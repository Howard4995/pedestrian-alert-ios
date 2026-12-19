import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import UIKit

/// PiP 事件（主執行緒回呼，見 PiPController.onEvent）。
///
/// 每個事件帶武裝 generation（每次成功 arm 遞增）：delegate
/// 回呼非同步轉送，舊 controller 的事件可能在新一輪 arm 之後
/// 才送達，引擎應丟棄 generation 小於目前已知 generation 的
/// 事件。型別定義在檔案層級（非 @MainActor 類別巢狀），
/// nonisolated delegate 可直接建構、無隔離警告；
/// PiPController.Event 為其 typealias。
struct PiPControllerEvent: Sendable {
    let generation: Int
    let kind: Kind

    enum Kind: Sendable {
        /// 系統即將浮起浮窗——最早的暫停訊號，引擎應在此
        /// 立即停偵測（不等 started、不等切背景通知）。
        case willStart
        /// 浮窗已浮起。
        case started
        /// 浮窗已收起（使用者收起、系統停止，或 disarm 的
        /// 非同步 stop 完成）。未曾浮起的 disarm 不會有此
        /// 事件，只會有 disarmed。
        case stopped
        /// 浮起失敗，附系統錯誤說明；偵測暫停語意不變。
        case failed(String)
        /// isPictureInPicturePossible 變化（arm 後以 KVO
        /// 觀察，含 arm 當下初值）。false = 目前系統判定
        /// 不能浮起，引擎應誠實標待驗證/失敗，不可宣稱
        /// 切背景必浮起；true 也不保證自動浮起成功，
        /// 仍以 willStart/started 為準。
        case possibleChanged(Bool)
        /// 本地 disarm 已完成釋放 controller（未浮起立即
        /// 釋放，或浮起中 stop 完成/逾時強制釋放）。
        /// 引擎收到後才可安全重新 arm；逾時強制釋放時
        /// 窗的實際狀態未知，只發此事件、不假發 stopped。
        case disarmed
    }
}

/// arm() / anchorHosted() 結果。armed 只代表 controller
/// 已建立且 anchor 在 window 內，不代表系統必能自動浮起
/// （見 possibleChanged 與檔頭誠實邊界）。
enum PiPControllerArmResult: Sendable, Equatable {
    /// 新武裝完成，附本輪 generation。
    case armed(generation: Int)
    /// 已武裝未浮起（不重建、不覆蓋現況）。
    case alreadyArmed(generation: Int)
    /// 浮窗浮起中/浮起或收起進行中——呼叫端不可把
    /// active 狀態覆蓋成 armed。
    case alreadyActive(generation: Int)
    /// anchor 尚未掛上 window（或不可見/尺寸為零）：
    /// 未建立 controller、未假裝 armed；anchor 掛上後
    /// 呼叫 anchorHosted() 補武裝。
    case anchorNotReady
    /// 上一輪 disarm 的非同步 stop 尚未完成，暫不可
    /// 重新武裝；收到 disarmed 事件後再試。
    case disarming(generation: Int)
    /// 裝置不支援 PiP。
    case unsupported
}

/// disarm() 結果。
enum PiPControllerDisarmResult: Sendable, Equatable {
    /// 未浮起，已立即釋放（disarmed 事件非同步送達）。
    case released
    /// 浮起中，已要求 stop，controller 延遲釋放到
    /// didStop 或逾時（期間 arm 回 .disarming）。
    case stopping(generation: Int)
    /// 本來就未武裝。
    case notArmed
}

