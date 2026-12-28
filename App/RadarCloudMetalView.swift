import Metal
import MetalKit
import SwiftUI
import UIKit
import simd

/// 主雷達點雲：v2.00 `bridge.js` 的 jitter、heightLUT、
/// 軟圓 splat 與透視點大小，用 Metal 畫在格線之上、
/// 人物模型之下。不改雷達相機與距離設計。
@MainActor
struct RadarCloudMetalView: UIViewRepresentable {
    var stale: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = Coordinator.Renderer(device: device)
        else {
            let fallback = UIView()
            fallback.backgroundColor = .clear
            fallback.isOpaque = false
            fallback.isUserInteractionEnabled = false
            return fallback
        }
        let view = MTKView(frame: .zero, device: device)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.preferredFramesPerSecond = 60
        view.isUserInteractionEnabled = false
        view.delegate = renderer
        context.coordinator.renderer = renderer
        renderer.stale = stale
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.renderer?.stale = stale
        if let metal = uiView as? MTKView {
            metal.isPaused = stale
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        if let metal = uiView as? MTKView {
            metal.isPaused = true
            metal.delegate = nil
        }
        coordinator.renderer = nil
    }

    @MainActor
    final class Coordinator {
        var renderer: Renderer?

        @MainActor
        final class Renderer: NSObject, MTKViewDelegate {
            var stale = false
            private let queue: MTLCommandQueue
            private let pipeline: MTLRenderPipelineState
            private var buffer: MTLBuffer?
            private var pointCount = 0
            private var cacheKey = ""
            private let heightLUT: [Float]

            init?(device: MTLDevice) {
                guard let queue = device.makeCommandQueue(),
                      let library = try? device.makeLibrary(
                        source: Self.shaderSource, options: nil),
                      let vertex = library.makeFunction(name: "pointVertex"),
                      let fragment = library.makeFunction(name: "pointFragment")
                else { return nil }
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vertex
                desc.fragmentFunction = fragment
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                guard let pipeline = try? device.makeRenderPipelineState(
                    descriptor: desc) else { return nil }
                self.queue = queue
                self.pipeline = pipeline
                self.heightLUT = Self.buildHeightLUT()
            }

            nonisolated func mtkView(
                _ view: MTKView, drawableSizeWillChange size: CGSize
            ) {}

            nonisolated func draw(in view: MTKView) {
                MainActor.assumeIsolated { drawMain(in: view) }
            }

            private func drawMain(in view: MTKView) {
                guard !stale,
                      view.bounds.width > 1,
                      view.bounds.height > 1,
                      view.drawableSize.width > 1,
                      view.drawableSize.height > 1,
                      let drawable = view.currentDrawable,
                      let pass = view.currentRenderPassDescriptor,
                      let command = queue.makeCommandBuffer()
                else { return }

                rebuildIfNeeded(device: view.device)
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                guard let encoder = command.makeRenderCommandEncoder(
                    descriptor: pass) else { return }
                if pointCount > 0, let buffer {
                    let width = Double(view.bounds.width)
                    let height = Double(view.bounds.height)
                    let cam = RadarV208.makeCamera(width: width, height: height)
                    let href = RadarV208.radarRefH(w: width, h: height)
                    let anchorA = Float(href / max(height, 1))
                    var uniforms = CloudUniforms(
                        mvp: Self.matrix(cam.mvp),
                        scale: Float(view.drawableSize.height) * anchorA * 0.96)
                    encoder.setRenderPipelineState(pipeline)
                    encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                    encoder.setVertexBytes(
                        &uniforms,
                        length: MemoryLayout<CloudUniforms>.stride,
                        index: 1)
                    encoder.drawPrimitives(
                        type: .point, vertexStart: 0, vertexCount: pointCount)
                }
                encoder.endEncoding()
                command.present(drawable)
                command.commit()
            }

