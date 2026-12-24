import SwiftUI
import AVFoundation

/// 原生相機預覽小窗（唯一定版）：疊在 WKWebView 右上，
/// 經 `CameraSession.attachPreviewLayer` 掛 `AVCaptureVideoPreviewLayer`
/// （session/旋轉/防手震/鏡像/scale 全在 camera queue 上設定並驗證，
/// 本檔不直接碰 session/connection，避免與 camera queue 競態），
/// 零編碼、零 bridge 流量；session 啟停仍由 WarningEngine 擁有，
/// 關閉小窗只改 `previewOn`，絕不停偵測。attach 驗證未通過
/// （completion=false，含 session 尚未組裝）一律維持遮罩誠實降級，
/// 不冒充即時畫面；驗證通過前每秒重試 attach，launch 後自動恢復。
/// 網頁層 pip 已移除（index.html/bridge.js/style.css 無 #viewport），
/// 不存在雙預覽；設定 sheet 開啟時由 ContentView 以 isSuppressed 壓掉。
/// 設定重開：× 只設 `engine.previewOn = false`（已存 UserDefaults），
/// 網頁設定頁「預覽小窗」toggle 綁同一欄位，不要再加第二份狀態。
/// 凍結把關（P0）：verified 不永久沿用——Coordinator 以計時器
/// 每秒檢查、每 5 秒重驗 attach、8 秒未重驗成功即過期回遮罩
/// （不只靠 updateUIView，凍結時 SwiftUI 可能不再重繪）；
/// 本層另以計時器每 250ms 查真幀年齡（frameAgeMs =
/// CameraSession.lastQualifiedFrameAgeMs，串流合格幀），
/// >1.2 秒判定畫面凍結。偵測結果年齡（stateAgeMs）另標
/// 「偵測過期」：偵測慢/停擺時預覽仍即時、不可誤標凍結，
/// 但舊 clear 不可冒充目前安全，邊框同改灰藍。兩者分開
/// 判定、分開文案。@MainActor 與 modifier 同隔離，閉包
/// 同步讀即時值（非 render 快照）。
@MainActor
struct PreviewOverlay: View {
    let camera: CameraSession
    let state: WarningState
    /// 真幀年齡即時讀取（毫秒，CameraSession 合格幀）；
    /// 計時器呼叫，不用快照值。預設大值 fail-closed。
    var frameAgeMs: @MainActor () -> Int = { Int.max / 2 }
    /// 偵測結果年齡即時讀取（毫秒，engine.stateAgeMs）：
    /// >1.2 秒標偵測過期，與畫面凍結分開。
    var detectionAgeMs: @MainActor () -> Int = { 0 }
    /// attachPreviewLayer 驗證結果；初始 false（fail-closed），
    /// completion=true 前遮罩不解除。
    @State private var attachVerified = false
    /// 畫面凍結（計時器判定）：真幀年齡 > 1200ms。
    @State private var frameStale = false
    /// 偵測過期（計時器判定）：偵測結果年齡 > 1200ms，
    /// 預覽本身可能仍即時。
    @State private var detectionStale = false
    /// nil = 由 `!state.gateReady` 推導（啟動中/警告暫停/未就緒皆算暫停）。
    /// 呼叫端若另有暫停訊號（傾角無效等）可明確傳入覆寫。
    var isPaused: Bool? = nil
    var onClose: () -> Void

    static let width: CGFloat = 104
    static let height: CGFloat = 139
    private let cornerRadius: CGFloat = 14
    /// 暫停灰藍（對齊 bannerColor.notReady / .bev-wrap.paused）。
    private let pausedColor = Color(red: 0.49, green: 0.58, blue: 0.66)

    private var effectivePaused: Bool {
        (isPaused ?? !state.gateReady) || !attachVerified
            || frameStale || detectionStale
    }

