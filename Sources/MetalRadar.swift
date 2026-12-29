import Foundation
import Metal
import MetalKit
import SwiftUI
import UIKit
import simd

/// 原生 Metal 雷達層（顯示 only，絕不進警告/綠燈/方向決策）：
/// MTKView + MSL shader 真渲染雷達場景，置於 WKWebView 之下，
/// WebUI 雷達區透明、2D 標籤仍由 WebUI overlay 畫，JS 回報
/// bevWrap rect 供 Metal viewport/scissor 對齊版面（變化即送
/// ＋每秒重送；rect 未到不畫、不退 bounds 亂對齊）。
/// 覆蓋範圍（對齊 bridge.js drawBev3D WebGL 圖層順序）：
/// 地面、Apple 地圖 quad（雙紋理 crossfade，未知區以
/// 距離 bin 邊界 O(1) 判別 alpha 上限 0.28）、未知斜紋（地圖顯示中
/// 才畫，同 WebGL）、可見多邊形亮區/近盲區（原生
/// visiblePolygonForDisplay 與 payload 同源，Metal 端再以
/// blindZoneM/roll/hfov 交叉驗證，不符整區不宣稱）、走廊/
/// 格線/距離圈（只畫到可見覆蓋 coverM 內，無 ring 不畫，
/// 不在未知區暗示覆蓋）、人物盒（含距離未知放 8m、綠色
/// clear 色、地面不確定帶）、ego、雲端點雲、GPS 精度圈。
/// 未遷移：文字標籤/側牆線/圖例仍在 WebUI 2D overlay
/// （labels-only 路徑照畫）；警告目標外框（WebGL lines）
/// Metal 未畫。ego 外圈用 #E9EBEE（WebGL #FFFFFF，零白
/// 維持的刻意差異）。可見 ring 無法取得時（閘門關/未運行/
/// 驗證不符）整區未知：無亮區、無格線、地圖 alpha 上限
/// 0.28，不把未知區畫成已知地面；JS 保守重建 ring 的
/// 情況 Metal 不重建（保守未知，標籤圖例以 JS 為準）。
/// 頂點資料一律 MTLBuffer + setVertexBuffer（setVertexBytes
/// 上限 4KB，格線/斜紋/點雲皆超限必爆）；只有 Uniforms
/// （112B）走 setVertexBytes/setFragmentBytes。
/// 失敗（無 device/shader 編譯失敗/eligible 狀態下連續
/// >2 秒無成功幀）自動回退 WebGL（engine.metalRadarFailed，
/// async 派發避免 view update 中 publish），開關可手動關閉。
/// eligible = app active、view 在 window 且未被 sheet/設定
/// 遮住；背景/遮住/停繪間隔不計入失敗判定，不誤殺。
/// 30fps 目標（preferredFramesPerSecond=30），過熱不降速
/// （Howard 指示，顯示層亦保持 30），背景不繪。
/// PiP 不受影響（本層不接 PiPController，背景不繪）。
struct MetalRadarView: UIViewRepresentable {
    @ObservedObject var engine: WarningEngine

    func makeCoordinator() -> MetalRadarRenderer {
        MetalRadarRenderer(engine: engine)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        Self.capDrawableScale(view)
        if let device = MTLCreateSystemDefaultDevice() {
            view.device = device
            view.colorPixelFormat = .bgra8Unorm
            view.depthStencilPixelFormat = .depth32Float
            // 融合灰 #C8CCCF（零白）：scissor 外整片 drawable
            // 亦以此 clear，Metal 模式下 WebUI 背景透明，
            // 雷達外區域同為此灰（刻意，見回報）。
            view.clearColor = MTLClearColor(
                red: 200.0 / 255, green: 204.0 / 255,
                blue: 207.0 / 255, alpha: 1)
            view.preferredFramesPerSecond = 40  // v1.99 Howard 雷達上限40
            view.enableSetNeedsDisplay = false
            view.isPaused = false
            view.framebufferOnly = true
            context.coordinator.attach(device: device)
            view.delegate = context.coordinator
        } else {
            DispatchQueue.main.async { [weak engine] in
                MainActor.assumeIsolated {
                    engine?.metalRadarFailed = true
                }
            }
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        Self.capDrawableScale(view)
        context.coordinator.engine = engine
    }

    /// drawable 解析度上限 @2x：@3x 裝置像素量降約 55%
    /// （(2/3)^2），fragment 成本同比例降。scaleX/scaleY
    /// 由 drawableSize/bounds 推導，rectPx/圓角半徑/點
    /// 大小（含 pointSize clamp，misc.z 帶 scale 換算）
    /// 皆隨 drawable 等比，幾何/原點/距離比例不變，
    /// 只是雷達層以 @2x 渲染後放大顯示（標籤仍 WebUI
    /// 原生解析度）。@1x/@2x 裝置不動。
    static func capDrawableScale(_ view: MTKView) {
        let native = view.traitCollection.displayScale > 0
            ? view.traitCollection.displayScale
            : UIScreen.main.scale
        let capped = min(max(native, 1), 2)
        if abs(view.contentScaleFactor - capped) > 0.01 {
            view.contentScaleFactor = capped
        }
    }
}

private struct ColorVertex {
    var position: SIMD3<Float>
    var color: SIMD4<Float>
    // stride 32 與 MSL ColorIn 對齊（勿加 pad）
}

private struct PointVertex {
    var position: SIMD3<Float>
    var color: SIMD4<Float>
    var size: Float
    // stride 48 與 MSL PointIn 對齊（勿加 pad）
}

private struct MapVertex {
    var position: SIMD3<Float>
    var uv: SIMD2<Float>
    // stride 32 與 MSL MapIn 對齊（勿加 pad）
}

private struct Uniforms {
    var mvp: simd_float4x4
    var params: SIMD4<Float>   // alpha, corridorHalf, fade, hasRing
    var rect: SIMD4<Float>     // originX, originY, width, height (px)
    var misc: SIMD4<Float>     // viewportHeightPx, radiusPx,
                               // drawableScale, 0
}

/// MTLBuffer 重用池：每幀 5–7 個頂點 buffer 改 checkout
/// 既有容量（best-fit，容量以 2 的冪成長）寫入重用，
/// command buffer completion 後才 recycle——GPU 仍在讀
/// 的 buffer 絕不被下一幀覆寫（無 triple-buffer 猜測）。
/// 點雲另有三槽輪替：新 seq 只寫 inFlight==0 的槽，
/// 每幀繪製 retain、completion release，全忙時保留
/// dirty 下幀再上傳、續畫舊槽，不撕裂、不掉點雲。
/// completion 在 Metal 佇列回呼，故以 NSLock 保護，
/// @unchecked Sendable；checkout/acquire 只在 MainActor。
private final class MetalBufferPool: @unchecked Sendable {
    private let lock = NSLock()
    private var free: [MTLBuffer] = []
    private var cloudSlots: [MTLBuffer?] = [nil, nil, nil]
    private var cloudInFlight: [Int] = [0, 0, 0]

    private func grownCapacity(_ byteCount: Int) -> Int {
        var cap = 256
        while cap < byteCount { cap <<= 1 }
        return cap
    }

    func checkout(device: MTLDevice, byteCount: Int)
        -> MTLBuffer? {
        lock.lock()
        var best: Int?
        for i in free.indices where free[i].length >= byteCount {
            if best == nil
                || free[i].length < free[best!].length {
                best = i
            }
        }
        if let best {
            let buffer = free.remove(at: best)
            lock.unlock()
            return buffer
        }
        lock.unlock()
        return device.makeBuffer(
            length: grownCapacity(byteCount),
            options: .storageModeShared)
    }

    func recycle(_ buffers: [MTLBuffer]) {
        lock.lock()
        for buffer in buffers where free.count < 24 {
            free.append(buffer)
        }
        lock.unlock()
    }

    /// 取一空閒點雲槽（容量不足才成長重建該槽）；
    /// 三槽全被 in-flight 幀占用回 nil，呼叫端保留
    /// dirty 下幀重試。取得後由呼叫端在 MainActor
    /// 寫入、繪製前 retainCloudSlot。
    func acquireCloudSlot(device: MTLDevice, byteCount: Int)
        -> (index: Int, buffer: MTLBuffer)? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = cloudInFlight.firstIndex(of: 0)
        else { return nil }
        if let existing = cloudSlots[index],
           existing.length >= byteCount {
            return (index, existing)
        }
        guard let buffer = device.makeBuffer(
            length: grownCapacity(byteCount),
            options: .storageModeShared) else { return nil }
        cloudSlots[index] = buffer
        return (index, buffer)
    }

    func cloudBuffer(_ index: Int) -> MTLBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return cloudSlots[index]
    }

    func retainCloudSlot(_ index: Int) {
        lock.lock()
        cloudInFlight[index] += 1
        lock.unlock()
    }

    func releaseCloudSlot(_ index: Int) {
        lock.lock()
        cloudInFlight[index] = max(0, cloudInFlight[index] - 1)
        lock.unlock()
    }
}