/// PiP 暫停提示浮窗（運行時開關、預設關，見 WarningEngine.pipEnabled）。
///
/// 誠實邊界（不可弱化）：
/// - PiP 窗內**只有**一張靜態「偵測已暫停」卡片，永遠不放相機預覽/
///   偵測畫面。相機幀從不進 PiP 窗，因此切背景相機停掉後不可能
///   留下凍結幀冒充即時畫面；卡片本身就是暫停宣告。
/// - PiP 不延續偵測：切背景仍由 WarningEngine.suspendForBackground
///   發暫停訊號、停相機/推論/聲震、清殘留等級，回前景不自動恢復。
///   本類別不碰偵測狀態、不開多工相機（CameraSession 明示
///   isMultitaskingCameraAccessEnabled = false）。willStart 事件
///   是額外的最早暫停訊號，不取代 suspend 路徑。
/// - 背景存活靠 Info.plist 的 voip + audio 背景模式（視訊通話型
///   PiP 路徑）；voip 在此只讓暫停卡片浮窗在背景存活，不是通話、
///   不保相機。非通話 App 宣告 voip 上架審核高風險
///   （Guideline 2.5.4），前提是自用側載（p12/Ad Hoc/TestFlight
///   內部）；上架版須移除 voip 並停用本浮窗。
/// - 武裝成功 ≠ 能浮起：isPictureInPictureSupported 只查裝置
///   支援。本類別 arm 後 KVO 觀察 isPictureInPicturePossible
///   並以 possibleChanged 回報（含初值），但不保證自動浮起：
///   本類別**不配置 AVAudioSession**——警告音 WarningSound 使用
///   .playback session 繞過靜音開關，為 PiP 改成通話型
///   （playAndRecord/voiceChat）會改變警告音路由/音量/中斷
///   行為、弱化警告，不可為浮窗犧牲警告通道。因此視訊通話型
///   PiP 的自動浮起在此 session 配置下**未驗證**，可能
///   silent no-start（無 willStart/failed）；引擎須以
///   possibleChanged + 切背景後逾時無 willStart 的 watchdog
///   誠實降級為 failed/待驗證，不可宣稱已保護或必浮起。
///
/// 施工要點：
/// - controller 必須強引用存 property；local 變數出 scope 直接停。
/// - anchor 不在 window 內時 arm 回 .anchorNotReady，不先建
///   controller 假 armed；anchorHosted() 在 anchor 掛上後
///   重驗，anchor 換 window 時重建 controller。
/// - disarm 浮起中不立即釋放：延遲到 didStop 或逾時，
///   restore 期間不釋放目標 view/controller（逾時對
///   restore 有限次展延，見 retiringTimedOut）。
/// - 預設關零成本：暫停卡片與 anchor chip 皆 lazy，首次
///   arm/取用才建；開關關閉時不繪卡、不建 controller。
/// - 內容雙保險：AVSampleBufferDisplayLayer 入列一幀繪好的暫停
///   卡片（滿足視訊通話 PiP 對 source 內容的要求），其上再疊同圖
///   UIImageView 不透明覆蓋——任一條渲染路徑顯示的都是暫停卡片，
///   不存在凍結幀路徑。入列失敗有標記（lastCardEnqueueFailed）
///   並靠 UIImageView，不退化成黑窗/舊幀。
/// - 使用者收起 PiP 窗 / 啟動失敗 → 本類別自動拆除武裝
///   （防下次切背景自動重浮）並回報事件，WarningEngine 誠實
///   降級文案，不假裝偵測中、不自動重浮。
/// @MainActor：AVKit/UIKit 物件皆主執行緒隔離；delegate 協定本身
/// nonisolated，方法標 nonisolated 滿足協定，內部經 serial queue
/// 轉送主執行緒觸發回呼（保序），不 assumeIsolated（delegate
/// 回呼執行緒不保證）。跨執行緒共享狀態（generation 登記、
/// phase、restore、anchor 在 window）走 NSLock 保護的
/// PiPControllerSharedState，delegate 當下同步更新，
/// disarm 決策不依賴非同步主執行緒任務是否已跑。
/// 唯一建立點 WarningEngine（@MainActor）屬性初始化，相容。
@MainActor
final class PiPController: NSObject {
    typealias Event = PiPControllerEvent
    typealias ArmResult = PiPControllerArmResult
    typealias DisarmResult = PiPControllerDisarmResult

    /// 一輪武裝的 controller 組（current 或 retiring）。
    private final class Slot {
        let generation: Int
        let pip: AVPictureInPictureController
        let callVC: AVPictureInPictureVideoCallViewController
        /// 武裝當下 anchor 所在 window（弱引用）；anchorHosted
        /// 重驗時 window 換了代表 source view 已換宿主，
        /// 舊 controller 的浮起動畫/還原目標失效，須重建。
        weak var anchorWindow: UIWindow?
        var possibleObservation: NSKeyValueObservation?
        var stopRequested = false
        var restoreTimeoutExtensions = 0
        var timeoutTask: Task<Void, Never>?

        init(generation: Int,
             pip: AVPictureInPictureController,
             callVC: AVPictureInPictureVideoCallViewController,
             anchorWindow: UIWindow?) {
            self.generation = generation
            self.pip = pip
            self.callVC = callVC
            self.anchorWindow = anchorWindow
        }

        var id: ObjectIdentifier { ObjectIdentifier(pip) }
    }

    private var current: Slot?
    /// disarm 後非同步 stop 進行中的舊組：釋放前不接受
    /// 新 arm（同 anchor/content 雙 controller 會競態）。
    private var retiring: Slot?
    /// 目前（或最近一輪）武裝 generation；0 = 從未武裝。
    private(set) var currentGeneration = 0

    private nonisolated let shared = PiPControllerSharedState()
    /// 事件轉送 serial queue：delegate/KVO 回呼在此依序
    /// 建立主執行緒任務，事件不亂序。
    private nonisolated let eventQueue =
        DispatchQueue(label: "PiPController.events")

