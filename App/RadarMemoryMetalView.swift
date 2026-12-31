import Metal
import MetalKit
import SwiftUI
import UIKit
import simd

/// 記憶幽靈改走 Metal：柱線 + 圓點，相機與 Canvas 同一套
/// `RadarV208.makeCamera`。只在記憶 seq／尺寸變化時重建緩衝。
/// v2.37 補幀：CGM1 10Hz 兩包間整層幽靈剛體外推，
/// 補到本層 30Hz 繪製率，不重建 buffer。主路徑用伺服器
/// pose（memory_v 4，速度含側移）；無 pose 時 fallback
/// 陀螺儀轉向 + 計步器平移（GPS／融合速度不進補幀）。
/// 柱線與圓點同吃
/// 這顆 MVP（柱線存 3D 底／頂，shader 投影後沿螢幕垂直
/// 方向偏移出 1.2pt 線寬），不脫節。顯示 only，不進警告。
@MainActor
struct RadarMemoryMetalView: UIViewRepresentable {
    /// 計步器單獨步速來源（顯示 only）：新鮮可用才回值，
    /// 否則 nil（平移補幀量 0）。不強制開啟速度融合。
    var speedProvider: () -> Double? = { nil }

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
        renderer.speedProvider = speedProvider
        context.coordinator.renderer = renderer
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.renderer?.speedProvider = speedProvider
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
            private let queue: MTLCommandQueue
            private let pointPipeline: MTLRenderPipelineState
            private let linePipeline: MTLRenderPipelineState
            private let wallPipeline: MTLRenderPipelineState
            private var pointBuffer: MTLBuffer?
            private var lineBuffer: MTLBuffer?
            private var wallBuffer: MTLBuffer?
            private var pointCount = 0
            private var lineCount = 0
            private var wallCount = 0
            private var cacheKey = ""
            var speedProvider: () -> Double? = { nil }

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
                        name: "memoryLineFragment"),
                      let wallVertex = library.makeFunction(
                        name: "memoryWallVertex"),
                      let wallFragment = library.makeFunction(
                        name: "memoryWallFragment")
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
                        vertex: lineVertex, fragment: lineFragment),
                      let wallPipeline = pipeline(
                        vertex: wallVertex, fragment: wallFragment)
                else { return nil }
                self.queue = queue
                self.pointPipeline = pointPipeline
                self.linePipeline = linePipeline
                self.wallPipeline = wallPipeline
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

                let stamp = CloudGaussianClient.shared
                    .displayMemoryStamp()
                rebuildIfNeeded(device: view.device, view: view,
                                stamp: stamp)
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor =
                    MTLClearColorMake(0, 0, 0, 0)
                guard let encoder = command.makeRenderCommandEncoder(
                    descriptor: pass) else { return }

                let width = Double(view.bounds.width)
                let height = Double(view.bounds.height)
                let cam = RadarV208.makeCamera(width: width, height: height)
                // 補幀主路徑（伺服器 pose，memory_v 4）：
                // 相機MVP × RotY(Δyaw外推) × T(transX,0,transZ)，
                // 速度向量含側移（MemoryYawCompensator
                // poseTransform 推導）。
                // Fallback（無 pose，舊伺服器）：陀螺儀轉向
                // 相機MVP × T(z+計步器speed×dt) × RotY(-積分)，
                // GPS／融合速度不進補幀路徑。
                let mvp: simd_float4x4
                if let poseRot = stamp.poseRotationRad {
                    mvp = Self.matrix(cam.mvp)
                        * Self.rotationY(Float(poseRot))
                        * Self.translation(
                            x: Float(stamp.poseTransX),
                            z: Float(stamp.poseTransZ))
                } else {
                    let translation = MemoryYawCompensator
                        .translationM(speedMps: speedProvider(),
                                      elapsedSec: stamp.ageSec)
                    mvp = Self.matrix(cam.mvp)
                        * Self.translation(
                            x: 0, z: Float(translation))
                        * Self.rotationY(
                            Float(stamp.yawRotationRad))
                }
                let scale = Float(view.contentScaleFactor)
                var uniforms = MemoryUniforms(
                    mvp: mvp,
                    params: SIMD4(Float(5 * view.contentScaleFactor),
                                  Float(view.drawableSize.width),
                                  Float(view.drawableSize.height),
                                  0.6 * scale))

                // v2.39 靜態牆面先畫（淺灰連續面），
                // 頂點為未補幀 3D、同吃上方 MVP，pose
                // 補幀與幽靈層同等適用；點柱畫在其上。
                if wallCount > 0, let wallBuffer {
                    encoder.setRenderPipelineState(wallPipeline)
                    encoder.setVertexBuffer(wallBuffer, offset: 0, index: 0)
                    encoder.setVertexBytes(
                        &uniforms,
                        length: MemoryLayout<MemoryUniforms>.stride,
                        index: 1)
                    encoder.drawPrimitives(
                        type: .triangle, vertexStart: 0,
                        vertexCount: wallCount)
                }
                if lineCount > 0, let lineBuffer {
                    encoder.setRenderPipelineState(linePipeline)
                    encoder.setVertexBuffer(lineBuffer, offset: 0, index: 0)
                    encoder.setVertexBytes(
                        &uniforms,
                        length: MemoryLayout<MemoryUniforms>.stride,
                        index: 1)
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

            private func rebuildIfNeeded(
                device: MTLDevice?, view: MTKView,
                stamp: CloudGaussianClient.DisplayMemoryStamp
            ) {
                let width = Int(view.bounds.width.rounded())
                let height = Int(view.bounds.height.rounded())
                let key = "\(stamp.seq)-\(stamp.live)-\(stamp.w)-\(stamp.h)-\(stamp.cell)-\(stamp.version)-\(width)-\(height)"
                guard key != cacheKey else { return }
                cacheKey = key
                guard stamp.live, let device else {
                    pointCount = 0
                    lineCount = 0
                    wallCount = 0
                    pointBuffer = nil
                    lineBuffer = nil
                    wallBuffer = nil
                    return
                }
                let cloud = CloudGaussianClient.shared.displaySnapshot()
                let cells = RadarV208.memoryDrawCells(
                    grid: cloud.memoryData,
                    heightGrid: cloud.memoryHeightData,
                    memoryW: cloud.memoryW,
                    memoryH: cloud.memoryH,
                    memoryCellM: cloud.memoryCellM,
                    memoryVersion: cloud.memoryVersion,
                    staticMask: cloud.memoryStaticMask)
                // v2.39 牆面 quad 與 Canvas 共用幾何
                // （memoryWallQuads，上限 2000 近優先）；
                // mask 缺席/畸形時空陣列 = 點狀 fallback。
                var walls: [MemoryVertex] = []
                for quad in RadarV208.memoryWallQuads(
                    grid: cloud.memoryData,
                    heightGrid: cloud.memoryHeightData,
                    staticMask: cloud.memoryStaticMask,
                    memoryW: cloud.memoryW,
                    memoryH: cloud.memoryH,
                    memoryCellM: cloud.memoryCellM,
                    memoryVersion: cloud.memoryVersion) {
                    let z = Float(-quad.fwd)
                    let bl = MemoryVertex(
                        position: SIMD3(Float(quad.lat0), 0.02, z),
                        color: RadarV208.wallRGBA)
                    let br = MemoryVertex(
                        position: SIMD3(Float(quad.lat1), 0.02, z),
                        color: RadarV208.wallRGBA)
                    let tr = MemoryVertex(
                        position: SIMD3(Float(quad.lat1),
                                        Float(quad.h), z),
                        color: RadarV208.wallRGBA)
                    let tl = MemoryVertex(
                        position: SIMD3(Float(quad.lat0),
                                        Float(quad.h), z),
                        color: RadarV208.wallRGBA)
                    walls.append(contentsOf: [bl, br, tr, bl, tr, tl])
                }
                wallCount = walls.count
                wallBuffer = Self.makeBuffer(device: device,
                                             vertices: walls)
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
                        // 柱線存 3D 底／頂（未補幀座標），
                        // 與圓點同吃 uniform MVP；上方 2D
                        // 投影只作近 eye 爆座標的取捨檢查，
                        // 補幀轉角 ≤150ms 內量級不改取捨。
                        let line = RadarV208.memoryRGBA(
                            code: cell.code, dist: dist, top: false)
                        Self.appendColumnLine(
                            lat: Float(cell.lat),
                            baseH: 0.02, topH: Float(cell.h),
                            z: Float(-cell.fwd), color: line,
                            into: &lines)
                    }
                }
                pointCount = points.count
                lineCount = lines.count
                pointBuffer = Self.makeBuffer(device: device, vertices: points)
                lineBuffer = Self.makeLineBuffer(device: device, vertices: lines)
            }

            /// 一柱六頂點（兩三角形）：每頂點帶 3D 底／頂
            /// 兩端 + side（左右偏移標記 ±1）+ t（0=底、
            /// 1=頂）。shader 以同一 MVP 投影兩端，沿螢幕
            /// 垂直方向偏移出 1.2pt 線寬（uniform 半寬）。
            private static func appendColumnLine(
                lat: Float, baseH: Float, topH: Float, z: Float,
                color: SIMD4<Float>,
                into lines: inout [MemoryLineVertex]
            ) {
                func vertex(side: Float, t: Float) -> MemoryLineVertex {
                    MemoryLineVertex(
                        baseSide: SIMD4(lat, baseH, z, side),
                        topT: SIMD4(lat, topH, z, t),
                        color: color)
                }
                lines.append(vertex(side: 1, t: 0))
                lines.append(vertex(side: -1, t: 0))
                lines.append(vertex(side: 1, t: 1))
                lines.append(vertex(side: 1, t: 1))
                lines.append(vertex(side: -1, t: 0))
                lines.append(vertex(side: -1, t: 1))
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

            /// 平移 T(x, 0, z)：補幀把幽靈往身後／側邊推。
            private static func translation(x: Float, z: Float)
                -> simd_float4x4 {
                simd_float4x4(columns: (
                    SIMD4(1, 0, 0, 0),
                    SIMD4(0, 1, 0, 0),
                    SIMD4(0, 0, 1, 0),
                    SIMD4(x, 0, z, 1)
                ))
            }

            /// RotY(θ)：x' = x·cosθ + z·sinθ，
            /// z' = -x·sinθ + z·cosθ（column-major）。
            private static func rotationY(_ theta: Float)
                -> simd_float4x4 {
                let c = cos(theta), s = sin(theta)
                return simd_float4x4(columns: (
                    SIMD4(c, 0, -s, 0),
                    SIMD4(0, 1, 0, 0),
                    SIMD4(s, 0, c, 0),
                    SIMD4(0, 0, 0, 1)
                ))
            }

            private static let shaderSource = """
            #include <metal_stdlib>
            using namespace metal;
            struct MemoryUniforms {
                float4x4 mvp;
                // x=pointSize(px) y/z=viewport(px)
                // w=柱線半寬(px，1.2pt/2 * scale)
                float4 params;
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
                out.pointSize = u.params.x;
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
                float4 baseSide; // xyz=柱底3D, w=side(+-1)
                float4 topT;     // xyz=柱頂3D, w=t(0底1頂)
                float4 color;
            };
            vertex MemoryOut memoryLineVertex(
                const device LineIn* verts [[buffer(0)]],
                constant MemoryUniforms& u [[buffer(1)]],
                uint vid [[vertex_id]]) {
                LineIn v = verts[vid];
                float4 clipBase = u.mvp * float4(v.baseSide.xyz, 1.0);
                float4 clipTop = u.mvp * float4(v.topT.xyz, 1.0);
                float4 clip = mix(clipBase, clipTop, v.topT.w);
                MemoryOut out;
                out.color = v.color;
                out.pointSize = 1.0;
                float wBase = max(clipBase.w, 1e-4);
                float wTop = max(clipTop.w, 1e-4);
                float2 ndcBase = clipBase.xy / wBase;
                float2 ndcTop = clipTop.xy / wTop;
                // 螢幕空間（px）方向，垂直偏移半寬。
                float2 dirPx = (ndcTop - ndcBase) * 0.5 * u.params.yz;
                float len = length(dirPx);
                float2 offsetNdc = float2(0.0);
                if (len > 0.2) {
                    float2 normalPx = float2(-dirPx.y, dirPx.x)
                        / len * u.params.w * v.baseSide.w;
                    offsetNdc = normalPx * 2.0 / u.params.yz;
                }
                float2 ndc = clip.xy / max(clip.w, 1e-4) + offsetNdc;
                out.position = float4(ndc * clip.w, clip.z, clip.w);
                return out;
            }
            fragment float4 memoryLineFragment(MemoryOut in [[stage_in]]) {
                return in.color;
            }
            vertex MemoryOut memoryWallVertex(
                const device MemoryIn* verts [[buffer(0)]],
                constant MemoryUniforms& u [[buffer(1)]],
                uint vid [[vertex_id]]) {
                MemoryOut out;
                out.position = u.mvp * float4(verts[vid].position, 1.0);
                out.color = verts[vid].color;
                out.pointSize = 1.0;
                return out;
            }
            fragment float4 memoryWallFragment(MemoryOut in [[stage_in]]) {
                return in.color;
            }
            """
        }
    }
}

private struct MemoryUniforms {
    var mvp: simd_float4x4
    /// x=pointSize(px)、y/z=viewport(px)、
    /// w=柱線半寬(px)。
    var params: SIMD4<Float>
}

private struct MemoryVertex {
    var position: SIMD3<Float>
    var color: SIMD4<Float>
}

private struct MemoryLineVertex {
    /// xyz=柱底 3D（lat, 0.02, -fwd），w=side（±1）。
    var baseSide: SIMD4<Float>
    /// xyz=柱頂 3D（lat, h, -fwd），w=t（0=底、1=頂）。
    var topT: SIMD4<Float>
    var color: SIMD4<Float>
}
