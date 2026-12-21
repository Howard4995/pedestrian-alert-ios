import SwiftUI
import UIKit
import AVFoundation

// MARK: - 熱更新呼叫端狀態機

/// 熱更新接線的單一狀態持有者（PedestrianApp 以 @StateObject
/// 持有，ContentView 重建不遺失/不雙份）。原則：
/// - 生效版 effectiveVersion = 介面與參數同版的一對；作用槽
///   state 已翻但未套用者是 pendingVersion，文案明示兩者，
///   不把 state 版號冒充生效版。
/// - 偵測中/非前景絕不套用參數、不重建 WebView、不 discard；
///   一律記 pending，停止且回前景（scenePhase==.active）後
///   才同時切 UI+參數。手動「重新載入介面」在 pending+偵測中
///   直接擋下（重載會先載新 UI、參數仍舊版 split-brain）。
///   WebBridge 自動恢復重載凍結目前成對版（偵測中連退
///   bundled 亦延後停原生備援）；ready/loadFailed 回報綁
///   reloadToken，舊 WebView 實例的遲到回報一律忽略。
///   啟動消費/套用驗證期間若介面已先切版而參數未同版，
///   原生與 JS 啟動偵測皆擋下（canStartDetection），
///   不讓 split 狀態進偵測；pending 新版但現行成對版
///   完整者可照常偵測，停止後才切換。
/// - 參數只走 HotUpdater.activeParameters(bundledVersion:)
///   （含 bundle version.json 比較，舊包不遮蔽新殼），且在
///   背景執行緒重驗，不凍結主執行緒停止按鈕；完成後重驗
///   世代/偵測/前景/期望版號才套。呼叫端不再自行
///   readState+verifiedSlotManifest 繞過 bundle 比較，
///   也不再呼叫 WebUILoader.resolve() 預測版號（重驗+寫
///   快照副作用）；介面版號以 state+marker 預測並標示為
///   預測，實際載入版以 bridge onLoadedVersionChange 的
///   ready 回報綁定：非 nil = 該版 bridge ready、來源
///   .hotUpdate 且版號與 awaiting/effective 同版時，經
///   confirmAwaiting 把關（前景/未偵測/參數同版/state 同版）
///   寫入 confirmHealthy——健康確認只認此正向證明，不以
///   「一段時間未失敗/曾失敗後恢復」推論確認。參數包
///   （activePackHasUI()==false）例外：預期介面版為 nil
///   （內建介面），成對為（UI=nil、參數=新版），健康確認
///   接受 bundled ready + 參數同版。(nil, nil) =
///   目前無 ready 介面，不可據此確認。
/// - 偵測閘門 HotUpdater.setDetectingActive(true) = 不可切槽：
///   偵測中或非前景一律 true，前景且未偵測才 false。閘門開啟
///   時檢查只下載驗證暫存（staged，尚未切槽），停止且回前景
///   後 applyPendingInstallIfSafe 切槽再走套用+健康確認；
///   已切槽未套用（pending）與已暫存未切槽（staged）文案分開。
/// - 試啟動：PedestrianApp init 儘早 beginLaunchTrialCheck
///   （本層 once 把關，onAppear 僅備援）；健康確認就緒才
///   confirmHealthy(實際生效版)，確認寫入前不宣稱更新完成。
/// - discard 用 expectedVersion 綁定 + 分級 reason：UI 連續
///   載入失敗/槽重驗失敗 = packFault（記失敗），暫時/殼端
///   原因只本次抑制；結果依 DiscardOutcome 分 busy /
///   versionMismatch / cleanupFailed / alreadyBundled，不靠
///   state 猜測，版號不符時新包不被誤記失敗。
/// - 套用後文案先「載入確認中」：bridge ready 回報同版
///   （參數包為 bundled ready）即確認，含 ready 先於參數
///   套用到達、套用後補確認；健康檢查窗只判持續載入失敗
///   （綁版號/世代/失敗集數，只計前景時間，背景凍結不
///   誤殺好包），永不推論確認。新包套用強制一輪失敗檢查，
///   含 loadFailed 已為 true 的備援情境（不等
///   false→true 轉換）。偵測中/背景收到 ready 只存訊號，
///   停止且回前景後才寫入確認。
@MainActor
final class HotUpdateSession: ObservableObject {
    @Published private(set) var statusText = "熱更新：尚未檢查"
    /// HotUpdateOutcome.userMessage 使用者可行動文案
    /// （Q6/Q8 接線）：incompatibleShell 明說請更新
    /// App、內建介面繼續可用；控制 sheet 狀態區顯示，
    /// 不只藏在 statusText 代碼式文案裡。
    @Published private(set) var outcomeUserMessage =
        HotUpdateOutcome.notChecked.userMessage
    /// WebView 重建計數（.id）：只在介面版號真的要換、
    /// discard 退內建、或使用者手動重載時遞增；同版重套
    /// 不重建（不洗 Coordinator 恢復計數/JS 狀態）。
    @Published private(set) var reloadToken = 0

    @Published private(set) var effectiveVersion: String?   // nil = 內建版一對
    @Published private(set) var pendingVersion: String?
    @Published private(set) var awaitingReadyVersion: String?
    /// bridge 最近一次 ready 回報（onLoadedVersionChange）：
    /// 非 nil = 該版介面已 ready。主要健康確認訊號；ready
    /// 可能先於參數套用到達（啟動載入），故先存下、套用後
    /// 補確認。(nil, nil) 回報或 WebView 重建（bumpReload）
    /// 即清除，舊實例的 ready 不冒充新介面就緒。
    @Published private var bridgeReadyVersion: String?
    @Published private var bridgeReadySource: WebUILoader.Source?
    private var confirmedVersion: String?
    private var requestedUIVersion: String?
    private var requestedUIKnown = false
    private var splitSuspected = false
    private var pendingSyncToBundled = false
    private var pendingDiscard:
        (version: String, reason: String, kind: HotUpdateFailureKind)?
    private var discardRetry:
        (version: String, reason: String, kind: HotUpdateFailureKind)?
    /// 試啟動檢查（beginLaunchTrialCheck）once 與結果文案；
    /// autoRolledBack 文案在退回內建同步時呈現一次後清除。
    private var launchTrialChecked = false
    private var launchTrialText: String?
    private var launchTrialVersion: String?
    private var launchTrialAutoRollback = false
    private var lastParamNotes = ""

    private var currentPhase: ScenePhase = .inactive
    private var loadFailed = false
    private var failureStreak = 0
    private var launchConsumed = false
    private var checking = false
    private var lastCheckUptime: TimeInterval?
    private var failureRetryCount = 0
    private var updater: HotUpdater?
    private var checkTask: Task<Void, Never>?
    private var modelCheckTask: Task<Void, Never>?
    /// 模型檢查延後排程單飛旗標（F4）：等待介面/模型
    /// ready 期間重複 checkIfIdle 不疊加第二份排程，
    /// 避免 staging smoke 與現行模型載入雙份 compile。
    private var modelCheckScheduled = false
    private var applyTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var settleRetryTask: Task<Void, Never>?
    private var confirmRetryTask: Task<Void, Never>?
    private var idleRecheckTask: Task<Void, Never>?
    /// 偵測中定期抓取暫存迴圈（每 300 秒只 checkAndApply，
    /// 見 startDetectingCheckLoop）；停偵測即取消。
    private var detectingCheckTask: Task<Void, Never>?
    /// 內建版介面未就緒的有界自動重載（見
    /// scheduleBundledAutoReload）：計數只在 ready 成功或
    /// 使用者手動重載時歸零，失敗本身不歸零，不無限重載。
    private var bundledAutoReloadTask: Task<Void, Never>?
    private var bundledAutoReloadGeneration = 0
    private var bundledAutoReloadAttempts = 0
    private var applyGeneration = 0
    private var healthGeneration = 0
    /// 非同步參數驗證進行中（世代綁定，舊 task 不清新旗標）。
    private var applyInFlightGeneration: Int?
    private var lastStartBlockAnnounceUptime: TimeInterval = -.infinity

    /// 殼版號缺失/不合法回 nil：本次不檢查不套用不 discard，
    /// 絕不用 "0.0.0" 把好包判不相容/記失敗。
    private let shellVersion: String?
    private let shellBuild: String?
    /// bundle version.json 標記版號；缺失/損壞回 nil
    /// （fail-closed：熱更新不遮蔽無標記新殼，不 discard）。
    private let bundledMarkerVersion: String?
    private let bundledMarkerPresent: Bool

    init() {
        let shell = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        shellVersion = shell.flatMap {
            HotUpdater.shellVersionParts($0) != nil ? $0 : nil
        }
        shellBuild = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion") as? String
        var marker: String?
        var present = false
        for sub in ["WebUI", nil] as [String?] {
            guard let url = Bundle.main.url(
                forResource: "version", withExtension: "json",
                subdirectory: sub) else { continue }
            present = true
            if let data = try? Data(contentsOf: url), data.count <= 65536,
               let obj = try? JSONSerialization.jsonObject(with: data),
               let dict = obj as? [String: Any],
               let v = dict["version"] as? String,
               HotUpdater.packVersionKey(v) != nil,
               HotUpdater.isSanePackVersion(v) {
                marker = v
            }
            break
        }
        bundledMarkerVersion = marker
        bundledMarkerPresent = present
        // fail-closed：前景且未偵測被確認前，閘門先關閉切槽；
        // onAppear/onScenePhase/onRunningChanged 再精確同步。
        HotUpdater.setDetectingActive(true)
    }

    /// 啟動儘早試啟動檢查（PedestrianApp init 呼叫，WebView
    /// resolve 前；onAppear 備援呼叫亦 once）。同程序核心只
    /// 計一次，結果文案在此保存，後續 resolve/activeParameters
    /// 的重複呼叫回 noPending 不覆蓋。殼版號不合法時不呼叫
    /// （不以假版號觸發回退/記失敗）。
    func beginLaunchTrialCheckEarly() {
        guard !launchTrialChecked else { return }
        launchTrialChecked = true
        guard let shellVersion else {
            launchTrialText = "殼版號缺失或不合法，未做試啟動檢查"
                + "（未記錄任何失敗版號）"
            statusText = "熱更新：\(launchTrialText!)，使用內建版"
            return
        }
        switch HotUpdater.beginLaunchTrialCheck(
            shellVersion: shellVersion,
            bundledVersion: bundledMarkerVersion) {
        case .noPending:
            break
        case .trial(let version, let attempt):
            launchTrialVersion = version
            launchTrialText = "熱更新 \(version) 試啟動第 "
                + "\(attempt)/\(HotUpdater.maxTrialLaunches) 次，"
                + "待介面與引擎健康確認；未確認前不算更新完成，"
                + "次數耗盡後下次啟動將自動回退"
            statusText = launchTrialText!
        case .autoRolledBack(let from, let to):
            launchTrialVersion = from
            launchTrialAutoRollback = true
            launchTrialText = "熱更新 \(from) 試啟動未確認，"
                + "已自動回退至"
                + (to == "bundled" ? "內建版" : to)
                + "，本次不採用 \(from)"
            statusText = launchTrialText!
        case .busy:
            launchTrialText = "熱更新試啟動檢查忙碌未完成，"
                + "將由介面載入/參數路徑重試，本次保守維持現行版"
            statusText = launchTrialText!
        }
    }

    /// 偵測閘門同步：setDetectingActive(true) 語意為「不可
    /// 切槽」——偵測中或非前景皆 true，前景且未偵測才 false。
    /// 檢查下載途中開始偵測/切背景，核心只暫存不切槽。
    /// 前景判定不只信 scenePhase 快照：onChange(of: isRunning)
    /// 帶的 phase 可能過期（PiP/切背景與停偵測同窗）。
    /// appState==.background 一律否決過期的 .active 快照；
    /// appState==.active 則收斂過期的背景快照；啟動過渡期
    /// scene .active + appState .inactive 視為前景（參數套用
    /// 另有引擎 appState 把關，擋下時記 pending 重試）。
    private var isForeground: Bool {
        let appState = UIApplication.shared.applicationState
        if appState == .background { return false }
        return appState == .active || currentPhase == .active
    }

    private func syncDetectingGate(engine: WarningEngine) {
        HotUpdater.setDetectingActive(
            engine.isRunning || !isForeground)
    }

    /// 目前介面成對版號（nil = bundled）：bridge ready 實際
    /// 回報優先，其次 requested 預測；兩者皆無回 known=false。
    private func uiPairVersion() -> (known: Bool, version: String?) {
        if let bridgeReadySource {
            return (true, bridgeReadySource == .hotUpdate
                ? bridgeReadyVersion : nil)
        }
        if requestedUIKnown { return (true, requestedUIVersion) }
        return (false, nil)
    }

    /// 作用槽是否為參數包（無 UI 檔）：以
    /// activePackKind(expectedVersion:) 綁版號判定，槽內容
    /// 未重驗通過/版號不符一律非參數包（不以「無 UI 檔」
    /// 把壞槽誤認參數包）。參數包的成對形態是
    /// （介面=nil 內建、參數=新版），不是 split-brain。
    private func activePackIsParamOnly(version: String?) -> Bool {
        guard let version else { return false }
        return HotUpdater.activePackKind(
            expectedVersion: version) == .paramOnly
    }

    /// 介面版/參數版成對判定：同版（含皆 nil 內建一對），
    /// 或參數包的（UI=nil、參數=新版）。
    private func uiParamPairMatches(uiVersion: String?,
                                    paramVersion: String?) -> Bool {
        if uiVersion == paramVersion { return true }
        return uiVersion == nil
            && activePackIsParamOnly(version: paramVersion)
    }

    /// bridge ready 正向證明：熱更新包須 .hotUpdate ready
    /// 且版號相符；參數包接受 bundled ready（參數同版由
    /// confirmAwaiting 另行把關）。無 ready/別版一律 false，
    /// 不以未失敗/已恢復推論就緒。
    private func hasReadyProof(version: String) -> Bool {
        if bridgeReadySource == .hotUpdate {
            return bridgeReadyVersion == version
        }
        return bridgeReadySource == .bundled
            && activePackIsParamOnly(version: version)
    }

    /// 版本身分常駐文案（原生控制 sheet 尾行）：殼版(build)·內建
    /// 標記·介面 loadedVersion/source·參數版·pending，
    /// 未 ready/缺失/損壞一律明示，不以預測冒充實際載入。
    func versionIdentityText(engine: WarningEngine) -> String {
        let shell = shellVersion ?? "不明"
        let build = shellBuild.map { "(\($0))" } ?? "(build不明)"
        let marker = bundledMarkerVersion
            ?? (bundledMarkerPresent ? "損壞" : "缺失")
        let ui: String
        switch bridgeReadySource {
        case .hotUpdate:
            ui = "\(bridgeReadyVersion ?? "版號不明")/hotUpdate"
        case .bundled:
            ui = "\(bridgeReadyVersion ?? "版號不明")/bundled"
        case nil:
            ui = "未ready"
        }
        let param = engine.hotParameterVersion ?? "殼預設"
        var pending = pendingVersion ?? "無"
        if let staged = HotUpdater.pendingStagedVersion(),
           staged != pendingVersion {
            pending += "；staged \(staged)"
        }
        if let awaitingReadyVersion {
            pending += "；待健康確認 \(awaitingReadyVersion)"
        }
        return "版本：殼 \(shell)\(build) · 內建標記 \(marker)"
            + " · 介面 \(ui) · 參數 \(param) · pending \(pending)"
    }

    /// 啟動偵測閘門（原生按鈕與 JS start 共用）：介面版與
    /// 參數版不一致（啟動消費驗證中介面先載新版、discard
    /// 後參數未 reset、bridge 先退 bundled 等）一律擋下並
    /// 觸發結算收斂，不讓 split 狀態進偵測。pending/staged
    /// 新版但現行成對版完整者放行（偵測中不切換、停止後套）。
    /// 介面載入失敗但 requested 與參數同版者放行原生備援偵測。
    func canStartDetection(engine: WarningEngine) -> Bool {
        if engine.isRunning {
            HotUpdater.setDetectingActive(true)
            return true
        }
        syncDetectingGate(engine: engine)
        let paramVersion = engine.hotParameterVersion
        var blockedReason: String?
        // ui 判定之前先擋：啟動消費未完成或參數套用驗證
        // 進行中時，介面/參數成對狀態尚未定案（即使 ui
        // 已知且暫時同版，套用完成瞬間參數即換版），一律
        // 不進偵測，等消費/套用結算完成再啟動。
        if applyInFlightGeneration != nil || !launchConsumed {
            blockedReason = "熱更新啟動消費/參數套用驗證尚未完成，"
                + "介面/參數尚未同步成對"
        }
        let ui = uiPairVersion()
        if blockedReason == nil, ui.known,
           !uiParamPairMatches(uiVersion: ui.version,
                               paramVersion: paramVersion) {
            blockedReason = "介面版（\(ui.version ?? "內建版")）與"
                + "參數版（\(paramVersion ?? "殼預設")）不一致"
        } else if blockedReason == nil, !ui.known {
            // 介面版未知：作用槽預測版與參數不同版時，
            // 介面可能已先載新版，擋下等成對。
            let predicted = predictedUIVersion(
                state: HotUpdater.readState())
            if !uiParamPairMatches(uiVersion: predicted,
                                   paramVersion: paramVersion) {
                blockedReason = "熱更新 \(predicted ?? "內建版") "
                    + "介面/參數尚未同步成對"
            }
        }
        if blockedReason == nil, pendingSyncToBundled,
           paramVersion != nil {
            blockedReason = "參數尚未同步退回殼預設"
        }
        guard let blockedReason else {
            // 成功路徑立即關閉切槽閘門，不等 isRunning 的
            // onChange：閘門檢查與 engine.start 之間的空窗
            // 不可讓下載切槽造成介面/參數 split。
            HotUpdater.setDetectingActive(true)
            return true
        }
        splitSuspected = true
        statusText = "熱更新：\(blockedReason)，暫不啟動偵測；"
            + "同步成對後再啟動（目前參數為"
            + "\(paramVersion.map { "熱更新 \($0)" } ?? "殼預設")）"
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastStartBlockAnnounceUptime >= 5 {
            lastStartBlockAnnounceUptime = now
            announce("介面與參數版本尚未同步，暫不啟動偵測")
        }
        // 消費/套用進行中被擋時不結算：settlePending 會
        // 重入 applyActive、取消進行中的套用驗證；等其
        // 完成結算（finishApply/checkIfIdle）自然收斂。
        if isForeground, applyInFlightGeneration == nil,
           launchConsumed {
            checkStateDrift(engine: engine)
            _ = settlePending(engine: engine)
        }
        return false
    }

    // MARK: 文案輔助（誠實：生效版與 pending 分開講）

    private var effectiveText: String {
        effectiveVersion.map { "現行版 \($0)" } ?? "內建版"
    }
    private var pendingSuffix: String {
        var text = ""
        if let pendingVersion {
            text += "；\(pendingVersion) 已下載並切換至作用槽，"
                + "尚未套用（目前介面與參數仍為\(effectiveText)）"
        }
        if let staged = HotUpdater.pendingStagedVersion(),
           staged != pendingVersion {
            text += "；\(staged) 已下載暫存（尚未切換作用槽），"
                + "停止偵測且回前景後套用"
                + "（目前介面與參數仍為\(effectiveText)）"
        }
        return text
    }
    private func announce(_ message: String) {
        guard isForeground else { return }
        UIAccessibility.post(notification: .announcement,
                             argument: message)
    }

    /// 介面版號預測（無副作用，不呼叫 resolve 重驗/寫快照）：
    /// 啟用閘門、state 非 bundled、達重播下限、非失敗版、
    /// 嚴格新於 bundle 標記、且作用槽包含 UI 檔
    /// （activePackHasUI）才預測熱更新 UI，否則內建；
    /// 參數包（無 UI）預期介面版為 nil（內建介面）。
    /// 槽內容重驗由 activeParameters 與 bridge resolve 把關；
    /// 預測與參數版不一致時不套參數（防 split-brain）。
    private func predictedUIVersion(
        state: HotUpdater.ActiveState) -> String? {
        guard HotUpdater.isActivationAllowed,
              state.version != "bundled",
              HotUpdater.isSanePackVersion(state.version),
              HotUpdater.isAtOrAboveReplayFloor(state.version),
              !HotUpdater.isFailedVersion(state.version),
              let marker = bundledMarkerVersion,
              let stateKey = HotUpdater.packVersionKey(state.version),
              let markerKey = HotUpdater.packVersionKey(marker),
              HotUpdater.keyCompare(stateKey, markerKey) > 0,
              HotUpdater.activePackHasUI()
        else { return nil }
        return state.version
    }

    // MARK: 生命週期入口（ContentView 轉呼叫）

    func onAppear(engine: WarningEngine, phase: ScenePhase) {
        beginLaunchTrialCheckEarly()   // 備援（App init 已呼叫則 no-op）
        currentPhase = phase
        syncDetectingGate(engine: engine)
        // 背景預熱不消費不檢查；回前景 activate 才做。
        if phase == .active { activate(engine: engine) }
    }

    func onScenePhase(engine: WarningEngine, phase: ScenePhase) {
        currentPhase = phase
        syncDetectingGate(engine: engine)
        if phase == .active {
            activate(engine: engine)
        }
        // inactive/background：不套用不 discard 不宣讀；
        // 健康檢查只計前景時間，自動暫停累計。
    }

    func onRunningChanged(engine: WarningEngine, running: Bool,
                          phase: ScenePhase) {
        currentPhase = phase
        syncDetectingGate(engine: engine)
        if running {
            retryTask?.cancel(); retryTask = nil
            idleRecheckTask?.cancel(); idleRecheckTask = nil
            startDetectingCheckLoop(engine: engine)
            if let staged = HotUpdater.pendingStagedVersion() {
                statusText = "熱更新 \(staged) 已下載暫存"
                    + "（尚未切換作用槽）；偵測中不切換"
                    + "（目前仍為\(effectiveText)），"
                    + "停止偵測後套用"
            } else if let pendingVersion {
                statusText = "熱更新 \(pendingVersion) 已下載並切換至"
                    + "作用槽；偵測中不切換介面與參數"
                    + "（目前仍為\(effectiveText)），停止偵測後套用。"
                    + "偵測中請勿重新載入介面，以免介面先切新版、"
                    + "參數仍舊版"
            }
        } else {
            // 停偵測即取消抓取迴圈（背景停偵測亦然）；
            // 已在飛的 checkAndApply 無取消語意，會自行
            // 完成並只暫存，下方結算/回前景結算接手。
            detectingCheckTask?.cancel()
            detectingCheckTask = nil
            guard isForeground else { return }
            // 停偵測觸發：先漂移偵測（偵測中 bridge discard
            // 退 bundled 等，pendingSync 在此補記），ready
            // 延後的健康確認補寫，再結算，否則檢查。
            checkStateDrift(engine: engine)
            tryConfirmAwaitingFromReady(engine: engine)
            if !settlePending(engine: engine) {
                if checking {
                    // 偵測中抓取仍在飛：暫存尚未落地，
                    // 等其完成後由結算重試接手套用，
                    // 不在此疊加 checkIfIdle。
                    scheduleSettleRetry(engine: engine)
                } else {
                    checkIfIdle(engine: engine, force: false)
                }
            }
        }
        // 背景停偵測（鎖屏 suspend）不在此套用，等回前景。
    }

    private func activate(engine: WarningEngine) {
        guard isForeground else { return }
        if !launchConsumed {
            launchConsumed = true   // once：重入不重跑 consume
            consumeOnLaunch(engine: engine)
            return
        }
        checkStateDrift(engine: engine)
        // 背景收到 ready 而延後的健康確認，回前景補寫。
        tryConfirmAwaitingFromReady(engine: engine)
        if !engine.isRunning, !settlePending(engine: engine) {
            checkIfIdle(engine: engine, force: false)
        }
    }

    /// state 與生效版漂移偵測（WebBridge 內部 discard、
    /// 外部下載翻槽）：只標記/結算，不在偵測中或背景切換。
    private func checkStateDrift(engine: WarningEngine) {
        if let staged = HotUpdater.pendingStagedVersion(),
           engine.isRunning || !isForeground {
            statusText = "熱更新 \(staged) 已下載暫存"
                + "（尚未切換作用槽）；偵測中或背景不切換"
                + "（目前仍為\(effectiveText)），"
                + "停止偵測且回前景後套用"
        }
        let state = HotUpdater.readState()
        if state.version == "bundled",
           effectiveVersion != nil
            || engine.hotParameterVersion != nil,
           pendingVersion == nil, !pendingSyncToBundled {
            // 介面恢復流程已 discard 退內建，參數仍舊包
            // （effective 可能已被清、參數版才是真相）：
            // 標待同步，停止且回前景後 reset（不重建已就緒 UI）。
            pendingSyncToBundled = true
            splitSuspected = true
            statusText = "熱更新介面已被丟棄退回內建版，參數仍為"
                + "\(engine.hotParameterVersion.map { "熱更新 \($0)" } ?? effectiveText)"
                + "；停止偵測且回前景後同步退回殼預設"
        } else if state.version != "bundled",
                  state.version != effectiveVersion,
                  pendingVersion == nil {
            pendingVersion = state.version
            if engine.isRunning || !isForeground {
                statusText = "熱更新 \(state.version) 已在作用槽；"
                    + "偵測中或背景不切換（目前仍為\(effectiveText)），"
                    + "停止偵測且回前景後套用"
            }
        }
    }

    // MARK: 啟動消費與檢查

    private func consumeOnLaunch(engine: WarningEngine) {
        guard let shellVersion else {
            if !engine.resetHotUpdateParametersIfIdle(),
               engine.hotParameterVersion != nil {
                // 非前景/偵測中參數未退預設：記 pending，
                // 停止且回前景後同步，不宣稱參數已是殼預設。
                pendingSyncToBundled = true
                splitSuspected = true
            }
            effectiveVersion = nil
            statusText = "熱更新：殼版號缺失或不合法，本次不檢查不套用"
                + "（未記錄任何失敗版號），使用內建版"
                + (pendingSyncToBundled
                    ? "；參數待停止且回前景後同步退回殼預設" : "")
            return
        }
        guard HotUpdater.isActivationAllowed else {
            if !engine.resetHotUpdateParametersIfIdle(),
               engine.hotParameterVersion != nil {
                pendingSyncToBundled = true
                splitSuspected = true
            }
            effectiveVersion = nil
            statusText = "熱更新：未啟用（信任錨或啟用前提未完成），"
                + "使用內建版"
                + (pendingSyncToBundled
                    ? "；參數待停止且回前景後同步退回殼預設" : "")
            return
        }
        if engine.isRunning {
            // 啟動即偵測（異常路徑）：不消費，記 pending 停後套。
            let state = HotUpdater.readState()
            if state.version != "bundled" {
                pendingVersion = state.version
            }
            statusText = "熱更新：偵測中不切換，停止偵測後套用"
                + pendingSuffix
            return
        }
        // 首次 WebView 已由 bridge resolve 載入，參數在此補齊
        // 同版；套完再檢查新包。reloadUI=false 不無謂重建。
        applyActive(engine: engine, expected: nil,
                    reloadUI: false, thenCheck: true)
    }

    func checkIfIdle(engine: WarningEngine, force: Bool) {
        syncDetectingGate(engine: engine)
        guard isForeground, !engine.isRunning,
              !checking else { return }
        // staged 先結算：閘門開啟的 checkAndApply 會取消暫存，
        // 絕不在有暫存時直接再檢查。
        if pendingVersion != nil || pendingDiscard != nil
            || discardRetry != nil || pendingSyncToBundled
            || HotUpdater.hasPendingStagedInstall {
            _ = settlePending(engine: engine)
            return
        }
        guard let shellVersion else {
            statusText = "熱更新：殼版號缺失或不合法，本次不檢查"
                + "（未記錄任何失敗版號），維持\(effectiveText)"
            return
        }
        guard HotUpdater.isActivationAllowed else {
            statusText = "熱更新：未啟用（信任錨或啟用前提未完成），"
                + "維持\(effectiveText)"
            return
        }
        // 60 秒節流用單調時鐘，牆鐘跳變不影響。
        let now = ProcessInfo.processInfo.systemUptime
        if !force, let last = lastCheckUptime, now - last < 60 {
            scheduleIdleRecheck(engine: engine)
            return
        }
        guard let updater = updater
                ?? HotUpdater.makeDefault(
                    shellVersion: shellVersion,
                    bundledVersion: bundledMarkerVersion ?? "bundled")
        else {
            statusText = "熱更新：manifest 位址未定案或不合法，"
                + "維持\(effectiveText)"
            return
        }
        self.updater = updater
        lastCheckUptime = now
        checking = true
        statusText = "熱更新：檢查中…（目前\(effectiveText)）"
        checkTask?.cancel()
        checkTask = Task { @MainActor [weak self] in
            // checkAndApply 無取消語意：取消本 task 不停下載；
            // 下載途中開始偵測/切背景，閘門使核心只暫存不切槽
            // （stagedAwaitingSafePoint），結果回來時以當下
            // 偵測/前景狀態決定套用或待結算，不在背景宣讀。
            // 閘門已由 setDetectingActive 維護，用無參數版。
            _ = await updater.checkAndApply()
            guard let self else { return }
            self.checking = false
            self.handleOutcome(engine: engine,
                               outcome: updater.lastOutcome)
            // 模型通道（下載式）：首次下載存 Application
            // Support、之後離線用下載版、bundled 備援。
            // F4 延後觸發：不在 onAppear/啟動檢查完成當下
            // 立即 checkAndDownload，改排程等介面 ready
            // 與模型載入完成後序列化執行（見
            // scheduleDeferredModelCheck），避免 staging
            // smoke 與現行模型同時 compile 雙份模型。
            scheduleDeferredModelCheck(
                engine: engine, shellVersion: shellVersion)
        }
    }