    /// PiP 事件回呼（型別編碼 @MainActor 隔離）。
    var onEvent: (@MainActor (Event) -> Void)?

    /// 暫停卡片內容，首次 arm 才建（預設關不繪卡）。
    private lazy var contentView = PausedCardView()
    private var contentViewCreated = false

    /// PiP source view（activeVideoCallSourceView）：前景偵測中由
    /// ContentView 掛在畫面左上方的可見 chip，文案即誠實提示
    /// 「切背景偵測暫停」；系統以此 view 的 frame 做浮起動畫與
    /// 回 App 的還原目標。不攔截觸控。lazy：引擎取用
    /// （開關開啟顯示 chip）才建。
    lazy var anchorView: UILabel = {
        let label = UILabel()
        label.text = "PiP 暫停提示已開啟\n切背景偵測暫停"
        label.numberOfLines = 2
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 12, weight: .bold)
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.8
        label.textColor = UIColor(red: 1, green: 0.9, blue: 0.7, alpha: 1)
        label.backgroundColor = UIColor(red: 0.10, green: 0.07,
                                        blue: 0.02, alpha: 0.96)
        label.layer.cornerRadius = 12
        label.layer.borderWidth = 1
        label.layer.borderColor = UIColor(red: 1, green: 0.77,
                                          blue: 0.19, alpha: 0.7).cgColor
        label.layer.masksToBounds = true
        label.isUserInteractionEnabled = false
        label.accessibilityLabel =
            "PiP 暫停提示浮窗已開啟，切到背景時偵測會暫停，浮窗只顯示暫停卡片"
        return label
    }()

    var isArmed: Bool { current != nil }
    var isActive: Bool { current?.pip.isPictureInPictureActive ?? false }
    /// 系統目前判定能否浮起（未武裝為 false）。僅供查詢，
    /// 變化以 possibleChanged 事件為準。
    var isPossible: Bool {
        current?.pip.isPictureInPicturePossible ?? false
    }
    var isDisarming: Bool { retiring != nil }
    /// 最近一次暫停卡片幀入列是否失敗（失敗時窗內容靠
    /// 上層 UIImageView 同圖覆蓋，仍是暫停卡片）。
    var lastCardEnqueueFailed: Bool {
        contentViewCreated && contentView.lastEnqueueFailed
    }

    /// 武裝自動浮起：建立 controller 並開
    /// canStartPictureInPictureAutomaticallyFromInline，之後使用者
    /// 切到背景時由系統浮起暫停卡片。只在前景偵測中呼叫
    /// （WarningEngine 把關）。anchor 不在 window 內回
    /// .anchorNotReady 不假 armed，anchor 掛上後由
    /// anchorHosted() 補武裝。armed 不保證能浮起：
    /// possibleChanged 事件與引擎 watchdog 負責誠實降級。
    func arm() -> ArmResult {
        if let current {
            return isBusy(current)
                ? .alreadyActive(generation: current.generation)
                : .alreadyArmed(generation: current.generation)
        }
        if let retiring {
            return .disarming(generation: retiring.generation)
        }
        guard AVPictureInPictureController
            .isPictureInPictureSupported() else {
            return .unsupported
        }
        guard let window = readyAnchorWindow() else {
            shared.setAnchorInWindow(false)
            return .anchorNotReady
        }

        currentGeneration += 1
        let generation = currentGeneration

        let callVC = AVPictureInPictureVideoCallViewController()
        callVC.preferredContentSize = PausedCardView.cardSize
        contentView.removeFromSuperview()
        contentView.translatesAutoresizingMaskIntoConstraints = false
        callVC.view.addSubview(contentView)
        // Auto Layout 貼齊 callVC.view，不靠建立當下 bounds
        // （可能為零）+ autoresizingMask 猜尺寸。
        NSLayoutConstraint.activate([
            contentView.leadingAnchor
                .constraint(equalTo: callVC.view.leadingAnchor),
            contentView.trailingAnchor
                .constraint(equalTo: callVC.view.trailingAnchor),
            contentView.topAnchor
                .constraint(equalTo: callVC.view.topAnchor),
            contentView.bottomAnchor
                .constraint(equalTo: callVC.view.bottomAnchor),
        ])

        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: anchorView,
            contentViewController: callVC)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = true

        let slot = Slot(generation: generation, pip: pip,
                        callVC: callVC, anchorWindow: window)
        current = slot   // 強引用，不可只存 local
        shared.register(id: slot.id, generation: generation)
        shared.setAnchorInWindow(true)

        // KVO 觀察 possible（含初值）：arm 後系統判定變化
        // 都回報引擎。回呼執行緒不保證，notify 經 serial
        // queue 轉主執行緒；generation 以值捕捉，舊輪事件
        // 帶舊號送出由引擎丟棄。
        slot.possibleObservation = pip.observe(
            \.isPictureInPicturePossible, options: [.initial, .new]
        ) { [weak self] _, change in
            guard let self, let isPossible = change.newValue
            else { return }
            self.notify(Event(generation: generation,
                              kind: .possibleChanged(isPossible)))
        }

        // 浮起前先入列暫停卡片幀：窗一出現就是暫停宣告，
        // 不先閃黑/舊內容再換卡片。入列被丟棄/失敗時
        // PausedCardView 內部待 ready 補入列，另有
        // anchorHosted/willStart/refresh 補入列時機。
        _ = enqueueCard()
        return .armed(generation: generation)
    }

    /// anchor chip 已掛上畫面（ContentView onAppear）後呼叫：
    /// - 未武裝：補武裝（等同 arm，含 anchor 就緒檢查）。
    /// - 已武裝未浮起：重驗 anchor——被移除則拆除舊組回
    ///   .anchorNotReady（不假 armed）；換了 window 則
    ///   重建 controller（新 generation）；正常則補入列
    ///   卡片幀並重發 possibleChanged 現值供引擎同步。
    /// - 浮起/收起進行中：不重建（會殺窗），回 .alreadyActive。
    /// 呼叫端須先把關意圖（開關開、偵測中、非 failed/
    /// dismissed 降級保留期），本函式不判斷該不該武裝。
    func anchorHosted() -> ArmResult {
        guard let slot = current else { return arm() }
        if isBusy(slot) {
            shared.setAnchorInWindow(anchorView.window != nil)
            return .alreadyActive(generation: slot.generation)
        }
        guard let window = readyAnchorWindow() else {
            teardownArmedSlot(slot)
            shared.setAnchorInWindow(false)
            return .anchorNotReady
        }
        if slot.anchorWindow !== window {
            teardownArmedSlot(slot)
            return arm()
        }
        shared.setAnchorInWindow(true)
        _ = enqueueCard()
        notify(Event(generation: slot.generation,
                     kind: .possibleChanged(
                        slot.pip.isPictureInPicturePossible)))
        return .alreadyArmed(generation: slot.generation)
    }

    /// 解除武裝並收起浮窗（關開關/手動停止/回前景/失敗降級）。
    /// 未浮起：立即釋放，不會有 didStop，合成 disarmed
    /// 事件（非同步送達）。浮起/浮起中/收起中/restore 中：
    /// 先關自動浮起、要求 stop，controller 與 callVC 延遲
    /// 釋放到 didStop 或逾時（restore 期間展延），期間
    /// arm 回 .disarming、收到 disarmed 後才可重武裝。
    @discardableResult
    func disarm() -> DisarmResult {
        guard let slot = current else {
            if let retiring {
                return .stopping(generation: retiring.generation)
            }
            return .notArmed
        }
        slot.stopRequested = true
        slot.pip.canStartPictureInPictureAutomaticallyFromInline = false
        slot.possibleObservation?.invalidate()
        slot.possibleObservation = nil

        if isBusy(slot) || shared.isRestoring(slot.id) {
            current = nil
            retiring = slot
            shared.setPhase(.stopping, for: slot.id)
            slot.pip.stopPictureInPicture()
            scheduleRetiringTimeout(slot)
            return .stopping(generation: slot.generation)
        }

        current = nil
        shared.unregister(id: slot.id)
        shared.setAnchorInWindow(false)
        removeContentView(from: slot)
        notify(Event(generation: slot.generation, kind: .disarmed))
        return .released
    }

    /// 切背景暫停當下重入列暫停卡片幀（新時間戳、
    /// DisplayImmediately）：確保浮窗內容是當下的暫停宣告，
    /// 不是武裝時入列後被系統 flush 掉的舊幀狀態。
    /// 未武裝回 false；入列失敗回 false 並標記
    /// lastCardEnqueueFailed（UIImageView 覆蓋仍在）。
    @discardableResult
    func refreshPausedCard() -> Bool {
        guard current != nil || retiring != nil else { return false }
        return enqueueCard()
    }

    // MARK: - 內部狀態

    /// 浮起中/已浮起/收起中皆視為忙碌：phase 由 delegate
    /// 同步寫入 shared，不依賴主執行緒任務排程；
    /// isPictureInPictureActive 為系統現值輔助判定。
    private func isBusy(_ slot: Slot) -> Bool {
        if slot.pip.isPictureInPictureActive { return true }
        switch shared.phase(for: slot.id) {
        case .starting, .active, .stopping: return true
        case .armed, .none: return false
        }
    }

    /// anchor 就緒判定：在 window 內、可見、尺寸非零。
    private func readyAnchorWindow() -> UIWindow? {
        guard let window = anchorView.window,
              !anchorView.bounds.isEmpty,
              !anchorView.isHidden,
              anchorView.alpha > 0.01 else { return nil }
        return window
    }

    /// 拆除已武裝未浮起的舊組（anchor 失效/換宿主重建前）。
    /// 未浮起無非同步 stop/restore，可立即釋放；不發事件，
    /// 後續 arm/anchorNotReady 結果即引擎同步依據。
    private func teardownArmedSlot(_ slot: Slot) {
        slot.pip.canStartPictureInPictureAutomaticallyFromInline = false
        slot.possibleObservation?.invalidate()
        slot.possibleObservation = nil
        if current === slot { current = nil }
        shared.unregister(id: slot.id)
        removeContentView(from: slot)
    }

    private func removeContentView(from slot: Slot) {
        guard contentViewCreated,
              contentView.superview === slot.callVC.view else { return }
        contentView.removeFromSuperview()
    }

    private func enqueueCard() -> Bool {
        contentViewCreated = true
        return contentView.enqueuePausedCard()
    }

    /// 入列曾失敗時補入列（didStart/possible 轉 true 等時機）。
    private func retryCardEnqueueIfNeeded() {
        guard contentViewCreated, contentView.lastEnqueueFailed,
              current != nil || retiring != nil else { return }
        _ = enqueueCard()
    }

    private func scheduleRetiringTimeout(_ slot: Slot) {
        slot.timeoutTask?.cancel()
        let generation = slot.generation
        slot.timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.retiringTimedOut(generation: generation)
        }
    }

    /// didStop 逾時未到（silent stop）：強制釋放避免永久
    /// 卡在 disarming。restore 進行中先展延（最多 2 次，
    /// 共約 9 秒），不釋放還原目標；展延耗盡仍強制釋放
    /// ——窗/還原實際狀態未知，誠實只發 disarmed，
    /// 不假發 stopped，引擎文案不可宣稱窗已收起。
    private func retiringTimedOut(generation: Int) {
        guard let slot = retiring, slot.generation == generation
        else { return }
        if shared.isRestoring(slot.id),
           slot.restoreTimeoutExtensions < 2 {
            slot.restoreTimeoutExtensions += 1
            scheduleRetiringTimeout(slot)
            return
        }
        retiring = nil
        slot.timeoutTask = nil
        slot.possibleObservation?.invalidate()
        slot.possibleObservation = nil
        shared.unregister(id: slot.id)
        shared.setAnchorInWindow(false)
        removeContentView(from: slot)
        notify(Event(generation: generation, kind: .disarmed))
    }

    /// didStop 後釋放（stopped 事件已先送達引擎，引擎在
    /// 事件處理中呼叫 disarm 會先把 current 移入 retiring，
    /// 此處接手完成釋放並補發 disarmed）。使用者收起而
    /// 引擎未 disarm 時自動拆除，防下次切背景自動重浮。
    private func handleDidStop(id: ObjectIdentifier, generation: Int) {
        shared.endRestore(id)
        if let slot = retiring, slot.id == id {
            retiring = nil
            slot.timeoutTask?.cancel()
            slot.timeoutTask = nil
            slot.possibleObservation?.invalidate()
            slot.possibleObservation = nil
            shared.unregister(id: id)
            shared.setAnchorInWindow(false)
            removeContentView(from: slot)
            if slot.stopRequested {
                notify(Event(generation: generation, kind: .disarmed))
            }
            return
        }
        if let slot = current, slot.id == id {
            current = nil
            slot.pip.canStartPictureInPictureAutomaticallyFromInline
                = false
            slot.possibleObservation?.invalidate()
            slot.possibleObservation = nil
            shared.unregister(id: id)
            shared.setAnchorInWindow(false)
            removeContentView(from: slot)
        }
        // 已逾時強制釋放的舊組：delegate 已依登記過濾，
        // 走到此處代表無事可做。
    }

    /// 浮起失敗後釋放（failed 事件已先送達）：controller
    /// 未浮起，可立即釋放，引擎之後可重新 arm 重試。
    private func handleFailed(id: ObjectIdentifier, generation: Int) {
        shared.endRestore(id)
        if let slot = retiring, slot.id == id {
            retiring = nil
            slot.timeoutTask?.cancel()
            slot.timeoutTask = nil
            slot.possibleObservation?.invalidate()
            slot.possibleObservation = nil
            shared.unregister(id: id)
            shared.setAnchorInWindow(false)
            removeContentView(from: slot)
            if slot.stopRequested {
                notify(Event(generation: generation, kind: .disarmed))
            }
            return
        }
        if let slot = current, slot.id == id {
            current = nil
            slot.pip.canStartPictureInPictureAutomaticallyFromInline
                = false
            slot.possibleObservation?.invalidate()
            slot.possibleObservation = nil
            shared.unregister(id: id)
            shared.setAnchorInWindow(false)
            removeContentView(from: slot)
        }
    }
}