    /// chip/無障礙文案與遮罩一致（第4輪C P1）：預覽凍結/
    /// 傾角無效覆寫暫停時 state.modeLabel 可能仍是「偵測中」，
    /// 灰罩上掛「偵測中」會誤導為即時畫面，改標預覽暫停；
    /// 幀流凍結明標「畫面凍結」（未驗證優先，兩者皆遮罩）。
    private var displayModeLabel: String {
        if !attachVerified { return "預覽未驗證" }
        if frameStale { return "畫面凍結" }
        if detectionStale { return "偵測過期" }
        return effectivePaused && state.modeLabel == "偵測中"
            ? "預覽暫停" : state.modeLabel
    }

    /// 邊框色跟 WarningState 等級；暫停一律灰藍覆寫，
    /// 不讓殘留的 danger/clear 色在未就緒時假裝還在看（fail-closed）。
    private var borderColor: Color {
        if effectivePaused { return pausedColor }
        switch state.level {
        case .danger: return Color(red: 1, green: 0.32, blue: 0.28)
        case .caution, .degraded: return Color(red: 1, green: 0.77, blue: 0.19)
        case .clear: return Color(red: 0.20, green: 0.88, blue: 0.48)
        case .notReady: return pausedColor
        }
    }

    /// 等級也用線寬區分（色弱/強光下不只靠顏色）：
    /// danger/caution 最粗，degraded 次之，clear/暫停細框。
    private var borderWidth: CGFloat {
        if effectivePaused { return 2.5 }
        switch state.level {
        case .danger, .caution: return 4
        case .degraded: return 2.5
        case .clear, .notReady: return 2
        }
    }

    var body: some View {
        ZStack {
            // session 未跑/中斷時是黑底，不透出下層網頁畫面假裝預覽。
            Color.black
            PreviewCameraView(camera: camera) { verified in
                // 回呼保證主執行緒（Coordinator completion
                // dispatch 回 main、重驗計時器 @MainActor）；
                // 本層 @MainActor，assumeIsolated 進入隔離。
                MainActor.assumeIsolated {
                    if attachVerified != verified {
                        attachVerified = verified
                    }
                }
            }
            if effectivePaused {
                // 中斷時 preview layer 可能凍結最後一幀：灰藍罩壓暗，
                // 加上 mode chip 文案（警告暫停/未就緒），不冒充即時畫面。
                pausedColor.opacity(0.35)
            }
            if frameStale, attachVerified {
                // 畫面凍結中央覆蓋：明示不是即時畫面，
                // 綠框已由 effectivePaused 改灰藍。
                VStack(spacing: 2) {
                    Text("畫面凍結")
                        .font(.system(size: 17, weight: .heavy))
                    Text("不是即時畫面")
                        .font(.system(size: 11.5, weight: .bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.72))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            } else if detectionStale, attachVerified {
                // 偵測過期中央覆蓋：預覽即時但結果未更新，
                // 不誤標凍結、也不讓舊 clear 冒充安全。
                VStack(spacing: 2) {
                    Text("偵測過期")
                        .font(.system(size: 17, weight: .heavy))
                    Text("結果未更新，請停下")
                        .font(.system(size: 11.5, weight: .bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.72))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)   // 已含在預覽 accessibilityLabel
            }
        }
        .frame(width: Self.width, height: Self.height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(borderColor, lineWidth: borderWidth)
        )
        .overlay(alignment: .topLeading) { modeChip.padding(6) }
        .overlay(alignment: .topTrailing) { closeButton }
        .shadow(color: .black.opacity(0.45), radius: 8, x: 0, y: 3)
        .animation(.easeInOut(duration: 0.2), value: borderColor)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("後鏡頭預覽，\(displayModeLabel)")
        .accessibilityHint("拖移可移動預覽視窗")
        .task {
            await frameStaleWatchdog()
        }
    }

    /// 新鮮度計時器：凍結/停擺時沒有 @Published 變化觸發
    /// 重繪，必須主動輪詢真幀年齡與偵測結果年齡（各
    /// >1.2 秒分別判定）；只在旗標翻轉時寫 @State。閉包
    /// 捕捉引擎/相機本體，舊 struct 快照仍讀即時值。
    private func frameStaleWatchdog() async {
        while !Task.isCancelled {
            let stale = frameAgeMs() > 1200
            if stale != frameStale { frameStale = stale }
            let detStale = detectionAgeMs() > 1200
            if detStale != detectionStale {
                detectionStale = detStale
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private var modeChip: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(borderColor)
                .frame(width: 7, height: 7)
            Text(displayModeLabel)
                .font(.system(size: 11.5, weight: .bold))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.black.opacity(0.62))
        .clipShape(Capsule())
        .accessibilityHidden(true)   // 模式已含在預覽的 accessibilityLabel
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Color.black.opacity(0.72))
                .clipShape(Circle())
                .frame(width: 44, height: 44)   // 觸控區 44，視覺圓 34
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("關閉預覽小窗")
        .accessibilityHint("可在設定重新開啟預覽小窗")
    }
}

/// `AVCaptureVideoPreviewLayer` 的 SwiftUI 包裝（本檔專用）。
/// 掛載/卸載一律經 CameraSession.attachPreviewLayer /
/// detachPreviewLayer（camera queue 上設定並驗證 connection），
/// 本檔不直接設 session/旋轉。completion=false（session 尚未
/// 組裝、connection 不存在或驗證不符）回報上層維持遮罩，
/// 並每秒重試 attach：launch/組裝完成後 CameraSession 雖會
/// 自動重套 connection 設定，但不回呼本層，重試才拿得到
/// verified=true 解除遮罩。全部回呼在主執行緒（make/update/
/// dismantle 為 SwiftUI 主執行緒、completion 由 CameraSession
/// dispatch 回 main、重試排在 main queue）；Coordinator 因此
/// 標 @MainActor（第5輪編譯 P0：previewLayer 為 MainActor
/// 隔離，nonisolated Coordinator 存取會警告），completion/
/// 重試閉包型別 nonisolated、以 assumeIsolated 進入隔離
/// （兩者保證 main queue 執行，見 startAttach/scheduleRetry）。
struct PreviewCameraView: UIViewRepresentable {
    let camera: CameraSession
    var onAttachResult: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(camera: camera, onAttachResult: onAttachResult)
    }

