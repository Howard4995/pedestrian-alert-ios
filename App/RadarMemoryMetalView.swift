import Metal
import MetalKit
import SwiftUI
import UIKit
import simd

/// 記憶幽靈改走 Metal：柱線 + 圓點，相機與 Canvas 同一套
/// `RadarV208.makeCamera`。只在記憶 seq／尺寸變化時重建緩衝。
/// 顯示 only，不進警告。
@MainActor
struct RadarMemoryMetalView: UIViewRepresentable {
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
        view.preferredFramesPerSecond = 30
        view.isUserInteractionEnabled = false
        view.delegate = renderer
        context.coordinator.renderer = renderer
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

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
            private let queue: MTLCommandQueue
            private let pointPipeline: MTLRenderPipelineState
            private let linePipeline: MTLRenderPipelineState
            private var pointBuffer: MTLBuffer?
            private var lineBuffer: MTLBuffer?
            private var pointCount = 0
            private var lineCount = 0
            private var cacheKey = ""

            init?(device: MTLDevice) {
                guard let queue = device.makeCommandQueue(),
                      let library = try? device.makeLibrary(
                        source: Self.shaderSource, options: nil),
                      let pointVertex = library.makeFunction(
                        name: "memoryPointVertex"),
                      let pointFragment = library.makeFunction(
                        name: "memoryPointFragment"),
                      let lineVertex = library.makeFunction(
                        name: "memoryLineVertex"),
                      let lineFragment = library.makeFunction(
                        name: "memoryLineFragment")
                else { return nil }

                func pipeline(vertex: MTLFunction, fragment: MTLFunction)
                    -> MTLRenderPipelineState? {
                    let desc = MTLRenderPipelineDescriptor()
                    desc.vertexFunction = vertex
                    desc.fragmentFunction = fragment
                    desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                    desc.colorAttachments[0].isBlendingEnabled = true
                    desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                    desc.colorAttachments[0].destinationRGBBlendFactor =
                        .oneMinusSourceAlpha
                    desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                    desc.colorAttachments[0].destinationAlphaBlendFactor =
                        .oneMinusSourceAlpha
                    return try? device.makeRenderPipelineState(
                        descriptor: desc)
                }
                guard let pointPipeline = pipeline(
                    vertex: pointVertex, fragment: pointFragment),
                      let linePipeline = pipeline(
                        vertex: lineVertex, fragment: lineFragment)
                else { return nil }
                self.queue = queue
                self.pointPipeline = pointPipeline
                self.linePipeline = linePipeline
            }

            nonisolated func mtkView(
                _ view: MTKView, drawableSizeWillChange size: CGSize
            ) {}

            nonisolated func draw(in view: MTKView) {
                MainActor.assumeIsolated { drawMain(in: view) }
            }

            private func drawMain(in view: MTKView) {
                guard view.bounds.width > 1,
                      view.bounds.height > 1,
                      view.drawableSize.width > 1,
                      view.drawableSize.height > 1,
                      let drawable = view.currentDrawable,
                      let pass = view.currentRenderPassDescriptor,
                      let command = queue.makeCommandBuffer()
                else { return }

                rebuildIfNeeded(device: view.device, view: view)
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor =
                    MTLClearColorMake(0, 0, 0, 0)
                guard let encoder = command.makeRenderCommandEncoder(
                    descriptor: pass) else { return }

                let width = Double(view.bounds.width)
                let height = Double(view.bounds.height)
                let cam = RadarV208.makeCamera(width: width, height: height)
                var uniforms = MemoryUniforms(
                    mvp: Self.matrix(cam.mvp),
                    pointSize: Float(5 * view.contentScaleFactor))

                if lineCount > 0, let lineBuffer {
                    encoder.setRenderPipelineState(linePipeline)
                    encoder.setVertexBuffer(lineBuffer, offset: 0, index: 0)
                    encoder.drawPrimitives(
                        type: .triangle, vertexStart: 0,
                        vertexCount: lineCount)
                }
                if pointCount > 0, let pointBuffer {
                    encoder.setRenderPipelineState(pointPipeline)
                    encoder.setVertexBuffer(pointBuffer, offset: 0, index: 0)
                    encoder.setVertexBytes(
                        &uniforms,
                        length: MemoryLayout<MemoryUniforms>.stride,
                        index: 1)
                    encoder.drawPrimitives(
                        type: .point, vertexStart: 0,
                        vertexCount: pointCount)
                }
                encoder.endEncoding()
                command.present(drawable)
                command.commit()
            }