            private func rebuildIfNeeded(device: MTLDevice?) {
                let stamp = CloudGaussianClient.shared.displayGridStamp()
                let key = "\(stamp.seq)-\(stamp.live)-\(stamp.w)-\(stamp.h)-\(stamp.cell)"
                guard key != cacheKey else { return }
                cacheKey = key
                guard stamp.live, let device else {
                    pointCount = 0
                    buffer = nil
                    return
                }
                let snap = CloudGaussianClient.shared.displaySnapshot()
                guard let grid = snap.gridData, !grid.isEmpty else {
                    pointCount = 0
                    buffer = nil
                    return
                }
                let points = Self.buildPoints(
                    grid: grid, height: snap.heightData,
                    gw: max(snap.gridW, 1), gh: max(snap.gridH, 1),
                    cell: (snap.cellM.isFinite && snap.cellM >= 0.01
                           && snap.cellM <= 1) ? snap.cellM : 0.1,
                    lut: heightLUT)
                pointCount = points.count
                guard !points.isEmpty else {
                    buffer = nil
                    return
                }
                let bytes = points.count * MemoryLayout<CloudPoint>.stride
                buffer = points.withUnsafeBytes { raw in
                    device.makeBuffer(bytes: raw.baseAddress!,
                                      length: bytes,
                                      options: .storageModeShared)
                }
            }

            private static func buildPoints(
                grid: Data, height: Data?,
                gw: Int, gh: Int, cell: Double, lut: [Float]
            ) -> [CloudPoint] {
                guard grid.count >= gw * gh else { return [] }
                let heights = (height?.count == gw * gh) ? height : nil
                let yMax = Double(gh) * cell
                let rLo = max(0, Int(ceil((yMax - 8) / cell - 0.5)))
                let rHi = min(gh - 1, Int(floor((yMax - 0.15) / cell - 0.5)))
                guard rLo <= rHi else { return [] }
                var occupied = 0
                grid.withUnsafeBytes { raw in
                    let bytes = raw.bindMemory(to: UInt8.self)
                    for r in rLo...rHi {
                        if yMax - (Double(r) + 0.5) * cell > 5 { continue }
                        let base = r * gw
                        for c in 0..<gw where bytes[base + c] != 0 {
                            occupied += 1
                        }
                    }
                }
                let keepMod = max(1, Int(ceil(Double(occupied) / 1400.0)))
                let xMin = -Double(gw) * cell / 2
                let sizeBase = max(0.065, cell * 1.15)
                var points: [CloudPoint] = []
                points.reserveCapacity(9000)
                var r = rHi
                while r >= rLo {
                    let distC = yMax - (Double(r) + 0.5) * cell
                    let fade = max(0.5, min(1, 1.18 - distC / 13))
                    let aFade = max(0.5, min(1, 1.15 - distC / 14))
                    let alphaK = Float(0.78 * aFade)
                    let alphaU = Float(0.34 * aFade)
                    let size = Float(sizeBase + 0.035 * exp(-distC / 1.5))
                    let rowBase = r * gw
                    for c in 0..<gw {
                        let idx = rowBase + c
                        guard idx < grid.count, grid[idx] != 0 else { continue }
                        let mod = distC > 5 ? keepMod * 3 : keepMod
                        if mod > 1 && ((r * 3 + c) % mod) != 0 { continue }
                        let code = Int(heights?[idx] ?? 0)
                        let lo = code * 28
                        let cr = lut[lo] * Float(fade)
                        let cg = lut[lo + 1] * Float(fade)
                        let cb = lut[lo + 2] * Float(fade)
                        let alpha = code > 0 ? alphaK : alphaU
                        let latC = xMin + (Double(c) + 0.5) * cell
                        var hh = UInt32(truncatingIfNeeded: r) &* 374761393
                            &+ UInt32(truncatingIfNeeded: c) &* 668265263
                        hh = (hh ^ (hh >> 13)) &* 1274126177
                        let jx = (Double((hh >> 22) & 1023) / 1023.0 - 0.5)
                            * cell * 0.5
                        let jz = (Double((hh >> 12) & 1023) / 1023.0 - 0.5)
                            * cell * 0.5
                        let n = Int(lut[lo + 3])
                        for k2 in 0..<n {
                            if points.count >= 9000 { return points }
                            let yl = lut[lo + 5 + k2 * 2]
                            points.append(CloudPoint(
                                position: SIMD3(
                                    Float(latC + jx),
                                    lut[lo + 4 + k2 * 2],
                                    Float(-distC + jz)),
                                color: SIMD4(cr * yl, cg * yl, cb * yl, alpha),
                                size: size))
                        }
                    }
                    r -= 1
                }
                return points
            }