@MainActor
final class MetalRadarRenderer: NSObject, MTKViewDelegate {
    weak var engine: WarningEngine?
    private var device: MTLDevice?
    private var queue: MTLCommandQueue?
    private var colorPipeline: MTLRenderPipelineState?
    private var pointPipeline: MTLRenderPipelineState?
    private var mapPipeline: MTLRenderPipelineState?
    private var depthWriteState: MTLDepthStencilState?
    private var depthNoWriteState: MTLDepthStencilState?
    private var failed = false
    /// 連續無成功幀起點：eligible 且逾 2 秒才失敗；
    /// ineligible（背景/sheet 遮住/停繪間隔）即重置。
    private var noSuccessSince =
        ProcessInfo.processInfo.systemUptime
    /// 啟動寬限：冷啟動 JS 載入＋首送 bevRect 可能逾 2 秒，
    /// 建立後 5 秒內不因無成功幀失敗（之後嚴格 2 秒）。
    private let initialGraceUntil =
        ProcessInfo.processInfo.systemUptime + 5
    private var lastDrawCallAt: TimeInterval = 0

    private var cloudSeq: Int64 = -1
    private var cloudPoints: [PointVertex] = []
    /// 點雲三槽輪替狀態：dirty=新 seq 待上傳至空閒槽，
    /// slot/drawCount=目前可畫的槽與點數（上傳失敗/
    /// 全忙時續畫舊槽舊點數，不空窗）。
    private var cloudDirty = false
    private var cloudSlot: Int?
    private var cloudDrawCount = 0
    private let bufferPool = MetalBufferPool()
    /// 靜態幾何常駐 buffer（建一次、永不改寫，多幀
    /// 並發讀安全）：地面兩色、距離圈 1–8m、ego。
    private var groundMapBuffer:
        (buffer: MTLBuffer, count: Int)?
    private var groundPlainBuffer:
        (buffer: MTLBuffer, count: Int)?
    private var ringBuffers:
        [(buffer: MTLBuffer, count: Int)?] =
        Array(repeating: nil, count: 8)
    private var egoBuffer: (buffer: MTLBuffer, count: Int)?
    /// key 快取（輸入未變跳過重算，key 全為精確值比較，
    /// 不量化、不改幾何）：斜紋/bins/overlay 基底以
    /// ring（＋mapActive）為 key，格線以 coverM，
    /// GPS 圈以 accuracyM（＋mapActive）。
    private var hatchCacheValid = false
    private var hatchCacheRing: [[Double]]?
    private var hatchCache: [ColorVertex] = []
    private var binsCacheValid = false
    private var binsCacheRing: [[Double]]?
    private var binsCache: [SIMD2<Float>]?
    private var overlayBaseCacheValid = false
    private var overlayBaseCacheRing: [[Double]]?
    private var overlayBaseCacheMapActive = false
    private var overlayBaseCache: [ColorVertex] = []
    private var gridCacheValid = false
    private var gridCacheCoverM: Float = 0
    private var gridCache: [ColorVertex] = []
    private var gpsCacheValid = false
    private var gpsCacheMapActive = false
    private var gpsCacheAcc: Double?
    private var gpsCache: [ColorVertex] = []
    private var mapCurSeq: Int64 = 0
    private var mapCurTex: MTLTexture?
    private var mapPrevTex: MTLTexture?
    private var mapFadeStart: TimeInterval = 0
    /// 紋理載入失敗的 seq：同 seq 不重試，新 seq
    /// （重產）才再試。
    private var mapFailedSeq: Int64 = 0
    /// v1.80 P0-2：非同步建紋理中的 seq；completion 只
    /// 接受仍為最新請求者，舊 seq 競態完成直接丟棄。
    private var mapLoadingSeq: Int64 = 0
    /// 目前紋理對應的 fields（四角/alpha 輸入）：新圖
    /// 非同步建紋理期間以舊 fields+舊紋理照畫，不空窗、
    /// 不拿新四角貼舊圖錯位。
    private var mapShownFields: MapOverlayController.Fields?
    private var textureLoader: MTKTextureLoader?

    init(engine: WarningEngine) {
        self.engine = engine
        super.init()
    }

    func attach(device: MTLDevice) {
        self.device = device
        queue = device.makeCommandQueue()
        textureLoader = MTKTextureLoader(device: device)
        do {
            let library = try device.makeLibrary(
                source: Self.shaderSource, options: nil)
            colorPipeline = try makePipeline(
                device: device, library: library,
                vertex: "colorVertex", fragment: "colorFragment")
            pointPipeline = try makePipeline(
                device: device, library: library,
                vertex: "pointVertex", fragment: "pointFragment")
            mapPipeline = try makePipeline(
                device: device, library: library,
                vertex: "mapVertex", fragment: "mapFragment")
            let writeDesc = MTLDepthStencilDescriptor()
            writeDesc.depthCompareFunction = .less
            writeDesc.isDepthWriteEnabled = true
            depthWriteState = device.makeDepthStencilState(
                descriptor: writeDesc)
            let noWriteDesc = MTLDepthStencilDescriptor()
            noWriteDesc.depthCompareFunction = .less
            noWriteDesc.isDepthWriteEnabled = false
            depthNoWriteState = device.makeDepthStencilState(
                descriptor: noWriteDesc)
            ensureStaticBuffers()
            if queue == nil || colorPipeline == nil
                || pointPipeline == nil || mapPipeline == nil {
                fail()
            }
        } catch {
            fail()
        }
    }