    /// 模型 checkAndDownload 延後＋序列化（F4）：
    /// 熱更新檢查完成後不立即觸發——先至少延遲 5 秒，
    /// 再等介面 ready（bridgeReadySource 非 nil，即
    /// paint-ack 正向證明）且模型載入完成
    /// （detectorReady 且深度開啟時 depthReady）、
    /// 前景且未偵測，才呼叫 ModelStore.
    /// checkAndDownload，使 staging smoke compile 不與
    /// 啟動/現行模型載入同時進行。等待有界 60 秒：
    /// 介面死亡或模型載入失敗/卡住時，逾時後只要
    /// 前景未偵測仍觸發（下載可能是修復路徑，不因
    /// ready 永不到達而永久不查）；偵測中/背景不觸發，
    /// 等回前景停止後（逾時已滿則立即）才觸發。
    /// 單飛：modelCheckScheduled + isDownloadInFlight
    /// 雙把關，等待期間重複 checkIfIdle 不疊加。
    /// 結果文案與延後前一致：installed/pending 才
    /// 閒置 reload，replayBlocked/badSignature 誠實
    /// 明示拒絕，其餘維持現行模型不假稱更新。
    private func scheduleDeferredModelCheck(
        engine: WarningEngine, shellVersion: String) {
        guard !modelCheckScheduled,
              !ModelStore.isDownloadInFlight else { return }
        modelCheckScheduled = true
        modelCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { modelCheckScheduled = false }
            try? await Task.sleep(for: .seconds(5))
            var waitedSeconds = 0
            while !Task.isCancelled {
                let interfaceReady = bridgeReadySource != nil
                let modelsReady = engine.detectorReady
                    && (!engine.depthOn || engine.depthReady)
                if isForeground, !engine.isRunning,
                   interfaceReady, modelsReady {
                    break
                }
                if waitedSeconds >= 60, isForeground,
                   !engine.isRunning {
                    break   // 有界等待逾時，見上方註解
                }
                try? await Task.sleep(for: .seconds(1))
                waitedSeconds += 1
            }
            guard !Task.isCancelled, isForeground,
                  !engine.isRunning,
                  !ModelStore.isDownloadInFlight else { return }
            let modelOutcome = await ModelStore
                .checkAndDownload(shellVersion: shellVersion)
            switch modelOutcome {
            case .installed(let version):
                if !engine.isRunning {
                    engine.reloadModelsFromStoreIfIdle()
                }
                statusText += "；模型 \(version) 已下載驗證"
                    + "（下載版優先，內建版備援）"
            case .pendingHealthConfirmation(let version):
                // 已切換 active 但健康確認未完成：
                // 閒置時立即成對 reload，由
                // loadModels 成功 confirm／失敗
                // quarantine 後成對退回，不可只
                // 顯示狀態放著未確認版不管（下次
                // 程序會被當未確認試用隔離）。
                // 偵測中不換模型，下次閒置檢查
                // 再回此 case 觸發。
                if !engine.isRunning {
                    engine.reloadModelsFromStoreIfIdle()
                    statusText += "；模型 \(version) 待健康"
                        + "確認，已觸發閒置成對載入確認"
                } else {
                    statusText += "；模型 \(version) 待健康"
                        + "確認，停止偵測後閒置載入確認"
                }
            case .replayBlocked(let version,
                                let highestSeen):
                statusText += "；模型 \(version) 低於本機"
                    + "曾見最高版 \(highestSeen)，已拒絕降級"
            case .badSignature:
                statusText += "；模型 manifest 簽章驗證"
                    + "失敗，已拒絕，維持現行模型"
            default:
                break
            }
        }
    }

    /// vm 診斷碼只在版號相符時附上：lastVerifyFailure 格式
    /// 「VMxx version=<版號>」（無版號者無法證明屬本次），
    /// 版號與作用槽不符即為舊包殘留碼，不附、不誤導定位。
    private func matchingVerifyFailure(
        for version: String) -> String? {
        let vm = HotUpdater.lastVerifyFailure
        guard let range = vm.range(of: " version=") else {
            return nil
        }
        let vmVersion = String(vm[range.upperBound...])
        // 作用槽同版，或失敗的是比作用槽更新的新包
        // （commit staging 失敗時 state 仍舊版）皆屬本次；
        // 比作用槽舊的殘留碼不附。
        if vmVersion == version
            || HotUpdater.isStrictlyNewerVersion(
                vmVersion, than: version) {
            return vm
        }
        return nil
    }

    private func handleOutcome(engine: WarningEngine,
                               outcome: HotUpdateOutcome) {
        outcomeUserMessage = outcome.userMessage
        let state = HotUpdater.readState()
        // vm 碼只附在 slotInvalid 且版號與作用槽相符時；
        // 其他 outcome 附舊 vm 碼會把失敗原因誤植到本次結果。
        if case .slotInvalid = outcome,
           let vm = matchingVerifyFailure(for: state.version) {
            WebDiagnostics.shared.setHotUpdate(
                "slotInvalid vm=\(vm)")
        } else {
            WebDiagnostics.shared.setHotUpdate("\(outcome)")
        }
        let maintain = "維持\(effectiveText)\(pendingSuffix)"
        switch outcome {
        case .applied(let version):
            handleApplied(engine: engine, version: version,
                          pendingConfirmation: false)
            return
        case .appliedPendingConfirmation(let version):
            // 已切槽試啟動，健康確認前不宣稱更新完成。
            handleApplied(engine: engine, version: version,
                          pendingConfirmation: true)
            return
        case .stagedAwaitingSafePoint(let version):
            failureRetryCount = 0
            statusText = "熱更新 \(version) 已下載驗證並暫存"
                + "（尚未切換作用槽）；偵測中或背景不切換"
                + "（目前仍為\(effectiveText)），"
                + "停止偵測且回前景後套用"
            announce("熱更新已下載暫存，停止偵測後套用")
            if isForeground, !engine.isRunning {
                _ = settlePending(engine: engine)
            }
            return
        case .missingBundledVersion:
            statusText = "熱更新未套用：內建版標記"
                + (bundledMarkerPresent ? "損壞" : "缺失")
                + "，無法證明更新包比內建版新，保守維持"
                + "\(effectiveText)（未記錄失敗版號）"
        case .pendingConfirmation(let version):
            statusText = "熱更新 \(version) 尚待健康確認，"
                + "不疊加新試啟動；先確認現行版健康，"
                + "\(maintain)"
            if state.version == version,
               version != effectiveVersion {
                pendingVersion = version
                if isForeground, !engine.isRunning {
                    _ = settlePending(engine: engine)
                    return
                }
            }
        case .trialExhausted(let version):
            // 冷卻結束後同版仍被曾裝最高版高水位擋下，
            // 不是等冷卻就能重裝；修復只能發更高版號。
            statusText = "熱更新 \(version) 試啟動次數耗盡、"
                + "冷卻中不重裝，\(maintain)；"
                + "冷卻後同版仍會被歷史最高版擋下，"
                + "修復須發更高版號"
        case .cancelled:
            statusText = "熱更新檢查已取消，未套用，\(maintain)"
        case .notNewer(let version):
            failureRetryCount = 0
            if HotUpdater.packVersionKey(version) != nil {
                statusText = "熱更新：伺服器版 \(version) 不比"
                    + "\(effectiveText)新，未套用；\(maintain)"
            } else {
                // 版號未回報時無從證明「沒有更新的包」，
                // 只呈現未套用，不宣稱已是最新。
                statusText = "熱更新：檢查完成，未套用新包"
                    + "（伺服器版號未回報）；\(maintain)"
            }
        case .disabled:
            statusText = "熱更新：未啟用（信任錨或啟用前提未完成），"
                + maintain
        case .invalidManifestURL:
            statusText = "熱更新：manifest 位址未定案或不合法，\(maintain)"
        case .busy:
            statusText = "熱更新：已有檢查或更新操作進行中，"
                + "未重複檢查，\(maintain)"
            scheduleFailureRetry(engine: engine)
        case .incompatibleShell(let required, let shell):
            statusText = "熱更新不相容：需殼版 \(required)，"
                + "目前 \(shell)，\(maintain)。"
                + outcome.userMessage
        case .failedVersion(let version):
            // 失敗版號同時進歷史下限，同版重發（含同版
            // 重簽不同內容）不會套用，修復須更高版號。
            statusText = HotUpdater.packVersionKey(version) != nil
                ? "熱更新 \(version) 先前失敗已略過，\(maintain)"
                    + "；修復須發更高版號，同版重發不會套用"
                : "熱更新：該版先前失敗已略過（版號未回報），\(maintain)"
                    + "；修復須發更高版號，同版重發不會套用"
        case .badSignature:
            statusText = "熱更新檢查失敗（簽章驗證失敗），\(maintain)"
            scheduleFailureRetry(engine: engine)
        case .invalidManifest:
            statusText = "熱更新檢查失敗（manifest 不合法），\(maintain)"
            scheduleFailureRetry(engine: engine)
        case .downloadFailed:
            statusText = "熱更新檢查失敗（下載失敗），\(maintain)"
            scheduleFailureRetry(engine: engine)
        case .deadlineExceeded:
            statusText = "熱更新檢查失敗（下載逾時），\(maintain)"
            scheduleFailureRetry(engine: engine)
        case .slotInvalid:
            // 同上：vm 碼版號與作用槽相符才附，否則不附舊碼。
            if let vm = matchingVerifyFailure(for: state.version) {
                statusText = "熱更新檢查失敗（更新包重驗失敗 \(vm)），\(maintain)"
            } else {
                statusText = "熱更新檢查失敗（更新包重驗失敗），\(maintain)"
            }
            scheduleFailureRetry(engine: engine)
        case .belowReplayFloor(let version):
            statusText = HotUpdater.packVersionKey(version) != nil
                ? "熱更新 \(version) 低於重播下限已拒絕，\(maintain)"
                    + "；修復須改發更高版號的新包"
                : "熱更新：該版低於重播下限已拒絕（版號未回報），\(maintain)"
                    + "；修復須改發更高版號的新包"
        case .replayBlocked(let version, let highestSeen):
            // 高水位擋下分三種：版號倒退（重播舊包/託管
            // 凍結換回舊版）、同版號內容不一致（同版重簽）、
            // 高水位記錄異常 fail-closed（highestSeen 為
            // "unknown" 等不合法值）。三者都不宣稱已是
            // 最新版；不排失敗重試，前景待機定期重查會在
            // 伺服器改發更高版號時再檢查。
            if let versionKey = HotUpdater.packVersionKey(version),
               let highestKey = HotUpdater.packVersionKey(highestSeen) {
                if HotUpdater.keyCompare(versionKey, highestKey) < 0 {
                    statusText = "熱更新未套用：伺服器版 \(version) "
                        + "低於本機曾見/曾裝最高版 \(highestSeen)，"
                        + "已拒絕降級/重播，\(maintain)；"
                        + "不代表已是最新版，若持續出現，"
                        + "可能是託管凍結或舊包重播，"
                        + "修復須發高於 \(highestSeen) 的新版號"
                } else if HotUpdater.keyCompare(versionKey,
                                                 highestKey) == 0 {
                    statusText = "熱更新未套用：伺服器版 \(version) "
                        + "與本機曾見/曾裝最高版 \(highestSeen) "
                        + "版號相同但內容不一致"
                        + "（或無法證明內容相同），"
                        + "已拒絕同版重發，\(maintain)；"
                        + "不代表已是最新版，修復須發更高版號，"
                        + "同版號重簽不會套用"
                } else {
                    // 理論上不應發生（來包高於歷史最高仍被
                    // 擋），不臆測原因，保守呈現。
                    statusText = "熱更新未套用：伺服器版 \(version) "
                        + "與本機曾見/曾裝最高版 \(highestSeen) "
                        + "的歷史記錄不一致，已保守拒絕，"
                        + "\(maintain)；不代表已是最新版"
                }
            } else {
                let shown = HotUpdater.packVersionKey(version) != nil
                    ? "伺服器版 \(version)" : "該版（版號未回報）"
                statusText = "熱更新未套用：無法核對本機歷史"
                    + "最高版（記錄異常或版號不合法），"
                    + "保守拒絕\(shown)，\(maintain)；"
                    + "不代表已是最新版"
            }
        case .modelUpdateNotEnabled(let path):
            // payload 是模型檔路徑，不是版號。
            statusText = "熱更新包含模型檔（\(path)），本期不啟用"
                + "已整包拒絕，\(maintain)"
        case .notChecked:
            statusText = "熱更新：檢查未完成，\(maintain)"
            scheduleFailureRetry(engine: engine)
        }
        // 忙碌解除後結算待重試 discard；前景待機定期重查。
        if isForeground, !engine.isRunning,
           discardRetry != nil {
            _ = settlePending(engine: engine)
        }
        // 有暫存時不排定期重查（重查會取消暫存），
        // 停止且回前景的結算事件負責套用。
        if !HotUpdater.hasPendingStagedInstall {
            scheduleIdleRecheck(engine: engine)
        }
    }

    /// 已切槽（applied / appliedPendingConfirmation 共用）：
    /// 偵測中或背景只記 pending 不切 UI/參數，前景未偵測
    /// 才同時套用並進健康確認窗。
    private func handleApplied(engine: WarningEngine,
                               version: String,
                               pendingConfirmation: Bool) {
        failureRetryCount = 0
        let state = HotUpdater.readState()
        guard state.version == version else {
            if state.version != "bundled",
               state.version != effectiveVersion {
                pendingVersion = state.version
            }
            statusText = "熱更新下載回報 \(version)，但作用槽為 "
                + "\(state.version)，未宣稱套用；維持\(effectiveText)"
                + pendingSuffix
            if isForeground, !engine.isRunning {
                _ = settlePending(engine: engine)
            }
            return
        }
        if engine.isRunning || !isForeground {
            pendingVersion = version
            pendingDiscard = nil   // 新包套用取代舊版 discard
            statusText = "熱更新 \(version) 已下載並驗證、已切換至"
                + "作用槽"
                + (pendingConfirmation ? "（試啟動待健康確認）" : "")
                + "；偵測中或背景不切換介面與參數"
                + "（目前仍為\(effectiveText)），停止偵測且回前景"
                + "後同時套用並確認健康。偵測中介面若被迫重新載入，"
                + "可能先載新介面、參數仍舊版，請先停下再停止偵測同步"
            announce("熱更新已下載，停止偵測後套用")
        } else {
            applyActive(engine: engine, expected: version,
                        reloadUI: true, thenCheck: false)
        }
    }

    /// 檢查失敗有界重試（120/300/600 秒，前景未偵測才真的查）。
    private func scheduleFailureRetry(engine: WarningEngine) {
        guard failureRetryCount < 3 else { return }
        let delays: [TimeInterval] = [120, 300, 600]
        let delay = delays[failureRetryCount]
        failureRetryCount += 1
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            if self.isForeground, !engine.isRunning {
                self.checkIfIdle(engine: engine, force: true)
            } else {
                // 偵測中/背景不查，延後再試（不吃重試額度）。
                self.failureRetryCount = max(0, self.failureRetryCount - 1)
                self.scheduleFailureRetry(engine: engine)
            }
        }
    }

    /// 偵測中定期抓取（每 300 秒）：只呼叫
    /// updater.checkAndApply() 下載驗證暫存——閘門
    /// setDetectingActive(true) 使核心只 staged 不切槽；
    /// 跳過模型下載與 settle（不切 UI/參數、不重建
    /// WebView），暫存由停偵測且回前景的結算套用。
    /// onRunningChanged 啟動、停偵測取消；首次抓取在
    /// 偵測滿 300 秒後（啟動/閒置檢查已涵蓋起點）。
    private func startDetectingCheckLoop(engine: WarningEngine) {
        detectingCheckTask?.cancel()
        detectingCheckTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                guard let self, !Task.isCancelled,
                      engine.isRunning else { return }
                await self.detectingFetchOnce(engine: engine)
            }
        }
    }

    /// 偵測中單次抓取：與閒置檢查共用 checking 單飛旗標
    /// （檢查進行中跳過本輪，不疊加 checkAndApply）；
    /// 殼版號/啟用前提/manifest 不合法時不查（不記失敗）。
    /// 結果不走 handleOutcome：不排重試/定期重查、不宣讀、
    /// 不 settle，只在已暫存時更新狀態文案；失敗等下一輪
    /// 或停偵測後的閒置檢查。
    private func detectingFetchOnce(engine: WarningEngine) async {
        guard engine.isRunning, !checking,
              let shellVersion, HotUpdater.isActivationAllowed,
              let updater = updater ?? HotUpdater.makeDefault(
                  shellVersion: shellVersion,
                  bundledVersion: bundledMarkerVersion ?? "bundled")
        else { return }
        self.updater = updater
        // 抓取前重申閘門：偵測中一律不可切槽，只暫存。
        HotUpdater.setDetectingActive(true)
        checking = true
        lastCheckUptime = ProcessInfo.processInfo.systemUptime
        _ = await updater.checkAndApply()
        checking = false
        if engine.isRunning,
           let staged = HotUpdater.pendingStagedVersion() {
            statusText = "熱更新 \(staged) 已下載驗證並暫存"
                + "（尚未切換作用槽）；偵測中不切換"
                + "（目前仍為\(effectiveText)），"
                + "停止偵測且回前景後套用"
        }
        // 抓取途中停偵測：暫存已落地者由停偵測結算套用，
        // 尚未落地者由停偵測排的 scheduleSettleRetry 在
        // 本呼叫完成後接手（背景停偵測則回前景結算），
        // 不在此 settle。
    }

    /// 前景待機定期重查（10 分鐘；偵測中/背景不查）。
    private func scheduleIdleRecheck(engine: WarningEngine) {
        idleRecheckTask?.cancel()
        idleRecheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard let self, !Task.isCancelled,
                  self.isForeground,
                  !engine.isRunning else { return }
            self.checkIfIdle(engine: engine, force: false)
        }
    }

    // MARK: 結算 pending（停止且回前景才呼叫）

    @discardableResult
    private func settlePending(engine: WarningEngine) -> Bool {
        syncDetectingGate(engine: engine)
        guard isForeground, !engine.isRunning else {
            return false
        }
        // 參數套用驗證進行中不結算：pending/staged 分支會
        // 重入 applyActive 取消進行中的驗證，discard/同步
        // 亦與 finishApply 競態。回 true 表示結算已在進行，
        // 呼叫端勿再 checkIfIdle 疊加檢查；剩餘待辦由套用
        // 完成後的檢查/下一個生命週期事件再結算。
        guard applyInFlightGeneration == nil else { return true }
        // 順序：已切槽 pending 先套用確認（試啟動未確認時
        // 暫存切槽會被核心拒絕並丟棄暫存）；其次 staged
        // 暫存切槽（新包取代舊版 discard/同步）；再 discard。
        if let pendingVersion {
            applyActive(engine: engine, expected: pendingVersion,
                        reloadUI: true, thenCheck: false)
            return true
        }
        if HotUpdater.hasPendingStagedInstall {
            return applyStaged(engine: engine)
        }
        if let discardRetry {
            attemptDiscard(engine: engine,
                           version: discardRetry.version,
                           reason: discardRetry.reason,
                           kind: discardRetry.kind)
            return true
        }
        if let pendingDiscard {
            attemptDiscard(engine: engine,
                           version: pendingDiscard.version,
                           reason: pendingDiscard.reason,
                           kind: pendingDiscard.kind)
            return true
        }
        if pendingSyncToBundled {
            syncToBundled(
                engine: engine,
                reloadUI: loadFailed,
                text: "熱更新已退回內建版，參數同步回殼預設")
            return true
        }
        return false
    }

    /// 停止且回前景後切換暫存安裝，再走既有套用+健康確認。
    /// busy 時暫存保留排重試；其餘失敗暫存已被核心丟棄，
    /// 依 lastOutcome 誠實呈現（不宣稱已套用）。
    private func applyStaged(engine: WarningEngine) -> Bool {
        guard let staged = HotUpdater.pendingStagedVersion()
        else { return false }
        syncDetectingGate(engine: engine)   // 前景未偵測 → false
        guard let shellVersion,
              let updater = updater ?? HotUpdater.makeDefault(
                  shellVersion: shellVersion,
                  bundledVersion: bundledMarkerVersion ?? "bundled")
        else {
            statusText = "熱更新 \(staged) 已下載暫存，但殼版號或"
                + "manifest 位址不合法，無法切換，維持\(effectiveText)"
            return true
        }
        self.updater = updater
        statusText = "熱更新 \(staged) 已下載暫存，正在切換"
            + "作用槽並載入確認中（確認前不宣稱更新完成）"
        if let version = updater.applyPendingInstallIfSafe() {
            applyActive(engine: engine, expected: version,
                        reloadUI: true, thenCheck: false)
            return true
        }
        switch updater.lastOutcome {
        case .busy:
            statusText = "熱更新 \(staged) 已下載暫存，更新操作"
                + "進行中尚未切換（目前仍為\(effectiveText)），"
                + "稍後自動重試"
            scheduleSettleRetry(engine: engine)
        case .stagedAwaitingSafePoint(let version):
            statusText = "熱更新 \(version) 已下載暫存"
                + "（尚未切換作用槽）；偵測中或背景不切換，"
                + "停止偵測且回前景後套用"
        default:
            handleOutcome(engine: engine,
                          outcome: updater.lastOutcome)
        }
        return true
    }

    /// busy 後重試結算（暫存切槽/discard）：前景未偵測
    /// 且無檢查進行中才真的結算，其餘等待不吃額度。
    /// 停偵測時偵測中抓取仍在飛（checking）亦走此路：
    /// 等抓取完成、暫存落地後結算；抓完無暫存則補一輪
    /// 閒置檢查（節流把關），不讓暫存 stranded。
    private func scheduleSettleRetry(engine: WarningEngine) {
        settleRetryTask?.cancel()
        settleRetryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self,
                      self.discardRetry != nil
                          || HotUpdater.hasPendingStagedInstall
                          || self.checking
                else { return }
                if self.isForeground,
                   !engine.isRunning, !self.checking {
                    if !self.settlePending(engine: engine) {
                        self.checkIfIdle(engine: engine,
                                         force: false)
                    }
                    return
                }
            }
        }
    }

    // MARK: 套用（背景重驗 → 主執行緒結算）

    private func applyActive(engine: WarningEngine,
                             expected: String?,
                             reloadUI: Bool, thenCheck: Bool) {
        guard isForeground, !engine.isRunning else {
            let state = HotUpdater.readState()
            if state.version != "bundled",
               state.version != effectiveVersion {
                pendingVersion = state.version
            }
            statusText = "熱更新：偵測中或背景不切換"
                + "（目前仍為\(effectiveText)）\(pendingSuffix)"
            return
        }
        guard let shellVersion else {
            statusText = "熱更新：殼版號缺失或不合法，本次不套用"
                + "（未記錄任何失敗版號），維持\(effectiveText)"
            return
        }
        applyGeneration += 1
        let generation = applyGeneration
        applyInFlightGeneration = generation
        let marker = bundledMarkerVersion ?? "bundled"
        statusText = "熱更新：驗證更新包中…（目前\(effectiveText)）"
        applyTask?.cancel()
        applyTask = Task { @MainActor [weak self] in
            // 全量重驗（逐檔雜湊+驗簽）移出主執行緒，
            // 不凍結停止按鈕；stateless 讀取可跨執行緒。
            let params = await Task.detached(priority: .userInitiated) {
                HotUpdater.activeParameters(
                    shellVersion: shellVersion, bundledVersion: marker)
            }.value
            guard let self, !Task.isCancelled,
                  generation == self.applyGeneration else { return }
            self.applyInFlightGeneration = nil
            self.finishApply(engine: engine, params: params,
                             expected: expected, reloadUI: reloadUI,
                             thenCheck: thenCheck)
        }
    }

    private func finishApply(engine: WarningEngine,
                             params: HotUpdateParameters,
                             expected: String?,
                             reloadUI: Bool, thenCheck: Bool) {
        guard isForeground, !engine.isRunning else {
            // 驗證期間開始偵測/切背景：不切換，記 pending。
            let state = HotUpdater.readState()
            if state.version != "bundled",
               state.version != effectiveVersion {
                pendingVersion = state.version
            }
            statusText = "熱更新：偵測中或背景不切換"
                + "（目前仍為\(effectiveText)）\(pendingSuffix)"
            return
        }
        let state = HotUpdater.readState()
        if params.sourceVersion == "bundled" {
            finishBundled(engine: engine, state: state,
                          expected: expected, reloadUI: reloadUI)
        } else {
            finishHot(engine: engine, params: params, state: state,
                      expected: expected, reloadUI: reloadUI)
        }
        // pending trial 期間亦觸發檢查（整合接線確認＋補
        // 缺口）：啟動消費 thenCheck 已獨立於 WebUI ready
        // 觸發 checkAndApply（壞包 UI 已死、永遠不 ready
        // 時緊急包仍能下載，核心對 pending trial 只擋
        // 不高於 pending 的版號）；但 settle/handleApplied
        // 路徑 thenCheck=false，套用試啟動包後若停留在
        // 前景待機，無下一個生命週期事件就不再檢查。
        // 故套用後仍有 awaiting/pending trial 且無待結算
        // 項時補觸發 checkIfIdle（60 秒節流、節流時排
        // 10 分鐘定期重查）；有待結算項時不觸發，避免
        // checkIfIdle→settlePending→applyActive 迴圈，
        // 結算完成後由本處再補。
        let trialPending = awaitingReadyVersion != nil
            || HotUpdater.pendingTrial() != nil
        let nothingToSettle = pendingVersion == nil
            && pendingDiscard == nil && discardRetry == nil
            && !pendingSyncToBundled
            && !HotUpdater.hasPendingStagedInstall
        if thenCheck || (trialPending && nothingToSettle) {
            checkIfIdle(engine: engine, force: false)
        }
    }

    private func finishBundled(engine: WarningEngine,
                               state: HotUpdater.ActiveState,
                               expected: String?, reloadUI: Bool) {
        if state.version == "bundled" {
            let mismatch = expected.map {
                "熱更新 \($0) 未成為生效版；"
            } ?? ""
            syncToBundled(engine: engine, reloadUI: reloadUI,
                          text: mismatch + "目前使用內建版，參數為殼預設")
            return
        }
        // state 是熱更新版但參數回 bundled：分辨原因，
        // 只有槽重驗失敗才 discard 記失敗，其餘不誤記好包。
        pendingVersion = nil
        if !HotUpdater.isActivationAllowed {
            syncToBundled(engine: engine, reloadUI: reloadUI,
                          text: "熱更新：未啟用（信任錨或啟用前提"
                              + "未完成），使用內建版")
            return
        }
        guard let marker = bundledMarkerVersion else {
            syncToBundled(
                engine: engine, reloadUI: reloadUI,
                text: "熱更新 \(state.version) 未套用：內建版標記"
                    + (bundledMarkerPresent ? "損壞" : "缺失")
                    + "，無法證明比內建版新，保守使用內建版"
                    + "（未記錄失敗版號）")
            return
        }
        if let stateKey = HotUpdater.packVersionKey(state.version),
           let markerKey = HotUpdater.packVersionKey(marker),
           HotUpdater.keyCompare(stateKey, markerKey) <= 0 {
            syncToBundled(
                engine: engine, reloadUI: reloadUI,
                text: "熱更新 \(state.version) 不比內建版 \(marker) 新，"
                    + "未套用，使用內建版（未記錄失敗版號）")
            return
        }
        if HotUpdater.isFailedVersion(state.version)
            || !HotUpdater.isAtOrAboveReplayFloor(state.version) {
            syncToBundled(
                engine: engine, reloadUI: reloadUI,
                text: "熱更新 \(state.version) 為已失敗或低於重播下限"
                    + "版號，未套用，使用內建版")
            return
        }
        // 本次已抑制（transient/shellSide）或試啟動冷卻中：
        // 參數回 bundled 是抑制/冷卻的預期結果，不是包故障，
        // 不可 packFault 誤記永久失敗；同步退內建即可。
        if HotUpdater.isSuppressedForSession(state.version)
            || HotUpdater.isTrialCoolingDown(state.version) {
            syncToBundled(
                engine: engine, reloadUI: reloadUI,
                text: "熱更新 \(state.version) 本次已抑制或試啟動"
                    + "冷卻中，未套用，使用內建版（未記錄失敗版號）")
            return
        }
        // 槽重驗失敗：綁定此版 discard 退內建。
        // 槽重驗失敗屬包本身故障：packFault 記失敗退內建。
        attemptDiscard(engine: engine, version: state.version,
                       reason: "熱更新 \(state.version) 重驗失敗",
                       kind: .packFault)
    }

    private func finishHot(engine: WarningEngine,
                           params: HotUpdateParameters,
                           state: HotUpdater.ActiveState,
                           expected: String?, reloadUI: Bool) {
        let version = params.sourceVersion
        // 成對判定：含 UI 包預測介面版須同版；參數包預測
        // 介面版 nil、參數新版亦為成對（內建介面+新參數）。
        guard state.version == version,
              uiParamPairMatches(
                  uiVersion: predictedUIVersion(state: state),
                  paramVersion: version) else {
            // 介面預測版與參數版不一致：不套參數防 split-brain。
            if state.version != "bundled",
               state.version != effectiveVersion {
                pendingVersion = state.version
            }
            statusText = "熱更新：介面版與參數版不一致"
                + "（作用槽 \(state.version)、參數 \(version)），"
                + "未套用，維持\(effectiveText)\(pendingSuffix)"
            return
        }
        let alreadyConfirmed = effectiveVersion == version
            && confirmedVersion == version
            && engine.hotParameterVersion == version
            && !loadFailed
        guard let rejected = engine.applyHotUpdateParametersIfIdle(params)
        else {
            // nil = 偵測中或非前景被引擎擋下，參數未動：
            // 記 pending，停止且回前景後由 settlePending 再套。
            pendingVersion = version
            statusText = "熱更新 \(version) 待套用：偵測中或非前景"
                + "不切換參數（目前仍為\(effectiveText)），"
                + "停止且回前景後套用"
            return
        }
        // ["<notForeground>"]/["<running>"] 是引擎非前景/
        // 偵測中哨兵，不是參數被拒鍵：參數根本未動、未退
        // 殼預設。須區別於整組被拒，記 pending 回前景再套，
        // 不可宣稱本版生效、不可寫健康確認。
        if rejected.contains("<notForeground>")
            || rejected.contains("<running>") {
            pendingVersion = version
            statusText = "熱更新 \(version) 待套用：非前景或偵測中"
                + "未切換參數（目前仍為\(effectiveText)），"
                + "停止且回前景後套用"
            return
        }
        // 參數整組被拒（引擎已退殼預設、hotParameterVersion
        // 清 nil）或套用後參數版不符：UI 版 != 參數版，
        // 絕不把本版宣稱為生效/健康確認。整包退回
        // bundled+殼預設成對狀態（transient 抑制，不永久
        // 封殺——可能是殼 bounds 變更）；discard busy 時
        // discardRetry 保留、split 明示、啟動閘門擋偵測，
        // 結算重試收斂，不假裝已退回。
        if !rejected.isEmpty
            || engine.hotParameterVersion != version {
            awaitingReadyVersion = nil
            splitSuspected = true
            lastParamNotes = paramNotes(params: params,
                                        rejected: rejected)
            attemptDiscard(
                engine: engine, version: version,
                reason: "熱更新 \(version) 參數整組被拒"
                    + "（\(rejected.joined(separator: "、"))），"
                    + "介面與參數無法同版，未宣稱更新完成",
                kind: .transient)
            return
        }
        effectiveVersion = version
        pendingVersion = nil
        pendingDiscard = nil
        discardRetry = nil
        pendingSyncToBundled = false
        splitSuspected = false
        lastParamNotes = paramNotes(params: params, rejected: rejected)
        let mismatchNote = (expected != nil && expected != version)
            ? "（下載回報 \(expected!) 與生效候選不一致，以作用槽為準）"
            : ""
        // 參數包預期介面版 nil（內建介面已 ready 且未失敗
        // 即免重載）；含 UI 包預期介面版為新版。
        let expectedUIVersion: String? =
            activePackIsParamOnly(version: version) ? nil : version
        let needReload = reloadUI
            && (!requestedUIKnown
                || requestedUIVersion != expectedUIVersion
                || loadFailed)
        if needReload {
            bumpReload(engine: engine)
        }
        requestedUIVersion = expectedUIVersion
        requestedUIKnown = true
        // 已確認版重套亦只認正向 ready 證明：bridgeReady
        // 為 nil（無證明）不放行，落入 awaiting 等 ready
        // 回報（參數包認 bundled ready，見 hasReadyProof）。
        if alreadyConfirmed, !needReload, hasReadyProof(version: version),
           let shellVersion {
            awaitingReadyVersion = nil
            // 本程序已健康確認過；再呼叫 confirmHealthy 冪等
            // 補寫 lastKnownGood（版號綁定實際生效版，殼版/
            // 內建標記一併傳入供核心複核相容性）。
            _ = HotUpdater.confirmHealthy(
                version: version, shellVersion: shellVersion,
                bundledVersion: bundledMarkerVersion)
            statusText = "熱更新 \(version) 已套用，介面已確認就緒"
                + mismatchNote + lastParamNotes
            return
        }
        // UI ready 前不宣稱更新完成；強制一輪健康檢查
        // （含 loadFailed 已 true 的備援情境）。
        awaitingReadyVersion = version
        let trialNote = (launchTrialVersion == version
            && !launchTrialAutoRollback)
            ? "；\(launchTrialText ?? "")" : ""
        statusText = "熱更新 \(version) "
            + (expectedUIVersion == nil
                ? "參數包載入確認中（內建介面+新參數；"
                    + "等內建介面 ready 回報寫入健康確認，"
                : "介面載入確認中（參數已套用；"
                    + "等介面 ready 回報寫入健康確認，")
            + "無正向 ready 證明不確認；確認前不宣稱更新完成）"
            + trialNote + mismatchNote + lastParamNotes
        scheduleHealth(engine: engine, version: version,
                       confirmWindow: true)
        // ready 可能已先到達（啟動時介面先載、參數後套，
        // 且未重建 WebView）：正向證明齊即立即確認；
        // 確認成功會取消健康 task。
        tryConfirmAwaitingFromReady(engine: engine)
    }

    /// 參數消費落差揭露（與 WarningEngine 註解同步）。
    private func paramNotes(params: HotUpdateParameters,
                            rejected: [String]) -> String {
        var notes = "；參數整組取代"
        if !rejected.isEmpty {
            notes += "；參數整組被拒（\(rejected.joined(separator: "、"))），"
                + "已退殼預設"
        }
        let d = HotUpdater.defaultParameters
        if params.vehicleNightThreshold
            != d.vehicleNightThreshold {
            notes += "；車輛門檻全天生效（無日夜訊號，bicycle 除外）"
        }
        if params.personThreshold != d.personThreshold {
            notes += "；行人門檻含靜物，未知障礙層不適用"
        }
        if params.vehicleNightThreshold
                != d.vehicleNightThreshold
            || params.personThreshold != d.personThreshold {
            notes += "；續命門檻固定、立即進場為門檻+0.15"
        }
        if params.dangerTtcSeconds != d.dangerTtcSeconds
            || params.cautionTtcSeconds != d.cautionTtcSeconds {
            // 文案讀生效參數本身，不寫死預設秒數。
            notes += String(
                format: "；危險約%.1f秒內、注意約%.1f秒內撞上",
                params.dangerTtcSeconds,
                params.cautionTtcSeconds)
        }
        return notes
    }

    private func syncToBundled(engine: WarningEngine,
                               reloadUI: Bool, text: String) {
        guard isForeground, !engine.isRunning else {
            pendingSyncToBundled = true
            statusText = text + "；偵測中或背景先不同步參數，"
                + "停止且回前景後同步（目前參數仍為\(effectiveText)）"
            return
        }
        guard engine.resetHotUpdateParametersIfIdle() else {
            // 非前景/偵測中參數未退預設：記 pending 回前景
            // 再同步，不宣稱介面與參數已同為內建版一對。
            pendingSyncToBundled = true
            splitSuspected = true
            statusText = text
                + "；參數待停止且回前景後同步退回殼預設"
                + "（目前參數仍為\(effectiveText)）"
            return
        }
        confirmRetryTask?.cancel(); confirmRetryTask = nil
        // bundled 生效不呼叫 confirmHealthy（無試啟動可確認）。
        var presentedText = text
        if launchTrialAutoRollback, let trial = launchTrialText {
            presentedText += "；\(trial)"
            launchTrialText = nil
            launchTrialVersion = nil
            launchTrialAutoRollback = false
        }
        effectiveVersion = nil
        pendingSyncToBundled = false
        awaitingReadyVersion = nil
        confirmedVersion = nil
        // 是否重載以實際介面版為準，不以 effective 猜測：
        // bridge 已 ready bundled 且未載入失敗才免重載；
        // 介面仍熱更新版/未知/載入失敗一律重載退 bundled，
        // 不把 requested 假寫成 nil 宣稱已成對。重載完成
        // 前 splitSuspected 保留，ready bundled 後才清。
        let uiAlreadyBundled = !loadFailed
            && bridgeReadySource != .hotUpdate
            && requestedUIVersion == nil
            && predictedUIVersion(state: HotUpdater.readState()) == nil
        if reloadUI || !uiAlreadyBundled {
            splitSuspected = true
            bumpReload(engine: engine)
            requestedUIVersion = nil
            requestedUIKnown = true
            statusText = presentedText + "；介面重新載入中"
                + "（載入確認前介面與參數尚未成對）"
            scheduleHealth(engine: engine, version: nil,
                           confirmWindow: true)
            // 退回內建版的新載入若失敗且 loadFailed 本來就
            // true，onChange 不會再觸發 noteLoadFailed：
            // 在此直接排有界自動重載（未失敗時 schedule
            // 自行 no-op，之後轉失敗再由 noteLoadFailed 排）。
            restartBundledAutoReload(engine: engine)
        } else {
            splitSuspected = false
            requestedUIVersion = nil
            requestedUIKnown = true
            statusText = presentedText
        }
    }

    private func bumpReload(engine: WarningEngine) {
        // JS 狀態全失：sheet 旗標同步重置，不殘留壓預覽。
        engine.webSettingsOpen = false
        // 新 WebView 實例尚未 ready：舊實例的 ready 回報
        // 作廢（detach 不發 (nil, nil)），等新實例回報。
        bridgeReadyVersion = nil
        bridgeReadySource = nil
        reloadToken += 1
    }

    // MARK: discard（expectedVersion 綁定 + 分級）

    /// 版號綁定 discard：作用槽已是別版時核心回
    /// versionMismatch 且不動狀態，新包不被誤記失敗，
    /// 故不再需要舊 pending 避讓；呼叫端仍把關偵測中/
    /// 背景不退回。kind=.packFault 才記永久失敗，
    /// .transient/.shellSide 只本次抑制、下次啟動可重試。
    private func attemptDiscard(engine: WarningEngine,
                                version: String, reason: String,
                                kind: HotUpdateFailureKind) {
        syncDetectingGate(engine: engine)
        guard isForeground, !engine.isRunning else {
            pendingDiscard = (version, reason, kind)
            statusText = "\(reason)；偵測中或背景不退回"
                + "（介面與參數維持\(effectiveText)一對），"
                + "目前靠原生備援警告（聲震依通道開關、靜音與可用性），請先停下，"
                + "停止且回前景後退回內建版"
            return
        }
        switch WebUILoader.discardHotUpdate(
            expectedVersion: version, reason: kind) {
        case .discarded(_, let recordedFailed):
            finishDiscard(engine: engine, reason: reason,
                          recordedFailed: recordedFailed,
                          cleanupFailed: false)
        case .cleanupFailed(_, let recordedFailed):
            // 狀態/抑制已生效，殘留檔案不會被重新採用。
            finishDiscard(engine: engine, reason: reason,
                          recordedFailed: recordedFailed,
                          cleanupFailed: true)
        case .busy:
            // 未退回：不 reset 參數、不重建、不宣稱退回。
            discardRetry = (version, reason, kind)
            statusText = "\(reason)；更新操作進行中，未退回"
                + "（介面與參數維持\(effectiveText)），稍後自動重試"
            scheduleSettleRetry(engine: engine)
        case .versionMismatch(let current):
            pendingDiscard = nil
            discardRetry = nil
            if current == "bundled" {
                // 作用槽已退 bundled：參數仍熱更新版時記
                // 待同步，不把 "bundled" 當 pending 版號套用。
                if engine.hotParameterVersion != nil
                    || effectiveVersion != nil {
                    pendingSyncToBundled = true
                    splitSuspected = true
                }
            } else if current != effectiveVersion {
                pendingVersion = current
            }
            statusText = "\(reason)；作用槽已是 \(current)，"
                + "未丟棄也未記錄 \(version) 失敗"
                + "（版號綁定保護），維持\(effectiveText)"
                + pendingSuffix
            _ = settlePending(engine: engine)
        case .alreadyBundled:
            pendingDiscard = nil
            discardRetry = nil
            syncToBundled(
                engine: engine,
                reloadUI: loadFailed || effectiveVersion != nil,
                text: "\(reason)，已是內建版")
        }
    }

    private func finishDiscard(engine: WarningEngine,
                               reason: String,
                               recordedFailed: Bool,
                               cleanupFailed: Bool) {
        discardRetry = nil
        pendingDiscard = nil
        pendingVersion = nil
        confirmRetryTask?.cancel(); confirmRetryTask = nil
        let paramVersionBefore = engine.hotParameterVersion
        let resetDone = engine.resetHotUpdateParametersIfIdle()
        if !resetDone, paramVersionBefore != nil {
            // 非前景/偵測中參數未退預設：介面照退內建，
            // 參數仍舊版——effective 保留參數版真相、
            // split 不清除、文案明示未成對，停止且回前景
            // 由 pendingSyncToBundled 同步，不假裝已退回。
            pendingSyncToBundled = true
            splitSuspected = true
            effectiveVersion = paramVersionBefore
        } else {
            pendingSyncToBundled = false
            splitSuspected = true   // 介面重載 ready 前未成對
            effectiveVersion = nil
        }
        awaitingReadyVersion = nil
        confirmedVersion = nil
        bumpReload(engine: engine)
        requestedUIVersion = nil
        requestedUIKnown = true
        statusText = "\(reason)，已退回內建版"
            + (recordedFailed
                ? "（失敗版號已記錄，不會再採用）"
                : "（只本次抑制該版，未記錄永久失敗，"
                    + "下次啟動可重試）")
            + (cleanupFailed
                ? "（檔案清理未完全成功，殘留不會被重新採用）"
                : "")
            + (pendingSyncToBundled
                ? "；介面退回內建版重新載入中，但參數仍為"
                    + "熱更新 \(effectiveVersion ?? "")，尚未成對，"
                    + "停止偵測且回前景後同步退回殼預設，"
                    + "同步前不啟動偵測"
                : "；介面重新載入中（載入確認前尚未成對）")
        announce("熱更新介面異常，已退回內建版")
        scheduleHealth(engine: engine, version: nil,
                       confirmWindow: true)
        // 同 syncToBundled：loadFailed 維持 true 時不會有
        // 新的 noteLoadFailed，退內建當下直接排自動重載。
        restartBundledAutoReload(engine: engine)
        // discard 後排定期重查（整合接線）：試啟動壞包退回
        // 後若停留在前景待機，修復包（更高版號）不應等
        // 下一個生命週期事件才被發現；10 分鐘 idle 重查
        // 由 checkIfIdle 把關（前景未偵測、節流）。
        if !HotUpdater.hasPendingStagedInstall {
            scheduleIdleRecheck(engine: engine)
        }
    }

    // MARK: 介面健康檢查（綁版號/世代/集數，只計前景時間）

    /// bridge ready 回報（WebUIView.onLoadedVersionChange，
    /// 主要健康確認訊號）：非 nil = 該版介面 bridge 已
    /// ready；(nil, nil) = 目前無 ready 介面（死亡恢復/
    /// 載入失敗），清除存訊號、不可據此確認（載入失敗
    /// 本身由 noteLoadFailed 處理）。ready 版號與
    /// awaiting/effective 同版且來源 .hotUpdate 時經
    /// confirmAwaiting 把關寫入 confirmHealthy；偵測中/
    /// 背景只存訊號，停止且回前景由 resume 掛鉤補確認；
    /// ready 先於參數套用到達者由 finishHot 補確認。
    func noteLoadedVersion(engine: WarningEngine,
                           version: String?,
                           source: WebUILoader.Source?,
                           token: Int) {
        // 舊 WebView 實例的遲到回報（async dispatch 排在
        // reloadToken 重建之後）一律忽略：舊 ready 不冒充
        // 新介面就緒、舊 (nil, nil) 不清新實例狀態。
        guard token == reloadToken else { return }
        guard let version, let source else {
            bridgeReadyVersion = nil
            bridgeReadySource = nil
            return
        }
        bridgeReadyVersion = version
        bridgeReadySource = source
        // 介面 ready 正向證明：開啟延後模型工作閘門
        // （staging smoke/未確認 smoke 確認序列化
        // 執行），冷啟動期不並行 compile（v1.42）。
        engine.noteInterfaceReadyForModelWork()
        // 實際載入版覆寫 requested 預測（凍結舊版重載時
        // requested 可能誤記 pending 新版）。
        requestedUIVersion = source == .hotUpdate ? version : nil
        requestedUIKnown = true
        // bridge 已 ready 是介面就緒的權威訊號（bridge 在
        // 回報前已發 loadFailed=false；此處同步 session
        // 副本，避免 onChange 順序使 confirmAwaiting 誤擋）。
        loadFailed = false
        failureStreak = 0
        // bridge 已 ready：內建版自動重載額度歸零並取消排程。
        cancelBundledAutoReload(resetAttempts: true)
        let uiVersion: String? = source == .hotUpdate ? version : nil
        // 參數包（UI=nil、參數=新版）為成對，不判 split；
        // 含 UI 包介面未切新版（ui nil、參數新版）仍判 split。
        if !uiParamPairMatches(uiVersion: uiVersion,
                               paramVersion: engine.hotParameterVersion)
            || !uiParamPairMatches(uiVersion: uiVersion,
                                   paramVersion: effectiveVersion) {
            // 介面版與參數版不一致（pending 期間先載新介面、
            // bridge discard 先退 bundled、參數被拒退預設）：
            // 誠實標示；未偵測且前景且無驗證進行中立即結算
            // 收斂（不等回前景/停止事件），偵測中只標示、
            // 停止後同步，期間啟動閘門擋新偵測。
            splitSuspected = true
            if engine.isRunning || !isForeground {
                statusText = "介面版（\(uiVersion ?? "內建版")）與"
                    + "參數版（\(engine.hotParameterVersion ?? "殼預設")）"
                    + "暫不一致；偵測中或背景不切換，停止偵測且"
                    + "回前景後同步成對"
            } else if applyInFlightGeneration == nil {
                checkStateDrift(engine: engine)
                if !settlePending(engine: engine),
                   pendingVersion == nil, !pendingSyncToBundled,
                   pendingDiscard == nil, discardRetry == nil {
                    // state 與介面/參數三方漂移但無待結算項
                    // （如參數已套、effective 未跟上）：重跑
                    // 套用以作用槽為準成對，不宣稱已一致。
                    applyActive(engine: engine, expected: nil,
                                reloadUI: false, thenCheck: false)
                }
            }
            return
        }
        if !pendingSyncToBundled { splitSuspected = false }
        // 介面已以正向 ready 證明恢復成對：先前健康檢查排的
        // packFault discardRetry 不得在 transient discard 成功後
        // 再結算把好包永久封殺（競態誤升級）。
        if let retry = discardRetry,
           retry.version == uiVersion
               || retry.version == effectiveVersion,
           hasReadyProof(version: retry.version) {
            discardRetry = nil
            pendingDiscard = nil
        }
        tryConfirmAwaitingFromReady(engine: engine)
    }

    /// 以存下的 ready 訊號確認 awaiting 版：版號須與
    /// awaiting/effective/作用槽三者同版，且有正向 ready
    /// 證明（含 UI 包須 .hotUpdate ready 同版；參數包接受
    /// bundled ready）；其餘把關（前景/未偵測/參數同版/
    /// 未載入失敗）全走 confirmAwaiting，不在此繞過。
    private func tryConfirmAwaitingFromReady(
        engine: WarningEngine) {
        guard let awaiting = awaitingReadyVersion,
              awaiting == effectiveVersion,
              hasReadyProof(version: awaiting),
              HotUpdater.readState().version == awaiting
        else { return }
        confirmAwaiting(engine: engine, version: awaiting)
    }

    func noteLoadFailed(engine: WarningEngine, failed: Bool,
                        phase: ScenePhase) {
        currentPhase = phase
        syncDetectingGate(engine: engine)
        loadFailed = failed
        if failed {
            failureStreak += 1
            if pendingVersion != nil, engine.isRunning {
                splitSuspected = true
                statusText = "介面載入失敗；待套用新版 \(pendingVersion!)"
                    + " 已在作用槽，自動恢復重載可能先載新介面、"
                    + "參數仍為\(effectiveText)，請先停下，"
                    + "停止偵測後同步套用"
            }
            // 即使已在備援（failed 本來就 true 的新包套用後），
            // scheduleHealth 亦強制重排一輪，不等轉換事件。
            scheduleHealth(engine: engine, version: effectiveVersion,
                           confirmWindow: awaitingReadyVersion != nil)
            // 內建版未就緒：bridge 內部有界恢復耗盡後由本層
            // 再給有界的新實例重載機會（熱更新版不走此路，
            // 由 discard/健康檢查處理，不重載壞包）。
            scheduleBundledAutoReload(engine: engine)
        } else {
            failureStreak = 0
            cancelBundledAutoReload(resetAttempts: true)
            checkStateDrift(engine: engine)
            if pendingDiscard != nil,
               HotUpdater.readState().version == effectiveVersion {
                // 同版介面已恢復：取消待 discard，不誤殺好包。
                pendingDiscard = nil
                statusText = "熱更新介面已恢復，維持\(effectiveText)"
                    + pendingSuffix
            }
            // 健康確認只認正向 ready 證明（參數包認 bundled
            // ready）：「曾失敗後 loadFailed 轉 false」本身
            // 不推論確認，ready 回報到達才由
            // noteLoadedVersion/tryConfirmAwaitingFromReady 確認。
            tryConfirmAwaitingFromReady(engine: engine)
            if pendingSyncToBundled, !engine.isRunning,
               isForeground {
                _ = settlePending(engine: engine)
            }
        }
    }

    /// UI ready 正向證明 + 參數同版 + 未載入失敗 + 前景
    /// 且未偵測，才寫入健康確認（confirmHealthy 綁實際
    /// 生效版並傳殼版/內建標記複核；bundled 不呼叫）。
    /// 唯一呼叫路徑是 bridge ready 回報
    /// （tryConfirmAwaitingFromReady）與其忙碌重試；
    /// 健康檢查窗/失敗後恢復永不推論確認。偵測中/
    /// 背景不寫入：保留 awaiting 並排重試，停止且回前景
    /// 由 resume 掛鉤補確認。寫入失敗（忙碌/版號已變）
    /// 不宣稱確認完成：忙碌排重試，版號已變走漂移結算。
    private func confirmAwaiting(engine: WarningEngine,
                                 version: String,
                                 confirmAttempt: Int = 0) {
        guard effectiveVersion == version,
              engine.hotParameterVersion == version,
              !loadFailed else {
            statusText = "熱更新 \(version) 健康確認條件未齊"
                + "（介面/參數/生效版未同版），未寫入確認，"
                + "維持\(effectiveText)"
            return
        }
        guard hasReadyProof(version: version) else {
            // 無正向 ready 證明（未 ready、別版 ready、或
            // 含 UI 包卻只有 bundled ready）：絕不寫健康
            // 確認。已有別版 ready 實證者標 split 並結算
            // 收斂成對；尚無 ready 者只等待回報，不推論。
            if bridgeReadySource != nil {
                splitSuspected = true
                statusText = "熱更新 \(version) 實際介面版與參數版"
                    + "不一致，未寫入健康確認；同步成對前不宣稱"
                    + "更新完成"
                if isForeground, !engine.isRunning {
                    checkStateDrift(engine: engine)
                    _ = settlePending(engine: engine)
                }
            } else {
                statusText = "熱更新 \(version) 等待介面 ready"
                    + "正向證明，未寫入健康確認"
                    + "（未確認前不算更新完成）"
            }
            return
        }
        guard isForeground, !engine.isRunning else {
            // 偵測中/背景收到 ready 只存訊號不寫入確認；
            // awaiting 保留，停止且回前景補確認（重試與
            // resume 掛鉤雙路徑），未確認前不算更新完成。
            statusText = "熱更新 \(version) 介面已就緒；"
                + "偵測中或背景先不寫入健康確認，停止偵測且"
                + "回前景後確認（未確認前不算更新完成）"
            scheduleConfirmRetry(engine: engine, version: version,
                                 attempt: confirmAttempt + 1)
            return
        }
        guard HotUpdater.readState().version == version else {
            awaitingReadyVersion = nil
            statusText = "熱更新 \(version) 作用槽版號已變，"
                + "未寫入健康確認，維持\(effectiveText)"
                + pendingSuffix
            checkStateDrift(engine: engine)
            if isForeground, !engine.isRunning {
                _ = settlePending(engine: engine)
            }
            return
        }
        guard let shellVersion else {
            // 殼版號不合法不以假版號確認；awaiting 保留，
            // 文案明示未寫入（正常路徑套用前已把關殼版）。
            statusText = "熱更新 \(version) 殼版號缺失或不合法，"
                + "未寫入健康確認（未記錄任何失敗版號）"
            return
        }
        if HotUpdater.confirmHealthy(
            version: version, shellVersion: shellVersion,
            bundledVersion: bundledMarkerVersion) {
            awaitingReadyVersion = nil
            confirmedVersion = version
            confirmRetryTask?.cancel(); confirmRetryTask = nil
            healthGeneration += 1
            healthTask?.cancel(); healthTask = nil
            if launchTrialVersion == version {
                launchTrialText = nil
                launchTrialVersion = nil
            }
            statusText = "熱更新 \(version) 已套用，介面已確認就緒"
                + "（健康確認已寫入）" + lastParamNotes
                + pendingSuffix
        } else {
            // 多為操作忙碌：保留 awaiting 重試，未確認前
            // 不宣稱更新完成（試啟動計數仍在）。
            statusText = "熱更新 \(version) 介面已就緒，但健康"
                + "確認未寫入（可能更新操作忙碌），將自動重試；"
                + "未確認前不算更新完成"
            scheduleConfirmRetry(engine: engine, version: version,
                                 attempt: confirmAttempt + 1)
        }
    }

    private func scheduleConfirmRetry(engine: WarningEngine,
                                      version: String,
                                      attempt: Int) {
        confirmRetryTask?.cancel()
        confirmRetryTask = Task { @MainActor [weak self] in
            // 有界重試（最多 12 次、每次前景+未偵測+就緒
            // 才真的確認）；背景/偵測中/載入失敗只等待不吃
            // 額度，逾時誠實呈現（awaiting 仍保留，停止且
            // 回前景的 resume 掛鉤仍可補確認）。
            var waited = 0
            while !Task.isCancelled, waited < 60 {
                try? await Task.sleep(for: .seconds(5))
                waited += 1
                guard let self, !Task.isCancelled,
                      self.awaitingReadyVersion == version,
                      self.effectiveVersion == version
                else { return }
                if self.isForeground, !engine.isRunning,
                   !self.loadFailed {
                    if attempt > 12 {
                        self.statusText = "熱更新 \(version) 介面已就緒，"
                            + "但健康確認多次未寫入；下次啟動仍計"
                            + "試啟動次數，未確認前不算更新完成"
                    } else {
                        self.confirmAwaiting(
                            engine: engine, version: version,
                            confirmAttempt: attempt)
                    }
                    return
                }
            }
        }
    }

    /// 單一健康 task（新排程取消舊的）：綁版號+世代+失敗集數，
    /// 只累計前景未偵測時間（背景/偵測中凍結不計、
    /// 不 discard 好包）；持續失敗 5 秒才判死。
    /// 確認窗只做失敗判定與
    /// 退內建後的成對核對，永不以「6 秒未失敗」推論健康
    /// 確認——確認只認 bridge ready 正向證明（參數包認
    /// bundled ready），ready 到達即確認並取消本 task。
    private func scheduleHealth(engine: WarningEngine,
                                version: String?,
                                confirmWindow: Bool) {
        healthGeneration += 1
        let generation = healthGeneration
        let streak = failureStreak
        healthTask?.cancel()
        healthTask = Task { @MainActor [weak self] in
            var activeSeconds = 0
            var failureSeconds = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled,
                      generation == self.healthGeneration,
                      self.effectiveVersion == version else { return }
                guard self.isForeground else { continue }
                // 偵測中不累計失敗（亦不推進確認窗）：介面
                // 異常不打斷進行中的偵測、不在此 discard，
                // 停止偵測後重新累計滿 5 秒才判死。
                if engine.isRunning {
                    failureSeconds = 0
                    continue
                }
                activeSeconds += 1
                if self.loadFailed {
                    failureSeconds += 1
                    if failureSeconds >= 5,
                       self.failureStreak >= streak {
                        self.handleHealthFailure(engine: engine,
                                                 version: version)
                        return
                    }
                } else {
                    failureSeconds = 0
                    if confirmWindow, activeSeconds >= 6 {
                        if let version,
                           self.awaitingReadyVersion == version {
                            // 無正向 ready 證明不確認：awaiting
                            // 保留等 ready 回報（試啟動計數
                            // 仍在），只誠實呈現等待狀態；
                            // ready 已到者早已確認並取消本
                            // task，不會走到此處。
                            if !self.hasReadyProof(version: version) {
                                self.statusText = "熱更新 \(version) "
                                    + "尚未收到介面 ready 正向證明，"
                                    + "未寫入健康確認；未確認前"
                                    + "不算更新完成，試啟動次數"
                                    + "耗盡後下次啟動將自動回退"
                            }
                        } else if version == nil {
                            if self.bridgeReadySource == .bundled {
                                self.splitSuspected = false
                                self.statusText = self.statusText
                                    .replacingOccurrences(
                                        of: "介面重新載入中",
                                        with: "介面已就緒")
                            } else if self.bridgeReadySource
                                        == .hotUpdate {
                                // 實際介面仍熱更新版、參數已退
                                // 預設：不宣稱就緒成對，結算
                                // 重載退 bundled。
                                self.splitSuspected = true
                                self.pendingSyncToBundled = true
                                if !engine.isRunning {
                                    _ = self.settlePending(
                                        engine: engine)
                                }
                            }
                            // bridgeReady 未回報且未載入失敗：
                            // 不推論就緒、不清除 split 標示，
                            // ready 回報到達才確認成對。
                        }
                        return
                    }
                    if !confirmWindow { return }   // 已恢復
                }
                if activeSeconds > 60 { return }
            }
        }
    }

    private func handleHealthFailure(engine: WarningEngine,
                                     version: String?) {
        guard let version else {
            statusText = "內建介面載入失敗，維持原生備援"
                + "（無熱更新包可退回）"
            return
        }
        // 本次已抑制或試啟動冷卻中：不 packFault 誤記永久
        // 失敗，同步退內建（重載內建介面）即可。
        if HotUpdater.isSuppressedForSession(version)
            || HotUpdater.isTrialCoolingDown(version) {
            syncToBundled(
                engine: engine, reloadUI: true,
                text: "熱更新 \(version) 本次已抑制或試啟動冷卻中，"
                    + "介面連續載入失敗，未套用，使用內建版"
                    + "（未記錄失敗版號）")
            return
        }
        // UI 連續載入失敗 = 包本身故障（packFault）。
        // 偵測中/背景由 attemptDiscard 把關排 pending；
        // 作用槽已是新版時版號綁定回 versionMismatch，
        // 不誤記新包、改結算新版。
        if engine.isRunning || !isForeground {
            announce("熱更新介面異常，停止偵測後退回內建版")
        }
        attemptDiscard(
            engine: engine, version: version,
            reason: "熱更新 \(version) 介面連續載入失敗",
            kind: .packFault)
    }

    // MARK: 手動重新載入（備援按鈕）

    /// 回傳是否已執行重載/結算。pending+偵測中擋下（重載會
    /// 先切新 UI 造成 split-brain）；pending+未偵測改結算套用；
    /// 背景不重載。
    @discardableResult
    func manualReload(engine: WarningEngine,
                      phase: ScenePhase) -> Bool {
        currentPhase = phase
        syncDetectingGate(engine: engine)
        guard phase == .active else {
            statusText = "熱更新：背景不重新載入介面，維持\(effectiveText)"
                + pendingSuffix
            return false
        }
        if engine.isRunning,
           pendingVersion != nil || pendingDiscard != nil
            || discardRetry != nil || pendingSyncToBundled {
            // pending/discard/待同步期間偵測中重載會先切
            // 介面版（新版或 bundled）、參數仍舊版 split。
            // staged 暫存未切槽不在此列：重載仍現行成對版。
            statusText = "偵測中重新載入會先切介面版、參數仍為"
                + "\(effectiveText)，已暫停重新載入；"
                + "請先停下，停止偵測後同時同步成對"
            announce("偵測中不重新載入介面，停止偵測後同步熱更新")
            return false
        }
        if !engine.isRunning, settlePending(engine: engine) {
            return true
        }
        checkStateDrift(engine: engine)
        if !engine.isRunning, settlePending(engine: engine) {
            return true
        }
        bumpReload(engine: engine)
        requestedUIVersion = predictedUIVersion(
            state: HotUpdater.readState())
        requestedUIKnown = true
        if !uiParamPairMatches(uiVersion: requestedUIVersion,
                               paramVersion: effectiveVersion) {
            splitSuspected = true
            statusText = "介面重新載入中；載入版預測為"
                + "\(requestedUIVersion ?? "內建版")，參數仍為"
                + "\(effectiveText)，停止且回前景後同步"
        } else if HotUpdater.hasPendingStagedInstall {
            // 暫存未切槽：重載仍是現行版，無 split-brain。
            statusText = "介面重新載入中\(pendingSuffix)"
        }
        scheduleHealth(engine: engine, version: effectiveVersion,
                       confirmWindow: awaitingReadyVersion != nil)
        // 使用者手動重載刷新內建版自動重載額度：手動這次
        // 若仍失敗（loadFailed 維持 true、無新 noteLoadFailed）
        // 後續仍有有界自動重載，不必反覆手按。
        restartBundledAutoReload(engine: engine)
        return true
    }

    // MARK: 內建版介面未就緒自動重載（有界）

    /// bridge（WebBridge.swift，本檔不可改）的 ready 逾時
    /// 為分段總上限 4 秒、paint-ack 1.2 秒，內部恢復最多
    /// 重載 2 次後停在原生備援等手動重載。冷啟 WebContent
    /// 編譯/模型載入搶 CPU 時，內建版可能只是慢、不是壞，
    /// 耗盡後若無人手按就永久停在「介面未就緒」。本層在
    /// bridge 內部恢復窗口之後，再給最多 3 次全新 WebView
    /// 實例（每次都有完整的分段 ready/paint-ack 窗口）：
    /// 等待 16/30/60 秒前景時間——第一段 16 秒刻意長於
    /// bridge 內部 3 次載入全失敗約 13.5 秒，不在它恢復
    /// 途中拆掉 WebView 重編 content rule、讓編譯逾時
    /// 一再重演。只限內建版成對狀態（生效/參數/預測介面
    /// 皆內建、無 pending/discard/awaiting）：熱更新壞包
    /// 不走此路，仍由 discard 退內建處理。備援遮罩全程
    /// 不撤（loadFailed 只由 bridge ready 清除），不假裝
    /// 就緒；額度耗盡誠實停備援等手動重載/重開 App。
    private func bundledAutoReloadEligible(
        engine: WarningEngine) -> Bool {
        effectiveVersion == nil
            && awaitingReadyVersion == nil
            && pendingVersion == nil
            && pendingDiscard == nil
            && discardRetry == nil
            && !pendingSyncToBundled
            && engine.hotParameterVersion == nil
            && predictedUIVersion(
                state: HotUpdater.readState()) == nil
    }

    private func cancelBundledAutoReload(resetAttempts: Bool) {
        bundledAutoReloadGeneration += 1
        bundledAutoReloadTask?.cancel()
        bundledAutoReloadTask = nil
        if resetAttempts { bundledAutoReloadAttempts = 0 }
    }

    /// 退回內建/手動重載等新一輪內建載入：額度歸零後排程
    /// （loadFailed 未成立或非內建成對時 schedule 自行
    /// no-op，之後轉失敗由 noteLoadFailed 補排）。
    private func restartBundledAutoReload(engine: WarningEngine) {
        cancelBundledAutoReload(resetAttempts: true)
        scheduleBundledAutoReload(engine: engine)
    }

    private func scheduleBundledAutoReload(engine: WarningEngine) {
        guard bundledAutoReloadTask == nil, loadFailed,
              bundledAutoReloadEligible(engine: engine)
        else { return }
        bundledAutoReloadGeneration += 1
        let generation = bundledAutoReloadGeneration
        bundledAutoReloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 每段等待後重載一次；最後一次重載後再等一段
            // 確認窗才宣稱額度耗盡，不在載入途中誤報仍失敗。
            let waits = [16, 30, 60]
            var aborted = false
            var waitIndex = self.bundledAutoReloadAttempts
            while !aborted, waitIndex <= waits.count {
                let wait = waitIndex < waits.count
                    ? waits[waitIndex] : 16
                var sleptForeground = 0
                // 只計前景時間：背景 JS 被系統凍結，ready/
                // paint-ack 判定在 bridge 亦暫停，不在此誤判
                // 或在背景拆建 WebView。
                while sleptForeground < wait || !self.isForeground {
                    try? await Task.sleep(for: .seconds(1))
                    if Task.isCancelled
                        || generation
                            != self.bundledAutoReloadGeneration {
                        aborted = true
                        break
                    }
                    if !self.loadFailed {
                        self.bundledAutoReloadAttempts = 0
                        aborted = true
                        break
                    }
                    if !self.bundledAutoReloadEligible(
                        engine: engine) {
                        aborted = true
                        break
                    }
                    if self.isForeground {
                        sleptForeground = min(wait,
                                              sleptForeground + 1)
                    }
                }
                if aborted { break }
                if waitIndex == waits.count { break }  // 確認窗滿
                guard self.loadFailed,
                      self.bundledAutoReloadEligible(engine: engine)
                else { aborted = true; break }
                waitIndex += 1
                self.bundledAutoReloadAttempts = waitIndex
                self.statusText = "內建介面仍未就緒，自動重新"
                    + "載入中（第 \(waitIndex)/\(waits.count) 次，"
                    + "原生備援維持顯示，載入確認前不宣稱就緒）"
                self.bumpReload(engine: engine)
                self.requestedUIVersion = nil
                self.requestedUIKnown = true
                self.scheduleHealth(engine: engine, version: nil,
                                    confirmWindow: true)
            }
            if !aborted, self.loadFailed,
               self.bundledAutoReloadEligible(engine: engine) {
                self.statusText = "內建介面多次自動重新載入仍"
                    + "未就緒，維持原生備援；請按「重新載入介面」"
                    + "或重新開啟 App"
                self.announce("介面仍未就緒，維持原生備援，"
                    + "請重新載入介面或重新開啟 App")
            }
            if generation == self.bundledAutoReloadGeneration {
                self.bundledAutoReloadTask = nil
            }
        }
    }
}