    func makeUIView(context: Context) -> PreviewLayerView {
        let view = PreviewLayerView()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: PreviewLayerView, context: Context) {
        context.coordinator.update(camera: camera,
                                   onAttachResult: onAttachResult,
                                   view: uiView)
    }

    static func dismantleUIView(_ uiView: PreviewLayerView,
                                coordinator: Coordinator) {
        // 小窗關閉/移除時放開 preview connection；不停 session 本身。
        coordinator.detach(from: uiView)
    }

    @MainActor
    final class Coordinator {
        private var camera: CameraSession
        private var onAttachResult: (Bool) -> Void
        private weak var view: PreviewLayerView?
        /// attach 世代：換 camera/dismantle 後舊 completion 一律丟棄，
        /// 不可把舊掛載的 verified 套到新掛載上解除遮罩。
        private var generation = 0
        private var attachInFlight = false
        private var verified = false
        private var lastVerifiedAt: Date = .distantPast
        private var retryWorkItem: DispatchWorkItem?
        /// verified 重驗計時器：不只靠 updateUIView（凍結時
        /// SwiftUI 可能不再重繪、update 不再被呼叫，舊
        /// verified 會永久沿用冒充即時畫面）。
        private var recheckTask: Task<Void, Never>?

        init(camera: CameraSession,
             onAttachResult: @escaping (Bool) -> Void) {
            self.camera = camera
            self.onAttachResult = onAttachResult
        }

        func attach(to view: PreviewLayerView) {
            self.view = view
            startAttach()
            startRecheckTimer()
        }

