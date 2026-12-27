import Metal
import MetalKit
import SwiftUI
import UIKit
import simd

/// 主雷達底下的 Apple 地圖地面。用與 v2.08 相同的
/// MVP 把 34×34m 快照貼成透視 quad，不改雷達建模。
@MainActor
struct RadarMapGroundView: UIViewRepresentable {
    @ObservedObject var engine: WarningEngine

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
        renderer.engine = engine
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.renderer?.engine = engine
        if let metal = uiView as? MTKView {
            metal.isPaused = !engine.isRunning || !engine.radarMapEnabled
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        if let metal = uiView as? MTKView {
            metal.isPaused = true
            metal.delegate = nil
        }
        coordinator.renderer?.engine = nil
        coordinator.renderer = nil
    }

    @MainActor
    final class Coordinator {
        var renderer: Renderer?

        @MainActor
        final class Renderer: NSObject, MTKViewDelegate {
            weak var engine: WarningEngine?
            private let device: MTLDevice
            private let queue: MTLCommandQueue
            private let pipeline: MTLRenderPipelineState
            private let loader: MTKTextureLoader
            private var currentSeq: Int64 = 0
            private var currentTexture: MTLTexture?
            private var previousTexture: MTLTexture?
            private var loadingSeq: Int64 = 0
            private var failedSeq: Int64 = 0
            private var fadeStart: TimeInterval = 0
            private var shownCorners: [[Double]]?
            private var lastValidAt: TimeInterval = 0

            init?(device: MTLDevice) {
                guard let queue = device.makeCommandQueue(),
                      let library = try? device.makeLibrary(
                        source: Self.shaderSource, options: nil),
                      let vertex = library.makeFunction(name: "mapVertex"),
                      let fragment = library.makeFunction(name: "mapFragment")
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
                self.device = device
                self.queue = queue
                self.pipeline = pipeline
                self.loader = MTKTextureLoader(device: device)
            }

            nonisolated func mtkView(
                _ view: MTKView, drawableSizeWillChange size: CGSize
            ) {}

            nonisolated func draw(in view: MTKView) {
                MainActor.assumeIsolated { drawMain(in: view) }
            }

            private func drawMain(in view: MTKView) {
                guard let engine,
                      engine.isRunning,
                      engine.radarMapEnabled,
                      view.drawableSize.width > 1,
                      view.drawableSize.height > 1,
                      let drawable = view.currentDrawable,
                      let pass = view.currentRenderPassDescriptor,
                      let command = queue.makeCommandBuffer()
                else { return }

                let fields = engine.mapOverlay.fields()
                loadTextureIfNeeded(engine: engine, fields: fields)
                // fields 瞬斷時以最後四角+紋理續顯，與 Canvas
                // 黑底遮蓋同源，不閃黑。
                if fields.seq != nil {
                    lastValidAt = ProcessInfo.processInfo.systemUptime
                }
                let withinGrace = ProcessInfo.processInfo.systemUptime
                    - lastValidAt <= 3
                let corners = (fields.seq == currentSeq ? fields.corners : nil)
                    ?? (withinGrace && shownCorners?.count == 4
                        ? shownCorners : nil)
                if fields.seq == currentSeq, fields.corners?.count == 4 {
                    shownCorners = fields.corners
                }

                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                guard let encoder = command.makeRenderCommandEncoder(
                    descriptor: pass) else { return }

                if let corners, corners.count == 4,
                   let texture = currentTexture,
                   corners.allSatisfy({ $0.count == 2 && $0[0].isFinite && $0[1].isFinite }) {
                    drawMap(encoder: encoder, view: view, corners: corners,
                            texture: texture, fields: fields)
                }
                encoder.endEncoding()
                command.present(drawable)
                command.commit()
            }

            private func loadTextureIfNeeded(
                engine: WarningEngine, fields: MapOverlayController.Fields
            ) {
                guard let seq = fields.seq, seq != currentSeq,
                      seq != failedSeq, seq != loadingSeq else { return }
                guard let image = engine.mapOverlay.currentImage(),
                      image.seq == seq else {
                    failedSeq = seq
                    return
                }
                loadingSeq = seq
                loader.newTexture(cgImage: image.cgImage,
                                  options: [.SRGB: false]) { [weak self] texture, _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.loadingSeq == seq else { return }
                        self.loadingSeq = 0
                        guard let texture else {
                            self.failedSeq = seq
                            return
                        }
                        self.previousTexture = self.currentTexture
                        self.currentTexture = texture
                        self.currentSeq = seq
                        self.fadeStart = ProcessInfo.processInfo.systemUptime
                    }
                }
            }