// MARK: - Native 視覺主題（全版框框灰底，與 WebUI style.css 同值）

/// 原生備援/遮罩/控制 pill 的唯一色票：全版淺灰
/// #C8CCCF（Howard 定案，與 Web --canvas 同值，
/// 氛圍漸層已移除）；語意字色在灰底對比皆 ≥4.5:1
/// （danger #A83A24 5.19、caution/amber #7C5514
/// 5.41、次字 #4A4A4F 7.18）。警告語意色只用於
/// 警告狀態，不作裝飾。備援/遮罩底為不透明灰，
/// 凍結 WebUI 的殘留綠色永遠透不出來；疊在 WebUI
/// 上的 pill 用近不透明填色，同理不透色。
private enum PedNativeTheme {
    static let canvas = Color(red: 0.784, green: 0.800, blue: 0.812) // #C8CCCF
    static let well = Color(red: 0.784, green: 0.800, blue: 0.812) // #C8CCCF 與 canvas 同色融合
    static let hairline = Color(red: 0.761, green: 0.761, blue: 0.745) // #C2C2BE
    static let ink = Color(red: 0.067, green: 0.067, blue: 0.075) // #111113
    static let ink2 = Color(red: 0.290, green: 0.290, blue: 0.310) // #4A4A4F 對比灰底 7.18:1
    static let amber = Color(red: 0.486, green: 0.333, blue: 0.078) // #7C5514 對比灰底 5.41:1
    static let buttonTheme = Color(red: 0.153, green: 0.525, blue: 0.933) // #2786EE 僅開關/控制 tint，不作按鈕填底（Howard 定案按鈕無色融合灰底）
    static let danger = Color(red: 0.659, green: 0.227, blue: 0.141) // #A83A24 對比灰底 5.19:1
    static let ok = Color(red: 0.184, green: 0.384, blue: 0.271) // #2F6245 對比灰底 5.79:1
    /// 疊在 WebUI 上的近不透明填色（不透出下層警告色假裝狀態）。
    static let glassOverWeb = canvas
    /// 疊在灰底上的面板填色。
    static let glassPanel = canvas
}