        /// 每秒檢查 verified 新鮮度：滿 5 秒重驗 attach
        /// （與 updateUIView 路徑同門檻、in-flight 去重）；
        /// 滿 8 秒仍未重驗成功（completion 掛住/路由重置）
        /// 即過期失效回遮罩，並遞增世代丟棄掛住的舊
        /// completion、重新 attach 自行恢復，不永久沿用。
        /// 未驗證時亦由計時器驅動重試（retry work item
        /// 去重，不灌爆 camera queue）。
        private func startRecheckTimer() {
            guard recheckTask == nil else { return }
            recheckTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled,
                          self.view != nil else { return }
                    let age = Date()
                        .timeIntervalSince(self.lastVerifiedAt)
                    if self.verified, age >= 8 {
                        self.verified = false
                        self.onAttachResult(false)
                        self.cancelRetry()
                        self.generation += 1
                        self.attachInFlight = false
                        self.startAttach()
                    } else if self.verified, age >= 5 {
                        self.startAttach(recheck: true)
                    } else if !self.verified {
                        self.startAttach()
                    }
                }
            }
        }

        func update(camera: CameraSession,
                    onAttachResult: @escaping (Bool) -> Void,
                    view: PreviewLayerView) {
            self.onAttachResult = onAttachResult
            self.view = view
            if camera !== self.camera {
                // 換 camera：先卸舊掛載、遮罩回到未驗證，再掛新的。
                cancelRetry()
                generation += 1
                attachInFlight = false
                verified = false
                lastVerifiedAt = .distantPast
                self.camera.detachPreviewLayer(view.previewLayer)
                self.camera = camera
                onAttachResult(false)
                startAttach()
            } else if !verified {
                // 未驗證時 update 亦可觸發重試（in-flight/排程去重，
                // 不因頻繁 render 灌爆 camera queue）。
                startAttach()
            } else if Date().timeIntervalSince(lastVerifiedAt) >= 5 {
                // 已驗證亦每 5 秒重驗：中斷/路由變化可能重置
                // preview connection，未經 launch 重套時舊
                // verified 不可無限沿用（重驗失敗即回遮罩）。
                startAttach(recheck: true)
            }
        }

        func detach(from view: PreviewLayerView) {
            cancelRetry()
            recheckTask?.cancel()
            recheckTask = nil
            generation += 1
            attachInFlight = false
            verified = false
            lastVerifiedAt = .distantPast
            camera.detachPreviewLayer(view.previewLayer)
            if self.view === view { self.view = nil }
        }

        private func startAttach(recheck: Bool = false) {
            guard recheck || !verified, !attachInFlight,
                  retryWorkItem == nil, let view else { return }
            attachInFlight = true
            let gen = generation
            // completion 由 CameraSession 兩條路徑皆 dispatch
            // 回 main queue（attachPreviewLayer 實作），
            // assumeIsolated 安全；閉包型別本身 nonisolated。
            camera.attachPreviewLayer(view.previewLayer) { [weak self] ok in
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen else { return }
                    self.attachInFlight = false
                    self.verified = ok
                    if ok { self.lastVerifiedAt = Date() }
                    self.onAttachResult(ok)
                    if !ok {
                        // 誠實降級維持遮罩；1 秒後重試（launch/組裝
                        // 完成後 connection 才存在/驗證才會通過）。
                        self.scheduleRetry(generation: gen)
                    }
                }
            }
        }

        private func scheduleRetry(generation gen: Int) {
            cancelRetry()
            // work item 只排 main queue（下行 asyncAfter），
            // assumeIsolated 安全；DispatchWorkItem 閉包型別
            // 本身 nonisolated。
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen else { return }
                    self.retryWorkItem = nil
                    self.startAttach()
                }
            }
            retryWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1,
                                          execute: item)
        }

        private func cancelRetry() {
            retryWorkItem?.cancel()
            retryWorkItem = nil
        }
    }

    final class PreviewLayerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}