/// 跨執行緒共享狀態（delegate/KVO 回呼執行緒不保證）：
/// controller 身分 → generation 登記、phase、restore 進行中、
/// anchor 是否在 window。全部 NSLock 保護，delegate 當下
/// 同步讀寫，disarm/restore 決策不依賴非同步任務排程。
private enum PiPControllerPhase: Sendable {
    case armed, starting, active, stopping
}

private final class PiPControllerSharedState: @unchecked Sendable {
    private let lock = NSLock()
    private var generations: [ObjectIdentifier: Int] = [:]
    private var phases: [ObjectIdentifier: PiPControllerPhase] = [:]
    private var restoring: Set<ObjectIdentifier> = []
    private var anchorInWindow = false

    func register(id: ObjectIdentifier, generation: Int) {
        lock.lock(); defer { lock.unlock() }
        generations[id] = generation
        phases[id] = .armed
    }

    func unregister(id: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        generations[id] = nil
        phases[id] = nil
        restoring.remove(id)
    }

    /// 未登記者（已釋放的舊 controller 遲到回呼）回 nil，
    /// delegate 直接丟棄，不發無主事件。
    func generation(for id: ObjectIdentifier) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return generations[id]
    }

    func setPhase(_ phase: PiPControllerPhase, for id: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        if generations[id] != nil { phases[id] = phase }
    }

    func phase(for id: ObjectIdentifier) -> PiPControllerPhase? {
        lock.lock(); defer { lock.unlock() }
        return phases[id]
    }

    func beginRestore(_ id: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        restoring.insert(id)
    }

    func endRestore(_ id: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        restoring.remove(id)
    }

    func isRestoring(_ id: ObjectIdentifier) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return restoring.contains(id)
    }

    func setAnchorInWindow(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        anchorInWindow = value
    }

    func isAnchorInWindow() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return anchorInWindow
    }
}