            private func drawMap(
                encoder: MTLRenderCommandEncoder,
                view: MTKView,
                corners: [[Double]],
                texture: MTLTexture,
                fields: MapOverlayController.Fields
            ) {
                let width = max(Double(view.bounds.width), 1)
                let height = max(Double(view.bounds.height), 1)
                let cam = RadarV208.makeCamera(width: width, height: height)
                var uniforms = MapUniforms(
                    mvp: Self.matrix(cam.mvp),
                    alpha: Self.mapAlpha(fields: fields),
                    fade: previousTexture == nil ? 1 : Float(min(
                        1, (ProcessInfo.processInfo.systemUptime - fadeStart) / 0.3)))
                let uv: [(Float, Float)] = [(0, 0), (1, 0), (1, 1), (0, 1)]
                let order = [0, 1, 2, 0, 2, 3]
                var vertices: [MapVertex] = order.map { i in
                    MapVertex(
                        position: SIMD3(Float(corners[i][0]), 0.008,
                                        Float(-corners[i][1])),
                        uv: SIMD2(uv[i].0, uv[i].1))
                }
                encoder.setRenderPipelineState(pipeline)
                encoder.setVertexBytes(
                    &vertices,
                    length: MemoryLayout<MapVertex>.stride * vertices.count,
                    index: 0)
                encoder.setVertexBytes(
                    &uniforms, length: MemoryLayout<MapUniforms>.stride, index: 1)
                encoder.setFragmentBytes(
                    &uniforms, length: MemoryLayout<MapUniforms>.stride, index: 1)
                encoder.setFragmentTexture(previousTexture ?? texture, index: 0)
                encoder.setFragmentTexture(texture, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                                       vertexCount: vertices.count)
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

            private static func mapAlpha(
                fields: MapOverlayController.Fields
            ) -> Float {
                let acc = fields.accuracyM ?? 99
                var a: Double = acc <= 5 ? 0.97 : acc <= 10 ? 0.95
                    : acc <= 15 ? 0.93 : acc <= 25 ? 0.88 : 0.82
                let ageMs = Double(fields.ageMs ?? 0)
                if ageMs > 30000 { a *= 0.85 }
                return Float(a)
            }

            private static let shaderSource = """
            #include <metal_stdlib>
            using namespace metal;
            struct MapUniforms {
                float4x4 mvp;
                float alpha;
                float fade;
            };
            struct MapIn {
                float3 position;
                float pad;
                float2 uv;
                float2 pad2;
            };
            struct MapOut {
                float4 position [[position]];
                float2 uv;
                float2 world;
            };
            vertex MapOut mapVertex(
                const device MapIn* verts [[buffer(0)]],
                constant MapUniforms& u [[buffer(1)]],
                uint vid [[vertex_id]]) {
                MapOut out;
                out.position = u.mvp * float4(verts[vid].position, 1.0);
                out.uv = verts[vid].uv;
                out.world = float2(verts[vid].position.x, -verts[vid].position.z);
                return out;
            }
            fragment float4 mapFragment(
                MapOut in [[stage_in]],
                constant MapUniforms& u [[buffer(1)]],
                texture2d<float> prevTex [[texture(0)]],
                texture2d<float> curTex [[texture(1)]]) {
                constexpr sampler s(address::clamp_to_edge, filter::linear);
                float4 c = mix(prevTex.sample(s, in.uv),
                               curTex.sample(s, in.uv), u.fade);
                float r = length(in.world);
                float a = u.alpha * (1.0 - smoothstep(14.0, 15.5, r));
                float luma = dot(c.rgb, float3(0.299, 0.587, 0.114));
                float3 boosted = clamp(mix(float3(luma), c.rgb, 1.25), 0.0, 1.0);
                return float4(boosted, a);
            }
            """
        }
    }
}

private struct MapUniforms {
    var mvp: simd_float4x4
    var alpha: Float
    var fade: Float
    var pad0: Float = 0
    var pad1: Float = 0
}

private struct MapVertex {
    var position: SIMD3<Float>
    var pad: Float = 0
    var uv: SIMD2<Float>
    var pad2: SIMD2<Float> = .zero
}