            /// 與 `WebUI/bridge.js` `buildHeightLUT()` 同式。
            private static func buildHeightLUT() -> [Float] {
                let ramp: [(Double, Double, Double, Double)] = [
                    (0, 0.18, 0.62, 0.56), (0.5, 0.34, 0.72, 0.29),
                    (1.0, 0.89, 0.79, 0.23), (1.7, 0.88, 0.47, 0.25),
                    (2.5, 0.78, 0.29, 0.78)
                ]
                var lut = [Float](repeating: 0, count: 256 * 28)
                for code in 0..<256 {
                    let known = code > 0
                    let hgt = known ? (code >= 255 ? 5.1 : Double(code) * 0.02) : 0.3
                    var cr = 0.78, cg = 0.29, cb = 0.78
                    for k in 1..<ramp.count {
                        if hgt <= ramp[k].0 || k == ramp.count - 1 {
                            let a = ramp[k - 1], b = ramp[k]
                            let t = max(0, min(1, (hgt - a.0) / (b.0 - a.0)))
                            cr = a.1 + (b.1 - a.1) * t
                            cg = a.2 + (b.2 - a.2) * t
                            cb = a.3 + (b.3 - a.3) * t
                            break
                        }
                    }
                    if !known {
                        let grey = (cr + cg + cb) / 3
                        cr = cr * 0.45 + grey * 0.55
                        cg = cg * 0.45 + grey * 0.55
                        cb = cb * 0.45 + grey * 0.55
                    }
                    let o = code * 28
                    lut[o] = Float(cr)
                    lut[o + 1] = Float(cg)
                    lut[o + 2] = Float(cb)
                    let step = max(0.26, hgt / 9)
                    var n = 0
                    var y = 0.09
                    while y <= hgt + 0.01 && n < 12 {
                        lut[o + 4 + n * 2] = Float(y)
                        lut[o + 5 + n * 2] = Float(0.82 + 0.18 * min(1, y / hgt))
                        n += 1
                        y += step
                    }
                    lut[o + 3] = Float(n)
                }
                return lut
            }

            private static func matrix(_ mvp: [Double]) -> simd_float4x4 {
                guard mvp.count == 16 else { return matrix_identity_float4x4 }
                return simd_float4x4(columns: (
                    SIMD4(Float(mvp[0]), Float(mvp[1]), Float(mvp[2]), Float(mvp[3])),
                    SIMD4(Float(mvp[4]), Float(mvp[5]), Float(mvp[6]), Float(mvp[7])),
                    SIMD4(Float(mvp[8]), Float(mvp[9]), Float(mvp[10]), Float(mvp[11])),
                    SIMD4(Float(mvp[12]), Float(mvp[13]), Float(mvp[14]), Float(mvp[15]))
                ))
            }

            private static let shaderSource = """
            #include <metal_stdlib>
            using namespace metal;
            struct CloudUniforms {
                float4x4 mvp;
                float scale;
            };
            struct PointIn {
                float3 position;
                float4 color;
                float size;
            };
            struct PointOut {
                float4 position [[position]];
                float4 color;
                float pointSize [[point_size]];
            };
            vertex PointOut pointVertex(
                const device PointIn* verts [[buffer(0)]],
                constant CloudUniforms& u [[buffer(1)]],
                uint vid [[vertex_id]]) {
                PointOut out;
                float4 mv = u.mvp * float4(verts[vid].position, 1.0);
                out.position = mv;
                out.color = verts[vid].color;
                out.pointSize = clamp(
                    verts[vid].size * u.scale / max(1.0, mv.w),
                    2.0, 34.0);
                return out;
            }
            fragment float4 pointFragment(
                PointOut in [[stage_in]],
                float2 pointCoord [[point_coord]]) {
                float d = length(pointCoord - float2(0.5));
                float a = in.color.a * smoothstep(0.5, 0.22, d);
                if (a < 0.01) discard_fragment();
                return float4(in.color.rgb, a);
            }
            """
        }
    }
}

private struct CloudUniforms {
    var mvp: simd_float4x4
    var scale: Float
}

private struct CloudPoint {
    var position: SIMD3<Float>
    var color: SIMD4<Float>
    var size: Float
}