extension PiPController: AVPictureInPictureControllerDelegate {
    /// 事件轉送：serial queue 依序建立主執行緒任務保序；
    /// followUp 在事件送達引擎之後同任務執行（釋放/補入列
    /// 不搶在事件之前）。強捕捉僅至執行完畢，不形成循環。
    nonisolated private func notify(
        _ event: Event,
        then followUp: (@MainActor () -> Void)? = nil) {
        eventQueue.async {
            Task { @MainActor in
                self.onEvent?(event)
                followUp?()
            }
        }
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ controller: AVPictureInPictureController) {
        let id = ObjectIdentifier(controller)
        guard let generation = shared.generation(for: id) else { return }
        shared.setPhase(.starting, for: id)
        // 最早暫停訊號先送引擎停偵測，再補入列定版卡片；
        // 本類別不直接碰偵測狀態。
        notify(Event(generation: generation, kind: .willStart)) {
            [weak self] in
            guard let self,
                  self.current?.id == id || self.retiring?.id == id
            else { return }
            _ = self.enqueueCard()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ controller: AVPictureInPictureController) {
        let id = ObjectIdentifier(controller)
        guard let generation = shared.generation(for: id) else { return }
        shared.setPhase(.active, for: id)
        notify(Event(generation: generation, kind: .started)) {
            [weak self] in
            self?.retryCardEnqueueIfNeeded()
        }
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(
        _ controller: AVPictureInPictureController) {
        // 只同步 phase 供 disarm 決策；對外事件以 didStop
        // 的 stopped 為準，不另發 willStop 免引擎雙重降級。
        shared.setPhase(.stopping, for: ObjectIdentifier(controller))
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController) {
        let id = ObjectIdentifier(controller)
        guard let generation = shared.generation(for: id) else { return }
        shared.setPhase(.stopping, for: id)
        // 窗被收起：偵測本來就已暫停，誠實降級文案由
        // WarningEngine 處理，不可繼續宣稱保護中。
        // stopped 先送達，釋放/補發 disarmed 在其後。
        notify(Event(generation: generation, kind: .stopped)) {
            [weak self] in
            self?.handleDidStop(id: id, generation: generation)
        }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        let id = ObjectIdentifier(controller)
        guard let generation = shared.generation(for: id) else { return }
        notify(Event(generation: generation,
                     kind: .failed(error.localizedDescription))) {
            [weak self] in
            self?.handleFailed(id: id, generation: generation)
        }
    }

    // 首編驗證點：completionHandler 的 @Sendable 標註須與
    // SDK 協定簽名相容（協定未標 @Sendable 時 witness 可能
    // 被拒）；若首編報錯，移除 @Sendable 即可，邏輯不變
    // （同步呼叫、不捕捉隔離狀態）。
    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
        completionHandler: @escaping @Sendable (Bool) -> Void) {
        // 使用者點 PiP 窗回 App：anchor 仍在 window 才誠實
        // 回 true（介面在、遮罩呈現暫停，偵測不自動恢復，
        // 由使用者手動重新啟動）；anchor 已不在 window 回
        // false，不假裝還原成功。restore 期間登記
        // restoring，disarm/逾時不釋放還原目標，
        // didStop 時解除。
        let id = ObjectIdentifier(controller)
        guard shared.generation(for: id) != nil else {
            completionHandler(false)
            return
        }
        shared.beginRestore(id)
        completionHandler(shared.isAnchorInWindow())
    }
}

/// PiP 窗內容：靜態「偵測已暫停」卡片。
/// 底層 AVSampleBufferDisplayLayer 入列繪好的卡片幀，上層同圖
/// UIImageView 不透明覆蓋；兩條路徑內容一致，皆非相機畫面。
/// 只在主執行緒建立/使用（PiPController 為 @MainActor，
/// requestMediaDataWhenReady 回呼指定 main queue），
/// 本類別不標隔離，避免 UIView override 的隔離推論問題。
private final class PausedCardView: UIView {
    static let cardSize = CGSize(width: 540, height: 720)

    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    private var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    private let cardImage: UIImage
    private let imageView: UIImageView
    /// 卡片 pixel buffer 快取：每次入列只換新時間戳包裝，
    /// 不重繪 540×720。
    private var cachedPixelBuffer: CVPixelBuffer?
    /// 最近一次入列失敗標記（PiPController 讀取回報）；
    /// 失敗期間窗內容靠 UIImageView 覆蓋，仍是暫停卡片。
    private(set) var lastEnqueueFailed = false
    private var pendingEnqueue = false
    private var mediaDataRequestActive = false
    private var mediaDataRetryCount = 0