/// 把小窗疊到宿主（WKWebView / BEV）右上的修飾符。
/// 顯示條件與網頁版一致：`isRunning && previewOn`；
/// × 設 `previewOn = false`，設定頁 toggle 重開（同一欄位）。
/// 用 `.overlay(alignment:)` 而非全螢幕 frame 對齊，
/// 小窗以外區域不攔截 WKWebView 的觸控。
@MainActor   // isVisible 讀 @MainActor WarningEngine 的 isRunning/previewOn，modifier 須同隔離
struct PreviewOverlayModifier: ViewModifier {
    @EnvironmentObject private var engine: WarningEngine
    /// 從 safe area 上緣起算。預設 69 = WebUI banner(≥52)+gap(7)+pip inset(10)，
    /// 對齊 BEV 右上而非螢幕右上（不蓋狀態帶）。banner 變兩行時
    /// BEV 會下移、此值不跟隨，精確對齊需 JS 回報 bevWrap rect。
    var topPadding: CGFloat = 64
    /// 預設 20 = WebUI body 右 padding(10)+pip inset(10)。
    var trailingPadding: CGFloat = 20
    /// 宿主有全螢幕覆蓋（網頁設定 sheet / boot loader）時可暫時壓掉，
    /// 否則原生小窗永遠浮在 WKWebView 之上、蓋住 sheet 右上。
    var isSuppressed: Bool = false
    /// v1.87 Howard：預覽視窗可移動。拖移後的位置以
    /// 「相對預設右下位置的偏移」持久化（UserDefaults），
    /// 下次開啟/重啟 App 停在拖到的地方；顯示與放手時
    /// 都夾在畫面內（4pt 邊距），旋轉/換機不跑出畫面。
    @AppStorage("previewDragOffsetX") private var storedDX: Double = 0
    @AppStorage("previewDragOffsetY") private var storedDY: Double = 0
    /// 拖移中的即時偏移（放手才寫入 stored）。
    /// GestureState：手勢被系統取消時自動重置，不殘留。
    @GestureState private var dragTranslation: CGSize = .zero
    /// 本次拖移全程最大位移（× 防護用，防拖回原點漏洞）。
    @State private var maxDragDistance: CGFloat = 0
    /// 最近一次有效拖移（>8pt）結束時刻：從 × 起拖
    /// 放手時 Button 可能誤觸發關閉，短時間內吞掉。
    @State private var lastDragEndAt: Date = .distantPast

    private var isVisible: Bool {
        engine.isRunning && engine.previewOn && !isSuppressed
    }

    /// 預設中心（v1.73 右下：不遮警告卡）：右緣距
    /// trailingPadding、底緣距 176（橫向 96）。
    /// stored 偏移永遠相對此基準，避讓不進基準，
    /// 放手不跳位（v1.87 驗證 P1-1）。
    private func defaultCenter(in size: CGSize) -> CGPoint {
        CGPoint(
            x: size.width - trailingPadding
                - PreviewOverlay.width / 2,
            y: size.height - (topPadding > 30 ? 176 : 96)
                - PreviewOverlay.height / 2)
    }

    /// 導航中且未拖過時的顯示避讓偏移（直向上移避
    /// 膠囊右欄、橫向左移）；拖過後 stored 含避讓量，
    /// 位置停在使用者放的地方，導航結束不跳。
    private var avoidOffset: CGSize {
        guard storedDX == 0, storedDY == 0 else { return .zero }
        if topPadding > 30 {
            return engine.navigation.isActive
                ? CGSize(width: 0, height: -112) : .zero
        }
        // 橫向預覽與導航入口/膠囊同高，恆左移避開
        return CGSize(width: -120, height: 0)
    }

    /// 夾在畫面內：整窗不超出邊界（4pt 邊距）。
    private func clamped(_ center: CGPoint,
                         in size: CGSize) -> CGPoint {
        let minX = PreviewOverlay.width / 2 + 4
        let maxX = max(minX, size.width
            - PreviewOverlay.width / 2 - 4)
        // 上不蓋頂部 pill 列、下不蓋底部控制列；
        // 左下再避 sheet 緊急停止 pill（安全區）。
        let minY = PreviewOverlay.height / 2 + 96
        var maxY = size.height - 88
            - PreviewOverlay.height / 2
        if center.x < 210 {
            maxY = min(maxY, size.height - 186
                - PreviewOverlay.height / 2)
        }
        maxY = max(minY, maxY)
        return CGPoint(x: min(max(center.x, minX), maxX),
                       y: min(max(center.y, minY), maxY))
    }