/// 全版框框灰底（不透明、無漸層）：備援/遮罩/主畫面
/// 共用，凍結 WebUI 一點都透不出來。
private struct PedNativeAtmosphere: View {
    var body: some View {
        PedNativeTheme.canvas
            .ignoresSafeArea()
    }
}

private extension View {
    /// 玻璃面板：毛玻璃 + 上亮下淡受光邊 + 唯一柔和陰影，
    /// 圓角只用 24/26/28（DESIGN.md 硬規則）。
    func pedNativeGlass(radius: CGFloat = 24,
                        overWeb: Bool = false) -> some View {
        self
            .background {
                RoundedRectangle(cornerRadius: radius,
                                 style: .continuous)
                    .fill(overWeb
                          ? AnyShapeStyle(PedNativeTheme.glassOverWeb)
                          : AnyShapeStyle(.ultraThinMaterial))
                    .overlay {
                        if !overWeb {
                            RoundedRectangle(cornerRadius: radius,
                                             style: .continuous)
                                .fill(PedNativeTheme.glassPanel)
                        }
                    }
            }
            .overlay {
                RoundedRectangle(cornerRadius: radius,
                                 style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [PedNativeTheme.canvas.opacity(0),
                                     PedNativeTheme.canvas.opacity(0)],
                            startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.5)
            }
            .shadow(color: PedNativeTheme.ink.opacity(0.07),
                    radius: 30, x: 0, y: 10)
    }

    /// 膠囊按鈕/pill 底：iOS 26 Liquid Glass
    /// （Howard 定案），框框灰 tint 融合背景、零白色；
    /// 舊系統降級同色填底、無框無影。
    @ViewBuilder
    func pedNativeCapsule(fill: Color) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(
                .regular.tint(PedNativeTheme.canvas),
                in: Capsule())
        } else {
            self
                .background(fill)
                .clipShape(Capsule())
        }
        #else
        if true {
            self
                .background(fill)
                .clipShape(Capsule())
        }
        #endif
    }
}