    override init(frame: CGRect) {
        cardImage = Self.makeCardImage()
        imageView = UIImageView(image: cardImage)
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.08, green: 0.11,
                                  blue: 0.16, alpha: 1)
        isOpaque = true
        displayLayer.videoGravity = .resizeAspectFill
        displayLayer.backgroundColor = backgroundColor?.cgColor
        displayLayer.isOpaque = true
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.isOpaque = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PausedCardView 不支援 storyboard 初始化")
    }

    /// 把暫停卡片幀入列 display layer（DisplayImmediately，
    /// 不設 controlTimebase）。入列前查 status/error/
    /// requiresFlushToResumeDecoding，失敗先 flush；
    /// layer 未 ready 時登記 pending，ready 回呼補入列
    /// （武裝當下入列被丟棄不再無人補）；入列後再查
    /// status/error，失敗 flush 後以新時間戳重試一次。
    /// 仍失敗標記 lastEnqueueFailed 並回 false，上層
    /// UIImageView 仍是不透明暫停卡片，不退化成黑窗/舊幀。
    @discardableResult
    func enqueuePausedCard() -> Bool {
        enqueuePausedCard(fromMediaDataCallback: false)
    }

    private func enqueuePausedCard(fromMediaDataCallback: Bool) -> Bool {
        if !fromMediaDataCallback { mediaDataRetryCount = 0 }
        if displayLayer.status == .failed
            || displayLayer.error != nil
            || displayLayer.requiresFlushToResumeDecoding {
            displayLayer.flush()
        }
        guard displayLayer.isReadyForMoreMediaData else {
            pendingEnqueue = true
            lastEnqueueFailed = true
            requestMediaDataIfNeeded()
            return false
        }
        if enqueueOnce() {
            pendingEnqueue = false
            lastEnqueueFailed = false
            stopRequestingMediaDataIfNeeded()
            return true
        }
        displayLayer.flush()
        if displayLayer.isReadyForMoreMediaData, enqueueOnce() {
            pendingEnqueue = false
            lastEnqueueFailed = false
            stopRequestingMediaDataIfNeeded()
            return true
        }
        pendingEnqueue = true
        lastEnqueueFailed = true
        requestMediaDataIfNeeded()
        return false
    }