            private func rebuildIfNeeded(device: MTLDevice?, view: MTKView) {
                let stamp = CloudGaussianClient.shared.displayMemoryStamp()
                let width = Int(view.bounds.width.rounded())
                let height = Int(view.bounds.height.rounded())
                let key = "\(stamp.seq)-\(stamp.live)-\(stamp.w)-\(stamp.h)-\(stamp.cell)-\(stamp.version)-\(width)-\(height)"
                guard key != cacheKey else { return }
                cacheKey = key
                guard stamp.live, let device else {
                    pointCount = 0
                    lineCount = 0
                    pointBuffer = nil
                    lineBuffer = nil
                    return
                }
                let cloud = CloudGaussianClient.shared.displaySnapshot()
                let cells = RadarV208.memoryDrawCells(
                    grid: cloud.memoryData,
                    heightGrid: cloud.memoryHeightData,
                    memoryW: cloud.memoryW,
                    memoryH: cloud.memoryH,
                    memoryCellM: cloud.memoryCellM,
                    memoryVersion: cloud.memoryVersion)
                let viewW = Double(width)
                let viewH = Double(height)
                let cam = RadarV208.makeCamera(width: viewW, height: viewH)
                var points: [MemoryVertex] = []
                var lines: [MemoryLineVertex] = []
                points.reserveCapacity(cells.count)
                lines.reserveCapacity(cells.count * 6)
                for cell in cells {
                    // 後方超過 -3m 不畫，額度規則與 Canvas 相同。
                    if cell.fwd < -RadarV208.rearPlaneM { continue }
                    let dist = abs(cell.fwd)
                    let dot = RadarV208.memoryRGBA(
                        code: cell.code, dist: dist, top: true)
                    points.append(MemoryVertex(
                        position: SIMD3(Float(cell.lat), Float(cell.h),
                                        Float(-cell.fwd)),
                        color: dot))
                    if cell.h > 0.12,
                       let base = cam.project(cell.lat, 0.02, -cell.fwd),
                       let top = cam.project(cell.lat, cell.h, -cell.fwd),
                       abs(top.x - cam.width / 2) < cam.width,
                       top.y > -cam.height, top.y < cam.height + 50,
                       abs(base.x - cam.width / 2) < cam.width,
                       base.y > -50, base.y < cam.height + 50 {
                        let line = RadarV208.memoryRGBA(
                            code: cell.code, dist: dist, top: false)
                        Self.appendThickLine(
                            base: base, top: top, color: line,
                            width: 1.2, viewW: viewW, viewH: viewH,
                            into: &lines)
                    }
                }
                pointCount = points.count
                lineCount = lines.count
                pointBuffer = Self.makeBuffer(device: device, vertices: points)
                lineBuffer = Self.makeLineBuffer(device: device, vertices: lines)
            }

            private static func appendThickLine(
                base: CGPoint, top: CGPoint, color: SIMD4<Float>,
                width: Double, viewW: Double, viewH: Double,
                into lines: inout [MemoryLineVertex]
            ) {
                let dx = top.x - base.x
                let dy = top.y - base.y
                let len = hypot(dx, dy)
                guard len > 0.2, viewW > 1, viewH > 1 else { return }
                let nx = CGFloat(-dy / len * width / 2)
                let ny = CGFloat(dx / len * width / 2)
                func ndc(_ p: CGPoint) -> SIMD2<Float> {
                    SIMD2(Float(p.x / viewW * 2 - 1),
                          Float(1 - p.y / viewH * 2))
                }
                let a = ndc(CGPoint(x: base.x + nx, y: base.y + ny))
                let b = ndc(CGPoint(x: base.x - nx, y: base.y - ny))
                let c = ndc(CGPoint(x: top.x + nx, y: top.y + ny))
                let d = ndc(CGPoint(x: top.x - nx, y: top.y - ny))
                lines.append(MemoryLineVertex(position: a, color: color))
                lines.append(MemoryLineVertex(position: b, color: color))
                lines.append(MemoryLineVertex(position: c, color: color))
                lines.append(MemoryLineVertex(position: c, color: color))
                lines.append(MemoryLineVertex(position: b, color: color))
                lines.append(MemoryLineVertex(position: d, color: color))
            }

            private static func makeBuffer(
                device: MTLDevice, vertices: [MemoryVertex]
            ) -> MTLBuffer? {
                guard !vertices.isEmpty else { return nil }
                let bytes = vertices.count * MemoryLayout<MemoryVertex>.stride
                return vertices.withUnsafeBytes { raw in
                    device.makeBuffer(bytes: raw.baseAddress!,
                                      length: bytes,
                                      options: .storageModeShared)
                }
            }

            private static func makeLineBuffer(
                device: MTLDevice, vertices: [MemoryLineVertex]
            ) -> MTLBuffer? {
                guard !vertices.isEmpty else { return nil }
                let bytes = vertices.count * MemoryLayout<MemoryLineVertex>.stride
                return vertices.withUnsafeBytes { raw in
                    device.makeBuffer(bytes: raw.baseAddress!,
                                      length: bytes,
                                      options: .storageModeShared)
                }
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
            struct MemoryUniforms {
                float4x4 mvp;
                float pointSize;
            };
            struct MemoryIn {
                float3 position;
                float4 color;
            };
            struct MemoryOut {
                float4 position [[position]];
                float4 color;
                float pointSize [[point_size]];
            };
            vertex MemoryOut memoryPointVertex(
                const device MemoryIn* verts [[buffer(0)]],
                constant MemoryUniforms& u [[buffer(1)]],
                uint vid [[vertex_id]]) {
                MemoryOut out;
                out.position = u.mvp * float4(verts[vid].position, 1.0);
                out.color = verts[vid].color;
                out.pointSize = u.pointSize;
                return out;
            }
            fragment float4 memoryPointFragment(
                MemoryOut in [[stage_in]],
                float2 pointCoord [[point_coord]]) {
                float d = length(pointCoord - float2(0.5));
                if (d > 0.5) discard_fragment();
                return in.color;
            }
            struct LineIn {
                float2 position;
                float2 pad;
                float4 color;
            };
            vertex MemoryOut memoryLineVertex(
                const device LineIn* verts [[buffer(0)]],
                uint vid [[vertex_id]]) {
                MemoryOut out;
                out.position = float4(verts[vid].position, 0.0, 1.0);
                out.color = verts[vid].color;
                out.pointSize = 1.0;
                return out;
            }
            fragment float4 memoryLineFragment(MemoryOut in [[stage_in]]) {
                return in.color;
            }
            """
        }
    }
}

private struct MemoryUniforms {
    var mvp: simd_float4x4
    var pointSize: Float
}

private struct MemoryVertex {
    var position: SIMD3<Float>
    var color: SIMD4<Float>
}

private struct MemoryLineVertex {
    var position: SIMD2<Float>
    var pad: SIMD2<Float> = .zero
    var color: SIMD4<Float>
}