    private func center(in size: CGSize) -> CGPoint {
        let base = defaultCenter(in: size)
        // UserDefaults 損壞的 NaN/inf 不可讓 position 變 NaN。
        let dx = storedDX.isFinite ? storedDX : 0
        let dy = storedDY.isFinite ? storedDY : 0
        let avoid = avoidOffset
        return clamped(CGPoint(
            x: base.x + dx + avoid.width
                + dragTranslation.width,
            y: base.y + dy + avoid.height
                + dragTranslation.height),
            in: size)
    }

    /// 拖移手勢：minimumDistance 8 才啟動，× 關閉鈕的
    /// 點按不受影響（simultaneous，不吞 tap）。
    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($dragTranslation) { value, state, _ in
                state = value.translation
            }
            .onChanged { value in
                maxDragDistance = max(maxDragDistance,
                    hypot(value.translation.width,
                          value.translation.height))
            }
            .onEnded { value in
                let base = defaultCenter(in: size)
                let avoid = avoidOffset
                let dx = storedDX.isFinite ? storedDX : 0
                let dy = storedDY.isFinite ? storedDY : 0
                let end = clamped(CGPoint(
                    x: base.x + dx + avoid.width
                        + value.translation.width,
                    y: base.y + dy + avoid.height
                        + value.translation.height),
                    in: size)
                storedDX = end.x - base.x
                storedDY = end.y - base.y
                if maxDragDistance > 8 {
                    lastDragEndAt = Date()
                }
                maxDragDistance = 0
            }
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                // GeometryReader 只量宿主尺寸供夾邊界；
                // 透明區域無 contentShape，不攔 WKWebView
                // 觸控，只有小窗本體可拖/可點。
                GeometryReader { geo in
                    if isVisible {
                        PreviewOverlay(
                            camera: engine.camera,
                            state: engine.state,
                            // 真幀年齡（串流合格幀）判畫面凍結；
                            // 偵測結果年齡另標偵測過期，不混用。
                            frameAgeMs: {
                                engine.camera.lastQualifiedFrameAgeMs
                            },
                            detectionAgeMs: { engine.stateAgeMs },
                            // previewFrozen：相機中斷/錯誤/啟動中時預覽可能
                            // 凍結在最後一幀，必須遮罩壓暗，不可冒充即時
                            // 畫面（CameraSession.onPreviewInterrupted →
                            // WarningEngine.previewFrozen）。
                            isPaused: !engine.state.gateReady
                                || !engine.tiltValid
                                || engine.previewFrozen,
                            onClose: {
                                // 拖移中/剛拖完的 × 放手不算關閉
                                let dragging = maxDragDistance > 8
                                let justDragged = Date()
                                    .timeIntervalSince(lastDragEndAt)
                                    < 0.35
                                if !dragging && !justDragged {
                                    engine.previewOn = false
                                }
                            }
                        )
                        .position(center(in: geo.size))
                        .simultaneousGesture(
                            dragGesture(in: geo.size))
                        // 雙擊回預設位（拖到不方便處的重置入口）
                        .simultaneousGesture(
                            TapGesture(count: 2).onEnded {
                                storedDX = 0
                                storedDY = 0
                            })
                        .transition(.opacity)
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isVisible)
            .onChange(of: isVisible) { _, visible in
                if !visible { maxDragDistance = 0 }
            }
    }
}

extension View {
    /// 疊原生預覽小窗（124×165、右上、等級色邊框、mode chip、× 關閉）。
    /// 需在環境中有 `WarningEngine`（PedestrianApp 已注入）。
    @MainActor   // modifier 本體已標 @MainActor，擴充函式同隔離（不依賴呼叫端推論）
    func previewOverlay(topPadding: CGFloat = 69,
                        trailingPadding: CGFloat = 20,
                        isSuppressed: Bool = false) -> some View {
        modifier(PreviewOverlayModifier(topPadding: topPadding,
                                        trailingPadding: trailingPadding,
                                        isSuppressed: isSuppressed))
    }
}