    private func enqueueOnce() -> Bool {
        guard let sampleBuffer = makeSampleBuffer() else { return false }
        displayLayer.enqueue(sampleBuffer)
        return displayLayer.status != .failed
            && displayLayer.error == nil
            && !displayLayer.requiresFlushToResumeDecoding
    }

    /// layer 未 ready/入列失敗時登記 ready 回呼補入列；
    /// 回呼在 main queue。補入列重試上限 3 次，耗盡停登記
    /// （lastEnqueueFailed 保留，靠 UIImageView；下次外部
    /// refresh/willStart 重置計數再試），不無限 flush 迴圈。
    private func requestMediaDataIfNeeded() {
        guard !mediaDataRequestActive else { return }
        mediaDataRequestActive = true
        displayLayer.requestMediaDataWhenReady(on: .main) { [weak self] in
            guard let self else { return }
            // 已無 pending（外部入列已成功）：停登記，
            // 不讓 ready 回呼空轉。
            guard self.pendingEnqueue else {
                self.stopRequestingMediaDataIfNeeded()
                return
            }
            guard self.displayLayer.isReadyForMoreMediaData else { return }
            self.mediaDataRetryCount += 1
            _ = self.enqueuePausedCard(fromMediaDataCallback: true)
            if !self.pendingEnqueue || self.mediaDataRetryCount >= 3 {
                self.stopRequestingMediaDataIfNeeded()
            }
        }
    }