    private func makePipeline(
        device: MTLDevice, library: MTLLibrary,
        vertex: String, fragment: String
    ) throws -> MTLRenderPipelineState {
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: vertex)
        desc.fragmentFunction = library.makeFunction(name: fragment)
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].rgbBlendOperation = .add
        desc.colorAttachments[0].alphaBlendOperation = .add
        desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        desc.colorAttachments[0].destinationRGBBlendFactor =
            .oneMinusSourceAlpha
        desc.colorAttachments[0].sourceAlphaBlendFactor = .one
        desc.colorAttachments[0].destinationAlphaBlendFactor =
            .oneMinusSourceAlpha
        desc.depthAttachmentPixelFormat = .depth32Float
        return try device.makeRenderPipelineState(descriptor: desc)
    }

    /// 失敗旗標 async 派發：attach 在 makeUIView（view
    /// update 中）呼叫，同步 publish @Published 會觸發
    /// SwiftUI「publishing changes from within view updates」。
    /// failed 本地旗標同步立起防重入；weak self 使已被
    /// 移除的舊 renderer 不誤殺重建後的新層。
    private func fail() {
        guard !failed else { return }
        failed = true
        DispatchQueue.main.async { [weak self, weak engine] in
            MainActor.assumeIsolated {
                guard let self, self.failed else { return }
                engine?.metalRadarFailed = true
            }
        }
    }

    // MTKViewDelegate 回呼不保證主執行緒隔離宣告相容：
    // nonisolated 入口 + assumeIsolated 進主執行緒實作
    // （MTKView 實務上在主執行緒呼叫 delegate）。
    nonisolated func mtkView(
        _ view: MTKView, drawableSizeWillChange size: CGSize
    ) {
        // 換螢幕/系統重設 scale 時重套 @2x 上限；已在
        // 上限時 capDrawableScale 不寫入，不觸發 resize
        // 迴圈。
        MainActor.assumeIsolated {
            MetalRadarView.capDrawableScale(view)
        }
    }

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { drawMain(in: view) }
    }

    private func drawMain(in view: MTKView) {
        let now = ProcessInfo.processInfo.systemUptime
        // 停繪間隔（背景/sheet 遮住 display link 暫停）：
        // 恢復首幀重置失敗時鐘，不拿遮住期間誤殺。
        if lastDrawCallAt > 0, now - lastDrawCallAt > 0.5 {
            noSuccessSince = now
        }
        lastDrawCallAt = now
        guard !failed, let engine else { return }
        let covered = engine.webSettingsOpen
            || view.window?.rootViewController?
                .presentedViewController != nil
        let eligible = engine.metalRadarEnabled
            && !engine.metalRadarFailed
            && UIApplication.shared.applicationState == .active
            && view.window != nil
            && !view.isHidden && view.alpha > 0.01
            && !covered
        guard eligible else {
            // 背景/被遮/關閉期間不計失敗，時鐘持續重置。
            noSuccessSince = now
            return
        }
        func checkFailure() {
            if now >= self.initialGraceUntil,
               now - self.noSuccessSince > 2 { self.fail() }
        }
        // bevRect 未到不畫、不退 bounds（錯位雷達比空白
        // 更誤導）；JS 每秒重送，逾 2 秒仍無 rect 視為
        // 失敗回退 WebGL，不留白雷達。
        let bounds = view.bounds
        let rect = engine.metalRadarRect.intersection(bounds)
        guard engine.metalRadarRect.width >= 50,
              engine.metalRadarRect.height >= 50,
              rect.width > 10, rect.height > 10 else {
            checkFailure()
            return
        }
        guard let queue,
              let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else {
            checkFailure()
            return
        }
        // metalDraw 樣本只記真正 encode 的幀：ineligible/
        // 被遮/rect 未到/drawable 未就緒的 early-return
        // 不記錄，避免近零樣本稀釋 p95（量測語意：雷達
        // 實際繪製 CPU 成本）。
        let _perf = PerfSignpost.start("metalDraw")
        defer { PerfSignpost.stop("metalDraw", _perf) }
        // 過熱不降速（Howard）：顯示層保持 30fps，
        // 不依 thermalState 調 preferredFramesPerSecond。

        let scaleX = view.drawableSize.width / max(bounds.width, 1)
        let scaleY = view.drawableSize.height / max(bounds.height, 1)
        let rectPx = SIMD4<Float>(
            Float(rect.minX * scaleX), Float(rect.minY * scaleY),
            Float(rect.width * scaleX), Float(rect.height * scaleY))
        // v1.85 Howard：雷達向下擴張不是放大。投影以
        // 參考高 href=min(h, w*0.97) 錨定頂部（同
        // bridge.js radarRefH）：原點/使用者/公尺位置
        // 不變，擴張區只延續地面/地圖背景。0.97 為
        // Howard 真機 v1.84 實量（高363/寬374pt）；
        // v1.85 誤用 1.04 使原點下移約21pt，v1.87 改回。
        // 上方也擴張後 top offset E=h-1.173w 錨定原點
        // 絕對位置（同 bridge.js radarTopOffset）：位置/
        // 視角高度/距離比例不變，多的高度只在上方露出
        // 更遠地面/地圖。橫向 href=h、E=0 同 v1.84。
        let expanded = rect.height > rect.width
        let href = expanded ? rect.width * 0.97 : rect.height
        let topOffset = expanded
            ? max(0, rect.height - rect.width * 1.173) : 0
        let anchorA = Float(href / max(rect.height, 1))
        let anchorB = 1 - anchorA
            - Float(2 * topOffset / max(rect.height, 1))
        let aspect = Float(rect.width / max(href, 1))
        var mvp = Self.perspective(
            fovY: 50 * .pi / 180, aspect: aspect, near: 0.1, far: 60)
            * Self.lookAt(eye: SIMD3(0, 3.6, 3.2),
                          center: SIMD3(0, 0, -2.4),
                          up: SIMD3(0, 1, 0))
        // clipY' = a*clipY + (1-a-2E/h)*clipW（原點錨定）
        for c in 0..<4 {
            mvp[c][1] = anchorA * mvp[c][1]
                + anchorB * mvp[c][3]
        }
        var uniforms = Uniforms(
            mvp: mvp, params: SIMD4(1, Float(GroundGeometry.corridorHalfWidthM), 1, 0), rect: rectPx,
            misc: SIMD4(Float(href * scaleY),
                        Float(28 * scaleX), Float(scaleY), 0))

        let ring = validatedRing(engine: engine)
        let mapFields = engine.mapOverlay.fields()
        updateMapTexture(engine: engine, fields: mapFields)
        updateCloudPoints()
        // 新 seq 紋理未就緒：沿用舊 seq 的 fields+紋理
        // 照畫（地圖仍可顯示時）；fields 無 seq（關閉/
        // heading 過期/GPS 不合格）即不畫，不留舊圖。
        let shownFields: MapOverlayController.Fields? =
            mapCurSeq == mapFields.seq ? mapFields
            : (mapFields.seq != nil
               && mapShownFields?.seq == mapCurSeq
               ? mapShownFields : nil)
        if mapCurSeq == mapFields.seq, mapFields.seq != nil {
            mapShownFields = mapFields
        }
        let mapDrawn = shownFields?.corners?.count == 4
            && mapCurTex != nil
        let scene = buildScene(engine: engine, ring: ring,
                               mapActive: mapDrawn,
                               fields: mapFields)

        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer
                .makeRenderCommandEncoder(descriptor: descriptor)
        else {
            checkFailure()
            return
        }
        encoder.setViewport(MTLViewport(
            originX: Double(rectPx.x), originY: Double(rectPx.y),
            width: Double(rectPx.z), height: Double(rectPx.w),
            znear: 0, zfar: 1))
        encoder.setScissorRect(MTLScissorRect(
            x: Int(rectPx.x), y: Int(rectPx.y),
            width: Int(rectPx.z), height: Int(rectPx.w)))

        // 本幀 checkout 的池 buffer，completion 後回收。
        var frameBuffers: [MTLBuffer] = []
        frameBuffers.reserveCapacity(7)
        var drawnCloudSlot: Int?
        ensureStaticBuffers()
        // 地面（不透明、寫深度；常駐靜態 buffer）
        var ok = true
        if let ground = mapDrawn ? groundMapBuffer
            : groundPlainBuffer {
            ok = drawColorBuffer(
                encoder, buffer: ground.buffer,
                count: ground.count, uniforms: &uniforms,
                depthWrite: true)
        } else {
            ok = false
        }
        // 地圖 quad（透明、不寫深度；未知區 alpha 上限
        // 在 shader 以 ring 距離 bin 邊界執行）
        if mapDrawn, let corners = shownFields?.corners,
           let curTex = mapCurTex {
            let fade = mapPrevTex == nil ? Float(1) : Float(min(
                1, (now - mapFadeStart) / 0.3))
            uniforms.params = SIMD4(
                mapAlpha(fields: shownFields ?? mapFields,
                         hasRing: ring != nil),
                Float(GroundGeometry.corridorHalfWidthM),
                fade, ring != nil ? 1 : 0)
            ok = drawMap(encoder, corners: corners,
                         uniforms: &uniforms,
                         bins: cachedRingBins(ring: ring),
                         prev: mapPrevTex ?? curTex,
                         cur: curTex,
                         frameBuffers: &frameBuffers) && ok
            uniforms.params = SIMD4(1, Float(GroundGeometry.corridorHalfWidthM), 1, 0)
        }
        // 未知斜紋（地圖之上、只在未知區；同 WebGL，
        // 地圖未顯示時不畫，靠無亮區/無格線標未知；
        // ring 未變用快取頂點，不重跑 PIP）
        if mapDrawn {
            ok = drawColor(encoder,
                           vertices: cachedHatch(ring: ring),
                           uniforms: &uniforms,
                           depthWrite: false,
                           frameBuffers: &frameBuffers) && ok
        }
        // 可見亮區/近盲區/走廊/色帶/人物不確定帶（透明）
        ok = drawColor(encoder, vertices: scene.overlay,
                       uniforms: &uniforms, depthWrite: false,
                       frameBuffers: &frameBuffers) && ok
        // 人物（不透明、寫深度遮擋點雲）
        ok = drawColor(encoder, vertices: scene.solid,
                       uniforms: &uniforms, depthWrite: true,
                       frameBuffers: &frameBuffers) && ok
        // ego（常駐靜態 buffer，序同原 solid 尾端）
        if let egoBuffer {
            ok = drawColorBuffer(
                encoder, buffer: egoBuffer.buffer,
                count: egoBuffer.count, uniforms: &uniforms,
                depthWrite: true) && ok
        } else {
            ok = false
        }
        // 雲端點雲（透明、不寫深度；三槽輪替重用，
        // 新 seq 只寫空閒槽，全忙保留 dirty 下幀再傳、
        // 本幀續畫舊槽，不覆寫 GPU 讀取中的 buffer）
        if let pointPipeline {
            if cloudDirty {
                if cloudPoints.isEmpty {
                    cloudDrawCount = 0
                    cloudDirty = false
                } else if let device,
                          let acquired = bufferPool
                            .acquireCloudSlot(
                                device: device,
                                byteCount: cloudPoints.count
                                    * MemoryLayout<PointVertex>
                                        .stride) {
                    cloudPoints.withUnsafeBytes { raw in
                        acquired.buffer.contents().copyMemory(
                            from: raw.baseAddress!,
                            byteCount: raw.count)
                    }
                    cloudSlot = acquired.index
                    cloudDrawCount = cloudPoints.count
                    cloudDirty = false
                }
            }
            if cloudDrawCount > 0, let slot = cloudSlot,
               let buffer = bufferPool.cloudBuffer(slot) {
                encoder.setRenderPipelineState(pointPipeline)
                if let depthNoWriteState {
                    encoder.setDepthStencilState(depthNoWriteState)
                }
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                encoder.setVertexBytes(
                    &uniforms,
                    length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(
                    &uniforms,
                    length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.drawPrimitives(
                    type: .point, vertexStart: 0,
                    vertexCount: cloudDrawCount)
                bufferPool.retainCloudSlot(slot)
                drawnCloudSlot = slot
            }
        }
        // 格線/距離圈/GPS 精度圈（透明，最上層同 WebGL
        // lines；序 grid→rings→GPS 同原單一 buffer，
        // 距離圈常駐靜態 buffer 只畫到 coverM 內）
        ok = drawColor(encoder, vertices: scene.grid,
                       uniforms: &uniforms, depthWrite: false,
                       frameBuffers: &frameBuffers) && ok
        for d in 1...8 where Float(d) <= scene.coverM {
            if let ringBuffer = ringBuffers[d - 1] {
                ok = drawColorBuffer(
                    encoder, buffer: ringBuffer.buffer,
                    count: ringBuffer.count,
                    uniforms: &uniforms,
                    depthWrite: false) && ok
            } else {
                ok = false
            }
        }
        ok = drawColor(encoder, vertices: scene.gps,
                       uniforms: &uniforms, depthWrite: false,
                       frameBuffers: &frameBuffers) && ok
        encoder.endEncoding()
        // 池 buffer/點雲槽在 GPU 完成後才回收/釋放，
        // 下一幀 checkout 絕不拿到仍在被讀的 buffer。
        let pool = bufferPool
        let buffersToRecycle = frameBuffers
        let cloudSlotToRelease = drawnCloudSlot
        commandBuffer.addCompletedHandler { _ in
            pool.recycle(buffersToRecycle)
            if let cloudSlotToRelease {
                pool.releaseCloudSlot(cloudSlotToRelease)
            }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        if ok {
            noSuccessSince = now
        } else {
            checkFailure()
        }
    }

    /// 頂點 MTLBuffer（setVertexBytes 上限 4KB 不可用於
    /// 場景幾何）：向池 checkout 既有容量寫入重用，
    /// 本幀 buffer 登記 frameBuffers，completion 回收。
    private func pooledBuffer<T>(
        _ vertices: [T], frameBuffers: inout [MTLBuffer]
    ) -> MTLBuffer? {
        guard let device, !vertices.isEmpty else { return nil }
        guard let buffer = bufferPool.checkout(
            device: device,
            byteCount: vertices.count
                * MemoryLayout<T>.stride) else { return nil }
        vertices.withUnsafeBytes { raw in
            buffer.contents().copyMemory(
                from: raw.baseAddress!, byteCount: raw.count)
        }
        frameBuffers.append(buffer)
        return buffer
    }

    /// 靜態幾何常駐 buffer：建一次、永不改寫。
    private func makeStaticBuffer<T>(_ vertices: [T])
        -> (buffer: MTLBuffer, count: Int)? {
        guard let device, !vertices.isEmpty else { return nil }
        let buffer = vertices.withUnsafeBytes { raw in
            device.makeBuffer(bytes: raw.baseAddress!,
                              length: raw.count,
                              options: .storageModeShared)
        }
        guard let buffer else { return nil }
        return (buffer, vertices.count)
    }

    @discardableResult
    private func drawColor(
        _ encoder: MTLRenderCommandEncoder,
        vertices: [ColorVertex], uniforms: inout Uniforms,
        depthWrite: Bool, frameBuffers: inout [MTLBuffer]
    ) -> Bool {
        guard !vertices.isEmpty else { return true }
        guard let buffer = pooledBuffer(
            vertices, frameBuffers: &frameBuffers)
        else { return false }
        return drawColorBuffer(
            encoder, buffer: buffer, count: vertices.count,
            uniforms: &uniforms, depthWrite: depthWrite)
    }

    @discardableResult
    private func drawColorBuffer(
        _ encoder: MTLRenderCommandEncoder,
        buffer: MTLBuffer, count: Int,
        uniforms: inout Uniforms, depthWrite: Bool
    ) -> Bool {
        guard let colorPipeline, count > 0 else { return false }
        encoder.setRenderPipelineState(colorPipeline)
        if let state = depthWrite ? depthWriteState
            : depthNoWriteState {
            encoder.setDepthStencilState(state)
        }
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms,
                               length: MemoryLayout<Uniforms>.stride,
                               index: 1)
        encoder.setFragmentBytes(
            &uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                               vertexCount: count)
        return true
    }

    @discardableResult
    private func drawMap(
        _ encoder: MTLRenderCommandEncoder,
        corners: [[Double]], uniforms: inout Uniforms,
        bins: [SIMD2<Float>]?, prev: MTLTexture, cur: MTLTexture,
        frameBuffers: inout [MTLBuffer]
    ) -> Bool {
        guard let mapPipeline, corners.count == 4,
              corners.allSatisfy({ $0.count == 2 })
        else { return false }
        let uv: [(Float, Float)] = [(0, 0), (1, 0), (1, 1), (0, 1)]
        let order = [0, 1, 2, 0, 2, 3]
        let vertices: [MapVertex] = order.map { i in
            MapVertex(
                position: SIMD3(Float(corners[i][0]), 0.008,
                                Float(-corners[i][1])),
                uv: SIMD2(uv[i].0, uv[i].1))
        }
        guard let buffer = pooledBuffer(
            vertices, frameBuffers: &frameBuffers) else {
            return false
        }
        // v1.80 P0-4：ring 預先摺成 80 個 0.1m 距離 bin
        // 的左右邊界區間，fragment 以 dist 直接索引 O(1)
        // 判未知區，不再逐像素跑最多 80 邊 PIP。無 ring
        // 綁 dummy 單點、params.w=0（shader 不讀，alpha
        // 已由 mapAlpha 上限 0.28）。bins 本身以 ring
        // 為 key 快取（cachedRingBins），buffer 走池。
        let ringBuffer = pooledBuffer(
            bins ?? [SIMD2<Float>(0, 0)],
            frameBuffers: &frameBuffers)
        guard let ringBuffer else { return false }
        encoder.setRenderPipelineState(mapPipeline)
        if let depthNoWriteState {
            encoder.setDepthStencilState(depthNoWriteState)
        }
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms,
                               length: MemoryLayout<Uniforms>.stride,
                               index: 1)
        encoder.setFragmentBytes(
            &uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentBuffer(ringBuffer, offset: 0, index: 2)
        encoder.setFragmentTexture(prev, index: 0)
        encoder.setFragmentTexture(cur, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                               vertexCount: vertices.count)
        return true
    }

    /// ring bins 快取：ring 精確未變不重摺 80 bin。
    private func cachedRingBins(ring: [[Double]]?)
        -> [SIMD2<Float>]? {
        if binsCacheValid, binsCacheRing == ring {
            return binsCache
        }
        let bins = Self.ringBins(ring: ring)
        binsCacheValid = true
        binsCacheRing = ring
        binsCache = bins
        return bins
    }

    // MARK: - 資料更新

    /// v1.80 P0-2：snapshot CGImage 非同步建紋理
    /// （MTKTextureLoader completion），draw 幀零解碼、
    /// 零同步上傳；新圖紋理未就緒前以 mapShownFields
    /// 舊四角+舊紋理照畫不空窗。seq 競態：completion
    /// 時 seq 已
    /// 不是最新請求（有更新圖）即丟棄舊紋理。
    private func updateMapTexture(
        engine: WarningEngine, fields: MapOverlayController.Fields
    ) {
        guard let seq = fields.seq, seq != mapCurSeq,
              seq != mapFailedSeq, seq != mapLoadingSeq
        else { return }
        guard let image = engine.mapOverlay.currentImage(),
              image.seq == seq,
              let loader = textureLoader else {
            mapFailedSeq = seq
            return
        }
        mapLoadingSeq = seq
        loader.newTexture(cgImage: image.cgImage,
                          options: [.SRGB: false]) {
            [weak self] texture, _ in
            // completion 佇列未定，跳回 MainActor 再碰狀態
            // （不可 assumeIsolated，非主執行緒會 trap）。
            Task { @MainActor [weak self] in
                guard let self, self.mapLoadingSeq == seq
                else { return }
                self.mapLoadingSeq = 0
                guard let texture else {
                    // 失敗記 seq，同 seq 不重試（新圖重產
                    // 換 seq 才再試）。v1.81：同時回退 WebGL
                    // 雷達——Metal 健康時 bridge 停送 JS 圖，
                    // 紋理失敗若不回退，JS 斷糧＋狀態假顯示
                    // 「顯示中」永久無地圖。回退後 bridge
                    // 補送 current 給 JS。
                    self.mapFailedSeq = seq
                    self.fail()
                    return
                }
                self.mapPrevTex = self.mapCurTex
                self.mapCurTex = texture
                self.mapCurSeq = seq
                self.mapFadeStart =
                    ProcessInfo.processInfo.systemUptime
            }
        }
    }

    /// v1.80 P0-4：配對列 ring（左近→遠＋右遠→近）摺成
    /// 80 個 0.1m 距離 bin 的保守左右邊界：bin 內左界
    /// 取 L(dist) 最大值、右界取 R(dist) 最小值（端點與
    /// 列 dist 處評估，L/R 分段線性極值必在該處），再
    /// 內縮 0.5mm；bin 未完全落在 [near, far] 內即空
    /// 區間。bin 判 inside 必為真 inside，邊界只往更
    /// 未知偏（alpha 上限 0.28 語意不變）。與 bridge.js
    /// ringBins 同演算法，ci/test_map_ring_bins.py 逐
    /// 像素比對原 PIP 驗證。無 ring 回 nil；形狀不符
    /// 回全空 bin（整區未知，不宣稱可見）。
    static func ringBins(ring: [[Double]]?) -> [SIMD2<Float>]? {
        guard let ring else { return nil }
        // 形狀不符：全空 bin（整區未知），不回 nil 讓
        // shader 在 hasRing=1 時讀 dummy buffer 越界。
        guard ring.count >= 4, ring.count % 2 == 0 else {
            return [SIMD2<Float>](
                repeating: SIMD2(1e9, -1e9), count: 80)
        }
        let rows = ring.count / 2
        var dists: [Double] = []
        var lefts: [Double] = []
        var rights: [Double] = []
        for i in 0..<rows {
            let lp = ring[i], rp = ring[ring.count - 1 - i]
            guard lp.count == 2, rp.count == 2,
                  lp.allSatisfy({ $0.isFinite }),
                  rp.allSatisfy({ $0.isFinite }),
                  abs(rp[1] - lp[1]) <= 0.01, lp[0] < rp[0],
                  dists.last.map({ lp[1] > $0 }) ?? true
            else {
                return [SIMD2<Float>](
                    repeating: SIMD2(1e9, -1e9), count: 80)
            }
            dists.append(lp[1]); lefts.append(lp[0])
            rights.append(rp[0])
        }
        func interp(_ values: [Double], _ d: Double) -> Double {
            if d <= dists[0] { return values[0] }
            if d >= dists[rows - 1] { return values[rows - 1] }
            var lo = 0, hi = rows - 1
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if dists[mid] <= d { lo = mid } else { hi = mid }
            }
            let t = (d - dists[lo]) / (dists[hi] - dists[lo])
            return values[lo] + t * (values[hi] - values[lo])
        }
        let empty = SIMD2<Float>(1e9, -1e9)
        var bins: [SIMD2<Float>] = []
        bins.reserveCapacity(80)
        for b in 0..<80 {
            let d0 = Double(b) * 0.1, d1 = d0 + 0.1
            guard d0 >= dists[0], d1 <= dists[rows - 1] else {
                bins.append(empty)
                continue
            }
            var samples = [d0, d1]
            for d in dists where d > d0 && d < d1 {
                samples.append(d)
            }
            let l = samples.map { interp(lefts, $0) }.max()!
                + 0.0005
            let r = samples.map { interp(rights, $0) }.min()!
                - 0.0005
            bins.append(l < r
                ? SIMD2(Float(l), Float(r)) : empty)
        }
        return bins
    }

    private func updateCloudPoints() {
        let snap = CloudGaussianClient.shared.snapshot()
        guard snap.gridData != nil, snap.gridSeq != cloudSeq else {
            if snap.gridData == nil {
                cloudPoints = []
                cloudDrawCount = 0
                cloudDirty = false
                cloudSlot = nil
            }
            return
        }
        cloudSeq = snap.gridSeq
        // v1.91 二進位砍法：直接讀 raw Data，不再 base64 解回。
        guard let gridData = snap.gridData else {
            cloudPoints = []
            cloudDrawCount = 0
            cloudDirty = false
            cloudSlot = nil
            return
        }
        let heightData = snap.heightData
        let gw = max(snap.gridW, 1), gh = max(snap.gridH, 1)
        let cell = snap.cellM > 0 ? snap.cellM : 0.1
        let grid = [UInt8](gridData)
        let heights = heightData.map { [UInt8]($0) } ?? []
        guard grid.count == gw * gh else {
            cloudPoints = []
            cloudDrawCount = 0
            cloudDirty = false
            cloudSlot = nil
            return
        }
        var points: [PointVertex] = []
        points.reserveCapacity(9000)
        let xMin = -Double(gw) * cell / 2
        let yMax = Double(gh) * cell
        outer: for r in stride(from: gh - 1, through: 0, by: -1) {
            let dist = yMax - (Double(r) + 0.5) * cell
            if dist < 0.15 || dist > 8 { continue }
            for c in 0..<gw {
                let idx = r * gw + c
                if grid[idx] == 0 { continue }
                let hCode = idx < heights.count ? heights[idx] : 0
                let height = hCode > 0
                    ? min(Double(hCode) * 0.02, 3.0) : 0.3
                let lat = xMin + (Double(c) + 0.5) * cell
                let color = Self.heightColor(height: height,
                                             known: hCode > 0,
                                             dist: dist)
                var y = 0.09
                while y <= height + 0.01 {
                    if points.count >= 9000 { break outer }
                    points.append(PointVertex(
                        position: SIMD3(Float(lat), Float(y),
                                        Float(-dist)),
                        color: color,
                        size: Float(max(0.065, cell * 1.15)
                            + 0.035 * exp(-dist / 1.5))))
                    y += max(0.18, height / 9)
                }
            }
        }
        cloudPoints = points
        // 上傳延到繪製時取空閒槽（見 drawMain 點雲段）；
        // 舊槽續畫至新槽就緒，不空窗。
        cloudDirty = true
    }

    /// 地圖 alpha（鏡像 bridge.js mapAlphaBase）：GPS
    /// accuracy 分級、圖齡衰減、未知區（無 ring）上限
    /// 0.40（v1.81 上調，舊 0.28 實機不可見）。報警不壓 alpha（v1.79 Howard 不要守衛設計）。
    /// ring 內/外逐 fragment 的 0.28 上限在 map shader。
    private func mapAlpha(
        fields: MapOverlayController.Fields,
        hasRing: Bool
    ) -> Float {
        let acc = fields.accuracyM ?? 99
        // v1.82（Howard 實機：太淡，前面確實有路）：
        // 地圖近乎不透明當地面，道路/路名要一眼可見；
        // 精度只做小幅分級＋文字標示，不再用淡化表
        // 不確定（淡化已被實機否決兩次）。
        var a: Double = acc <= 5 ? 0.97 : acc <= 10 ? 0.95
            : acc <= 15 ? 0.93 : acc <= 25 ? 0.88 : 0.82
        let ageMs = Double(fields.ageMs ?? 0)
        if ageMs > 30000 { a *= 0.85 }
        if !hasRing { a = min(a, 0.88) }
        return Float(a)
    }

    // MARK: - 可見多邊形

    /// 可見 ring：原生 visiblePolygonForDisplay（與
    /// payload 同源）＋鏡像 bridge.js nativeVisiblePolygon
    /// 的關鍵交叉驗證（配對列形狀/列距、前緣與 blindZoneM
    /// 一致、前緣交走廊、roll/hfov 合理）。任一不符回 nil
    /// 整區不宣稱可見（未知），不退保守重建冒充。
    private func validatedRing(
        engine: WarningEngine
    ) -> [[Double]]? {
        guard let ring = engine.visiblePolygonForDisplay(),
              ring.count >= 4, ring.count % 2 == 0,
              engine.blindZoneM > 0, engine.blindZoneM < 90,
              abs(engine.rollDeg) <= 25.5,
              engine.hfovDeg >= 10, engine.hfovDeg <= 70
        else { return nil }
        let rows = ring.count / 2
        var prevDist: Double?
        for i in 0..<rows {
            let lp = ring[i], rp = ring[ring.count - 1 - i]
            guard lp.count == 2, rp.count == 2,
                  lp.allSatisfy({ $0.isFinite }),
                  rp.allSatisfy({ $0.isFinite }),
                  abs(rp[1] - lp[1]) <= 0.01,
                  lp[1] >= 0.19, lp[1] <= 8.01,
                  lp[0] < rp[0] else { return nil }
            if let prevDist {
                let step = lp[1] - prevDist
                guard step >= 0.1, step <= 0.3 else { return nil }
            }
            prevDist = lp[1]
        }
        let nearD = ring[0][1]
        let nearLeft = ring[0][0]
        let nearRight = ring[ring.count - 1][0]
        guard nearD >= engine.blindZoneM - 0.35,
              nearD <= engine.blindZoneM + 0.45,
              nearRight >= -0.6, nearLeft <= 0.6 else { return nil }
        return ring
    }

    private func pointInPolygon(
        _ x: Double, _ y: Double, _ poly: [[Double]]
    ) -> Bool {
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let xi = poly[i][0], yi = poly[i][1]
            let xj = poly[j][0], yj = poly[j][1]
            if (yi > y) != (yj > y),
               x < (xj - xi) * (y - yi) / (yj - yi) + xi {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// 未知斜紋（鏡像 WebGL hatchG）：diagonal 線段中點
    /// 不在可見 ring 內才畫；無 ring 整體未知全覆蓋。
    private func hatchVertices(
        ring: [[Double]]?
    ) -> [ColorVertex] {
        var v: [ColorVertex] = []
        let color = Self.hex(0x5A6B7A, 0.12)
        var hx = -9.0
        while hx <= 9 {
            var hd = -1.0
            while hd <= 8 {
                let mx = hx + 0.16, md = hd + 0.16
                if ring == nil
                    || !pointInPolygon(mx, md, ring!) {
                    quad(&v,
                         [Float(hx), 0.016, Float(-hd)],
                         [Float(hx + 0.05), 0.016, Float(-hd)],
                         [Float(hx + 0.37), 0.016,
                          Float(-hd - 0.32)],
                         [Float(hx + 0.32), 0.016,
                          Float(-hd - 0.32)],
                         color: color)
                }
                hd += 0.45
            }
            hx += 0.45
        }
        return v
    }

    /// 斜紋快取：ring 精確未變不重跑逐格 PIP
    /// （41×21 格 × ring 邊）；ring 變才重建。
    private func cachedHatch(ring: [[Double]]?)
        -> [ColorVertex] {
        if hatchCacheValid, hatchCacheRing == ring {
            return hatchCache
        }
        let vertices = hatchVertices(ring: ring)
        hatchCacheValid = true
        hatchCacheRing = ring
        hatchCache = vertices
        return vertices
    }

    /// 綠色 clear 資格（鏡像 bridge.js greenPrerequisites
    /// ＋ obstacleMaxLevel，gen 欄原生無對應不驗）：任一
    /// 前置不成立不給綠，人物維持灰色，不假安全。
    private func greenClear(
        engine: WarningEngine, ringValid: Bool
    ) -> Bool {
        guard ringValid, engine.isRunning,
              engine.state.gateReady,
              engine.state.level == .clear,
              engine.state.modeLabel == "偵測中",
              engine.detectorReady, engine.cameraReady,
              engine.gyroFresh, engine.fps >= 3,
              engine.blindZoneM > 0, engine.blindZoneM <= 1.2,
              engine.tiltDeg >= 50, engine.tiltDeg <= 120,
              engine.tiltValid, abs(engine.rollDeg) <= 25,
              engine.depthOn, engine.depthReady,
              engine.depthFresh,
              engine.geometryCalibrated,
              engine.depthScaleCalibratedEffective,
              engine.soundOn, engine.soundChannelReady,
              !engine.muted, engine.muteRemaining == 0,
              engine.vibrationOn, engine.vibrationChannelReady,
              engine.wakeLockHeld,
              engine.warnTargetId == nil else { return false }
        return !engine.obstacles.contains {
            $0.level != .clear || $0.dist == nil
                || ($0.dist ?? 0) <= 6 || $0.tooClose
                || $0.depthUnknown || $0.lat == nil
        }
    }

    // MARK: - 幾何

    private func groundVertices(mapActive: Bool)
        -> [ColorVertex] {
        var v: [ColorVertex] = []
        // 地圖 active 時地面底色同 Apple Maps 深色路面
        // 深灰（Howard 2026-12-24），地圖邊緣外不跳色。
        // 遠邊延到 -120m：上方擴張區地面延續填滿，
        // 不留 clear 色橫帶（v1.87 驗證 P1）。
        quad(&v, [-14, 0, 3], [14, 0, 3], [80, 0, -120],
             [-80, 0, -120],
             color: Self.hex(mapActive ? 0x2D333F : 0xD6DADE, 1))
        return v
    }

    /// 距離圈 d 公尺（1–8）靜態幾何：座標只依 d，
    /// 建一次常駐 buffer，繪製時只畫 d <= coverM 者
    /// （同原「只到 coverM」語意，座標逐點不變）。
    private func ringVertices(d: Int) -> [ColorVertex] {
        var v: [ColorVertex] = []
        var prev: SIMD3<Float>?
        var a = -70.0
        while a <= 70 {
            let rad = Float(a * .pi / 180)
            let pt = SIMD3(sin(rad) * Float(d), 0.03,
                           -cos(rad) * Float(d))
            if let prev {
                quad(&v, prev, pt,
                     SIMD3(pt.x, 0.045, pt.z),
                     SIMD3(prev.x, 0.045, prev.z),
                     color: Self.hex(0x5A6B7A, 0.9))
            }
            prev = pt
            a += 5
        }
        return v
    }

    /// ego 平面原點圓點靜態幾何（外圈 #E9EBEE 零白，
    /// WebGL 為白）：座標固定，建一次常駐 buffer。
    private func egoVertices() -> [ColorVertex] {
        var v: [ColorVertex] = []
        for (r, hex, y) in [(Float(0.22), UInt32(0xE9EBEE),
                             Float(0.04)),
                            (Float(0.15), UInt32(0x2B2F36),
                             Float(0.05))] {
            for k in 0..<24 {
                let a0 = Float(k) / 24 * 2 * .pi
                let a1 = Float(k + 1) / 24 * 2 * .pi
                tri(&v, SIMD3(0, y, 0),
                    SIMD3(cos(a0) * r, y, sin(a0) * r),
                    SIMD3(cos(a1) * r, y, sin(a1) * r),
                    color: Self.hex(hex, 1))
            }
        }
        return v
    }

    /// 靜態 buffer 冪等建立（attach 時建、繪製時補建
    /// 失敗者；已建者不重建、不改寫）。
    private func ensureStaticBuffers() {
        if groundMapBuffer == nil {
            groundMapBuffer = makeStaticBuffer(
                groundVertices(mapActive: true))
        }
        if groundPlainBuffer == nil {
            groundPlainBuffer = makeStaticBuffer(
                groundVertices(mapActive: false))
        }
        if egoBuffer == nil {
            egoBuffer = makeStaticBuffer(egoVertices())
        }
        for d in 1...8 where ringBuffers[d - 1] == nil {
            ringBuffers[d - 1] = makeStaticBuffer(
                ringVertices(d: d))
        }
    }

    private struct Scene {
        var overlay: [ColorVertex] = []
        var solid: [ColorVertex] = []
        var grid: [ColorVertex] = []
        var gps: [ColorVertex] = []
        var coverM: Float = 0
    }

    /// overlay 基底（可見亮區/近盲區/走廊/色帶）：只依
    /// ring＋mapActive，精確未變跳過重算（人物不確定
    /// 帶另每幀 append 至副本，COW 不污染快取）。
    private func cachedOverlayBase(
        ring: [[Double]]?, mapActive: Bool, coverM: Float
    ) -> [ColorVertex] {
        if overlayBaseCacheValid,
           overlayBaseCacheRing == ring,
           overlayBaseCacheMapActive == mapActive {
            return overlayBaseCache
        }
        var v: [ColorVertex] = []
        if let ring {
            // 可見亮區（fan 三角化，同 WebGL）
            let c0 = SIMD3(Float(ring[0][0]), 0.012,
                           Float(-ring[0][1]))
            let bright = Self.hex(0xF4F6F8, mapActive ? 0.0 : 1)
            for i in 1..<(ring.count - 1) {
                tri(&v, c0,
                    SIMD3(Float(ring[i][0]), 0.012,
                          Float(-ring[i][1])),
                    SIMD3(Float(ring[i + 1][0]), 0.012,
                          Float(-ring[i + 1][1])),
                    color: bright)
            }
            // 近盲區扇形
            let nearD = ring[0][1]
            if nearD > 0.3 {
                tri(&v, SIMD3(0, 0.02, 0),
                    SIMD3(Float(ring[0][0]), 0.02,
                          Float(-ring[0][1])),
                    SIMD3(Float(ring[ring.count - 1][0]), 0.02,
                          Float(-ring[ring.count - 1][1])),
                    color: Self.hex(0xE8D9B0,
                                    mapActive ? 0.4 : 0.85))
            }
            // 走廊藍帶（總寬 60cm，只到 coverM）：半寬
            // 單一真相 corridorHalfWidthM，v2.38 雲端
            // 警告藍帶與此同寬，不再各寫死 0.3。
            let bandHalf = Float(
                GroundGeometry.corridorHalfWidthM)
            quad(&v, [-bandHalf, 0.025, 0],
                 [bandHalf, 0.025, 0],
                 [bandHalf, 0.025, -coverM],
                 [-bandHalf, 0.025, -coverM],
                 color: Self.hex(0x9CC4E8,
                                 mapActive ? 0.25 : 0.55))
            // 0.5m 交替色帶
            var bd: Float = 0
            while bd < coverM {
                if Int((bd * 2).rounded()) % 2 == 1 {
                    let far = min(coverM, bd + 0.5)
                    quad(&v,
                         [-2.5, 0.028, -bd], [2.5, 0.028, -bd],
                         [2.5, 0.028, -far], [-2.5, 0.028, -far],
                         color: Self.hex(0xC9D4DE,
                                         mapActive ? 0.0 : 0.35))
                }
                bd += 0.5
            }
        }
        overlayBaseCacheValid = true
        overlayBaseCacheRing = ring
        overlayBaseCacheMapActive = mapActive
        overlayBaseCache = v
        return v
    }

    /// 縱/橫格線：只依 coverM，精確未變跳過重算。
    private func cachedGridLines(coverM: Float)
        -> [ColorVertex] {
        if gridCacheValid, gridCacheCoverM == coverM {
            return gridCache
        }
        var v: [ColorVertex] = []
        var gx: Float = -2
        while gx <= 2.001 {
            let major = abs(gx.truncatingRemainder(
                dividingBy: 1)) < 0.01
            quad(&v,
                 [gx - 0.008, 0.032, 0], [gx + 0.008, 0.032, 0],
                 [gx + 0.008, 0.032, -coverM],
                 [gx - 0.008, 0.032, -coverM],
                 color: Self.hex(major ? 0x7E8FA0 : 0xA9B8C6,
                                 major ? 0.75 : 0.45))
            gx += 0.5
        }
        var gd: Float = 0.5
        while gd <= coverM + 0.001 {
            let major = abs(gd.truncatingRemainder(
                dividingBy: 1)) < 0.01
            quad(&v,
                 [-2.5, 0.032, -gd - 0.008],
                 [2.5, 0.032, -gd - 0.008],
                 [2.5, 0.032, -gd + 0.008],
                 [-2.5, 0.032, -gd + 0.008],
                 color: Self.hex(major ? 0x64798C : 0xA9B8C6,
                                 major ? 0.9 : 0.45))
            gd += 0.5
        }
        gridCacheValid = true
        gridCacheCoverM = coverM
        gridCache = v
        return v
    }

    /// GPS 精度圈 1:1（地圖顯示中才畫，同 WebGL）：
    /// 只依 mapActive＋accuracyM，精確未變跳過重算。
    private func cachedGpsCircle(
        mapActive: Bool, acc: Double?
    ) -> [ColorVertex] {
        if gpsCacheValid, gpsCacheMapActive == mapActive,
           gpsCacheAcc == acc {
            return gpsCache
        }
        var v: [ColorVertex] = []
        if mapActive, let acc, acc > 0 {
            var prev: SIMD3<Float>?
            var a = -180.0
            while a <= 180 {
                let rad = Float(a * .pi / 180)
                let pt = SIMD3(sin(rad) * Float(acc), 0.034,
                               -cos(rad) * Float(acc))
                if let prev, hypot(pt.x, pt.z) <= 9.5,
                   hypot(prev.x, prev.z) <= 9.5 {
                    quad(&v, prev, pt,
                         SIMD3(pt.x, 0.05, pt.z),
                         SIMD3(prev.x, 0.05, prev.z),
                         color: Self.hex(0x5C82C0, 0.95))
                }
                prev = pt
                a += 6
            }
        }
        gpsCacheValid = true
        gpsCacheMapActive = mapActive
        gpsCacheAcc = acc
        gpsCache = v
        return v
    }

    /// 場景幾何（鏡像 drawBev3D 的 g/lines/solidG）：
    /// overlay=可見亮區/近盲區/走廊/色帶/人物不確定帶，
    /// grid=格線（距離圈為常駐靜態 buffer、GPS 圈另
    /// 快取，繪製序 grid→rings→GPS 同原 lines），
    /// solid=人物（ego 為常駐靜態 buffer）。
    /// 無 ring 時走廊/格線/距離圈全不畫（未知不暗示覆蓋），
    /// coverM = ring 實際掃到最遠列。未變部分（overlay
    /// 基底/格線/GPS 圈）以精確 key 快取跳過重算；
    /// 人物與 greenClear 每幀照算（警告相關不快取）。
    private func buildScene(
        engine: WarningEngine, ring: [[Double]]?,
        mapActive: Bool, fields: MapOverlayController.Fields
    ) -> Scene {
        var scene = Scene()
        let rangeM: Float = 8
        if let ring {
            scene.coverM = Float(min(
                ring.map { $0[1] }.max() ?? 0, Double(rangeM)))
            scene.grid = cachedGridLines(coverM: scene.coverM)
        }
        scene.overlay = cachedOverlayBase(
            ring: ring, mapActive: mapActive,
            coverM: scene.coverM)
        scene.gps = cachedGpsCircle(
            mapActive: mapActive, acc: fields.accuracyM)
        // 人物（只畫 person，同 WebGL；距離未知放 8m
        // 邊緣標未知，2D 標籤由 WebUI overlay 顯示）
        if engine.isRunning {
            let green = greenClear(engine: engine,
                                   ringValid: ring != nil)
            for o in engine.obstacles
            where o.superClass == .person {
                let dist: Double
                let lat: Double
                let isWall = o.heightM != nil
                if isWall, let d = o.dist {
                    dist = min(max(d, 0.3), 8)
                    lat = min(max(o.lat ?? 0, -3.4), 3.4)
                } else if o.tooClose {
                    let br = min(max(o.bearing, -60), 60)
                        * .pi / 180
                    lat = sin(br) * 0.9
                    dist = cos(br) * 0.9
                } else if o.dist == nil {
                    let a2 = min(max(o.bearing * .pi / 180,
                                     -1.05), 1.05)
                    lat = sin(a2) * 8
                    dist = cos(a2) * 8
                } else if let d = o.dist {
                    dist = min(d, 8)
                    lat = min(max(o.lat ?? sin(
                        min(max(o.bearing, -60), 60) * .pi / 180) * d,
                        -3.4), 3.4)
                } else {
                    continue
                }
                let hex: UInt32 = !engine.state.gateReady
                    ? 0xBFC6CD
                    : o.level == .danger ? 0xC2452D
                    : o.level == .caution ? 0xD99A2B
                    : green ? 0x2E9E57 : 0x8A939E
                let color = Self.hex(hex, 1)
                // 地面半透明不確定帶（安全半寬）
                let bandHalf = Float(min(max(o.halfWidth, 0), 3.4))
                let depth: Float = isWall ? 0.15 : 0.30
                quad(&scene.overlay,
                     [Float(lat) - bandHalf, 0.035, Float(-dist)],
                     [Float(lat) + bandHalf, 0.035, Float(-dist)],
                     [Float(lat) + bandHalf, 0.035,
                      Float(-dist) - depth],
                     [Float(lat) - bandHalf, 0.035,
                      Float(-dist) - depth],
                     color: Self.hex(0x3A4652,
                                     o.widthTruncated ? 0.14 : 0.28))
                let cz = Float(-dist) - depth / 2
                if isWall, let heightM = o.heightM {
                    let w = Float(min(max(o.widthM ?? 0.3, 0.15), 8))
                    let h = Float(min(max(heightM, 0.15), 3))
                    box(&scene.solid, cx: Float(lat), y0: 0, cz: cz,
                        w: w, h: h, d: depth, color: color)
                } else {
                    let w = Float(min(max(o.widthM ?? 0.45, 0.15),
                                      0.6))
                    let cx = Float(lat)
                    box(&scene.solid, cx: cx - w * 0.24, y0: 0,
                        cz: cz, w: w * 0.33, h: 0.8, d: 0.18,
                        color: color)
                    box(&scene.solid, cx: cx + w * 0.24, y0: 0,
                        cz: cz, w: w * 0.33, h: 0.8, d: 0.18,
                        color: color)
                    box(&scene.solid, cx: cx, y0: 0.8, cz: cz,
                        w: w, h: 0.6, d: 0.24, color: color)
                    box(&scene.solid, cx: cx, y0: 1.42, cz: cz,
                        w: 0.26, h: 0.28, d: 0.26, color: color)
                }
            }
        }
        return scene
    }

    private func tri(
        _ v: inout [ColorVertex], _ a: SIMD3<Float>,
        _ b: SIMD3<Float>, _ c: SIMD3<Float>,
        color: SIMD4<Float>
    ) {
        v.append(ColorVertex(position: a, color: color))
        v.append(ColorVertex(position: b, color: color))
        v.append(ColorVertex(position: c, color: color))
    }

    private func quad(
        _ v: inout [ColorVertex], _ a: SIMD3<Float>,
        _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>,
        color: SIMD4<Float>
    ) {
        tri(&v, a, b, c, color: color)
        tri(&v, a, c, d, color: color)
    }

    private func box(
        _ v: inout [ColorVertex], cx: Float, y0: Float, cz: Float,
        w: Float, h: Float, d: Float, color: SIMD4<Float>
    ) {
        let x0 = cx - w / 2, x1 = cx + w / 2
        let z0 = cz - d / 2, z1 = cz + d / 2, y1 = y0 + h
        quad(&v, [x0, y1, z1], [x1, y1, z1], [x1, y1, z0],
             [x0, y1, z0], color: color)
        quad(&v, [x0, y0, z1], [x1, y0, z1], [x1, y1, z1],
             [x0, y1, z1], color: color)
        quad(&v, [x1, y0, z0], [x0, y0, z0], [x0, y1, z0],
             [x1, y1, z0], color: color)
        quad(&v, [x0, y0, z0], [x0, y0, z1], [x0, y1, z1],
             [x0, y1, z0], color: color)
        quad(&v, [x1, y0, z1], [x1, y0, z0], [x1, y1, z0],
             [x1, y1, z1], color: color)
    }

    // MARK: - 數學/顏色

    private static func hex(
        _ value: UInt32, _ alpha: Float
    ) -> SIMD4<Float> {
        SIMD4(Float((value >> 16) & 0xFF) / 255,
              Float((value >> 8) & 0xFF) / 255,
              Float(value & 0xFF) / 255, alpha)
    }

    private static func heightColor(
        height: Double, known: Bool, dist: Double
    ) -> SIMD4<Float> {
        let fade = Float(max(0.5, min(1, 1.15 - dist / 14)))
        if !known {
            return SIMD4(0.55, 0.58, 0.62, 0.34 * fade)
        }
        let t = Float(min(max(height / 2.5, 0), 1))
        // 低青綠 -> 綠 -> 黃 -> 橘 -> 高紫紅（近似 JS 色階）
        let stops: [(Float, SIMD3<Float>)] = [
            (0, SIMD3(0.1, 0.85, 0.75)),
            (0.35, SIMD3(0.2, 0.85, 0.3)),
            (0.6, SIMD3(0.95, 0.85, 0.2)),
            (0.8, SIMD3(0.95, 0.5, 0.15)),
            (1, SIMD3(0.75, 0.25, 0.85)),
        ]
        var rgb = stops[stops.count - 1].1
        for i in 1..<stops.count where t <= stops[i].0 {
            let span = stops[i].0 - stops[i - 1].0
            let k = span > 0 ? (t - stops[i - 1].0) / span : 0
            rgb = stops[i - 1].1 + k * (stops[i].1 - stops[i - 1].1)
            break
        }
        return SIMD4(rgb.x, rgb.y, rgb.z, 0.78 * fade)
    }

    private static func perspective(
        fovY: Float, aspect: Float, near: Float, far: Float
    ) -> simd_float4x4 {
        let f = 1 / tan(fovY / 2)
        // Metal clip z 0..1
        return simd_float4x4(columns: (
            SIMD4(f / aspect, 0, 0, 0),
            SIMD4(0, f, 0, 0),
            SIMD4(0, 0, far / (near - far), -1),
            SIMD4(0, 0, near * far / (near - far), 0)))
    }

    private static func lookAt(
        eye: SIMD3<Float>, center: SIMD3<Float>, up: SIMD3<Float>
    ) -> simd_float4x4 {
        let z = simd_normalize(eye - center)
        let x = simd_normalize(simd_cross(up, z))
        let y = simd_cross(z, x)
        return simd_float4x4(columns: (
            SIMD4(x.x, y.x, z.x, 0),
            SIMD4(x.y, y.y, z.y, 0),
            SIMD4(x.z, y.z, z.z, 0),
            SIMD4(-simd_dot(x, eye), -simd_dot(y, eye),
                  -simd_dot(z, eye), 1)))
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct Uniforms {
        float4x4 mvp;
        float4 params;
        float4 rect;
        float4 misc;
    };
    static bool outsideRounded(float2 frag, constant Uniforms& u) {
        float2 local = frag - u.rect.xy;
        float2 halfSize = u.rect.zw * 0.5;
        float2 q = abs(local - halfSize) - (halfSize - u.misc.y);
        float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0)
            - u.misc.y;
        return d > 0.0;
    }
    struct ColorIn { float3 position; float4 color; };
    struct ColorOut {
        float4 position [[position]];
        float4 color;
    };
    vertex ColorOut colorVertex(
        const device ColorIn* verts [[buffer(0)]],
        constant Uniforms& u [[buffer(1)]],
        uint vid [[vertex_id]]) {
        ColorOut out;
        out.position = u.mvp * float4(verts[vid].position, 1.0);
        out.color = verts[vid].color;
        return out;
    }
    fragment float4 colorFragment(
        ColorOut in [[stage_in]],
        constant Uniforms& u [[buffer(1)]]) {
        if (outsideRounded(in.position.xy, u)) discard_fragment();
        return in.color;
    }
    struct PointIn { float3 position; float4 color; float size; };
    struct PointOut {
        float4 position [[position]];
        float4 color;
        float pointSize [[point_size]];
    };
    vertex PointOut pointVertex(
        const device PointIn* verts [[buffer(0)]],
        constant Uniforms& u [[buffer(1)]],
        uint vid [[vertex_id]]) {
        PointOut out;
        float4 clip = u.mvp * float4(verts[vid].position, 1.0);
        out.position = clip;
        out.color = verts[vid].color;
        // clamp 常數原為 @3x 的 px 值（2..34px =
        // 0.67..11.33pt）；隨 drawable scale 換算
        // （misc.z，@2x 上限後為 2），視覺 pt 尺寸
        // 不因 @2x cap 放大 1.5 倍。
        float ptScale = max(u.misc.z, 0.5);
        out.pointSize = clamp(
            verts[vid].size * u.misc.x * 0.96 / max(1.0, clip.w),
            (2.0 / 3.0) * ptScale, (34.0 / 3.0) * ptScale);
        return out;
    }
    fragment float4 pointFragment(
        PointOut in [[stage_in]],
        float2 pointCoord [[point_coord]],
        constant Uniforms& u [[buffer(1)]]) {
        if (outsideRounded(in.position.xy, u)) discard_fragment();
        float d = length(pointCoord - float2(0.5));
        float a = in.color.a * (1.0 - smoothstep(0.22, 0.5, d));
        if (a < 0.01) discard_fragment();
        return float4(in.color.rgb, a);
    }
    struct MapIn { float3 position; float2 uv; };
    struct MapOut {
        float4 position [[position]];
        float2 uv;
        float2 world;
    };
    vertex MapOut mapVertex(
        const device MapIn* verts [[buffer(0)]],
        constant Uniforms& u [[buffer(1)]],
        uint vid [[vertex_id]]) {
        MapOut out;
        out.position = u.mvp * float4(verts[vid].position, 1.0);
        out.uv = verts[vid].uv;
        out.world = float2(verts[vid].position.x,
                           -verts[vid].position.z);
        return out;
    }
    fragment float4 mapFragment(
        MapOut in [[stage_in]],
        constant Uniforms& u [[buffer(1)]],
        const device float2* ring [[buffer(2)]],
        texture2d<float> prevTex [[texture(0)]],
        texture2d<float> curTex [[texture(1)]]) {
        if (outsideRounded(in.position.xy, u)) discard_fragment();
        constexpr sampler s(address::clamp_to_edge,
                            filter::linear);
        float4 c = mix(prevTex.sample(s, in.uv),
                       curTex.sample(s, in.uv), u.params.z);
        float d = in.world.y;
        float r = length(in.world);
        float a = u.params.x;
        // 未知區（可見 ring 外）alpha 上限 0.28。v1.80
        // P0-4：ring buffer 為 80 個 0.1m 距離 bin 的
        // 保守左右邊界，dist 直接索引 O(1) 判 inside，
        // 不再逐像素 PIP；邊界只往更未知偏。
        if (u.params.w > 0.5) {
            bool inside = false;
            if (d >= 0.0 && d < 8.0) {
                float2 bin = ring[int(d * 10.0)];
                inside = in.world.x > bin.x
                    && in.world.x < bin.y;
            }
            if (!inside) a = min(a, 0.88);
        }
        // v1.82：走廊/近/遠/身後衰減全刪（Howard：
        // 太淡）。只留半徑 14–15.5m 邊緣淡出（v1.93 地圖半徑 14m）。
        a *= 1.0 - smoothstep(14.0, 15.5, r);
        // 不乘紋理 alpha：snapshot alpha 不可信任，
        // 異常即整圖消失（v1.81，encode 亦已 opaque 化）。
        // 飽和/對比增強：standard 淺色地圖在雷達上
        // 道路邊界與路名要跳出來（顯示 only，不改
        // 幾何/判別，地圖仍只顯示不判別）。
        float luma = dot(c.rgb, float3(0.299, 0.587, 0.114));
        float3 boosted = clamp(
            mix(float3(luma), c.rgb, 1.25), 0.0, 1.0);
        return float4(boosted, a);
    }
    """
}