/// 主介面 = WebUI 顯示層（WKWebView，見 Sources/WebBridge.swift 的 WebUIView / WebUI/bridge.js）。
/// 狀態真相只有 WarningEngine：相機/CoreML/陀螺儀/警告決策/聲音/震動全在
/// 原生，WebUI 只畫快照、回傳按鈕與設定事件。
/// WebUI 載入失敗時顯示原生備援（狀態文案 + 啟動/停止），不假裝介面正常；
/// 即使顯示層掛掉，原生警告仍運作；聲音/震動依通道開關、
/// 靜音與通道可用性，不保證兩通道皆有警告。
///
/// 第5輪（fail-closed 補強，本檔範圍）：
/// - 切 inactive/background 當下先蓋不透明原生遮罩、再請 engine 發暫停
///   訊號並停偵測；回前景遮罩不自動消失（除非偵測仍在跑且已驗證新鮮
///   幀），凍結/過期的 WebUI 綠色畫面永遠露不出來假裝保護中。
/// - idle timer 只在「前景 + 偵測中」停用，停止/切背景/離開畫面即恢復，
///   不讓螢幕在未偵測時假裝還在保護、也不在偵測中被系統熄屏。
/// - 啟動/降級狀態以原生條即時呈現（未開始、模型未就緒、相機權限、
///   認不出的障礙、完整降級理由不截斷），設定/靜音/雙通道關閉的
///   變更由 @Published 直接推導，不等下一幀 publish、不顯示過期綠。
/// - 設定 sheet 開啟時壓掉預覽小窗，並留一顆原生緊急停止（JS 凍結時
///   sheet 內的停止鈕按不到，原生停止永遠可用）。
@MainActor
struct ContentView: View {
    @EnvironmentObject var engine: WarningEngine
    @EnvironmentObject var hot: HotUpdateSession
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var webUILoadFailed = false
    /// WebUI 橋接診斷 log（備援畫面顯示/複製/分享）。
    @ObservedObject private var webDiag = WebDiagnostics.shared
    @State private var logCopied = false
    /// 切出前景（鎖屏/來電/切 App）的不透明原生遮罩。回前景後預設
    /// 保留到使用者明確選擇（啟動/顯示介面），或偵測仍在跑且新鮮幀
    /// 已驗證（授權對話框等短暫 inactive）才自動解除——回前景瞬間
    /// WebUI 可能還停在切出前的綠色畫面，不可閃現假安全。
    @State private var sceneCoverVisible = false
    @State private var sceneCoverReason = "已切出 App"
    /// 本次程序是否曾真的進過前景（scenePhase
    /// .active）：sceneCover 只在曾 active 後切出才
    /// 蓋，冷啟動 inactive/background 預熱不誤蓋
    /// （v1.42 全黑判別：冷啟動首幀應為淺灰介面，
    /// 不是遮罩/黑屏）。
    @State private var hasBeenActive = false
    /// 延後啟動工作（prepare/hot.onAppear/
    /// activateAfterFirstFrame）once 把關：.task 重跑/
    /// 重掛載不重複執行；sleep 期間 task 被取消（視窗
    /// 拆除）時重置旗標，重掛載可補跑，不永久跳過。
    @State private var deferredLaunchWorkStarted = false
    /// 回前景新鮮度檢查的 task 身分；每次 phase/遮罩變化遞增重跑。
    @State private var foregroundCheckToken = 0
    /// inactive 寬限 token：截圖/短暫系統畫面不立即蓋遮罩，
    /// 寬限逾期仍 inactive 才蓋（與 engine 寬限同步）。
    @State private var inactiveCoverToken = 0
    /// 前景偵測過期 watchdog 結果：偵測中但 stateAgeMs
    /// （偵測結果年齡，非預覽幀年齡）超過門檻即 true。
    /// 停擺時沒有任何
    /// @Published 變化觸發重繪，必須靠 staleWatchdog 計時器
    /// 主動翻此旗標，控制 pill/橫幅色才會降級，不殘留綠色無限。
    @State private var stateStale = false
    /// 遮罩下按啟動的時刻（systemUptime）：遮罩只能在啟動後
    /// 首個新鮮幀確認後撤除，啟動前殘留的 clear 狀態（年齡
    /// 大於啟動後經過時間）不算新鮮幀。nil = 非此路徑。
    @State private var coverAwaitingFreshSinceUptime: TimeInterval?
    /// 相機權限不是 @Published，回前景/啟停時遞增強制重讀系統狀態，
    /// 不沿用去設定改完權限前的舊文案。
    @State private var cameraAuthRefresh = 0
    /// 備援按鈕防連按（原生直連 engine，無 JS pending 鎖保護）：
    /// 各按鈕獨立計時（P1-12：共用計時器會讓按靜音後 0.5 秒內
    /// 按不了重新載入/啟動，緊急時誤擋）；停止永遠優先不受擋，
    /// 但停止會重置啟動計時，防啟停交替連按重啟相機。
    @State private var lastFallbackRunTapAt: Date = .distantPast
    @State private var lastFallbackRetryTapAt: Date = .distantPast
    @State private var lastFallbackMuteTapAt: Date = .distantPast
    /// 原生 sheet 單一真相（UI 改版共識）：只有統一
    /// 控制 sheet（control，含降級全清單/車路/PiP/
    /// 自動步速/深度/AR/診斷/版本，診斷併入不另開；
    /// 舊 diag 死碼已移除，診斷入口在控制 sheet 內
    /// 「診斷 log」摺疊區）。單一 enum + 單一
    /// .sheet(item:)，消除多個 sheet 同時 true 時
    /// 系統靜默吞棄後者。Web 設定 sheet
    /// （engine.webSettingsOpen）不在此 enum 內，
    /// 其「背景與車路（原生控制）」入口經
    /// openNativeControl 開本 sheet 疊在其上。
    private enum ActiveSheet: Identifiable {
        case control
        var id: Self { self }
    }
    @State private var activeSheet: ActiveSheet?
    /// sheet 條件保留（Q7 共識）：切出前景被迫關
    /// sheet 時只記意圖（哪個 sheet 開著），回前景
    /// 不自動重開；pill VO 提示曾關閉，使用者手動
    /// 重開即清。
    @State private var sheetIntentBeforeInterrupt: String?
    /// ModelStore 待安裝/確認/smoke 狀態行（控制
    /// sheet 開啟與偵測狀態變化時刷新，不每幀掃目錄）。
    @State private var modelStatusLines: [String] = []
    /// 診斷匯出選項（預設最小）與預覽確認、清除
    /// 逐 store 結果（Q8 接線）。
    @State private var diagExportOptions =
        WebDiagnostics.ExportOptions.minimal
    @State private var diagExportPreviewConfirmed = false
    @State private var diagPurgeReportText: String?
    @State private var showDiagPurgeConfirm = false
    /// 回前景宣讀用：記住最近非 idle phase（active/failed/
    /// dismissed），PedestrianApp 可能先於本檔收窗把 phase
    /// 洗回 idle，宣讀仍能講浮窗結果。
    @State private var lastNonIdlePiPPhase: WarningEngine.PiPPhase?
    /// 關閉 PiP 開關後 anchor 保留：僅關閉前浮窗真的浮起
    /// 中（lastNonIdlePiPPhase == .active）才保留——disarm
    /// 非同步收尾（didStop/逾時）期間 anchor 仍是還原
    /// 目標，保留真 anchor（關閉後 engine.pipAnchorView
    /// 回 placeholder，須用開啟期間擷取的本體）在階層至
    /// 保守上限（controller 逾時約 3 秒、restore 展延至
    /// 約 9 秒，取 10 秒）；收尾完成 controller 隱藏
    /// anchor 本體，chip 先消失、不等上限留空白框。
    /// 未浮起（armed/idle/failed/dismissed）關閉時 disarm
    /// 同步釋放，不保留、chip 立即移除。保留期間 chip
    /// 明示已關閉收起中（不壓制成空白框），不假稱浮窗
    /// 仍可用。重新開啟即取消保留、改走正常武裝路徑。
    @State private var retainedPiPAnchorView: UIView?
    @State private var pipAnchorRetainedAfterDisable = false
    @State private var pipAnchorRetainToken = 0
    /// chip 尺寸跟隨動態字體（上限見 pipAnchorChip，窄寬
    /// 不與右上預覽重疊）。
    @ScaledMetric(relativeTo: .caption) private var pipChipHeight: CGFloat = 44
    @ScaledMetric(relativeTo: .caption) private var pipChipWidth: CGFloat = 96
    /// pill 字級跟隨 DT 但封頂 19.5（1.5 倍）：列高
    /// 由 lineLimit 2＋封頂決定，AX 不侵入 hero
    /// 文字本體。Web --chrome-h 以 pill 實測高注入
    /// （見 controlPill onGeometryChange），CSS
    /// fallback 公式只供量測前/舊殼。
    @ScaledMetric(relativeTo: .footnote) private var pillFontSize: CGFloat = 13
    /// pill 列實測高（safe 起算：頂距 8＋pill 本體
    /// 高），傳 WebUIView 注入 --chrome-h。nil =
    /// 尚未量測（pill 未顯示過），Web 用 fallback
    /// 公式；pill 隱藏（原生 sheet/備援/遮罩）保留
    /// 最後實測值不歸零，版面不跳回 fallback。
    @State private var measuredChromeHeight: CGFloat?
    /// chip 尺寸封頂（ScaledMetric 上限）：寬 ≤88、
    /// 高 ≤56，AX 時不侵入 hero、不擠 pill 至重疊。
    private var pipChipFrameWidth: CGFloat {
        min(pipChipWidth, 88)
    }
    private var pipChipFrameHeight: CGFloat {
        min(pipChipHeight, 56)
    }
    /// 熱更新狀態全在 HotUpdateSession（PedestrianApp 持有），
    /// 本檔不另存 @State 副本，避免雙份/重建遺失。
    var body: some View {
        ZStack {
            // 全版框框灰底 #C8CCCF（與 WebUI --canvas
            // 同值，載入不閃色、無氛圍漸層）
            PedNativeAtmosphere()
            WebUIView(engine: engine,
                      retryToken: hot.reloadToken,
                      // pill 列實測高注入 --chrome-h（DT/
                      // 旋轉/段數變化經 onGeometryChange
                      // 更新此值，Coordinator 變化才注入）。
                      chromeHeight: measuredChromeHeight,
                      // JS start 與原生啟動共用成對閘門：
                      // 介面/參數不一致時擋下不進偵測。
                      startGate: {
                          MainActor.assumeIsolated {
                              hot.canStartDetection(engine: engine)
                          }
                      },
                      // loadFailed/ready 回報綁 reloadToken：
                      // 舊 WebView 實例遲到回報不寫新實例狀態。
                      onLoadFailedChange: { failed, token in
                          MainActor.assumeIsolated {
                              guard token == hot.reloadToken
                              else { return }
                              webUILoadFailed = failed
                          }
                      },
                      onLoadedVersionChange: { version, source, token in
                          MainActor.assumeIsolated {
                              hot.noteLoadedVersion(
                                  engine: engine, version: version,
                                  source: source, token: token)
                          }
                      },
                      // Web 設定「背景與車路（原生控制）」
                      // 入口：開統一原生控制 sheet（開關
                      // 本體只在原生，JS 不持有真相）。
                      // 遮罩/備援期間不開（那些畫面已有
                      // 開關列，JS 亦不可信）。
                      onOpenNativeControl: {
                          MainActor.assumeIsolated {
                              guard !sceneCoverVisible,
                                    !webUILoadFailed
                              else { return }
                              sheetIntentBeforeInterrupt = nil
                              activeSheet = .control
                          }
                      })
                // reloadToken 變化即重建 WebView（session 只在
                // 介面版號真的要換/discard/手動重載時遞增，
                // 同版重套不重建洗 JS 狀態；dismantle detach
                // 舊 coordinator）。
                // 顯式全尺寸（v1.44 空白修復）：不靠
                // UIViewRepresentable intrinsic size 參與
                // ZStack 版面（零高 proposal 使 WebView
                // 零高載入、CSS 高度鏈全塌、介面全空白）；
                // WebUIView.sizeThatFits 亦回傳 proposal。
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
                .id(hot.reloadToken)
                // 頂部 safe area 由 WebUI CSS env(safe-area-inset-top)
                // 處理（viewport-fit=cover），CSS 頂部預留 =
                // --chrome-h（pill 列實測高原生注入，量測
                // 前 fallback 約 52）；底部降級框已移除、
                // 不再 safeAreaInset 佔位，BEV 吃滿剩餘高、
                // 近區/ego 不被原生條蓋住。
                .ignoresSafeArea(.container, edges: .top)
                // 備援/遮罩蓋住時，VoiceOver 不可再讀到下層可能過期
                // 的網頁狀態（視覺遮住但輔助科技仍宣讀綠色同樣是假安全）。
                .accessibilityHidden(webUILoadFailed || sceneCoverVisible)
            if showSheetStopPill {
                sheetStopPill
            }
            if webUILoadFailed {
                fallback
                    .accessibilityHidden(sceneCoverVisible)
            }
            if sceneCoverVisible {
                sceneCover
            }
            if showControlPill {
                controlPill
            }
            // PiP anchor chip 保留在階層最上層：武裝/浮起中
            // source view 不可被移除（系統以此判定可浮起與
            // 還原目標）；sheet/遮罩/備援開啟時只降 alpha +
            // VO 隱藏壓制視覺（不移除、不 alpha 0，避免系統
            // 判定不可浮起），取捨是 chip 仍留淡淡輪廓，
            // 但不遮 sheet/banner/遮罩文字判讀。不攔觸控、
            // 不蓋停止鈕（左上，預覽小窗在右上）。
            if showPiPAnchor {
                pipAnchorChip
            }
        }
        // 根容器顯式全尺寸（空白修復）：ZStack 不以
        // 子 view intrinsic size 收縮，WebUIView 與
        // 備援/遮罩皆拿到全螢幕 proposal。
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 原生預覽只有一套；WebUI 載入失敗、設定 sheet 開啟、切出
        // 前景遮罩期間一律壓掉，不浮在 sheet/遮罩之上、不與網頁
        // pip 雙預覽（網頁 pip 已移除），也不在背景露出凍結幀。
        // 註：previewOverlay 擴充函式與 modifier 本體在
        // PreviewOverlay.swift 皆已標 @MainActor（第5輪整合B），
        // 隔離不依賴呼叫端推論。
        // 預覽右上 safe+8、尺寸參數化（PreviewOverlay.
        // size）；提示區高度由 Web CSS 容納預覽，雷達
        // 在其下不被預覽遮標籤。
        .previewOverlay(topPadding: 8,
                        isSuppressed: webUILoadFailed
                        || engine.webSettingsOpen
                        || activeSheet != nil
                        || sceneCoverVisible
                        || scenePhase != .active)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .control: controlSheet
            }
        }
        .preferredColorScheme(.light)
        .tint(PedNativeTheme.buttonTheme)
        .onAppear {
            // 黑屏 P0：onAppear 不做同步 prepare/
            // hot.onAppear（相機接線/模型派工/熱更新
            // 消費皆主執行緒工作，不得堵首幀呈現）；
            // 移至下方 .task sleep 50ms 後執行（once
            // 把關，見 runDeferredLaunchWorkOnce）。
            // 此處只留輕量狀態同步。
            if scenePhase == .active {
                hasBeenActive = true
            }
            // 冷啟動未曾 active 不蓋遮罩（raiseSceneCover
            // 內把關）；曾 active 後重掛載且不在前景才蓋。
            if scenePhase != .active {
                raiseSceneCover(reason: "App 不在前景")
            }
            syncIdleTimer()
        }
        .onDisappear {
            // 畫面離開即恢復自動熄屏，不把 idle timer 停用狀態
            // 遺留在其他畫面假裝仍在偵測保護。
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: scenePhase) { _, phase in
            handleScenePhase(phase)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.userDidTakeScreenshotNotification)) { _ in
            // 截圖延長遮罩寬限，與 engine 同步不先蓋遮罩。
            guard scenePhase == .inactive else { return }
            inactiveCoverToken += 1
            let token = inactiveCoverToken
            Task { @MainActor in
                try? await Task.sleep(
                    for: .seconds(WarningEngine.screenshotGraceSeconds))
                guard token == inactiveCoverToken,
                      scenePhase == .inactive else { return }
                raiseSceneCover(
                    reason: "畫面被中斷（鎖屏、來電或系統畫面）")
            }
        }
        .onChange(of: engine.isRunning) { _, running in
            cameraAuthRefresh += 1
            syncIdleTimer()
            // 停偵測且前景才結算 pending；背景停（鎖屏）等回前景。
            hot.onRunningChanged(engine: engine, running: running,
                                 phase: scenePhase)
        }
        .onChange(of: webUILoadFailed) { _, failed in
            if failed {
                // JS 已死/凍結，sheet 開關狀態不可信：原生真相重置
                // 為關閉，恢復後由快照 settingsOpen 同步 JS 收 sheet，
                // 預覽小窗不被殘留的 true 永久壓掉、也不浮在死 sheet 上。
                engine.webSettingsOpen = false
                announce("介面未就緒，已切換原生備援，無法靠畫面確認前方是否安全")
            }
            hot.noteLoadFailed(engine: engine, failed: failed,
                               phase: scenePhase)
        }
        .onChange(of: engine.pipEnabled) { _, enabled in
            // 關閉後僅浮起中才保留 anchor 至 disarm 非同步
            // 收尾（保守上限見 retainedPiPAnchorView 註解，
            // 收尾完成 controller 隱藏本體先消失）；未浮起
            // 不保留、chip 立即移除，不留 10 秒空白框。
            // 重新開啟取消保留。背景中亦須保留，故在宣讀
            // 的前景把關之前處理。phase 在 didSet 已回
            // idle，以 lastNonIdlePiPPhase 判關閉前是否浮起。
            let wasActive = lastNonIdlePiPPhase == .active
            pipAnchorRetainToken += 1
            if enabled {
                pipAnchorRetainedAfterDisable = false
            } else if wasActive, retainedPiPAnchorView != nil {
                pipAnchorRetainedAfterDisable = true
                let token = pipAnchorRetainToken
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(10))
                    guard token == pipAnchorRetainToken,
                          !engine.pipEnabled else { return }
                    pipAnchorRetainedAfterDisable = false
                }
            } else {
                pipAnchorRetainedAfterDisable = false
            }
            // Toggle 本身已宣讀開/關值，此處只補後果不重複
            // 狀態：PiP 視訊預覽型（背景相機/偵測續跑）。
            // 背景中不宣讀。
            guard scenePhase == .active else { return }
            announce(enabled
                ? "開啟後（偵測運行中開啟時多工相機延至下次啟動偵測前啟用、本輪切背景暫停）切背景會嘗試浮起視訊預覽窗，不保證浮起；浮起且多工相機啟用成功時相機與偵測繼續、浮窗顯示警告橫幅，聲震依通道開關、靜音與可用性。收起浮窗即暫停偵測；裝置不支援多工相機或多工相機啟用失敗時降級暫停。\(PiPCapabilityState.canonicalText)缺失只降級 PiP 暫停、不 crash。多工相機啟用成功時鎖屏也可能繼續相機與偵測。切背景前請先關閉設定或 PiP 面板，面板開啟時浮窗可能無法浮起。開關會保存，下次開啟 App 仍保持開啟。背景續跑靠 voip 背景模式保活，長時間可能增加耗電與發熱，尚未真機量測"
                : wasActive
                ? "已關閉並保存，浮窗收起中；之後切到背景或鎖屏時偵測暫停且無浮窗"
                : "已關閉並保存，浮窗未浮起、已解除武裝；之後切到背景或鎖屏時偵測暫停且無浮窗")
        }
        .onChange(of: engine.pipPhase) { _, phase in
            if phase != .idle { lastNonIdlePiPPhase = phase }
            // phase 變化宣讀（前景才宣讀；背景的 failed/
            // dismissed 由回前景宣讀補講結果，不遺失）。
            guard scenePhase == .active else { return }
            switch phase {
            case .failed:
                let reason = engine.pipFailureReason
                    .map { "（\($0)）" } ?? ""
                // 依 isRunning 分流：前景偵測仍在跑時不可
                // 誤報已暫停；未偵測才講降級暫停。
                announce(engine.isRunning
                    ? "PiP 視訊預覽窗未能浮起\(reason)，偵測進行中；切到背景或鎖屏將暫停且無浮窗提示"
                    : "PiP 視訊預覽窗未能浮起\(reason)，已降級暫停偵測，沒有在背景保護你")
            case .dismissed:
                announce(engine.isRunning
                    ? "PiP 視訊預覽窗已收起，偵測進行中；切到背景或鎖屏將暫停且無浮窗提示"
                    : "PiP 視訊預覽窗已收起，偵測已暫停，沒有在保護你")
            case .active:
                // active 只代表浮窗顯示，不代表多工相機已
                // 啟用、背景偵測會續跑：依 multitasking
                // 分流宣讀，不假保證（與 chip 文案同向）。
                if !engine.isRunning {
                    announce("PiP 視訊預覽窗顯示中，但偵測已暫停，沒有在保護你")
                } else if pipMultitaskingUnsupported {
                    announce("PiP 視訊預覽窗顯示中，前景偵測進行中；但多工相機不支援或啟用失敗，切到背景或鎖屏偵測將暫停，浮窗至多顯示暫停卡片，不會在背景繼續保護你")
                } else if engine.pipMultitaskingCameraSupported == nil {
                    announce("PiP 視訊預覽窗顯示中，前景偵測進行中；多工相機是否支援確認中，不保證切背景或鎖屏後偵測續跑，可能降級暫停")
                } else if engine.pipBackgroundContinuationActive {
                    announce("PiP 視訊預覽窗顯示中，背景續跑已確認，相機與偵測進行中，警告橫幅會顯示在浮窗")
                } else {
                    announce("PiP 視訊預覽窗顯示中，前景偵測進行中；背景續跑待確認，不保證切背景或鎖屏後偵測續跑")
                }
            case .idle:
                // anchorNotReady/disarming 後 phase 回 idle：
                // chip 已掛上時 onAppear 不會重發，在此補一次
                // pipAnchorHosted 重驗/排隊補武裝（引擎把關
                // 開關/偵測/failed/dismissed，anchor 仍未就緒
                // 時保持 idle 不迴圈——phase 不再變化）。
                if engine.pipEnabled, engine.isRunning {
                    engine.pipAnchorHosted()
                }
            case .armed:
                break   // 武裝成功由 chip/pill 文案呈現，不吵
            }
        }
        .onChange(of: dualChannelOff) { _, off in
            // 雙通道關閉不可繞過降級：設定變更當下（不等下一幀
            // publish）原生條即顯示、並以 VoiceOver 宣讀。
            if off, engine.isRunning {
                announce("警告聲音與震動皆已關閉，不會有聲震警告，只能靠畫面")
            }
        }
        .onChange(of: engine.roadAheadEnabled) { _, enabled in
            // Toggle 本身已宣讀開/關值，此處只補即時後果：
            // 偵測中切換立即生效（引擎 didSet 同步 start/
            // stop service），不需停止偵測。背景中不宣讀。
            guard scenePhase == .active else { return }
            announce(enabled
                ? (engine.isRunning
                    ? "前方車路已開啟，偵測中立即開始定位並查詢地圖，座標將送至 Overpass 伺服器；障礙偵測繼續"
                    : "前方車路已開啟，尚未偵測，目前不查詢、不送座標；開始偵測後才定位並查詢地圖")
                : (engine.isRunning
                    ? "前方車路已關閉，立即停止查詢並清除快取，雷達維持六公尺；障礙偵測繼續，不受影響"
                    : "前方車路已關閉，不查詢地圖、不送座標，雷達維持六公尺"))
        }
        .task(id: foregroundCheckToken) {
            await dismissSceneCoverWhenFresh()
        }
        .task {
            await staleWatchdog()
        }
        .task {
            await runDeferredLaunchWorkOnce()
        }
    }

    /// 延後啟動工作（黑屏 P0，once）：ContentView
    /// 首幀呈現後 sleep 50ms，才依原順序執行
    /// engine.prepare()（模型走背景 dispatchModelLoad，
    /// ready 誠實 false）→ hot.onAppear（熱更新 once
    /// 消費/檢查在 session 內把關，重入與背景預熱不
    /// 重跑，phase 以執行當下現值為準）→
    /// activateAfterFirstFrame（診斷快照還原/
    /// CLLocationManager/RoadAhead rate-limit/授權
    /// guidance 首幀後啟用，v1.42；維持在 prepare/
    /// hot 之後，原 onAppear yield 路徑同序）。
    /// 50ms 窗內使用者啟動偵測由 engine.start() 自行
    /// prepare（once 把關）補齊，本函式 prepare 屆時
    /// no-op、hot.onAppear 照常補消費，不遺漏。
    /// sleep 期間 task 被取消（視窗拆除）重置 once
    /// 旗標，重掛載補跑，不永久跳過啟動工作。
    private func runDeferredLaunchWorkOnce() async {
        guard !deferredLaunchWorkStarted else { return }
        deferredLaunchWorkStarted = true
        try? await Task.sleep(for: .milliseconds(50))
        if Task.isCancelled {
            deferredLaunchWorkStarted = false
            return
        }
        engine.prepare()
        hot.onAppear(engine: engine, phase: scenePhase)
        engine.activateAfterFirstFrame()
    }

    /// 前景偵測過期 watchdog：每 250ms 查 stateAgeMs
    /// （偵測結果年齡，單調時鐘錨定幀擷取時刻）。偵測中
    /// 年齡 >1.2 秒即判定偵測過期（非畫面凍結，預覽真幀
    /// 年齡由 PreviewOverlay 另判），翻 stateStale 重繪——控制 pill
    /// 強制顯示降級理由、備援/遮罩橫幅不給綠；恢復 publish
    /// 後年齡回落即自動解除。只在旗標翻轉時寫 @State，
    /// 不因計時器本身頻繁重繪 WebView。
    private func staleWatchdog() async {
        while !Task.isCancelled {
            let stale = engine.isRunning && engine.stateAgeMs > 1200
            if stale != stateStale {
                stateStale = stale
                if stale, scenePhase == .active {
                    announce("偵測結果已超過一點二秒未更新，"
                        + "偵測過期，不可視為安全，請先停下")
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    // MARK: - Scene phase / idle timer

    /// PiP 視訊預覽型：inactive（鎖屏/來電/控制中心）與
    /// background 都先蓋遮罩再交 engine.suspendFor* 判定——
    /// PiP 開啟且裝置支援多工相機時背景相機/偵測續跑、浮窗
    /// 顯示視訊預覽與警告橫幅；多工相機啟用成功時鎖屏亦
    /// 可能續跑（相機/偵測/浮窗繼續，耗電較高）。
    /// Entitlement 單一真相 PiPCapabilityState.
    /// canonicalText：runtime 讀回為準，profile 是否含
    /// multitasking-camera-access 為 unknown 待簽名
    /// profile 確認，不宣稱須含或不需；缺失只降級 PiP
    /// 暫停、不 crash。
    /// PiP 關閉/不支援多工相機/浮窗收起
    /// 或浮起失敗即降級暫停（判定在 WarningEngine 內，
    /// 本檔不重複實作）。遮罩順序不可反：先停後蓋的空窗會
    /// 露出殘留綠色；暫停訊號由 engine 在 stop 前發出（逐
    /// 通道送達、未送達 latch 重試同在引擎內）。回前景收起
    /// PiP 浮窗；背景已暫停者不自動恢復，須手動重新啟動。
    /// sheet 條件保留（Q7 共識）：偵測中＋PiP 啟用/
    /// 武裝時 .inactive 立即關原生 sheet＋Web 設定
    /// sheet（PiP 浮起優先，面板開啟浮窗可能無法
    /// 浮起）；未偵測＋授權等待保留 sheet（授權對話
    /// 框本身造成 inactive，關掉會遺失引導位置）；
    /// 進 background 一律關。只記 sheet 意圖、回前景
    /// 不自動重開（pill VO 提示，使用者手動重開）。
    private func closeSheetsForInterrupt() {
        if activeSheet != nil || engine.webSettingsOpen {
            sheetIntentBeforeInterrupt =
                activeSheet != nil ? "原生控制面板" : "設定頁"
        }
        activeSheet = nil
        if engine.webSettingsOpen {
            // 原生真相先關，快照同步 JS 收 sheet；
            // JS 凍結期間亦不殘留 true 壓預覽。
            engine.webSettingsOpen = false
        }
    }

    /// 蓋切出前景遮罩：只在本次程序曾真的 active
    /// 後才蓋。冷啟動 inactive/background 預熱（未曾
    /// 前景）不誤蓋——首幀應呈現淺灰介面而非遮罩，
    /// 全黑/遮罩判別由此分明（v1.42）。停偵測由
    /// 呼叫端一律執行，不受此把關影響。
    private func raiseSceneCover(reason: String) {
        guard hasBeenActive else { return }
        sceneCoverReason = reason
        sceneCoverVisible = true
        coverAwaitingFreshSinceUptime = nil
        foregroundCheckToken += 1
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            closeSheetsForInterrupt()
        case .inactive:
            if engine.isRunning,
               engine.pipEnabled || engine.pipArmedOrActive {
                closeSheetsForInterrupt()
            }
            // 未偵測＋授權等待（authorizationGuidanceText
            // 存在）與其他短暫 inactive 保留 sheet。
        case .active:
            break
        @unknown default:
            closeSheetsForInterrupt()
        }
        switch phase {
        case .inactive:
            // 寬限期：截圖系統畫面/短暫中斷不立即蓋遮罩、
            // 不立即暫停（engine 同步寬限）；逾期仍 inactive
            // 才蓋遮罩。真背景走 .background 立即蓋。
            inactiveCoverToken += 1
            let token = inactiveCoverToken
            Task { @MainActor in
                try? await Task.sleep(
                    for: .seconds(WarningEngine.inactiveGraceSeconds))
                guard token == inactiveCoverToken,
                      scenePhase == .inactive else { return }
                raiseSceneCover(
                    reason: "畫面被中斷（鎖屏、來電或系統畫面）")
            }
            engine.suspendForInactive()
        case .background:
            inactiveCoverToken += 1
            raiseSceneCover(reason: "已切出 App")
            engine.suspendForBackground()
            if !engine.isRunning {
                // 未偵測時 suspend 不走 stop，sheet 旗標不會被清；
                // 背景期間 JS sheet 狀態不可信，原生重置、回前景
                // 由快照同步 JS（settingsOpen=false 收 sheet）。
                engine.webSettingsOpen = false
            }
        case .active:
            let wasActiveBefore = hasBeenActive
            hasBeenActive = true
            inactiveCoverToken += 1
            cameraAuthRefresh += 1
            foregroundCheckToken += 1
            // 回前景（非冷啟動首次 active）補延後模型
            // 工作：背景停止時未派的未確認 smoke 確認
            // 在此序列化補上；冷啟動首次 active 仍等
            // bridge ready 才開閘門（v1.42）。
            if wasActiveBefore {
                engine.noteInterfaceReadyForModelWork()
            }
            // 先記 phase 再收窗：PedestrianApp 可能已先呼叫
            // handleReturnToForeground 把 active/armed 洗回
            // idle，故以 lastNonIdlePiPPhase 為準補結果。
            let pipPhaseBefore = engine.pipPhase != .idle
                ? engine.pipPhase : lastNonIdlePiPPhase
            let wasBackgroundContinuing =
                engine.pipBackgroundContinuationActive
            // 回前景收起 PiP 浮窗/解除武裝（偵測仍在跑的短暫
            // inactive 例外，engine 內把關）；背景已暫停者
            // 不自動恢復偵測，須手動重新啟動鏡頭。
            // PedestrianApp 亦呼叫（不依賴本檔掛載），重複安全。
            engine.handleReturnToForeground()
            if sceneCoverVisible, engine.isRunning,
               (wasBackgroundContinuing
                   || pipPhaseBefore == .active
                   || pipPhaseBefore == .failed
                   || pipPhaseBefore == .dismissed) {
                // 回前景續跑宣讀：背景/鎖屏續跑回來偵測仍
                // 在跑，須明講（浮窗收起/解除武裝、聲震依
                // 通道設定），不可只在已暫停時宣讀讓使用者
                // 誤以為偵測已停或仍在背景保護。
                // failed/dismissed 但偵測仍跑者亦分流明講
                // 下次切背景將暫停。
                switch pipPhaseBefore {
                case .failed:
                    announce("已回前景，PiP 視訊預覽窗未能浮起，偵測進行中；切到背景或鎖屏將暫停且無浮窗提示")
                case .dismissed:
                    announce("已回前景，PiP 視訊預覽窗已收起，偵測進行中；切到背景或鎖屏將暫停且無浮窗提示")
                default:
                    // 只有背景續跑已確認（wasBackground-
                    // Continuing）才宣稱續跑結束；active 但
                    // 多工不支援/未確認時，浮窗顯示不代表
                    // 背景期間偵測曾續跑，不假保證。
                    if wasBackgroundContinuing {
                        announce("已回前景，PiP 視訊預覽窗已收起，背景續跑結束，偵測進行中；警告聲震依通道開關、靜音與可用性")
                    } else if pipMultitaskingUnsupported {
                        announce("已回前景，PiP 視訊預覽窗已收起，偵測進行中；多工相機不支援或啟用失敗，浮窗不代表背景期間偵測曾續跑，切到背景或鎖屏將暫停")
                    } else {
                        announce("已回前景，PiP 視訊預覽窗已收起，偵測進行中；背景續跑未確認，不保證背景期間偵測曾續跑，切到背景或鎖屏可能暫停")
                    }
                }
            } else if sceneCoverVisible, !engine.isRunning {
                var message = "偵測已暫停，無法確認前方是否安全，請重新啟動鏡頭"
                if engine.pipEnabled {
                    switch pipPhaseBefore {
                    case .active:
                        message += "。PiP 視訊預覽窗已收起，偵測已暫停"
                    case .failed:
                        message += "。PiP 視訊預覽窗未能浮起，已降級暫停偵測，沒有在背景保護你"
                    case .dismissed:
                        message += "。PiP 視訊預覽窗已在背景或鎖屏期間被收起，收起即暫停偵測，沒有在保護你"
                    case .armed, .idle, nil:
                        break
                    }
                }
                announce(message)
            }
            lastNonIdlePiPPhase = engine.pipPhase != .idle
                ? engine.pipPhase : nil
        @unknown default:
            // 未知 phase 一律當不在前景（fail-closed）：曾
            // active 才蓋遮罩、停偵測一律執行。
            raiseSceneCover(reason: "App 不在前景")
            engine.suspendForBackground()
        }
        // 遮罩/停偵測先行，熱更新結算在後：inactive/background
        // session 不套用不 discard，active 且未偵測才結算/檢查。
        hot.onScenePhase(engine: engine, phase: phase)
        syncIdleTimer()
    }

    /// 遮罩下啟動後是否已確認首個新鮮幀：相機串流驗證中 +
    /// 狀態年齡 <1.2 秒，且狀態錨點在啟動之後（stateAgeMs
    /// 不大於啟動後經過時間；啟動前殘留的 clear 錨點在啟動
    /// 前，年齡必然大於經過時間，不冒充新幀）。非遮罩啟動
    /// 路徑（awaiting 為 nil）只查串流與年齡。
    private var coverFreshFrameConfirmed: Bool {
        // ARKit 牆面模式不啟動 AVCapture，cameraReady 永遠
        // false：新鮮定義改 ARSession 運行＋最近 ARFrame
        // 讀數（<1.2 秒）；tracking 受限的讀數亦算新鮮
        // （橫幅誠實降級、永不給綠），手動顯示介面不死鎖。
        let streamFresh = engine.arWallModeActive
            ? engine.arWallReadingFresh
            : engine.cameraReady
        guard engine.isRunning, streamFresh,
              engine.stateAgeMs < 1200 else { return false }
        guard let since = coverAwaitingFreshSinceUptime
        else { return true }
        let elapsedMs = Int((ProcessInfo.processInfo.systemUptime
            - since) * 1000)
        return engine.stateAgeMs <= elapsedMs
    }

    /// 只有「偵測仍在跑 + 首個新鮮幀已確認 + 閘門開」才自動
    /// 解除遮罩（授權對話框/短暫 inactive 未被 suspend、或
    /// 遮罩下按啟動後新幀到達的情況）。已停偵測者永遠等
    /// 使用者明確選擇，不自動露出可能過期的 WebUI 畫面；
    /// 偵測中但閘門未開（傾角無效等）新鮮幀確認後可由
    /// 「顯示介面」手動解除（橫幅誠實顯示暫停，非綠色）。
    /// 狀態年齡用 engine.stateAgeMs（幀擷取時刻起算，
    /// 心跳重送不洗白）。
    private func dismissSceneCoverWhenFresh() async {
        guard sceneCoverVisible, scenePhase == .active else { return }
        while !Task.isCancelled {
            // ARKit 模式 gateReady 恆 false（永不給綠），自動
            // 撤遮罩改要求 tracking normal 的新鮮讀數；tracking
            // 受限時不自動撤，但手動按鈕已可按（見遮罩按鈕）。
            let gateOK = engine.state.gateReady
                || (engine.arWallModeActive
                    && engine.arWallTrackingNormal)
            if coverFreshFrameConfirmed, gateOK {
                coverAwaitingFreshSinceUptime = nil
                sceneCoverVisible = false
                syncIdleTimer()
                return
            }
            if !engine.isRunning {
                return   // 已暫停：等使用者按啟動/顯示介面
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /// idle timer 跟隨偵測狀態：前景偵測中停用自動熄屏（走路看
    /// 警告不可被系統熄屏中斷），其餘一律恢復。
    private func syncIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled =
            engine.isRunning && scenePhase == .active
    }

    private func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement,
                             argument: message)
    }

    // MARK: - 即時推導狀態（設定/靜音變更當下反映，不等 publish）

    private var dualChannelOff: Bool {
        !engine.soundOn && !engine.vibrationOn
    }

    /// 降級理由完整清單（原生 @Published 直接推導，關鍵項排前、
    /// 不截斷）：engine banner 只列前 3 項＋「等N項」，原生條/
    /// 備援/遮罩列全部。聲音/震動可用性讀 channelReady（開關
    /// ＋實際 isReady），雙關/靜音/關閉當下即出現，不顯示過期綠。
    /// 幀內理由（深度新鮮度/畫面品質/FOV 不符等）讀 engine
    /// 暴露的完整 degradedReasons 陣列（單一真相）；下方即時
    /// 推導補設定/靜音變更當下、下一幀 publish 前的空窗，合併
    /// 去重後回傳，任一來源有理由都不顯示過期綠。
    /// 降級理由顯示去重＋嚴重度排序（Q5 結構化 id
    /// 尚未備，字串正規化去重）：正規化＝去頭尾空白、
    /// 連續空白合一、去尾端句號；同義重複只留一條，
    /// 計數＝唯一項數（pill/sheet/VO 同數）。排序依
    /// 嚴重度（雙通道關/凍結最前、校準類最後），
    /// 同級保原序（stable）。ForEach 以 enumerated
    /// offset 為 identity，不因重複字串碰撞。
    private static func degradedSeverityRank(
        _ reason: String) -> Int {
        let rules: [(Int, [String])] = [
            (0, ["聲音與震動皆已關閉"]),
            (1, ["凍結", "狀態凍結"]),
            (2, ["過期", "未更新", "尚未驗證", "未驗證"]),
            (3, ["未授權", "授權"]),
            (4, ["傾角不在", "警告暫停"]),
            (5, ["尚未就緒", "未就緒", "尚未載入",
                 "串流尚未", "無新資料"]),
            (6, ["盲區"]),
            (7, ["靜音中"]),
            (8, ["警告聲音已關閉", "警告聲音不可用"]),
            (9, ["震動已關閉", "震動不可用"]),
            (10, ["深度輔助已關閉", "未知障礙層停用"]),
            (11, ["過熱"]),
            (12, ["辨識速度過慢"]),
            (13, ["相對深度"]),
            (14, ["未捲尺校準", "未校準", "僅供參考"]),
            (15, ["尚未開始"]),
        ]
        for (rank, needles) in rules
        where needles.contains(where: {
            reason.contains($0)
        }) {
            return rank
        }
        return 12
    }

    /// 未濾降級清單（安全判定專用）：engine 本體＋
    /// instant 推導去重排序，定案不顯示五項與
    /// instant 替身都在內——fallbackBannerColor 等
    /// 安全判定讀此清單，不因顯示濾除假綠。
    private var degradedReasonsUnfiltered: [String] {
        // 盲區理由只在偵測中成立：停機後引擎殘留的盲區降級
        // （角度太直/左右視野不足等）不得繼續顯示，否則未
        // 偵測畫面殘留與當下無關的降級理由。
        let engineReasons = engine.isRunning
            ? engine.degradedReasons
            : engine.degradedReasons.filter { !$0.contains("盲區") }
        return Self.dedupSortedDegraded(
            engineReasons + instantDegradedReasons)
    }

    private static func dedupSortedDegraded(
        _ reasons: [String]) -> [String] {
        var seen = Set<String>()
        var unique: [String] = []
        for reason in reasons {
            let normalized = reason
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
                .trimmingCharacters(
                    in: CharacterSet(charactersIn: "。；; "))
            guard !normalized.isEmpty,
                  seen.insert(normalized).inserted
            else { continue }
            unique.append(reason)
        }
        return unique.enumerated().sorted { a, b in
            let ra = Self.degradedSeverityRank(a.element)
            let rb = Self.degradedSeverityRank(b.element)
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// 顯示用降級清單（pill/sheet/備援同源）：單一
    /// predicate 切段濾定案不顯示五項（含飽和變體，
    /// 落差針修正為「落差」涵蓋原文「落差偵測無法
    /// 評估」），不列文案、不計數。instant 泛稱替身
    /// 「警告聲音不可用」不進顯示：成因音量0 直接
    /// 丟（VO 短句另播）、成因可見（音量過低等）以
    /// 原文顯示且與 engine 本體去重只計一項、成因
    /// 未明才保留泛稱。安全判定不讀此清單。
    private var degradedReasons: [String] {
        var display: [String] = []
        for reason in degradedReasonsUnfiltered {
            if reason == "警告聲音不可用",
               let specific = engine.soundDegradationReason {
                let visibleSpecific = HiddenDegradedDisplay
                    .visibleText(specific)
                if !visibleSpecific.isEmpty {
                    display.append(visibleSpecific)
                }
                continue
            }
            let visible = HiddenDegradedDisplay
                .visibleText(reason)
            if !visible.isEmpty {
                display.append(visible)
            }
        }
        return Self.dedupSortedDegraded(display)
    }

    private var instantDegradedReasons: [String] {
        var reasons: [String] = []
        if dualChannelOff {
            reasons.append("警告聲音與震動皆已關閉，不會有聲震警告")
        } else {
            if engine.muted {
                reasons.append("靜音中（剩\(engine.muteRemaining)秒）")
            }
            if !engine.soundOn {
                reasons.append("警告聲音已關閉")
            } else if !engine.soundChannelReady {
                reasons.append("警告聲音不可用")
            }
            if !engine.vibrationOn {
                reasons.append("震動已關閉")
            } else if !engine.vibrationChannelReady {
                reasons.append("震動不可用")
            }
        }
        if !engine.detectorReady {
            reasons.append("辨識模型尚未就緒（載入中或載入失敗"
                + (engine.detectorLoadFailure.map { "：\($0)" }
                   ?? "")
                + "）")
        }
        if engine.isRunning, stateStale {
            reasons.append("偵測結果已超過1.2秒未更新（狀態凍結），"
                + "畫面不可視為安全")
        }
        if engine.arWallModeActive {
            if !engine.arWallReadingFresh {
                reasons.append("ARKit 牆面讀數尚未驗證新鮮")
            } else if !engine.arWallTrackingNormal {
                reasons.append("ARKit 追蹤受限，牆面可能漏檢")
            }
        } else if engine.isRunning, !engine.cameraReady {
            reasons.append("相機串流尚未驗證")
        }
        if engine.isRunning, !engine.gyroFresh {
            reasons.append("陀螺儀無新資料")
        } else if engine.isRunning, !engine.tiltValid {
            reasons.append("手機傾角不在50–90°，警告暫停")
        }
        if !engine.depthOn {
            reasons.append(
                "深度輔助已關閉（\(depthBackendStatusLabel)）")
        } else if !engine.depthReady {
            // 未就緒亦帶實際後端名（與所選不同時一併明示，
            // 不拿所選冒充實際載入的那顆）。
            reasons.append(
                "深度模型尚未就緒（\(depthBackendStatusLabel)），未知障礙層停用")
        }
        if engine.isRunning, engine.state.gateReady, engine.fps < 3 {
            reasons.append("辨識速度過慢")
        }
        // blindZoneM >= 90（含 99）是「算不出」的哨兵值，
        // 不是實際距離：只顯示無法估算，絕不顯示 99 公尺
        // （與 WarningEngine 降級文案同一門檻）。負值同樣
        // 不是實際距離（幾何無效），一律無法估算，不可因
        // 負值 <= 1.2 就靜默當盲區合格。只在偵測中列入：
        // 停機後 blindZoneM 是殘值，盲區理由不殘留。
        // 文案須講後果：盲區內障礙看不見、可能來不及警告；
        // 距離向上取整到 0.1 公尺（%.1f 四捨五入會把
        // 1.21 顯示成 1.2，低估看不見的範圍）。
        if engine.isRunning {
            if !engine.blindZoneM.isFinite
                || engine.blindZoneM < 0
                || engine.blindZoneM >= 90 {
                reasons.append("近距離盲區無法估算，腳邊近處"
                    + "障礙可能看不見、來不及警告，請先停下"
                    + "自己看路並傾斜手機")
            } else if engine.blindZoneM > 1.2 {
                let blindCeilTenth = ((engine.blindZoneM * 10)
                    - 1e-9).rounded(.up) / 10
                reasons.append("近距離盲區約"
                    + "\(String(format: "%.1f", blindCeilTenth))"
                    + "公尺，此範圍內障礙可能看不見、來不及"
                    + "警告，請傾斜手機或先停下自己看路")
            }
        }
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            reasons.append("裝置過熱（不降速，系統可能節流）")
        default:
            break
        }
        if !engine.geometryCalibrated {
            reasons.append("地面幾何未捲尺校準，距離僅供參考")
        }
        if engine.depthOn, engine.depthReady,
           engine.actualDepthBackend.isRelativeAnchored {
            // 相對後端永遠降級且帶名（DA3-Small/V2），與
            // DepthMap.degradedReason 同文案、合併時去重。
            reasons.append(
                "\(engine.actualDepthBackend.displayName) 相對深度經地面幾何錨定，非公尺校準，距離僅供參考")
        } else if engine.depthOn, engine.depthReady,
                  !engine.depthScaleCalibrated {
            // metric 後端才談深度尺度捲尺校準；未就緒時上方
            // 未就緒理由已帶後端名，不再疊一條校準理由。
            reasons.append(
                "深度尺度未捲尺校準（\(engine.actualDepthBackend.displayName)），深度距離可能偏差")
        }
        return reasons
    }

    /// 相機權限誠實文案（每次 render 讀系統狀態，cameraAuthRefresh
    /// 遞增強制重讀；不把「尚未詢問」寫成已授權）。
    private var cameraAuthText: String {
        _ = cameraAuthRefresh
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return "相機權限：已授權"
        case .notDetermined:
            return "相機權限：尚未授權（啟動鏡頭時會詢問）"
        case .denied, .restricted:
            return "相機權限：未授權，無法偵測（請到系統設定開啟）"
        @unknown default:
            return "相機權限：狀態不明，無法確認能偵測"
        }
    }

    /// 實際深度後端標籤（單一文案來源）：實際與所選不同
    /// 時一併明示所選尚未生效——生效時機全 App 一致：
    /// 閒置切換立即重載，偵測中切換待停止後生效（停止時
    /// 重載），不再寫「下次啟動生效」。
    private var depthBackendStatusLabel: String {
        // 未載入時 actualDepthBackend 只是所選佔位，不可
        // 冒充實際：明示所選名 + 實際後端未載入。
        guard let loaded = engine.actualDepthBackendIfLoaded
        else {
            return "所選 \(engine.depthBackend.displayName)"
                + "，實際後端未載入"
        }
        guard loaded != engine.depthBackend
        else { return "實際後端 \(loaded.displayName)" }
        return "實際後端 \(loaded.displayName)，所選 "
            + "\(engine.depthBackend.displayName) 尚未生效"
            + "（偵測中切換待停止後生效）"
    }

    private var modelText: String {
        let detector = engine.detectorReady
            ? "辨識模型：已載入"
            : "辨識模型：尚未就緒（載入中或載入失敗"
                + (engine.detectorLoadFailure.map { "：\($0)" }
                   ?? "")
                + "）"
        // 已載入/尚未就緒/已關閉一律帶實際後端名。
        let depth = !engine.depthOn
            ? "深度輔助：已關閉（\(depthBackendStatusLabel)）"
            : (engine.depthReady
                ? "深度模型：已載入（\(depthBackendStatusLabel)）"
                : "深度模型：尚未就緒（\(depthBackendStatusLabel)）")
        return "\(detector) · \(depth)"
    }

    /// 認不出的障礙永遠明示，不因狀態綠色就消失。
    private let capabilityLimitText =
        "樓梯、坑洞、三角錐、玻璃門認不出；柱子靠深度補，細桿遠距可能漏"
    /// 長揭露摺疊（統一控制 sheet 用）：fold 時長文案
    /// 收進 DisclosureGroup，Toggle 的 accessibilityHint
    /// 仍保留後果全文（VO 不需展開即聽得到）；備援/遮罩
    /// 明細 fold=false 全文直呈（JS 死時不藏資訊）。
    @ViewBuilder
    private func longDisclosure<Content: View>(
        fold: Bool,
        @ViewBuilder content: () -> Content) -> some View {
        let inner = content()
        if fold {
            DisclosureGroup("詳細說明") { inner }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(PedNativeTheme.ink2)
                .frame(minHeight: 44)
        } else {
            inner
        }
    }


    /// road/PiP/自動步速可重用 section（語意批抽取，
    /// 新版設定頁直接嵌入）：三列開關/狀態/揭露/VO
    /// hint 皆在各 row 內不遺失，授權引導緊跟車路列、
    /// 清除設定說明在尾。三列的 engine 綁定為單一真相，
    /// section 本身不存狀態副本。
    private func nativeToggleSection(foldDisclosure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            roadAheadToggleRow(foldDisclosure: foldDisclosure)
            authorizationGuidanceView
            Divider()
                .background(PedNativeTheme.hairline)
            pipToggleRow(foldDisclosure: foldDisclosure)
            Divider()
                .background(PedNativeTheme.hairline)
            autoSpeedToggleRow(foldDisclosure: foldDisclosure)
            Text("清除已存設定（於設定頁操作、需展開確認）實際重置值：預覽小窗開、警告聲音開、震動開、深度輔助開、深度模型 YOLO26n-depth；PiP 浮窗關、AR 牆面關、自動步速關、前方車路關；手持高度 1.10 公尺、長邊視野角 60°、步速 1.4 公尺/秒、深度尺度 1.00 倍、傾角偏差 0，並撤銷幾何與深度校準。清除設定不會清除診斷 log，診斷 log 請於診斷面板以「清除 log」清除（車路診斷僅記憶體不落盤，其他診斷本機保留 7 天）。")
                .font(.footnote)
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 授權引導（語意批，引擎推導單一真相）：
    /// authorizationGuidanceText 存在才顯示引導文 +
    /// 依旗標的系統設定/授權定位/授權步態按鈕
    /// （冷啟動 persisted-on 未決定者按鈕脫困，
    /// 不自動跳框）；消失條件只跟
    /// 推導，不跟車路開關或停止偵測（停偵測後引導不
    /// 消失、冷啟動未授權不假稱將量測）。idle 由
    /// nativeToggleSection 呈現，偵測中由車路 sheet
    /// 與備援/遮罩明細呈現，皆可達。
    @ViewBuilder
    private var authorizationGuidanceView: some View {
        if let guidance = engine.authorizationGuidanceText {
            VStack(alignment: .leading, spacing: 6) {
                Text(guidance)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PedNativeTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                    .accessibilityAddTraits(.updatesFrequently)
                if engine.authorizationNeedsSettings {
                    Button {
                        engine.openAuthorizationSettings()
                    } label: {
                        Text("前往系統設定")
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity,
                                   minHeight: 50)
                    }
                    .foregroundStyle(PedNativeTheme.ink)
                    .pedNativeCapsule(fill: PedNativeTheme.well)
                    .accessibilityHint(
                        "開啟本 App 的系統設定頁，調整授權後返回")
                }
                if engine.authorizationNeedsLocationRequest {
                    Button {
                        engine
                            .requestLocationAuthorizationFromUser()
                    } label: {
                        Text("授權定位")
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity,
                                   minHeight: 50)
                    }
                    .foregroundStyle(PedNativeTheme.ink)
                    .pedNativeCapsule(fill: PedNativeTheme.well)
                    .accessibilityHint(
                        "請求定位授權，供已開啟的前方車路"
                        + "或自動步速使用；授權前輔助功能"
                        + "降級、核心偵測照常")
                }
                if engine.authorizationNeedsMotionRequest {
                    Button {
                        engine.requestMotionAuthorizationFromUser()
                    } label: {
                        Text("授權步態")
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity,
                                   minHeight: 50)
                    }
                    .foregroundStyle(PedNativeTheme.ink)
                    .pedNativeCapsule(fill: PedNativeTheme.well)
                    .accessibilityHint(
                        "請求步態感測授權，供自動步速量測")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - PiP 視訊預覽開關（原生層，不進 WebUI/熱更新包）

    /// PiP 開關綁定走引擎 setPiPEnabled 方法（不直接綁
    /// $engine.pipEnabled，避免 @MainActor 隔離警告；引擎
    /// 內部持久化 + 立即武裝/解除）。
    private var pipEnabledBinding: Binding<Bool> {
        Binding(get: { engine.pipEnabled },
                set: { engine.setPiPEnabled($0) })
    }

    /// PiP 開關列：統一控制 sheet、備援/
    /// 遮罩明細共用同一綁定（engine 單一真相，預設關）。
    /// 文案誠實：開啟後切背景嘗試浮起視訊預覽窗（不保證）、
    /// 浮起且多工相機啟用成功時相機與偵測繼續、警告橫幅
    /// 顯示於浮窗，聲震依通道開關/靜音/可用性；收起浮窗
    /// 即暫停偵測；不支援多工相機或啟用失敗時降級暫停
    /// （entitlement 單一真相 PiPCapabilityState.
    /// canonicalText：runtime 讀回為準，profile 是否含
    /// multitasking-camera-access 為 unknown 待簽名
    /// profile 確認、不宣稱須含或不需，本專案不附
    /// entitlements 檔，缺失只降級 PiP 暫停、不
    /// crash）；開關
    /// 持久化保存、鎖屏可能續跑、sheet 開啟切背景先關
    /// 面板、audio/voip
    /// 背景模式用途、耗電/發熱與 voip 自用側載審核風險
    /// 一併揭露。字體跟隨動態字體，
    /// Toggle 觸控目標 >=44pt。
    private func pipToggleRow(foldDisclosure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: pipEnabledBinding) {
                Text("PiP 視訊預覽浮窗（背景偵測）")
                    .font(.headline)
                    .foregroundStyle(PedNativeTheme.ink)
            }
            .tint(PedNativeTheme.buttonTheme)
            .frame(minHeight: 44)
            .accessibilityHint(engine.pipEnabled
                ? "關閉後解除武裝並收起浮窗（收起完成前 anchor 暫留畫面）；背景或鎖屏續跑中關閉即暫停偵測，之後切背景或鎖屏偵測暫停且無浮窗。關閉狀態會保存"
                : "開啟後（偵測運行中開啟時多工相機延至下次啟動偵測前啟用、本輪切背景暫停）切背景會嘗試浮起視訊預覽窗，不保證浮起；浮起且多工相機啟用成功時相機與偵測繼續、浮窗顯示警告橫幅，聲震依通道開關、靜音與可用性。收起浮窗即暫停偵測；裝置不支援多工相機或多工相機啟用失敗時降級暫停。\(PiPCapabilityState.canonicalText)缺失只降級 PiP 暫停、不 crash。多工相機啟用成功時鎖屏也可能繼續相機與偵測。切背景前先關閉設定或 PiP 面板。開關會保存，下次開啟 App 仍保持開啟。背景續跑靠 voip 背景模式保活，警告音靠 audio 背景模式，長時間可能增加耗電與發熱，未真機量測")
            // 狀態文案單一真相 = engine.pipStatusText，
            // UI 不另造（phase 變化即時反映，failed 明示
            // 未能浮起、armed 只稱嘗試浮起）。
            Text(engine.pipStatusText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(engine.pipPhase == .failed
                    && engine.pipEnabled
                    ? PedNativeTheme.danger
                    : PedNativeTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
            longDisclosure(fold: foldDisclosure) {
            Text("開啟後：偵測中切到背景，PiP 嘗試浮起視訊預覽窗（不保證浮起）；浮起且多工相機啟用成功時相機與偵測才繼續在背景運行，浮窗內顯示相機預覽與警告橫幅，警告聲震依聲音/震動開關、靜音與通道可用性（關閉或不可用的通道不會有警告）。多工相機啟用成功時鎖屏也可能繼續相機、偵測與浮窗（耗電較高）；不需要時請停止偵測或關閉本開關。收起浮窗（滑掉/關閉）即暫停偵測、不再保護你；裝置不支援多工相機、浮窗未能浮起或被系統收起時，降級暫停偵測並誠實提示，回 App 須手動重新啟動鏡頭。Entitlement 條件：\(PiPCapabilityState.canonicalText)本專案不附 entitlements 檔，缺失只降級 PiP 暫停、不 crash；裝置不支援多工相機或多工相機啟用失敗時，切背景或鎖屏降級暫停（浮窗至多顯示暫停卡片）。切背景或鎖屏前請先關閉設定 sheet 與本 PiP 面板：面板開啟時浮窗可能無法浮起，偵測可能降級暫停且無浮窗提示。持久化：本開關會保存（首次預設關），下次開啟 App 仍保持你上次的開/關，開啟狀態下啟動偵測即嘗試武裝。偵測運行中切換不即時切換多工相機旗標（避免串流凍結）：開啟延至下次啟動偵測前啟用、本輪切背景暫停；關閉立即解除武裝收窗、旗標延至停止後停用（收起完成前 anchor 暫留畫面；背景或鎖屏續跑中關閉即暫停偵測）。背景模式用途：audio 供背景/浮窗期間警告音與暫停提示音播放（非錄音、非音樂播放，即使 PiP 關閉仍宣告）；voip 供浮窗與背景續跑保活（非通話）。耗電揭露：背景相機+推論續跑靠 voip 背景模式保活，長時間浮窗明顯增加耗電/發熱，尚未真機量測；不需要時請關閉。審核風險：非通話 App 宣告 voip 上架審核高風險（Guideline 2.5.4），本功能前提是自用側載，上架版須移除 voip 並停用浮窗。")
                .font(.footnote)
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// ARKit 牆面實驗模式開關（原生層，預設關）：開啟後
    /// 下次啟動偵測改 ARSession 持有鏡頭，YOLO/深度/PiP
    /// 暫停；<1.5m 警告。未找到平面不代表無牆。
    /// 深度模型切換（原生層）：YOLO26n-depth（預設、
    /// metric）、DepthAnythingV2 與 DA3-Small（相對深度
    /// 地面錨定、永遠降級）並存，舊模型不刪。生效時機
    /// 全 App 一致：閒置切換立即重載，偵測中切換待停止
    /// 後生效（停止時重載）。Picker 選的是所選後端，
    /// 實際後端另行明示，兩者不同時不冒充已生效。
    /// 清除已存設定會把所選重置為 YOLO26n-depth。
    private func depthBackendRow(foldDisclosure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("深度模型")
                .font(.headline)
                .foregroundStyle(PedNativeTheme.ink)
            Picker("深度模型", selection: Binding(
                get: { engine.depthBackend },
                set: { engine.depthBackend = $0 })) {
                ForEach(DepthEstimator.Backend.allCases,
                        id: \.self) { backend in
                    Text(backend.pickerShortName).tag(backend)
                }
            }
            .pickerStyle(.segmented)
            .frame(minHeight: 44)
            .accessibilityHint(engine.isRunning
                ? "偵測中切換待停止後生效（停止時重載）；\(depthBackendStatusLabel)"
                : "閒置切換立即重載；\(depthBackendStatusLabel)")
            Text(depthBackendStatusLabel
                 + (engine.depthReady ? "" : "，尚未就緒"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PedNativeTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
            longDisclosure(fold: foldDisclosure) {
            Text(depthBackendDescription)
                .font(.footnote)
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 深度後端說明文案（三路 switch，新增後端漏寫會
    /// 編譯失敗）：相對後端明示非公尺校準、距離僅供
    /// 參考；生效時機三路共用同一句，不各寫一份。
    private var depthBackendDescription: String {
        let timing = "閒置切換立即重載，偵測中切換待停止後生效（停止時重載）；切換不刪舊模型，隨時切回。本選擇會保存，下次開啟 App 仍保持；清除已存設定會重置為 YOLO26n-depth。"
        switch engine.depthBackend {
        case .yolo26Depth:
            return "YOLO26n-depth：metric 公尺深度（預設）、ANE 推論，深度尺度可捲尺校準。\(timing)"
        case .depthAnythingV2:
            return "DepthAnythingV2：ANE 推論；相對深度經地面幾何錨定轉距離，非公尺校準、永遠降級，距離僅供參考，深度尺度倍率不適用；錨定失敗時誠實無深度。\(timing)"
        case .depthAnythingV3Small:
            return "DA3-Small：ANE 推論；相對深度（inverse depth，越大越近）經地面幾何錨定轉距離，非公尺校準、永遠降級，距離僅供參考，深度尺度倍率不適用；錨定失敗時誠實無深度。\(timing)"
        case .depthPro2B:
            return "DepthPro2-B：ANE 推論；公制 inverse depth，以相機焦距換算公尺；焦距/尺度未捲尺校準前距離僅供參考。\(timing)"
        case .depthPro2S:
            return "DepthPro2-S：官方 w4 時間窗、640×360、官方 GPU 匯出故例外以 GPU 推論（其餘深度模型走 ANE、偵測走 GPU），實際幀率受推論耗時封頂；公制 inverse depth 以焦距換算公尺，未捲尺校準前距離僅供參考。\(timing)"
        }
    }

    private func arWallToggleRow(foldDisclosure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { engine.arWallEnabled },
                                 set: { engine.arWallEnabled = $0 })) {
                Text("ARKit 牆面偵測（實驗）")
                    .font(.headline)
                    .foregroundStyle(PedNativeTheme.ink)
            }
            .tint(PedNativeTheme.buttonTheme)
            .frame(minHeight: 44)
            .accessibilityHint(engine.arWallEnabled
                ? "關閉後下次啟動偵測恢復 YOLO 與深度偵測"
                : "開啟後下次啟動偵測改由 ARKit 接管鏡頭偵測牆面，YOLO、深度與 PiP 同時暫停")
            longDisclosure(fold: foldDisclosure) {
            Text(engine.arWallEnabled
                 ? "下次啟動偵測生效：ARKit 接管鏡頭偵測前方牆面，<1.5 公尺警告；YOLO/深度/PiP 同時暫停。素面白牆/玻璃可能找不到平面，未找到不代表無牆。本開關預設關、狀態會保存，下次開啟 App 仍保持開啟；清除已存設定會重置為關。"
                 : "關閉：維持 YOLO+深度偵測，不偵測牆面。本開關狀態會保存（首次預設關）；清除已存設定會重置為關。")
                .font(.footnote)
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            }
            Text(engine.arWallStatusText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PedNativeTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 自動步速開關（原生層，預設關、狀態保存）：GPS＋步態
    /// 融合量測步速，警告只提前不延後；本功能只取速度在
    /// 本機算、不上傳座標——但前方車路開啟時座標會由該
    /// 功能送出，文案依 roadAheadEnabled 分流明示，不讓
    /// 「不上傳」與車路開啟狀態衝突（第22項）。
    private var autoSpeedDescription: String {
        switch (engine.autoSpeedEnabled,
                engine.roadAheadEnabled) {
        case (true, true):
            return "偵測期間用定位速度（GPS）與步態感測估計步速調整警告時機，訊號不足退回設定步速；自動步速本身只取速度數值在本機計算、不上傳座標，但前方車路目前開啟，偵測期間座標會依下方說明反覆送至 Overpass 伺服器，關閉自動步速不會停止該送出。停止偵測即停止自動步速定位。本開關預設關、狀態會保存，下次開啟 App 仍保持開啟，啟動偵測即定位；清除已存設定會重置為關。"
        case (true, false):
            return "偵測期間用定位速度（GPS）與步態感測估計步速調整警告時機，訊號不足退回設定步速；只取速度數值在本機計算，不儲存、不上傳位置或軌跡（前方車路關閉時；若之後開啟前方車路，座標將依其說明送至 Overpass 伺服器）。停止偵測即停止自動步速定位。本開關預設關、狀態會保存，下次開啟 App 仍保持開啟，啟動偵測即定位；清除已存設定會重置為關。"
        case (false, true):
            return "關閉：使用設定步行速度，自動步速不定位；但前方車路開啟中，仍會定位並把座標送至 Overpass 伺服器（見下方說明），關閉自動步速不影響它。本開關狀態會保存（首次預設關）；清除已存設定會重置為關。"
        case (false, false):
            return "關閉：使用設定步行速度，不因自動步速請求定位權限（開啟前方車路時另依其說明定位並送座標）。本開關狀態會保存（首次預設關）；清除已存設定會重置為關。"
        }
    }

    /// 自動步速狀態文案：冷啟動/未偵測且授權引導存在
    /// 時，不沿用「偵測啟動後量測」假宣稱（授權未過
    /// 量測不會啟動），改由 guidance 推導明示暫用
    /// 設定步速；其餘沿用引擎 speedStatusText 單一
    /// 真相。引導按鈕在 authorizationGuidanceView，
    /// 自動步速不再無設定入口。
    private var autoSpeedStatusText: String {
        if engine.autoSpeedEnabled, !engine.isRunning,
           engine.authorizationGuidanceText != nil {
            return "自動步速：已開啟但授權未完成（見授權引導），"
                + "量測未啟動，暫用設定步速"
        }
        return engine.speedStatusText
    }

    private func autoSpeedToggleRow(foldDisclosure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { engine.autoSpeedEnabled },
                                 set: { engine.autoSpeedEnabled = $0 })) {
                Text("自動步速（GPS＋步態）")
                    .font(.headline)
                    .foregroundStyle(PedNativeTheme.ink)
            }
            .tint(PedNativeTheme.buttonTheme)
            .frame(minHeight: 44)
            .accessibilityHint(autoSpeedDescription)
            longDisclosure(fold: foldDisclosure) {
            Text(autoSpeedDescription)
                .font(.footnote)
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            }
            Text(autoSpeedStatusText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PedNativeTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 前方車路狀態文案（單一推導，開關列/pill/sheet
    /// VO 共用）：由開關 + 是否偵測中 + service 狀態推導，
    /// 不直接顯示 roadAheadState.statusText——service 只在
    /// 偵測中運行，idle/停止後其 status 恆為 off，舊法
    /// 開關開著卻顯示「前方車路：關閉」自相矛盾（第23項）。
    /// 開關關：一律關閉文案（不沿用殘留 service 狀態）；
    /// 開關開未偵測：明示已開啟但尚未查詢/送座標；
    /// 開關開偵測中：service 狀態為準，off 過渡期（剛開啟
    /// 尚未 emit）稱啟動中，不稱關閉。
    private var roadAheadStatusText: String {
        guard engine.roadAheadEnabled else {
            return "前方車路：關閉（不查詢地圖、不送座標，"
                + "雷達顯示維持 6 公尺）"
        }
        // 授權問題優先（第21項前半）：未偵測亦明示
        // 拒絕/受限/精確關閉與設定引導，不被
        // 「已開啟，尚未偵測」遮住。
        if engine.roadAheadState.authorizationIssue != nil {
            return engine.roadAheadState.statusText
        }
        guard engine.isRunning else {
            return "前方車路：已開啟，尚未偵測"
                + "（目前不查詢、不送座標，雷達顯示維持 6 公尺；"
                + "開始偵測後才定位並查詢地圖）"
        }
        if engine.roadAheadState.status == "off" {
            return "前方車路：已開啟，啟動中…"
                + "（雷達顯示維持 6 公尺）"
        }
        // 新鮮度把關（第23項後半）：錨點過期不沿用舊
        // statusText 冒充即時，顯示擴大到 10m 附偵測
        // 上限 6m 說明（RoadAhead.State.accessibilityText）；
        // 精確 noRoad 等膠囊不可見狀態設定列/pill 仍顯示
        // 原文案（未提示不代表無路口），故 nil 時退回。
        return engine.roadAheadState.accessibilityText(
            isRunning: true,
            nowUptime: ProcessInfo.processInfo.systemUptime)
            ?? engine.roadAheadState.statusText
    }

    /// 備援/遮罩橫幅 VO 後綴：WebUI 不可用時原生橫幅是
    /// 唯一狀態來源，車路狀態一併讀出（開關關/未偵測
    /// 不加噪音；文案同 roadAheadStatusText 單一推導）。
    private var roadAccessibilitySuffix: String {
        guard engine.roadAheadEnabled, engine.isRunning
        else { return "" }
        return "。" + roadAheadStatusText
    }

    /// 前方車路開關（原生層，預設關）：Overpass 線上查
    /// 周圍30m車行道路，前方有車路時雷達顯示擴大到10m（僅地圖層，偵測上限仍6m）。偵測中
    /// 切換即時生效：引擎 didSet 同步 start/stop service
    /// （關閉即取消查詢、清快取、快照下一幀回 off/6m），
    /// 不需停止偵測；idle 開啟只保存+請求授權，開始偵測
    /// 才查詢。狀態文案緊跟開關（roadAheadStatusText），
    /// 隱私揭露在其後，不把狀態埋到長文案下方。
    private func roadAheadToggleRow(foldDisclosure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { engine.roadAheadEnabled },
                                 set: { engine.roadAheadEnabled = $0 })) {
                Text("前方車路（地圖）")
                    .font(.headline)
                    .foregroundStyle(PedNativeTheme.ink)
            }
            .tint(PedNativeTheme.buttonTheme)
            .frame(minHeight: 44)
            .accessibilityHint(engine.roadAheadEnabled ? "目前開啟；關閉後立即停止查詢並清除快取，不再送出座標，雷達顯示維持 6 公尺，障礙偵測上限仍為 6 公尺。" : "僅地圖提示：雷達顯示擴大至 10 公尺時障礙偵測上限仍為 6 公尺，6 到 10 公尺未偵測。開啟後偵測期間會反覆查詢（移動時約每 9–15 公尺或數秒至十餘秒一次，靜止較少）：查詢座標四捨五入到小數 5 位（約 1.1 公尺），移動中可能沿行進方向前移最多 10 公尺，送至 Overpass 伺服器（主站 overpass-api.de 或備援站 z/lz4.overpass-api.de、overpass.private.coffee、ovp.dresel.systems（亞洲區，座標與 IP 可能保留 14 天），資料來自 OpenStreetMap），不附帳號或裝置 ID、不送也不保存 cookie。伺服器會看到你的 IP 位址與 User-Agent（PedestrianAlert/〈App 版號〉 (personal)，只含 App 名稱與版號），並可能依其政策記錄查詢座標與時間；多次查詢的記錄可拼出約略移動軌跡，App 無法控制該記錄。座標與地圖快取僅保留於記憶體，App 不在本機儲存座標歷史，關閉本開關或停止偵測即停止查詢並清除座標與快取；車路診斷僅保留於記憶體、不落盤，其他診斷 log 本機保留 7 天，可於診斷面板清除。本開關預設關、狀態會保存，下次開啟 App 仍保持，啟動偵測即依開關定位並查詢，不會每次再問；清除已存設定會重置為關。")
            Text(roadAheadStatusText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PedNativeTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.updatesFrequently)
            longDisclosure(fold: foldDisclosure) {
            Text(engine.roadAheadEnabled
                 ? "偵測期間線上查詢周圍 \(Int(engine.hotParameters.roadQueryRadiusM.rounded())) 公尺機車可走的車行道路（高速公路、機車禁行路段與行人專用道不顯示），正前方有車路時雷達顯示範圍擴大到 10 公尺，僅多畫地圖車路淡化層，障礙偵測上限仍為 6 公尺，6–10 公尺未偵測、留空不代表安全；沒有車路顯示維持 6 公尺。偵測期間會反覆查詢（移動時約每 9–15 公尺或數秒至十餘秒一次，靜止較少）：查詢座標四捨五入到小數 5 位（約 1.1 公尺），移動中可能沿行進方向前移最多 10 公尺，送至 Overpass 伺服器（主站 overpass-api.de 或備援站 z/lz4.overpass-api.de、overpass.private.coffee、ovp.dresel.systems（亞洲區，座標與 IP 可能保留 14 天），資料來自 OpenStreetMap），不附帳號或裝置 ID、不送也不保存 cookie。伺服器會看到你的 IP 位址與 User-Agent（PedestrianAlert/〈App 版號〉 (personal)，只含 App 名稱與版號），並可能依其政策記錄查詢座標與時間；多次查詢的記錄可拼出約略移動軌跡，App 無法控制該記錄。座標與地圖快取僅保留於記憶體，App 不在本機儲存座標歷史，關閉本開關或停止偵測即停止查詢並清除座標與快取；車路診斷僅保留於記憶體、不落盤，其他診斷 log 本機保留 7 天，可於診斷面板清除。本開關預設關、狀態會保存，下次開啟 App 仍保持，啟動偵測即依開關定位並查詢，不會每次再問；清除已存設定會重置為關。未提示不代表無路口。© OpenStreetMap contributors"
                 : "目前關閉：不查詢地圖、不送座標，雷達顯示維持 6 公尺，障礙偵測上限 6 公尺。未偵測時開啟會請求定位授權；偵測中開啟不會跳授權框打斷偵測，待停止偵測後才請求，在此之前道路層維持 6 公尺。授權後查詢周圍 \(Int(engine.hotParameters.roadQueryRadiusM.rounded())) 公尺機車可走的車行道路（高速公路、機車禁行路段與行人專用道不顯示）。偵測期間會反覆查詢（移動時約每 9–15 公尺或數秒至十餘秒一次，靜止較少）：查詢座標四捨五入到小數 5 位（約 1.1 公尺），移動中可能沿行進方向前移最多 10 公尺，送至 Overpass 伺服器（主站 overpass-api.de 或備援站 z/lz4.overpass-api.de、overpass.private.coffee、ovp.dresel.systems（亞洲區，座標與 IP 可能保留 14 天），資料來自 OpenStreetMap），不附帳號或裝置 ID、不送也不保存 cookie。伺服器會看到你的 IP 位址與 User-Agent（PedestrianAlert/〈App 版號〉 (personal)，只含 App 名稱與版號），並可能依其政策記錄查詢座標與時間；多次查詢的記錄可拼出約略移動軌跡，App 無法控制該記錄。座標與地圖快取僅保留於記憶體，App 不在本機儲存座標歷史，關閉本開關或停止偵測即停止查詢並清除座標與快取；車路診斷僅保留於記憶體、不落盤，其他診斷 log 本機保留 7 天，可於診斷面板清除。本開關預設關、狀態會保存，下次開啟 App 仍保持，啟動偵測即依開關定位並查詢，不會每次再問；清除已存設定會重置為關。")
                .font(.footnote)
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 車路短徽章（語意批）：由結構化欄位推導，不解析
    /// statusText 字串。降級一律帶 ⚠ 與原因短詞（顏色
    /// 只輔助、不只靠顏色）；正常只寫查詢中/已查詢，
    /// 絕不寫正常/安全（未提示不代表無路口）。純函式
    /// 供 pill 與新版設定列共用同一推導。優先序：授權
    /// （可行動）> 錨點過期（其餘欄位皆舊值，不沿用
    /// 冒充即時）> 狀態降級 > 資料不完整 > 查詢中/
    /// 已查詢；未知 status fail-closed 稱等待中⚠，
    /// 不假稱已查詢。
    struct RoadAheadBadge: Equatable {
        let text: String
        let isDegraded: Bool
    }

    static func roadAheadBadge(
        enabled: Bool, isRunning: Bool,
        state: RoadAhead.State,
        nowUptime: TimeInterval) -> RoadAheadBadge {
        guard enabled else {
            return RoadAheadBadge(text: "關", isDegraded: false)
        }
        if state.authorizationIssue != nil {
            return RoadAheadBadge(text: "開·未授權⚠",
                                  isDegraded: true)
        }
        guard isRunning else {
            return RoadAheadBadge(text: "開·尚未偵測",
                                  isDegraded: false)
        }
        if state.status != "off",
           nowUptime - state.updatedUptime
               > RoadAhead.Parameters.freshnessWindowS {
            return RoadAheadBadge(text: "開·資料過期⚠",
                                  isDegraded: true)
        }
        switch state.status {
        case "poorGPS":
            return RoadAheadBadge(text: "開·定位不佳⚠",
                                  isDegraded: true)
        case "headingUnknown":
            return RoadAheadBadge(text: "開·朝向未知⚠",
                                  isDegraded: true)
        case "waiting", "off":
            // off = 剛開啟 service 尚未 emit 的過渡期，
            // 與 waiting 同稱等待中，不假稱查詢中。
            return RoadAheadBadge(text: "開·等待中⚠",
                                  isDegraded: true)
        case "error":
            return RoadAheadBadge(text: "開·查詢失敗⚠",
                                  isDegraded: true)
        case "ok", "onRoad", "sideRoad", "noRoad":
            break
        default:
            return RoadAheadBadge(text: "開·等待中⚠",
                                  isDegraded: true)
        }
        if state.cacheIncomplete
            || state.queryPhase == "degradedWayOnly" {
            return RoadAheadBadge(text: "開·資料不完整⚠",
                                  isDegraded: true)
        }
        return RoadAheadBadge(
            text: state.queryPhase == "querying"
                ? "開·查詢中" : "開·已查詢",
            isDegraded: false)
    }

    /// pill 當下徽章（推導輸入皆即時讀 engine，不存副本）。
    private var roadAheadPillBadge: RoadAheadBadge {
        Self.roadAheadBadge(
            enabled: engine.roadAheadEnabled,
            isRunning: engine.isRunning,
            state: engine.roadAheadState,
            nowUptime: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: - 合併控制 pill（UI 改版共識）

    /// 常駐控制 pill 顯示條件：idle＋偵測中皆顯示
    /// （PiP 開關進設定主畫面不放、主畫面入口在此），
    /// 備援/遮罩不顯示（那些畫面已有開關列）；Web
    /// 設定開啟時不隱藏，與 sheetStopPill 組隊疊在
    /// Web sheet 上——JS 凍結時關車路/PiP 各 2 tap
    /// （pill → 原生控制 sheet 開關），不需停偵測。
    /// 原生控制 sheet 開啟時隱藏（模態已在上）。
    private var showControlPill: Bool {
        scenePhase == .active && !webUILoadFailed
            && !sceneCoverVisible && activeSheet == nil
    }

    /// 降級關鍵項短詞（pill 段用，依嚴重度排序）：
    /// 雙通道關/凍結/過期/未授權等關鍵項不可被
    /// 「降級N項」吞掉——pill 顯示計數＋關鍵短詞，
    /// sheet 全清單、VO 全文同源（degradedReasons
    /// 去重清單，pill/sheet 同數）。
    private var degradedKeyShorts: [String] {
        let rules: [(String, [String])] = [
            ("雙通道關", ["聲音與震動皆已關閉"]),
            ("凍結", ["凍結"]),
            ("過期", ["過期", "未更新"]),
            ("未授權", ["未授權"]),
            ("傾角暫停", ["傾角不在"]),
            ("未就緒", ["尚未就緒", "未就緒", "尚未驗證",
                        "未驗證", "尚未載入"]),
            ("盲區", ["盲區"]),
            ("靜音中", ["靜音中"]),
            ("聲音關", ["警告聲音已關閉", "警告聲音不可用"]),
            ("震動關", ["震動已關閉", "震動不可用"]),
            ("深度關閉", ["深度輔助已關閉"]),
            ("過熱降速", ["過熱"]),
            ("辨識過慢", ["辨識速度過慢"]),
            ("相對深度", ["相對深度"]),
            ("未校準", ["未捲尺校準", "未校準"]),
            ("尚未開始", ["尚未開始偵測"]),
        ]
        return rules.compactMap { short, needles in
            degradedReasons.contains { reason in
                needles.contains { reason.contains($0) }
            } ? short : nil
        }
    }

    /// pill 段組裝（優先序：onRoad > 降級（雙通道
    /// 關/凍結在短詞首位）> 車路降級 > idle 持久
    /// 開關 > PiP；寬度不足先丟低價值段——PiP 段
    /// 先丟、idle 開關次之，不縮安全文字、不截斷
    /// 安全文案尾端）。消費引擎單一真相：
    /// roadPillText/pipDisplayState＋roadAheadBadge
    /// 細粒度短詞，不自算 pipPillText。
    private struct PillParts {
        var onRoad = false
        var degradedFull: String?
        var degradedMid: String?
        var road: String?
        var idleSwitches: [String] = []
        var pip: String?
        var hasAbnormal: Bool {
            onRoad || degradedFull != nil
                || road != nil || pip != nil
        }
        var fullSegments: [String] {
            var out: [String] = []
            if onRoad { out.append("⚠ 車路在車道") }
            if let degradedFull { out.append(degradedFull) }
            if let road { out.append(road) }
            out += idleSwitches
            if let pip { out.append(pip) }
            return out
        }
    }

    private var pillParts: PillParts {
        var parts = PillParts()
        let road = engine.roadPillText
        parts.onRoad = engine.roadAheadEnabled
            && engine.isRunning && road.level == .unsafe
        if !degradedReasons.isEmpty {
            let shorts = degradedKeyShorts
            var full = "⚠ 降級\(degradedReasons.count)項"
            if !shorts.isEmpty {
                // 全文級顯示至多 6 個嚴重度短詞（不只
                // prefix(4)），其餘以「等N」計數揭露，
                // 全文在 sheet/VO 同源。
                full += "·" + shorts.prefix(6)
                    .joined(separator: "·")
                if shorts.count > 6 {
                    full += "等\(shorts.count - 6)"
                }
            }
            parts.degradedFull = full
            parts.degradedMid =
                "⚠ 降級\(degradedReasons.count)項"
                + (shorts.first.map { "·\($0)" } ?? "")
        }
        // 車路段本地守衛（Q5 單一推導未含 incomplete
        // 時）：badge 降級或 incompleteRelevant/
        // cacheIncomplete/degradedWayOnly 任一成立即
        // 露段；有 ⚠ 必有原因詞，永不出現
        // 「⚠ 已查詢/查詢中」。
        let badge = roadAheadPillBadge
        let roadState = engine.roadAheadState
        let incomplete = roadState.incompleteRelevant
            || roadState.cacheIncomplete
            || roadState.queryPhase == "degradedWayOnly"
        if !parts.onRoad, engine.roadAheadEnabled,
           engine.isRunning
               || roadState.authorizationIssue != nil,
           road.level == .degraded || badge.isDegraded
               || incomplete {
            var short = badge.text
                .replacingOccurrences(of: "開·", with: "")
                .replacingOccurrences(of: "⚠", with: "")
            if incomplete
                || ["已查詢", "查詢中", ""].contains(short) {
                short = "資料不完整"
            }
            parts.road = "⚠ 車路\(short)"
        }
        // idle 持久開關主畫面可見狀態：已開者露段
        // （資訊段不帶 ⚠，不冒充異常、也不給綠）。
        if !engine.isRunning {
            if engine.roadAheadEnabled, parts.road == nil {
                parts.idleSwitches.append("車路開")
            }
            if engine.pipEnabled,
               engine.pipPhase != .failed {
                parts.idleSwitches.append("PiP開")
            }
            if engine.autoSpeedEnabled {
                parts.idleSwitches.append("自動步速開")
            }
            if engine.arWallEnabled {
                parts.idleSwitches.append("AR牆面開")
            }
        }
        let pip = engine.pipDisplayState
        let pipAbnormal = pip.kind == .degraded
            || pip.kind == .unsafe
        let pipRelevant = engine.isRunning
            || engine.pipPhase == .failed
            || engine.pipPhase == .dismissed
            || engine.pipPhase == .active
        // PiP 段與 anchor chip 不同時消失：chip 被
        // sheet/遮罩壓制（pipChipSuppressed）時段
        // 必須露，關 PiP 恆在 2 tap 內（pill→sheet
        // 開關）；chip 可見時不重複，唯 failed 永遠
        // 露段（主畫面可見）。
        if pipAbnormal, pipRelevant,
           !showPiPAnchor || pipChipSuppressed
               || engine.pipPhase == .failed {
            parts.pip = "⚠ " + pip.pillText
        }
        return parts
    }

    /// pill 嚴重度：onRoad/雙通道關/凍結/PiP 浮窗中
    /// 已暫停 = 紅；任一異常段 = 琥珀；只有 idle
    /// 開關資訊段或無段 = 正常。顏色取最嚴重＋⚠
    /// 原因詞，不只靠顏色。
    private var controlPillSeverity: Int {
        if dualChannelOff || stateStale
            || engine.roadPillText.level == .unsafe
            || engine.pipDisplayState.kind == .unsafe {
            return 2
        }
        return pillParts.hasAbnormal ? 1 : 0
    }

    /// pill 文案依可用寬分級（avail = 按鈕可用寬，
    /// 已扣 chip/預覽讓位）：≥220 全文、150–220
    /// 計數＋第一關鍵詞（丟 PiP/idle 段）、<150
    /// 緊湊「⚠N項›/⚠車路›」。段含「控制」入口
    /// 語意；VO 全文真相不隨分級縮減，段數變化不
    /// 移除按鈕本體、焦點不丟失。
    private func controlPillText(avail: CGFloat) -> String {
        let parts = pillParts
        if avail >= 220 {
            let segments = parts.fullSegments
            return segments.isEmpty
                ? "⚙ 控制"
                : segments.joined(separator: " ")
                    + " ⚙控制"
        }
        if avail >= 150 {
            var segments: [String] = []
            if parts.onRoad {
                segments.append("⚠ 車路在車道")
            }
            if let degradedMid = parts.degradedMid {
                segments.append(degradedMid)
            }
            if let road = parts.road {
                segments.append(road)
            }
            if segments.isEmpty {
                segments = Array(parts.idleSwitches.prefix(2))
                if segments.isEmpty, let pip = parts.pip {
                    segments = [pip]
                }
            }
            return segments.isEmpty
                ? "⚙ 控制"
                : segments.joined(separator: " ")
                    + " ⚙控制"
        }
        if parts.onRoad { return "⚠車路›" }
        if parts.degradedFull != nil {
            return "⚠\(degradedReasons.count)項›"
        }
        if parts.road != nil { return "⚠車路›" }
        if parts.pip != nil { return "⚠PiP›" }
        return "⚙控制›"
    }

    /// VO 全真相：可見降級全部原因（與 sheet 同源
    /// 同數，不隨視覺分級縮減）＋定案不顯示五項的
    /// VO 短句（視覺不列、VO 不可全刪，幾何除外）
    /// ＋roadPillText.fullText＋pipStatusText＋idle
    /// 持久開關＋sheet 意圖。
    private var controlPillAccessibilityLabel: String {
        var shorts = engine.voiceOverHiddenShortSentences
        // publish 前 instant 空窗：音量0 替身已不進
        // 顯示，VO 短句仍須在（engine 本體未含時補）。
        if let specific = engine.soundDegradationReason,
           HiddenDegradedDisplay.visibleText(specific).isEmpty,
           !shorts.contains(where: { $0.contains("音量為0") }) {
            shorts.insert(
                "音量為0，警告聲聽不到，請調高音量", at: 0)
        }
        let degraded = degradedReasons.isEmpty
            ? (shorts.isEmpty
                ? "目前無降級原因（不代表前方安全）"
                : shorts.joined(separator: "。"))
            : "降級原因全部 \(degradedReasons.count) 項："
                + degradedReasons.joined(separator: "；")
                + (shorts.isEmpty ? ""
                    : "。" + shorts.joined(separator: "。"))
        var label = "原生控制。\(degraded)。"
            + engine.roadPillText.fullText + "。"
            + engine.pipStatusText
        if !engine.isRunning {
            label += "。持久開關：前方車路"
                + (engine.roadAheadEnabled ? "開" : "關")
                + "、PiP"
                + (engine.pipEnabled ? "開" : "關")
                + "、自動步速"
                + (engine.autoSpeedEnabled ? "開" : "關")
                + "、AR 牆面"
                + (engine.arWallEnabled ? "開" : "關")
        }
        if let intent = sheetIntentBeforeInterrupt {
            label += "。先前\(intent)因切出前景已關閉，"
                + "未自動重開，點按可重新開啟"
        }
        return label
    }

    /// 控制 pill 本體：頂部 pill 列（safe+8，列高
    /// 由字級封頂＋lineLimit 2 決定，實測高經
    /// onGeometryChange 回報注入 Web --chrome-h，
    /// 不靠 fallback 公式猜）；左避 anchor chip、右避
    /// 擴張預覽，maxWidth=max(52, avail) 無 96
    /// 地板——320 寬不壓預覽、chip+preview+pill
    /// 不重疊、觸控不互偷（chip 不攔觸控、預覽
    /// × 在預覽區內）。
    private var controlPill: some View {
        GeometryReader { geo in
            let chipW = showPiPAnchor
                ? pipChipFrameWidth + 18 : 0
            let previewVisible = engine.isRunning
                && engine.previewOn
                && !engine.webSettingsOpen
                && activeSheet == nil
            let previewW = previewVisible
                ? PreviewOverlay.size(
                    containerWidth: geo.size.width,
                    containerHeight: geo.size.height,
                    compact: verticalSizeClass == .compact,
                    accessibilityText:
                        dynamicTypeSize.isAccessibilitySize
                  ).width + 20
                : 0
            let avail = geo.size.width - 24
                - chipW - previewW
            VStack {
                HStack {
                    Button {
                        sheetIntentBeforeInterrupt = nil
                        activeSheet = .control
                    } label: {
                        Text(controlPillText(avail: avail))
                            .font(.system(
                                size: min(pillFontSize, 19.5),
                                weight: .semibold))
                            .lineLimit(2)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .frame(minWidth: 44, minHeight: 44)
                            .frame(maxWidth: max(52, avail),
                                   alignment: .leading)
                    }
                    .foregroundStyle(controlPillSeverity == 2
                        ? PedNativeTheme.danger
                        : controlPillSeverity == 1
                        ? PedNativeTheme.amber
                        : PedNativeTheme.ink)
                    .pedNativeCapsule(fill:
                        PedNativeTheme.canvas)
                    .accessibilityLabel(
                        controlPillAccessibilityLabel)
                    .accessibilityHint(
                        "開啟原生控制面板，可關閉前方車路或 PiP，不需停止偵測；面板開啟期間畫面被遮，請先停下")
                    .accessibilitySortPriority(9)
                    // pill 本體實測高回報：chrome 列高 =
                    // 頂距 8＋本體高（Web body 頂部預留
                    // safe＋--chrome-h，與此列 safe+8
                    // 對齊）。DT 字級/旋轉換行/段數增減
                    // 改變本體高即觸發；差 <0.5pt 不寫
                    // state，注入改 Web 版面不回頭改變
                    // pill 高，無迴圈。pill 隱藏時本
                    // modifier 隨之移除、state 保留最後
                    // 實測值（見 measuredChromeHeight）。
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { pillHeight in
                        guard pillHeight.isFinite,
                              pillHeight > 0 else { return }
                        let chromeHeight = pillHeight + 8
                        if let measuredChromeHeight,
                           abs(chromeHeight
                               - measuredChromeHeight) < 0.5 {
                            return
                        }
                        measuredChromeHeight = chromeHeight
                    }
                    Spacer()
                }
                Spacer()
            }
            .padding(.leading, 12 + chipW)
            .padding(.top, 8)
        }
    }

    // MARK: - 統一原生控制 sheet

    /// 統一控制 sheet 順序（共識）：警語一句 → 降級
    /// 摘要全原因逐條（無降級明示、不寫安全）→ 車路
    /// 開關+狀態+授權引導 → PiP 開關+phase → 自動
    /// 步速 → 深度後端 → AR 牆 → 長揭露摺疊（各列
    /// DisclosureGroup，hint 保留後果全文）→ 診斷/
    /// 版本常駐一行 → 緊急停止 safeAreaInset 釘底
    /// 不捲動（偵測中）。底部降級框獨有資訊（降級
    /// 全清單、model/cameraAuth/capability/version、
    /// idle 開關列、診斷、深度、AR）全在此不遺失。
    /// 開關本體只在原生 sheet/原生列，不進 Web。
    private var controlSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("此面板開啟期間畫面被遮，請先停下再操作；警告聲震依聲音/震動開關、靜音與通道可用性。切到背景或鎖屏前請先關閉此面板：面板開啟時 PiP 浮窗可能無法浮起，偵測可能降級暫停且無浮窗提示。切換前方車路/PiP 即時生效、不需停止偵測。")
                        .font(.footnote)
                        .foregroundStyle(PedNativeTheme.ink2)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                    degradedSummarySection
                    Divider()
                        .background(PedNativeTheme.hairline)
                    nativeToggleSection(foldDisclosure: true)
                    Divider()
                        .background(PedNativeTheme.hairline)
                    depthBackendRow(foldDisclosure: true)
                    Divider()
                        .background(PedNativeTheme.hairline)
                    arWallToggleRow(foldDisclosure: true)
                    Divider()
                        .background(PedNativeTheme.hairline)
                    statusInfoSection
                    modelStatusSection
                    DisclosureGroup("診斷 log") {
                        webDiagnosticsPanel
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PedNativeTheme.ink2)
                    .frame(minHeight: 44)
                    Text(hot.versionIdentityText(engine: engine))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PedNativeTheme.ink2)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .textSelection(.enabled)
                }
                .padding(20)
            }
            .background { PedNativeAtmosphere() }
            .navigationTitle("原生控制")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { activeSheet = nil }
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if engine.isRunning {
                    Button {
                        lastFallbackRunTapAt = Date()
                        engine.stop()
                        activeSheet = nil
                    } label: {
                        Text("■ 緊急停止")
                            .font(.headline)
                            .frame(maxWidth: .infinity,
                                   minHeight: 54)
                    }
                    .foregroundStyle(PedNativeTheme.canvas)
                    .pedNativeCapsule(
                        fill: PedNativeTheme.danger)
                    .accessibilityLabel("緊急停止偵測")
                    .accessibilitySortPriority(10)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 8)
                    .background(PedNativeTheme.canvas)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.light)
        .tint(PedNativeTheme.buttonTheme)
        .onAppear { refreshModelStatusLines() }
        .onChange(of: engine.isRunning) { _, _ in
            refreshModelStatusLines()
        }
    }

    /// ModelStore 狀態接線（Q6）：deferredInstallStatus
    /// 待安裝、confirmStatus 確認失敗、lastSmoke-
    /// Degradation（cpuOnly 等）誠實揭露，不冒充
    /// 正常加速器（偵測 GPU／深度 ANE，DepthPro2-S
    /// 例外 GPU）確認。開啟 sheet 與偵測狀態變化時
    /// 刷新（deferredInstallStatus 掃目錄，不每幀跑）。
    private func refreshModelStatusLines() {
        var lines: [String] = []
        let deferred = ModelStore.deferredInstallStatus()
        if deferred.retained || deferred.version != nil {
            var line = "模型 \(deferred.version ?? "新版")"
                + " 待安裝"
            if deferred.detectionRunning {
                line += "（偵測中不搶運算，停止偵測後重試）"
            } else if let next = deferred.nextRetryAt,
                      next > Date() {
                line += "（退避等待中，稍後自動重試）"
            } else {
                line += "（閒置時自動重試安裝）"
            }
            if deferred.attempts > 0 {
                line += "；已嘗試 \(deferred.attempts) 次"
            }
            if let reason = deferred.lastReason {
                line += "；原因 \(reason)"
            }
            line += "。待安裝期間維持現行模型。"
            lines.append(line)
        }
        let confirm = ModelStore.confirmStatus
        if let failure = confirm.lastFailure {
            var line = "模型健康確認失敗"
            if let version = confirm.version {
                line += "（\(version)）"
            }
            line += "：\(failure)。"
                + "未確認版不宣稱健康，pending 保留"
            if confirm.retryScheduled {
                line += "，閒置重試已排程"
                    + "（已嘗試 \(confirm.retryAttempts) 次）"
            }
            line += "。"
            lines.append(line)
        }
        if let smoke = ModelStore.lastSmokeDegradation {
            lines.append("模型 smoke 降級：\(smoke)。"
                + "此為降級服役（如 cpuOnly），"
                + "不代表已通過正常加速器（GPU／ANE）確認。")
        }
        if lines.isEmpty {
            lines.append("模型安裝：無待安裝、"
                + "無確認失敗、無 smoke 降級紀錄。")
        }
        modelStatusLines = lines
    }

    private var modelStatusSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("模型下載與安裝狀態")
                .font(.headline)
                .foregroundStyle(PedNativeTheme.ink)
            ForEach(Array(modelStatusLines.enumerated()),
                    id: \.offset) { _, line in
                Text(line)
                    .font(.subheadline)
                    .foregroundStyle(PedNativeTheme.ink2)
                    .fixedSize(horizontal: false,
                               vertical: true)
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 降級摘要全原因逐條（與 pill 同源 degradedReasons
    /// 合併清單、同數）：關鍵項不被計數吞掉；無降級
    /// 明示且不寫安全；未偵測明示不會保護你。
    private var degradedSummarySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !engine.isRunning {
                Text("⚠ 尚未開始偵測，不會保護你。")
                    .font(.headline)
                    .foregroundStyle(PedNativeTheme.danger)
                    .fixedSize(horizontal: false,
                               vertical: true)
            }
            if degradedReasons.isEmpty {
                Text("目前無降級原因；這不代表前方安全，仍請自己看路。")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PedNativeTheme.amber)
                    .fixedSize(horizontal: false,
                               vertical: true)
            } else {
                Text("降級原因（全部 \(degradedReasons.count) 項）：")
                    .font(.headline)
                    .foregroundStyle(PedNativeTheme.ink)
                ForEach(Array(degradedReasons.enumerated()),
                        id: \.offset) { _, reason in
                    Text("• \(reason)")
                        .font(.subheadline)
                        .foregroundStyle(PedNativeTheme.ink)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                }
                if engine.isRunning,
                   engine.state.level == .clear {
                    Text("目前畫面狀態可能過期，不可視為安全。")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PedNativeTheme.danger)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                }
                Text("仍請自己看路。")
                    .font(.subheadline)
                    .foregroundStyle(PedNativeTheme.ink2)
            }
            if engine.isRunning, engine.pipEnabled,
               engine.pipPhase == .failed {
                Text(engine.pipStatusText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PedNativeTheme.danger)
                    .fixedSize(horizontal: false,
                               vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 原底部框獨有資訊：模型/相機權限/授權健康/
    /// 能力上限/熱更新狀態（版本身分另常駐
    /// sheet 尾行）。授權健康一行消費引擎發布的
    /// authorizationHealth（idle/冷啟動亦可見，
    /// 不只偵測中 guidance）。
    private var statusInfoSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(modelText)
            Text(cameraAuthText)
            if let healthText =
                engine.authorizationHealthText {
                Text(healthText)
            }
            Text(capabilityLimitText)
            Text(hot.statusText)
            // HotUpdateOutcome.userMessage：請更新 App/
            // 內建介面可用等可行動文案常駐顯示。
            Text(hot.outcomeUserMessage)
        }
        .font(.subheadline)
        .foregroundStyle(PedNativeTheme.ink2)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 多工相機不支援/啟用失敗（引擎公開狀態；啟用中
    /// pending 與本輪 active 未公開，chip 以
    /// pipMultitaskingCameraSupported==nil 與保守文案
    /// 表達確認中/續跑待確認，不假保證續跑，完整狀態
    /// 以 pipStatusText 為 VO 單一真相）。
    private var pipMultitaskingUnsupported: Bool {
        engine.pipMultitaskingCameraSupported == false
            || engine.pipMultitaskingEnableFailed
    }

    /// anchor chip 顯示條件：開關開且偵測中、已武裝/浮起中
    /// （source view 仍須留在階層供系統浮起視訊預覽窗/還原；
    /// 背景續跑或降級暫停皆然），或關閉開關後 disarm
    /// 非同步收尾保留期（pipAnchorRetainedAfterDisable，
    /// 至收起完成/保守上限才移除，見該旗標註解）。掛載
    /// API 維持 engine.pipAnchorView（關閉後回 placeholder，
    /// 保留期改掛擷取的真 anchor 本體）。
    private var showPiPAnchor: Bool {
        (engine.pipEnabled
            && (engine.isRunning || engine.pipArmedOrActive))
            || engine.pipArmedOrActive
            || pipAnchorRetainedAfterDisable
    }

    /// sheet/遮罩/備援開啟時 chip 視覺壓制（降 alpha 保留
    /// 階層與非零可見度供武裝，VO 隱藏不洩漏到模態外）。
    /// 關閉後保留期不壓制：chip 明示已關閉收起中，
    /// 不清空文字留空白框（收尾完成由 controller 隱藏
    /// anchor 本體使 chip 消失）。
    private var pipChipSuppressed: Bool {
        engine.webSettingsOpen || sceneCoverVisible
            || webUILoadFailed || activeSheet != nil
    }

    /// chip 短文案依 phase + 多工支援/確認中/不浮起分流
    /// （與 pipStatusText 同向不矛盾）：armed 前景當下
    /// 並未在浮起，只稱已武裝未浮起、切背景才嘗試且
    /// 不保證（不稱嘗試浮起誤導為正在浮/必浮），亦不
    /// 假保證預覽/偵測繼續——不支援只稱暫停卡片、支援
    /// 未確認稱確認中、possible=false 稱可能不浮起；
    /// idle 明示自動重試中（定期補武裝見 pipAnchorChip，
    /// 引擎有限重試耗盡不卡死在此文案）；failed/
    /// dismissed 依 isRunning 分流，不誤報已暫停。
    private var pipChipText: String {
        if pipAnchorRetainedAfterDisable, !engine.pipEnabled {
            return "PiP 已關閉·收起中\n收起完成後移除"
        }
        switch engine.pipPhase {
        case .idle:
            if pipMultitaskingUnsupported {
                return "PiP 未武裝·重試中\n多工不支援·切背景暫停"
            }
            if engine.pipMultitaskingCameraSupported == nil {
                return "PiP 未武裝·重試中\n多工確認中·可能暫停"
            }
            return "PiP 未武裝·重試中\n切背景可能無浮窗"
        case .armed:
            if engine.pipPossible == false {
                return "PiP 已武裝·可能不浮起\n未浮起將暫停偵測"
            }
            if pipMultitaskingUnsupported {
                return engine.isRunning
                    ? "PiP 已武裝·未浮起\n僅暫停卡片·偵測將暫停"
                    : "PiP 已武裝·未浮起\n偵測已暫停·僅暫停卡片"
            }
            if engine.pipMultitaskingCameraSupported == nil {
                return "PiP 已武裝·未浮起\n多工確認中·未確認將暫停"
            }
            return engine.isRunning
                ? "PiP 已武裝·未浮起\n切背景才嘗試·不保證浮起"
                : "PiP 已武裝·未浮起\n偵測已暫停"
        case .active:
            if !engine.isRunning {
                return "PiP 預覽顯示中\n偵測已暫停"
            }
            if engine.pipBackgroundContinuationActive {
                return "PiP 預覽顯示中\n背景偵測繼續中"
            }
            if pipMultitaskingUnsupported {
                return "PiP 預覽顯示中\n切背景將暫停"
            }
            if engine.pipMultitaskingCameraSupported == nil {
                return "PiP 預覽顯示中\n多工相機確認中"
            }
            return "PiP 預覽顯示中\n偵測進行中·續跑待確認"
        case .failed:
            return engine.isRunning
                ? "PiP 未能浮起\n偵測進行中·切背景暫停"
                : "PiP 未能浮起\n降級暫停·無浮窗"
        case .dismissed:
            return engine.isRunning
                ? "PiP 已收起\n偵測進行中·切背景暫停"
                : "PiP 已收起\n偵測仍暫停"
        }
    }

    private var pipAnchorChip: some View {
        VStack {
            HStack {
                PiPAnchorHost(
                    anchorView: engine.pipEnabled
                        ? engine.pipAnchorView
                        : (retainedPiPAnchorView
                           ?? engine.pipAnchorView),
                    // 壓制時清空文字只留 anchor 本體，避免
                    // 半透明文字與遮罩/備援文字重疊判讀。
                    chipText: pipChipSuppressed ? "" : pipChipText,
                    // 非關閉保留期取消 controller 收尾隱藏
                    // （failed/dismissed 資訊 chip 與下次武裝
                    // 須看得見）；保留期不取消，收尾完成
                    // 隱藏後 chip 消失、不被重繪復活。
                    unhideAnchor: !(pipAnchorRetainedAfterDisable
                        && !engine.pipEnabled),
                    accessibilityText:
                        pipAnchorRetainedAfterDisable
                            && !engine.pipEnabled
                        ? "PiP 浮窗收起中，解除武裝完成後移除；之後切背景或鎖屏偵測暫停且無浮窗"
                        : engine.pipStatusText)
                    // 寬/高封頂（88/56）收斂左上遮擋，
                    // 控制 pill 讓位此寬；AX 不侵入 hero。
                    // 壓制時整體降 alpha（見
                    // pipChipSuppressed），保留階層供武裝。
                    .frame(width: pipChipFrameWidth,
                           height: pipChipFrameHeight)
                    .onAppear {
                        // 擷取真 anchor 本體供關開關後保留期
                        // 使用（關閉後 engine 回 placeholder）；
                        // 保留期不重武裝。
                        if engine.pipEnabled {
                            retainedPiPAnchorView =
                                engine.pipAnchorView
                            engine.pipAnchorHosted()
                        }
                    }
                Spacer()
            }
            Spacer()
        }
        .padding(.leading, 10)
        // 與控制 pill/預覽同列（safe+8），左上最小
        // 指示不蓋右上預覽、不蓋底部停止鈕。
        .padding(.top, 8)
        .opacity(pipChipSuppressed ? 0.18 : 0.92)
        .allowsHitTesting(false)
        .accessibilityHidden(pipChipSuppressed)
        // anchor 重試耗盡不卡死：引擎 anchorNotReady 有限
        // 重試（約 6 秒）耗盡後 phase 停 idle、onAppear
        // 不重發、phase 不再變化，無人再補武裝。chip 在
        // 階層期間，idle＋開關開＋偵測中＋前景時每 8 秒
        // 補一次 pipAnchorHosted（引擎把關 failed/
        // dismissed/背景，重置其重試次數）；武裝成功
        // phase 離開 idle 即由 task id 變化取消。
        .task(id: pipIdleRetryKey) {
            guard engine.pipEnabled, engine.isRunning,
                  engine.pipPhase == .idle,
                  scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, engine.pipEnabled,
                      engine.isRunning,
                      engine.pipPhase == .idle,
                      scenePhase == .active else { return }
                engine.pipAnchorHosted()
            }
        }
    }

    /// idle 補武裝 task 身分：任一條件變化即重啟/取消。
    private var pipIdleRetryKey: String {
        "\(engine.pipEnabled)-\(engine.isRunning)"
            + "-\(engine.pipPhase == .idle)"
            + "-\(scenePhase == .active)"
    }

    // MARK: - 設定 sheet 緊急停止

    /// sheet 開啟且偵測中：原生停止 pill（JS 凍結時 sheet 內與
    /// 控制列的停止鈕都按不到，凍結偵測在 WebBridge 觸發備援前
    /// 仍要有停止路徑）。位置在控制列上方左側，不蓋 global
    /// banner（頂部）也不蓋控制列停止鈕；sheet 內容可捲動，
    /// pill 下方控制仍可由捲動露出。
    private var showSheetStopPill: Bool {
        engine.webSettingsOpen && engine.isRunning
            && !webUILoadFailed && !sceneCoverVisible
            && scenePhase == .active
    }

    /// 操作列高同源推導（與 Web --actions-h fallback
    /// 同公式：DT 倍率 body/17 封頂 1.5、直向容器
    /// 66 起、橫向兩列 116 起）：sheetStopPill 位置
    /// 引用此值 clamp 44–180，橫向不壓 actions。
    /// Web 實測值（ResizeObserver 注入 --actions-h）
    /// 若與公式不同，兩邊差距只影響 sheet 底距，
    /// 緊急停止永遠在操作列上方。
    private var actionsHeightEstimate: CGFloat {
        let body = UIFontMetrics(forTextStyle: .body)
            .scaledFont(for: .systemFont(ofSize: 17))
            .pointSize
        let dtActions = min(max(body / 17, 0.82), 1.5)
        if verticalSizeClass == .compact {
            return 116 + (dtActions - 1) * 48
        }
        return 66 + (dtActions - 1) * 36
    }

    private var sheetStopPill: some View {
        VStack {
            Spacer()
            HStack {
                Button {
                    // 停止永遠優先、不防連按擋；stop 內清
                    // webSettingsOpen，sheet 由快照同步收起。
                    lastFallbackRunTapAt = Date()
                    engine.stop()
                } label: {
                    Text("■ 緊急停止")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 18)
                        .frame(minHeight: 50)
                }
                .foregroundStyle(PedNativeTheme.canvas)
                .pedNativeCapsule(fill: PedNativeTheme.danger)
                .accessibilityLabel("緊急停止偵測")
                .accessibilityHint("偵測進行中；設定開啟中也可立即停止偵測")
                .accessibilitySortPriority(10)
                Spacer()
            }
            .padding(.leading, 12)
            .padding(.bottom,
                     min(max(actionsHeightEstimate + 16,
                             44), 180))
        }
    }

    // MARK: - 共用狀態明細（備援/遮罩）

    /// 完整降級理由＋模型/權限＋能力上限，逐行完整顯示不截斷。
    /// 降級理由排在 PiP 開關之前：PiP 開關列文案很長，
    /// 排前面會把安全降級理由擠到捲動區下方看不到。
    private var statusDetailLines: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !degradedReasons.isEmpty {
                Text("降級理由（全部）：")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PedNativeTheme.ink)
                ForEach(Array(degradedReasons.enumerated()),
                        id: \.offset) { _, reason in
                    Text("• \(reason)")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                    .background(PedNativeTheme.hairline)
            }
            // PiP 開關（同一綁定）：遮罩中開啟於下次啟動
            // 偵測武裝，偵測中（備援）開啟立即武裝、下次
            // 切背景嘗試浮起視訊預覽窗（不保證），關閉
            // 解除武裝收窗（背景/鎖屏續跑中關閉即暫停）。
            // 車路開關排 PiP 長文案之前（第23項）：備援/
            // 遮罩下亦可先單獨關車路，不埋捲動區底部。
            roadAheadToggleRow()
            authorizationGuidanceView
            pipToggleRow()
            arWallToggleRow()
            autoSpeedToggleRow()
            Divider()
                .background(PedNativeTheme.hairline)
            Text(modelText)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Text(hot.statusText)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Text(hot.versionIdentityText(engine: engine))
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Text(cameraAuthText)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Text(capabilityLimitText)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(PedNativeTheme.ink2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .pedNativeGlass(radius: 26)
    }

    /// 關閉的警告通道在原生畫面可直接重開：didSet 會 prepare
    /// 通道並補發未送達的暫停/恢復訊號（WarningEngine 內），
    /// 雙通道關閉不需回 WebUI 設定才能解除降級。
    @ViewBuilder
    private var channelReopenButtons: some View {
        if !engine.soundOn || !engine.vibrationOn {
            HStack(spacing: 12) {
                if !engine.soundOn {
                    Button {
                        engine.soundOn = true
                    } label: {
                        Text("開啟警告聲音")
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .foregroundStyle(PedNativeTheme.ink)
                    .pedNativeCapsule(fill: PedNativeTheme.well)
                    .accessibilityHint("警告聲音目前關閉；開啟後未送達的暫停或恢復訊號會補發")
                }
                if !engine.vibrationOn {
                    Button {
                        engine.vibrationOn = true
                    } label: {
                        Text("開啟震動")
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .foregroundStyle(PedNativeTheme.ink)
                    .pedNativeCapsule(fill: PedNativeTheme.well)
                    .accessibilityHint("震動目前關閉；開啟後未送達的暫停或恢復訊號會補發")
                }
            }
        }
    }

    /// 啟動/停止主按鈕（備援與遮罩共用）：停止永遠不受防連按擋，
    /// 啟動防連按。遮罩下啟動絕不先撤遮罩：先記啟動時刻並
    /// 重跑新鮮度檢查，首個新鮮幀確認（且閘門開）才由
    /// dismissSceneCoverWhenFresh 撤遮罩，不露出切出前殘留的
    /// 綠色畫面；等待期間遮罩文案明示無法確認安全、停止鈕
    /// 仍可按。備援（遮罩未顯示）啟動不另蓋遮罩。
    private var runStopButton: some View {
        Button {
            if engine.isRunning {
                lastFallbackRunTapAt = Date()
                coverAwaitingFreshSinceUptime = nil
                engine.stop()
            } else if Date().timeIntervalSince(lastFallbackRunTapAt) >= 0.5 {
                lastFallbackRunTapAt = Date()
                // 介面/參數未成對（啟動消費驗證中、discard
                // 後參數未 reset 等）擋下啟動並觸發結算，
                // 不讓 split 狀態進偵測；遮罩保持顯示。
                guard hot.canStartDetection(engine: engine)
                else { return }
                if sceneCoverVisible {
                    coverAwaitingFreshSinceUptime =
                        ProcessInfo.processInfo.systemUptime
                }
                engine.start()
                if sceneCoverVisible {
                    // 重跑新鮮度檢查（先前 task 可能因未偵測
                    // 已返回）；遮罩保持到新鮮幀確認才撤。
                    foregroundCheckToken += 1
                }
                syncIdleTimer()
            }
        } label: {
            Text(engine.isRunning ? "■ 停止" : "▶ 啟動鏡頭")
                .font(.title3.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 56)
        }
        .foregroundStyle(engine.isRunning
            ? PedNativeTheme.canvas : PedNativeTheme.ink)
        // 緊急停止鈕不要任何玻璃效果（Howard 定案）：
        // 停止=實色紅；啟動無填色融合灰底，不用
        // .glassEffect/.buttonStyle(.glass)/.glassProminent。
        .background(engine.isRunning
            ? PedNativeTheme.danger : PedNativeTheme.canvas)
        .clipShape(Capsule())
        .accessibilityLabel(engine.isRunning ? "停止偵測" : "啟動鏡頭開始偵測")
        .accessibilityHint(engine.isRunning
            ? "立即停止相機與警告"
            : "啟動後等待第一幀結果前無法確認前方是否安全")
        .accessibilitySortPriority(10)
    }

    // MARK: - 切出前景遮罩

    /// 不透明全屏遮罩：切出期間與回前景未確認前，WebUI 畫面
    /// （可能殘留綠色）一點都看不到也點不到；明示偵測已暫停/
    /// 未在保護，不自動恢復。操作按鈕固定在捲動區外，停止/
    /// 啟動/顯示介面永遠可見可按。
    private var sceneCover: some View {
        ZStack {
            // 不透明淺灰底：凍結 WebUI 一點都透不出來
            PedNativeAtmosphere()
            VStack(spacing: 0) {
              ScrollView {
                VStack(spacing: 16) {
                    Text(engine.isRunning
                         ? "⚠ 無法確認前方是否安全"
                         : "⚠ 偵測已暫停")
                        .font(.title.weight(.bold))
                        .foregroundStyle(PedNativeTheme.ink)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(fallbackBannerText)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(PedNativeTheme.ink)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                        .background(fallbackBannerColor.opacity(0.16))
                        .clipShape(RoundedRectangle(
                            cornerRadius: 24, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 24,
                                             style: .continuous)
                                .strokeBorder(
                                    fallbackBannerColor.opacity(0.45),
                                    lineWidth: 1)
                        }
                        .accessibilityLabel("目前狀態：\(fallbackBannerText)\(roadAccessibilitySuffix)")
                    Text(engine.isRunning
                         ? "\(sceneCoverReason)期間畫面不可信；偵測尚未驗證新鮮結果前，請先停下，不要靠畫面判斷前方是否安全。"
                         : "\(sceneCoverReason)，偵測已停止且不會自動恢復，目前沒有在保護你。回到 App 後請重新啟動鏡頭，啟動後等待第一幀結果前同樣無法確認前方是否安全。")
                        .font(.subheadline)
                        .foregroundStyle(PedNativeTheme.ink2)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    statusDetailLines
                    webDiagnosticsPanel
                }
                .foregroundStyle(PedNativeTheme.ink)
                .padding(.horizontal, 20)
                .padding(.top, showPiPAnchor ? 8 + pipChipFrameHeight + 16 : 24) // 預留 chip 列不重疊
              }
              VStack(spacing: 12) {
                    channelReopenButtons
                    runStopButton
                    Button {
                        // 未偵測時明確選擇看介面才解除（橫幅誠實
                        // 顯示尚未開始、控制 pill 常駐）；偵測中
                        // 只有首個新鮮幀已確認才可解除，未確認前
                        // 按鈕停用，不露出切出前殘留的綠色畫面。
                        coverAwaitingFreshSinceUptime = nil
                        sceneCoverVisible = false
                        syncIdleTimer()
                    } label: {
                        Text(engine.isRunning
                             ? (coverFreshFrameConfirmed
                                ? "顯示介面"
                                : "等待新鮮偵測結果…")
                             : "顯示介面（尚未開始偵測）")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .foregroundStyle(PedNativeTheme.ink)
                    .pedNativeCapsule(
                        fill: PedNativeTheme.glassOverWeb)
                    .disabled(engine.isRunning
                              && !coverFreshFrameConfirmed)
                    .opacity(engine.isRunning
                             && !coverFreshFrameConfirmed ? 0.45 : 1)
                    .accessibilityHint(engine.isRunning
                        ? (coverFreshFrameConfirmed
                           ? "回到主介面，狀態以橫幅為準"
                           : "新鮮偵測結果確認前不可顯示介面，"
                             + "以免露出過期畫面；可先停止偵測")
                        : "回到主介面，目前沒有在偵測保護")
              }
              .foregroundStyle(PedNativeTheme.ink)
              .padding(.horizontal, 20)
              .padding(.top, 12)
              .padding(.bottom, 24)
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - WebUI 備援

    /// WebUI 載入失敗/凍結備援（P0-2 全屏遮罩）：不透明全屏覆蓋，
    /// 凍結的 WebView 畫面（可能殘留綠色 clear）一點都看不到、也
    /// 點不到；即時顯示原生 banner 與最近障礙，啟動/停止/靜音/
    /// 重新載入介面都在原生完成。恢復成功（ready）後自動消失。
    private var fallback: some View {
        ZStack {
            // 不透明淺灰底：凍結 WebUI 一點都透不出來
            PedNativeAtmosphere()
            VStack(spacing: 0) {
              ScrollView {
                VStack(spacing: 16) {
                    Text("⚠ 介面未就緒")
                        .font(.title.weight(.bold))
                        .foregroundStyle(PedNativeTheme.ink)
                    Text(fallbackBannerText)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(PedNativeTheme.ink)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                        .background(fallbackBannerColor.opacity(0.16))
                        .clipShape(RoundedRectangle(
                            cornerRadius: 24, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 24,
                                             style: .continuous)
                                .strokeBorder(
                                    fallbackBannerColor.opacity(0.45),
                                    lineWidth: 1)
                        }
                        .accessibilityLabel("目前狀態：\(fallbackBannerText)\(roadAccessibilitySuffix)")
                    // 最近障礙只在偵測中且結果新鮮時顯示：
                    // stale（>1.2 秒未更新，watchdog 旗標或
                    // 當下年齡任一判定）或未偵測時，nearest
                    // 是殘留舊結果，隱藏標題/距離/副文案，
                    // 改標過期，不讓舊距離冒充目前前方狀態。
                    if !engine.state.nearestTitle.isEmpty,
                       !(engine.isRunning && !stateStale
                           && engine.stateAgeMs <= 1200) {
                        Text(engine.isRunning
                             ? "最近障礙資訊已過期（超過1.2秒未更新），舊結果不顯示，無法確認前方是否安全，請先停下"
                             : "未偵測，最近障礙資訊已過期，舊結果不顯示，無法確認前方是否安全")
                            .font(.headline)
                            .foregroundStyle(PedNativeTheme.danger)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                    } else if !engine.state.nearestTitle.isEmpty {
                        VStack(spacing: 4) {
                            Text(engine.state.nearestTitle)
                                .font(.largeTitle.weight(.medium))
                                .foregroundStyle(PedNativeTheme.ink)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                            if !engine.state.nearestDistance.isEmpty {
                                Text(engine.state.nearestDistance)
                                    .font(.title.weight(.medium))
                                    .foregroundStyle(PedNativeTheme.ink)
                                    .fixedSize(horizontal: false,
                                               vertical: true)
                            }
                            if !fallbackNearestSubText.isEmpty {
                                Text(fallbackNearestSubText)
                                    .font(.subheadline)
                                    .foregroundStyle(PedNativeTheme.ink2)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false,
                                               vertical: true)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                    Text("顯示層（WebUI）未能載入或已凍結，無法靠畫面確認前方是否安全。原生偵測不靠顯示層，警告聲震依聲音/震動開關、靜音與通道可用性；請先停下，再重新載入介面或重新開啟 App。")
                        .font(.subheadline)
                        .foregroundStyle(PedNativeTheme.ink2)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    statusDetailLines
                    webDiagnosticsPanel
                }
                .foregroundStyle(PedNativeTheme.ink)
                .padding(.horizontal, 20)
                .padding(.top, showPiPAnchor ? 8 + pipChipFrameHeight + 16 : 24) // 預留 chip 列不重疊
              }
              /* 操作按鈕固定在捲動區外：橫幅/巨字再長、小螢幕/橫向時
                 停止與重新載入永遠可見可按，不必先捲動找按鈕。 */
              VStack(spacing: 12) {
                    channelReopenButtons
                    runStopButton
                    HStack(spacing: 12) {
                        Button {
                            if Date().timeIntervalSince(lastFallbackRetryTapAt) >= 0.5 {
                                lastFallbackRetryTapAt = Date()
                                // pending+偵測中 session 擋下重載
                                // 防 split-brain（文案說明）。
                                hot.manualReload(engine: engine,
                                                 phase: scenePhase)
                            }
                        } label: {
                            Text("重新載入介面")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .foregroundStyle(PedNativeTheme.ink)
                        .pedNativeCapsule(
                            fill: PedNativeTheme.glassOverWeb)
                        .accessibilityHint("重新載入顯示層，偵測不受影響")
                        Button {
                            if Date().timeIntervalSince(lastFallbackMuteTapAt) >= 0.5 {
                                lastFallbackMuteTapAt = Date()
                                engine.toggleMute()
                            }
                        } label: {
                            Text(engine.muted
                                 ? "靜音中 \(engine.muteRemaining)秒"
                                 : "靜音30秒")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .foregroundStyle(engine.muted
                            ? PedNativeTheme.amber
                            : PedNativeTheme.ink)
                        .pedNativeCapsule(
                            fill: PedNativeTheme.glassOverWeb)
                        .accessibilityLabel(engine.muted
                            ? "取消靜音，剩\(engine.muteRemaining)秒"
                            : "靜音30秒")
                        .accessibilityHint(engine.muted
                            ? "點按取消靜音，剩\(engine.muteRemaining)秒；震動不受靜音影響"
                            : "靜音 30 秒，只擋警告聲音，震動不受影響")
                        .accessibilityAddTraits(engine.muted
                            ? .isSelected : [])
                    }
              }
              .foregroundStyle(PedNativeTheme.ink)
              .padding(.horizontal, 20)
              .padding(.top, 12)
              .padding(.bottom, 24)
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// 診斷 log 面板：死因/content rule 錯誤/document URL/
    /// ready/ack 狀態 + 最近 log 行，附複製/分享按鈕回報定位。
    private var webDiagnosticsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("診斷 log")
                .font(.headline)
            Text("死因：\(webDiag.lastCause)")
            Text("content rule 錯誤：\(webDiag.contentRuleError)")
            Text("document URL：\(webDiag.documentURL)")
            Text("ready：\(webDiag.readyState)")
            Text("ack：\(webDiag.ackState)")
            Text("熱更新：\(webDiag.hotUpdateState)")
            Text("前方車路診斷僅保留於記憶體、不落盤，App 重啟即消失，關閉前方車路或停止偵測不清當次診斷（按「清除 log」可立即清除）；其他診斷 log 本機只保留 7 天，逾期自動清除，也可按下方「清除 log」立即清除。清除已存設定不會清除診斷 log。")
            ForEach(Array(webDiag.lines.suffix(12).enumerated()),
                    id: \.offset) { _, line in
                Text(line)
                    .font(.caption.monospaced())
            }
            // 匯出先預覽確認（Q8）：預設最小匯出，
            // 車路 map 行/摘要/document URL 逐項開啟，
            // 改選項即取消先前預覽確認，複製/分享
            // 預覽前停用。
            Text("匯出範圍（預設最小）")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PedNativeTheme.ink)
            Toggle(isOn: Binding(
                get: { diagExportOptions.includeMapLines },
                set: { diagExportOptions.includeMapLines = $0
                    diagExportPreviewConfirmed = false })) {
                Text("含車路 map 行（可推移動軌跡）")
            }
            .frame(minHeight: 44)
            Toggle(isOn: Binding(
                get: { diagExportOptions.includeRoadSummary },
                set: { diagExportOptions.includeRoadSummary = $0
                    diagExportPreviewConfirmed = false })) {
                Text("含前方車路摘要")
            }
            .frame(minHeight: 44)
            Toggle(isOn: Binding(
                get: { diagExportOptions.includeDocumentURL },
                set: { diagExportOptions.includeDocumentURL = $0
                    diagExportPreviewConfirmed = false })) {
                Text("含 document URL（App container 路徑）")
            }
            .frame(minHeight: 44)
            Button {
                diagExportPreviewConfirmed = true
            } label: {
                Text(diagExportPreviewConfirmed
                     ? "已預覽匯出範圍" : "預覽匯出範圍")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .foregroundStyle(PedNativeTheme.ink)
            .pedNativeCapsule(fill: PedNativeTheme.well)
            .accessibilityHint(
                "顯示將匯出的欄位與摘要，確認後才可複製或分享")
            if diagExportPreviewConfirmed {
                ForEach(Array(webDiag.exportPreview(
                    options: diagExportOptions).enumerated()),
                        id: \.offset) { _, field in
                    Text("\(field.included ? "✓ 包含" : "✕ 不含")"
                        + " \(field.name)：\(field.summary)")
                        .fixedSize(horizontal: false,
                                   vertical: true)
                }
            } else {
                Text("複製/分享前請先預覽匯出範圍。")
            }
            HStack(spacing: 12) {
                Button {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": webDiag.exportText(options: diagExportOptions)]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(3600)])
                    logCopied = true
                } label: {
                    Text(logCopied ? "已複製 log" : "複製 log")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .foregroundStyle(PedNativeTheme.ink)
                .pedNativeCapsule(fill: PedNativeTheme.glassOverWeb)
                .disabled(!diagExportPreviewConfirmed)
                .opacity(diagExportPreviewConfirmed ? 1 : 0.45)
                ShareLink(item: webDiag.exportText(
                    options: diagExportOptions)) {
                    // 偵測中分享 sheet 會蓋停止鈕：停用並明示先停止
                    Text("分享 log")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .foregroundStyle(PedNativeTheme.ink)
                .pedNativeCapsule(fill: PedNativeTheme.glassOverWeb)
                .disabled(engine.isRunning
                          || !diagExportPreviewConfirmed)
                .opacity(engine.isRunning
                         || !diagExportPreviewConfirmed
                         ? 0.45 : 1)
                .accessibilityHint(engine.isRunning
                    ? "偵測中請先停止再分享 log"
                    : diagExportPreviewConfirmed
                    ? "分享已預覽範圍的診斷 log"
                    : "請先預覽匯出範圍")
            }
            Button {
                showDiagPurgeConfirm = true
            } label: {
                Text("清除 log")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .foregroundStyle(PedNativeTheme.ink)
            .pedNativeCapsule(fill: PedNativeTheme.glassOverWeb)
            .accessibilityHint("立即清除全部診斷 log 與保存的快照，無法復原；清除已存設定不會清除診斷 log")
            .confirmationDialog(
                "清除全部診斷 log？",
                isPresented: $showDiagPurgeConfirm,
                titleVisibility: .visible) {
                Button("清除 log", role: .destructive) {
                    // purgeDiagnostics 逐 store 回報：
                    // 快照/記憶體 map/verifyDiag 各自
                    // 結果＋OSLog 不可刪揭露，不假裝全清。
                    let report = webDiag.purgeDiagnostics()
                    diagPurgeReportText =
                        "清除結果：快照檔"
                        + (report.snapshotDeleted
                           ? "已刪除" : "刪除失敗")
                        + "；記憶體車路診斷"
                        + (report.memoryMapCleared
                           ? "已清除" : "未完全清除")
                        + "；熱更新驗證診斷"
                        + (report.verifyDiagCleared
                           ? "已清除" : "未完全清除")
                        + "。\(report.osLogNote)"
                    if report.snapshotDeleted {
                        logCopied = false
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("清除快照檔、記憶體車路診斷與熱更新驗證診斷，無法復原。系統 OSLog 既有事件無法由 App 刪除。")
            }
            if let diagPurgeReportText {
                Text(diagPurgeReportText)
                    .font(.footnote.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            if let clearError = webDiag.clearError {
                Text("清除 log 失敗：\(clearError)")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PedNativeTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            if engine.isRunning {
                Text("偵測中分享已停用（避免蓋住停止鈕），請先停止；複製仍可用。")
            }
        }
        .font(.footnote)
        .foregroundStyle(PedNativeTheme.ink2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(PedNativeTheme.glassOverWeb)
        .clipShape(RoundedRectangle(cornerRadius: 24,
                                    style: .continuous))
        .textSelection(.enabled)
        .onAppear { webDiag.pruneExpired() }
        .onChange(of: webDiag.lines.last) { _, _ in logCopied = false }
    }

    /// 備援/遮罩顯示防禦濾：banner/nearestSub 顯示前
    /// 切段濾定案不顯示五項（原生組裝點已濾，此為
    /// 殘留/舊狀態防禦）；濾後空 banner 給泛稱、
    /// nearestSub 不顯示。安全判定不讀此文案。
    private var fallbackBannerText: String {
        let visible = HiddenDegradedDisplay
            .visibleText(engine.state.bannerText)
        return visible.isEmpty
            ? "⚠ 無法確認前方是否安全" : visible
    }
    private var fallbackNearestSubText: String {
        HiddenDegradedDisplay
            .visibleText(engine.state.nearestSub)
    }

    /// 備援橫幅色只由原生等級決定；clear 且閘門未開不給綠（fail-closed）。
    /// clear 但已有即時降級理由（設定剛關通道/靜音等、publish 未跟上）
    /// 亦不給綠，避免過期綠。
    private var fallbackBannerColor: Color {
        switch engine.state.level {
        case .danger: return PedNativeTheme.danger
        case .caution, .degraded: return PedNativeTheme.amber
        case .clear:
            // stateStale 明示不給綠（未濾清單亦含凍結
            // 理由，雙重把關，watchdog 翻旗標即降級）；
            // 安全判定讀未濾來源：定案不顯示五項/instant
            // 替身雖不進顯示，仍擋綠不假綠。閘門未開/
            // 有降級理由時以 amber 警告色呈現，不給綠。
            return engine.state.gateReady && !stateStale
                && degradedReasonsUnfiltered.isEmpty
                ? PedNativeTheme.ok
                : PedNativeTheme.amber
        case .notReady: return PedNativeTheme.ink2
        }
    }
}

/// PiP source view 的 SwiftUI 掛載：anchor view 本體由
/// PiPController 持有（強引用），本包裝只把它放進畫面階層；
/// 移除時 SwiftUI 將其移出階層，controller 仍持有，下次
/// 武裝/顯示再掛回。dismantle 不解除武裝——切背景（續跑
/// 或降級暫停）期間 chip 依 pipArmedOrActive 留在階層，
/// 解除武裝只由
/// engine 的停止/關開關/回前景路徑決定。
/// chip 文案/VO label 由呼叫端依 phase 傳入（VO 用
/// pipStatusText 單一真相），updateUIView 同步到 label
/// 本體；字體跟隨動態字體（caption1 縮放）。
@MainActor
private struct PiPAnchorHost: UIViewRepresentable {
    let anchorView: UIView
    let chipText: String
    /// 是否取消 controller disarm 收尾對 anchor 本體的
    /// 隱藏：關閉保留期為 false（收尾完成 chip 消失、
    /// 重繪不復活），其餘為 true（failed/dismissed
    /// 資訊 chip 與下次武裝須看得見）。
    let unhideAnchor: Bool
    let accessibilityText: String

    func makeUIView(context: Context) -> UIView {
        applyText()
        return anchorView
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        applyText()
    }

    private func applyText() {
        if unhideAnchor, anchorView.isHidden {
            anchorView.isHidden = false
        }
        guard let label = anchorView as? UILabel else {
            anchorView.accessibilityLabel = accessibilityText
            return
        }
        if label.text != chipText { label.text = chipText }
        label.accessibilityLabel = accessibilityText
        label.numberOfLines = 2
        label.adjustsFontForContentSizeCategory = true
        label.font = UIFontMetrics(forTextStyle: .caption1)
            .scaledFont(for: .systemFont(ofSize: 12, weight: .bold))
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.75
    }
}