    private func stopRequestingMediaDataIfNeeded() {
        guard mediaDataRequestActive else { return }
        mediaDataRequestActive = false
        displayLayer.stopRequestingMediaData()
    }

    /// 繪製暫停卡片（540×720、scale 1）：深底、琥珀框、
    /// 大字「偵測已暫停」與誠實說明，縮到 PiP 窗尺寸仍可讀。
    private static func makeCardImage() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: cardSize,
                                               format: format)
        return renderer.image { context in
            let rect = CGRect(origin: .zero, size: cardSize)
            UIColor(red: 0.08, green: 0.11, blue: 0.16, alpha: 1)
                .setFill()
            context.fill(rect)
            let border = rect.insetBy(dx: 14, dy: 14)
            let path = UIBezierPath(roundedRect: border, cornerRadius: 36)
            path.lineWidth = 8
            UIColor(red: 1, green: 0.77, blue: 0.19, alpha: 1).setStroke()
            path.stroke()

            func draw(_ text: String, y: CGFloat, height: CGFloat,
                      size: CGFloat, weight: UIFont.Weight,
                      color: UIColor) {
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                paragraph.lineBreakMode = .byWordWrapping
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: size, weight: weight),
                    .foregroundColor: color,
                    .paragraphStyle: paragraph,
                ]
                (text as NSString).draw(
                    in: CGRect(x: 40, y: y,
                               width: cardSize.width - 80,
                               height: height),
                    withAttributes: attributes)
            }

            let amber = UIColor(red: 1, green: 0.77, blue: 0.19, alpha: 1)
            let white = UIColor.white
            let dim = UIColor(red: 0.82, green: 0.88, blue: 0.93, alpha: 1)
            draw("⚠", y: 84, height: 110, size: 96,
                 weight: .heavy, color: amber)
            draw("偵測已暫停", y: 212, height: 100, size: 76,
                 weight: .heavy, color: white)
            draw("PiP 只是暫停提示", y: 340, height: 56, size: 40,
                 weight: .bold, color: amber)
            draw("相機與警告已停止\n沒有在保護你", y: 420, height: 110,
                 size: 38, weight: .bold, color: dim)
            draw("回 App 手動\n重新啟動鏡頭", y: 562, height: 110,
                 size: 38, weight: .bold, color: white)
        }
    }

    /// 卡片幀 CMSampleBuffer（32BGRA、DisplayImmediately）。
    /// 時間戳每次入列取 host clock 現值：無 controlTimebase
    /// 時 PTS 不參與排程（DisplayImmediately 立即顯示），
    /// 新時間戳只為避免同 PTS 幀被 layer 當重複/flush 後
    /// 狀態混淆，不宣稱播放時序。
    private func makeSampleBuffer() -> CMSampleBuffer? {
        if cachedPixelBuffer == nil {
            cachedPixelBuffer = Self.makePixelBuffer(from: cardImage)
        }
        guard let pixelBuffer = cachedPixelBuffer else { return nil }

        var formatDescription: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription) == noErr,
            let formatDescription else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .indefinite,
            presentationTimeStamp: CMClockGetTime(
                CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer) == noErr,
            let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer, createIfNecessary: true)
                as? NSMutableArray,
           let first = attachments.firstObject as? NSMutableDictionary {
            first.setObject(
                NSNumber(value: true),
                forKey: kCMSampleAttachmentKey_DisplayImmediately
                    as NSString)
        }
        return sampleBuffer
    }

    private static func makePixelBuffer(from image: UIImage)
        -> CVPixelBuffer? {
        guard let cgImage = image.cgImage else { return nil }
        let width = Int(cardSize.width)
        let height = Int(cardSize.height)
        var pixelBuffer: CVPixelBuffer?
        let attributes: NSDictionary = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
            let pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: baseAddress, width: width, height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        // CGContext 原點在左下，翻轉後與 UIImage 方向一致。
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(cgImage, in: CGRect(x: 0, y: 0,
                                         width: width, height: height))
        return pixelBuffer
    }
}
