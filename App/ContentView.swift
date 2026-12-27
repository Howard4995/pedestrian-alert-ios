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
    /// 頂部版本膠囊 UI 行：實際載入且 paint 確認的 WebUI
    /// seq，未 ready 誠實顯示 UI 未ready（不拿預測版冒充）。
    var topUIVersionText: String {
        AppVersionDisplay.uiVersionText(bridgeReadyVersion)
    }
    private var confirmedVersion: String?
    private var requestedUIVersion: String?
    private var requestedUIKnown = false
    /// v2.09：走路主畫面是原生 SwiftUI HUD，不再等 WKWebView
    /// bridge ready。參數包/內建介面以 HUD 掛載為正向證明。
    private var nativeHUDReady = false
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
        if nativeHUDReady {
            if let bridgeReadySource {
                return (true, bridgeReadySource == .hotUpdate
                    ? bridgeReadyVersion : nil)
            }
            if requestedUIKnown { return (true, requestedUIVersion) }
            return (true, nil)
        }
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
        if nativeHUDReady {
            // 原生 HUD 不載入熱更新 HTML；參數同版由
            // confirmAwaiting 把關。UI 包的顯示層已改為殼內
            // SwiftUI，HUD 掛載即視為介面就緒。
            return true
        }
        if bridgeReadySource == .hotUpdate {
            return bridgeReadyVersion == version
        }
        return bridgeReadySource == .bundled
            && activePackIsParamOnly(version: version)
    }

    /// 原生走路 HUD 已掛上畫面：標記介面就緒，不再建立
    /// WKWebView，避免啟動閃白與熱更新快取劫持主畫面。
    func noteNativeWalkingHUDReady(engine: WarningEngine) {
        nativeHUDReady = true
        loadFailed = false
        failureStreak = 0
        cancelBundledAutoReload(resetAttempts: true)
        let predicted = predictedUIVersion(state: HotUpdater.readState())
        let marker = bundledMarkerVersion ?? "native"
        noteLoadedVersion(
            engine: engine,
            version: predicted ?? marker,
            source: predicted == nil ? .bundled : .hotUpdate,
            token: reloadToken)
    }

    /// 版本身分常駐文案（原生狀態條）：殼版(build)·內建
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
            // Support、之後離線用下載版、bundled 備援；
            // 與 UI 熱更新同一閒置時機觸發，但獨立 task
            // 不堵熱更新檢查狀態（雙模型約 15MB）。下載
            // 失敗不影響現行模型；裝好且未偵測才 reload，
            // 偵測中裝好則下次載入模型時生效。
            if !ModelStore.isDownloadInFlight {
                self.modelCheckTask = Task { @MainActor [weak self] in
                    let modelOutcome = await ModelStore
                        .checkAndDownload(shellVersion: shellVersion)
                    guard let self else { return }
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
                + "目前 \(shell)，\(maintain)"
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
        let d = HotUpdater.parameterDefaults
        if params.vehicleNightThreshold
            != d["vehicleNightThreshold"] {
            notes += "；車輛門檻全天生效（無日夜訊號，bicycle 除外）"
        }
        if params.personThreshold != d["personThreshold"] {
            notes += "；行人門檻含靜物，未知障礙層不適用"
        }
        if params.vehicleNightThreshold
                != d["vehicleNightThreshold"]
            || params.personThreshold != d["personThreshold"] {
            notes += "；續命門檻固定、立即進場為門檻+0.15，"
                + "標籤挑選仍用內建門檻"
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


// MARK: - Apple 視覺主題（DESIGN.md / tokens.css 同步值）

/// 原生備援/遮罩/狀態條的唯一色票：羊皮紙底、白卡片 18pt、
/// 1pt hairline、單一 Action Blue。警告語意色只用於警告狀態。
/// 備援與遮罩的底為不透明，凍結 WebUI 的殘留綠色透不出來。
private enum PedNativeTheme {
    static let canvas = Color(red: 0.961, green: 0.961, blue: 0.969) // #f5f5f7
    static let pearlPink = canvas
    static let well = Color(red: 0.980, green: 0.980, blue: 0.988) // #fafafc
    static let hairline = Color(red: 0.878, green: 0.878, blue: 0.878) // #e0e0e0
    static let ink = Color(red: 0.114, green: 0.114, blue: 0.122) // #1d1d1f
    static let ink2 = Color(red: 0.478, green: 0.478, blue: 0.478) // #7a7a7a
    static let secondary = Color(red: 0.200, green: 0.200, blue: 0.200) // #333333
    static let amber = Color(red: 0.698, green: 0.369, blue: 0.000) // #b25e00
    static let iris = Color(red: 0.000, green: 0.400, blue: 0.800) // #0066cc Action Blue
    static let glow = Color(red: 0.000, green: 0.443, blue: 0.890) // #0071e3
    static let mist = canvas
    static let danger = Color(red: 0.851, green: 0.188, blue: 0.145) // #d93025
    static let ok = Color(red: 0.122, green: 0.478, blue: 0.227) // 僅確認可通行
    static let tile = Color(red: 0.153, green: 0.153, blue: 0.161) // #272729
    /// 疊在 WebUI 上的近不透明白卡（不透出下層警告色假裝狀態）。
    static let glassOverWeb = Color.white.opacity(0.96)
    static let glassPanel = Color.white
    static let cardShadow = Color.clear
}

/// 不透明羊皮紙底。
private struct PedNativeAtmosphere: View {
    var body: some View {
        PedNativeTheme.canvas
            .ignoresSafeArea()
    }
}

private extension View {
    /// 白卡片：18pt 連續圓角、1pt hairline、無陰影。
    func pedNativeGlass(radius: CGFloat = 18,
                        overWeb: Bool = false) -> some View {
        self
            .background {
                RoundedRectangle(cornerRadius: radius,
                                 style: .continuous)
                    .fill(overWeb
                          ? PedNativeTheme.glassOverWeb
                          : PedNativeTheme.glassPanel)
            }
            .overlay {
                RoundedRectangle(cornerRadius: radius,
                                 style: .continuous)
                    .strokeBorder(PedNativeTheme.hairline, lineWidth: 1)
            }
    }

    /// 膠囊按鈕底（主按鈕 Action Blue、次按鈕白、停止 danger）。
    func pedNativeCapsule(fill: Color) -> some View {
        self
            .background(fill)
            .clipShape(Capsule())
            .overlay {
                Capsule().strokeBorder(
                    fill == PedNativeTheme.glassPanel
                    || fill == PedNativeTheme.glassOverWeb
                    || fill == PedNativeTheme.well
                    ? PedNativeTheme.hairline : Color.clear,
                    lineWidth: 1)
            }
    }
}

private struct PedPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(ExpressiveMotion.press,
                       value: configuration.isPressed)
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
    /// 回前景新鮮度檢查的 task 身分；每次 phase/遮罩變化遞增重跑。
    @State private var foregroundCheckToken = 0
    /// inactive 寬限 token：截圖/短暫系統畫面不立即蓋遮罩，
    /// 寬限逾期仍 inactive 才蓋（與 engine 寬限同步）。
    @State private var inactiveCoverToken = 0
    /// 前景偵測過期 watchdog 結果：偵測中但 stateAgeMs
    /// （偵測結果年齡，非預覽幀年齡）超過門檻即 true。
    /// 停擺時沒有任何
    /// @Published 變化觸發重繪，必須靠 staleWatchdog 計時器
    /// 主動翻此旗標，狀態條/橫幅色才會降級，不殘留綠色無限。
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
    /// 偵測中 PiP 原生面板（左上 pill 開啟）：WebUI 設定 sheet
    /// 無 PiP 開關，偵測中正常畫面靠此入口切換，不必先停止。
    @State private var pipSheetOpen = false
    /// 未偵測時原生狀態條的「診斷 log」sheet（介面正常時
    /// 亦可開，不必等備援/遮罩畫面才看得到 log）。
    @State private var diagSheetOpen = false
    /// 步行導航搜尋 sheet（原生層，目的地不儲存）。
    @State private var navSheetOpen = false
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
    @ScaledMetric(relativeTo: .caption) private var pipChipWidth: CGFloat = 150
    /// 遮罩／備援卡內披露：降級理由、PiP 說明、更多設定、診斷。
    @State private var degradeDisclosureOpen = false
    @State private var pipInfoDisclosureOpen = false
    @State private var moreSettingsDisclosureOpen = false
    @State private var diagnosticsDisclosureOpen = false
    /// v2.09 原生設定 sheet（取代 WebUI settings）。
    @State private var walkingSettingsOpen = false
    @State private var pendingMapOpen = false
    @State private var mapScreenOpen = false
    /// 版本晶片本體（IPA 版號＋實際載入 UI seq）。IPA 版號讀
    /// CI 注入 Info.plist，缺失顯示 v不明不寫死。
    private var versionChipLabel: some View {
        HStack(spacing: 6) {
            Text(AppVersionDisplay.ipaVersionText)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(PedNativeTheme.ink)
            Text(hot.topUIVersionText)
                .font(.system(size: 11, weight: .regular, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(PedNativeTheme.ink2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(PedNativeTheme.glassPanel))
        .overlay(Capsule().stroke(PedNativeTheme.hairline, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "版本 \(AppVersionDisplay.ipaVersionText)，"
            + hot.topUIVersionText)
    }

    /// 未偵測主畫面頂列：版本晶片靠右，落在 safe area 下方，
    /// 不與標題、PiP chip、預覽小窗重疊。
    private var topVersionCapsule: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer(minLength: 0)
                versionChipLabel
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            Spacer(minLength: 0)
        }
        .allowsHitTesting(false)
    }

    /// 熱更新狀態全在 HotUpdateSession（PedestrianApp 持有），
    /// 本檔不另存 @State 副本，避免雙份/重建遺失。
    var body: some View {
        ZStack {
            PedNativeAtmosphere()
            // v2.09：主畫面是純 SwiftUI HUD，啟動不再經過
            // WKWebView。MetalRadarView 仍保留型別供診斷開關
            // 與舊契約，走路舞台改由 WalkingRadarCanvas 繪製。
            WalkingHUDView(
                engine: engine,
                navigation: engine.navigation,
                stale: stateStale,
                versionText: AppVersionDisplay.ipaVersionText,
                onStartStop: { handleWalkingStartStop() },
                onToggleSound: { handleWalkingSoundToggle() },
                onOpenSettings: {
                    walkingSettingsOpen = true
                    engine.webSettingsOpen = true
                })
            .opacity(sceneCoverVisible ? 0 : 1)
            .accessibilityHidden(sceneCoverVisible)
            .allowsHitTesting(!sceneCoverVisible)
            .accessibilityValue(showPiPRunningPill ? pipPillText : "")
            if engine.metalRadarEnabled, engine.metalRadarFailed {
                // 保留 MetalRadarView 符號，失敗時不蓋住 Canvas。
                MetalRadarView(engine: engine)
                    .frame(width: 0, height: 0)
                    .hidden()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            // 步行導航原生層：入口 pill（右下，控制列上方）
            // 或導航膠囊（箭頭/距轉彎/指令/剩餘/結束一鍵）。
            // 不遮頂部警告橫幅與底部停止鈕；備援/遮罩時
            // 不顯示（下層已蓋，導航語音仍受警告優先閘）。
            // v2.11：主導航入口改在設定。導航進行中才留膠囊，
            // 不放右下「導航」pill，避免蓋住停止鈕。
            // v2.12：白色導航卡不再蓋在走路畫面上。路線改畫在雷達裡。
            // NavigationOverlayView 仍保留給既有導航契約。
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
            // 頂部版本號：只在未偵測主頁以 safe-area 頂列
            // 靠右顯示。遮罩／備援改由該畫面頂列自己排版本，
            // 避免與「偵測已暫停」標題重疊。設定 sheet 開啟
            // 時隱藏。不攔觸控。
            // v2.12：主畫面不再顯示版本膠囊。識別字留在
            // topVersionCapsule，不掛進 ZStack，避免隱形層參與開始瞬間的排版。
            // v2.11：PiP 開關改在設定，主畫面不再放 PiP pill。
            // 武裝仍靠下方 anchor chip，不從畫面移除。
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
        // 原生預覽只有一套；WebUI 載入失敗、設定 sheet 開啟、切出
        // 前景遮罩期間一律壓掉，不浮在 sheet/遮罩之上、不與網頁
        // pip 雙預覽（網頁 pip 已移除），也不在背景露出凍結幀。
        // 註：previewOverlay 擴充函式與 modifier 本體在
        // PreviewOverlay.swift 皆已標 @MainActor（第5輪整合B），
        // 隔離不依賴呼叫端推論。
        // 狀態條入流佔位（見 WebView 底部 safe area 註解）：
        // 顯示時整體版面下緣上移條高，BEV 縮小但近區/ego
        // 不被遮；隱藏時不佔位，BEV 用滿收回的底部空間。
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showNativeStatusStrip {
                nativeStatusStrip
            }
        }
        .previewOverlay(topPadding: verticalSizeClass == .compact
                            ? 12 : 64,
                        isSuppressed: webUILoadFailed
                        || engine.webSettingsOpen
                        || sceneCoverVisible
                        || scenePhase != .active)
        .sheet(isPresented: $pipSheetOpen) {
            pipControlSheet
        }
        .sheet(isPresented: $navSheetOpen,
               onDismiss: {
                   engine.navigation.endSearchSession()
               }) {
            NavigationSearchSheet(
                manager: engine.navigation,
                engine: engine,
                isPresented: $navSheetOpen,
                onEmergencyStop: {
                    lastFallbackRunTapAt = Date()
                    engine.stop()
                    navSheetOpen = false
                })
        }
        .sheet(isPresented: $walkingSettingsOpen, onDismiss: {
            engine.webSettingsOpen = false
            if pendingMapOpen {
                pendingMapOpen = false
                // sheet 關閉當下同步 present 會被系統丟掉。
                DispatchQueue.main.async {
                    mapScreenOpen = true
                }
            }
        }) {
            WalkingSettingsSheet(
                engine: engine,
                isPresented: $walkingSettingsOpen,
                versionText: AppVersionDisplay.ipaVersionText,
                onOpenMap: {
                    pendingMapOpen = true
                    walkingSettingsOpen = false
                })
        }
        .fullScreenCover(isPresented: $mapScreenOpen, onDismiss: {
            engine.navigation.endSearchSession()
        }) {
            // iOS 18 可能在尚未 present 時預建 cover 內容。
            // 地圖 MKMapView 只能在真正開啟後建立。
            if mapScreenOpen {
                WalkingMapScreen(
                    manager: engine.navigation,
                    engine: engine,
                    onClose: { mapScreenOpen = false },
                    onEmergencyStop: {
                        engine.stop()
                        mapScreenOpen = false
                    })
            }
        }
        .sheet(isPresented: $diagSheetOpen) {
            // 既有診斷面板（死因/ready/ack/log/複製/分享）
            // 原樣呈現；只在未偵測時由狀態條開啟，sheet
            // 不會蓋住偵測中停止鈕。
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(hot.versionIdentityText(engine: engine))
                        .font(.system(.footnote, design: .rounded).weight(.semibold))
                        .foregroundStyle(PedNativeTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    webDiagnosticsPanel
                    Button {
                        diagSheetOpen = false
                    } label: {
                        Text("完成")
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .foregroundStyle(PedNativeTheme.ink)
                    .pedNativeCapsule(fill: PedNativeTheme.well)
                }
                .padding(20)
            }
            .background(PedNativeTheme.canvas)
            .presentationDetents([.medium, .large])
        }
        .preferredColorScheme(.light)
        .tint(PedNativeTheme.iris)
        .onAppear {
            engine.prepare()
            // 熱更新 once 消費/檢查在 session 內把關，
            // 重入與背景預熱不重跑（見 HotUpdateSession）。
            hot.onAppear(engine: engine, phase: scenePhase)
            hot.noteNativeWalkingHUDReady(engine: engine)
            webUILoadFailed = false
            if scenePhase != .active {
                sceneCoverReason = "App 不在前景"
                sceneCoverVisible = true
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
                sceneCoverReason = "畫面被中斷（鎖屏、來電或系統畫面）"
                sceneCoverVisible = true
                coverAwaitingFreshSinceUptime = nil
                foregroundCheckToken += 1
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
                ? "開啟後（偵測運行中開啟時多工相機延至下次啟動偵測前啟用、本輪切背景暫停）切背景會嘗試浮起視訊預覽窗，不保證浮起；浮起且多工相機啟用成功時相機與偵測繼續、浮窗顯示警告橫幅，聲震依通道開關、靜音與可用性。收起浮窗即暫停偵測；裝置不支援多工相機或多工相機啟用失敗時降級暫停。iOS 18 以上 voip 路徑不需 restricted entitlement（multitasking-camera-access），不要把該 entitlement 塞入自簽 profile。多工相機啟用成功時鎖屏也可能繼續相機與偵測。切背景前請先關閉設定或 PiP 面板，面板開啟時浮窗可能無法浮起。開關會保存，下次開啟 App 仍保持開啟。背景續跑靠 voip 背景模式保活，長時間可能增加耗電與發熱，尚未真機量測"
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
        .task(id: foregroundCheckToken) {
            await dismissSceneCoverWhenFresh()
        }
        .task {
            await staleWatchdog()
        }
    }

    /// 前景偵測過期 watchdog：每 250ms 查 stateAgeMs
    /// （偵測結果年齡，單調時鐘錨定幀擷取時刻）。偵測中
    /// 年齡 >1.2 秒即判定偵測過期（非畫面凍結，預覽真幀
    /// 年齡由 PreviewOverlay 另判），翻 stateStale 重繪——原生狀態條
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
    /// 可能續跑（相機/偵測/浮窗繼續，耗電較高）。iOS 18
    /// 以上 voip 路徑不需 restricted entitlement
    /// （multitasking-camera-access），勿塞入自簽 profile。
    /// PiP 關閉/不支援多工相機/浮窗收起
    /// 或浮起失敗即降級暫停（判定在 WarningEngine 內，
    /// 本檔不重複實作）。遮罩順序不可反：先停後蓋的空窗會
    /// 露出殘留綠色；暫停訊號由 engine 在 stop 前發出（逐
    /// 通道送達、未送達 latch 重試同在引擎內）。回前景收起
    /// PiP 浮窗；背景已暫停者不自動恢復，須手動重新啟動。
    private func handleScenePhase(_ phase: ScenePhase) {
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
                sceneCoverReason = "畫面被中斷（鎖屏、來電或系統畫面）"
                sceneCoverVisible = true
                coverAwaitingFreshSinceUptime = nil
                foregroundCheckToken += 1
            }
            engine.suspendForInactive()
        case .background:
            inactiveCoverToken += 1
            sceneCoverReason = "已切出 App"
            sceneCoverVisible = true
            coverAwaitingFreshSinceUptime = nil
            foregroundCheckToken += 1
            engine.suspendForBackground()
            if !engine.isRunning {
                // 未偵測時 suspend 不走 stop，sheet 旗標不會被清；
                // 背景期間 JS sheet 狀態不可信，原生重置、回前景
                // 由快照同步 JS（settingsOpen=false 收 sheet）。
                engine.webSettingsOpen = false
            }
        case .active:
            inactiveCoverToken += 1
            cameraAuthRefresh += 1
            foregroundCheckToken += 1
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
            // 未知 phase 一律當不在前景（fail-closed）：蓋遮罩停偵測。
            sceneCoverReason = "App 不在前景"
            sceneCoverVisible = true
            coverAwaitingFreshSinceUptime = nil
            foregroundCheckToken += 1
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
        let streamFresh = engine.cameraReady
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
            let gateOK = engine.state.gateReady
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
    private var degradedReasons: [String] {
        // 盲區理由只在偵測中成立：停機後引擎殘留的盲區降級
        // （角度太直/左右視野不足等）不得繼續顯示，否則未
        // 偵測畫面殘留與當下無關的降級理由。
        let engineReasons = engine.isRunning
            ? engine.degradedReasons
            : engine.degradedReasons.filter { !$0.contains("盲區") }
        return engineReasons + instantDegradedReasons.filter {
            !engineReasons.contains($0)
        }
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
        if engine.isRunning, !engine.cameraReady {
            reasons.append("相機串流尚未驗證")
        }
        if engine.isRunning, !engine.gyroFresh {
            reasons.append("陀螺儀無新資料")
        } else if engine.isRunning, !engine.tiltValid {
            reasons.append("手機傾角不在50–120°，警告暫停")
        }
        if !engine.depthOn {
            reasons.append("深度輔助已關閉")
        } else if !engine.depthReady,
                  engine.depthLoadState != "deferredCloud" {
            reasons.append(engine.depthLoadState == "loading"
                ? "本地深度載入中，未知障礙層未確認"
                : "深度模型尚未就緒，未知障礙層停用")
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
            reasons.append("裝置過熱，系統可能降頻")
        default:
            break
        }
        if !engine.geometryCalibrated {
            reasons.append("地面幾何未捲尺校準，距離僅供參考")
        }
        if engine.depthOn, !engine.depthScaleCalibrated {
            reasons.append("深度尺度未捲尺校準，深度距離可能偏差")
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

    private var modelText: String {
        let detector = engine.detectorReady
            ? "辨識模型：已載入"
            : "辨識模型：尚未就緒（載入中或載入失敗"
                + (engine.detectorLoadFailure.map { "：\($0)" }
                   ?? "")
                + "）"
        let depth = !engine.depthOn
            ? "深度輔助：已關閉"
            : (engine.depthReady
                ? "深度模型：已載入（\(engine.actualDepthBackend.displayName)\(engine.actualDepthBackend != engine.depthBackend ? "，切換待停止後生效" : "")）"
                                 : (engine.depthLoadState
                                        == "deferredCloud"
                                    ? "深度模型：雲端模式未載入（斷線自動載入）"
                                    : engine.depthLoadState
                                        == "loading"
                                    ? "深度模型：載入中"
                                    : "深度模型：尚未就緒"))
        return "\(detector) · \(depth)"
    }

    /// 認不出的障礙永遠明示，不因狀態綠色就消失。
    private let capabilityLimitText =
        "樓梯、坑洞、三角錐、玻璃門認不出；柱子靠深度補，細桿遠距可能漏"

    /// 原生狀態條顯示條件：未開始（啟動誠實）必顯示；偵測中只在
    /// banner 會截斷（理由 >3）、雙通道關閉、或狀態仍是 clear
    /// 但已有降級理由（過期綠）時顯示完整理由，不常駐遮 BEV。
    /// sheet 開啟時一般不顯示（不蓋 sheet 內容/停止鈕），唯雙
    /// 通道關閉是關鍵降級、必須即時明示，例外顯示。
    private var showNativeStatusStrip: Bool {
        // v2.09 原生 HUD 已含狀態與設定入口，主畫面不疊狀態條。
        false
    }

    private var nativeStatusText: String {
        if !engine.isRunning {
            return "⚠ 尚未開始偵測，不會保護你。\(modelText)。\(cameraAuthText)。\(hot.statusText)。\(capabilityLimitText)。"
        }
        let stale = engine.state.level == .clear
            ? "目前畫面狀態可能過期，不可視為安全。" : ""
        return "⚠ 降級：\(degradedReasons.joined(separator: "；"))。\(stale)仍請自己看路。"
    }

    /// 入流佔位在控制列下方（body 的 safeAreaInset）：不再
    /// 疊在 WebView 上，BEV 近區/ego 與停止鈕都不被蓋；
    /// 顯示時 BEV 依條高縮小，故條高封頂 + 可捲動，界定
    /// BEV 最多縮多少（小高度裝置尤其）。文字不截斷：
    /// 捲動可讀全文，偵測中 VO label 亦為完整文案。
    /// global banner 在頂部、原生條在底部，互不重疊。
    @ViewBuilder
    private var nativeStatusStrip: some View {
        // 未偵測時狀態條含 PiP 開關列（可操作、VoiceOver 可達）；
        // 偵測中 PiP 切換走左上 pill 面板（正常畫面可達）。
        // 兩者皆封頂捲動：compact（橫向）高度更緊、上限更低。
        if engine.isRunning {
            nativeStatusStripLayout {
                ScrollView {
                    nativeStatusStripCard
                }
                .frame(maxHeight: verticalSizeClass == .compact
                       ? 64 : 72)
                .scrollBounceBehavior(.basedOnSize)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(runningStripAccessibilityLabel)
            .accessibilityAddTraits(.updatesFrequently)
        } else {
            nativeStatusStripLayout {
                ScrollView {
                    nativeStatusStripCard
                }
                .frame(maxHeight: verticalSizeClass == .compact
                       ? 168 : 220)
                .scrollBounceBehavior(.basedOnSize)
            }
            .accessibilityElement(children: .contain)
        }
    }

    private func nativeStatusStripLayout<Content: View>(
        @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 4)
    }

    /// 偵測中狀態條 VO：降級文案 + PiP 失敗結果（單一真相
    /// pipStatusText，不另造矛盾文案）。
    private var runningStripAccessibilityLabel: String {
        var label = nativeStatusText
        if engine.pipEnabled, engine.pipPhase == .failed {
            label += "。" + engine.pipStatusText
        }
        // 版本身分常駐：VO label 亦含，不只視覺文字。
        label += "。" + hot.versionIdentityText(engine: engine)
        return label
    }

    private var nativeStatusStripCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(engine.isRunning
                 ? nativeStatusText
                 : "尚未開始偵測，目前沒有保護")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(PedNativeTheme.ink)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if engine.isRunning, engine.pipEnabled,
               engine.pipPhase == .failed {
                Text(engine.pipStatusText)
                    .font(.system(.footnote, design: .rounded).weight(.semibold))
                    .foregroundStyle(PedNativeTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !engine.isRunning {
                pipCompactToggleRow
                DisclosureGroup(isExpanded: $moreSettingsDisclosureOpen) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(nativeStatusText)
                            .font(.system(size: 13, design: .rounded))
                            .foregroundStyle(PedNativeTheme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(hot.versionIdentityText(engine: engine))
                            .font(.system(.caption, design: .rounded))
                            .foregroundStyle(PedNativeTheme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        depthBackendRow
                        autoSpeedToggleRow
                        radarMapToggleRow
                        metalRadarToggleRow
                        cloudGaussianRow
                        Button {
                            diagSheetOpen = true
                        } label: {
                            Text("診斷 log")
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .foregroundStyle(PedNativeTheme.ink)
                        .pedNativeCapsule(fill: PedNativeTheme.well)
                        .accessibilityHint("開啟診斷 log，可複製或分享回報")
                    }
                    .padding(.top, 8)
                } label: {
                    Text("更多設定與狀態")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundStyle(PedNativeTheme.ink)
                        .frame(minHeight: 44, alignment: .leading)
                }
                .tint(PedNativeTheme.iris)
            } else {
                Text(hot.versionIdentityText(engine: engine))
                    .font(.system(.caption, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .pedNativeGlass(radius: 18, overWeb: true)
    }

    // MARK: - PiP 視訊預覽開關（原生層，不進 WebUI/熱更新包）

    /// PiP 開關綁定走引擎 setPiPEnabled 方法（不直接綁
    /// $engine.pipEnabled，避免 @MainActor 隔離警告；引擎
    /// 內部持久化 + 立即武裝/解除）。
    private var pipEnabledBinding: Binding<Bool> {
        Binding(get: { engine.pipEnabled },
                set: { engine.setPiPEnabled($0) })
    }

    /// PiP 開關列：未偵測狀態條、偵測中 pill 面板、備援/
    /// 遮罩明細共用同一綁定（engine 單一真相，預設開）。
    /// 文案誠實：開啟後切背景嘗試浮起視訊預覽窗（不保證）、
    /// 浮起且多工相機啟用成功時相機與偵測繼續、警告橫幅
    /// 顯示於浮窗，聲震依通道開關/靜音/可用性；收起浮窗
    /// 即暫停偵測；不支援多工相機或啟用失敗時降級暫停
    /// （iOS 18 以上 voip 路徑不需 restricted entitlement
    /// multitasking-camera-access，本專案不附 entitlements
    /// 檔、勿把該 entitlement 塞入自簽 profile）；開關
    /// 持久化保存、鎖屏可能續跑、sheet 開啟切背景先關
    /// 面板、audio/voip
    /// 背景模式用途、耗電/發熱與 voip 自用側載審核風險
    /// 一併揭露。字體跟隨動態字體，
    /// Toggle 觸控目標 >=44pt。
    private var pipToggleRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: pipEnabledBinding) {
                Text("PiP 視訊預覽浮窗（背景偵測）")
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink)
            }
            .tint(PedNativeTheme.iris)
            .frame(minHeight: 44)
            .accessibilityHint(engine.pipEnabled
                ? "關閉後解除武裝並收起浮窗（收起完成前 anchor 暫留畫面）；背景或鎖屏續跑中關閉即暫停偵測，之後切背景或鎖屏偵測暫停且無浮窗。關閉狀態會保存"
                : "開啟後（偵測運行中開啟時多工相機延至下次啟動偵測前啟用、本輪切背景暫停）切背景會嘗試浮起視訊預覽窗，不保證浮起；浮起且多工相機啟用成功時相機與偵測繼續、浮窗顯示警告橫幅，聲震依通道開關、靜音與可用性。收起浮窗即暫停偵測；裝置不支援多工相機或多工相機啟用失敗時降級暫停。iOS 18 以上 voip 路徑不需 restricted entitlement（multitasking-camera-access），不要把該 entitlement 塞入自簽 profile。多工相機啟用成功時鎖屏也可能繼續相機與偵測。切背景前先關閉設定或 PiP 面板。開關會保存，下次開啟 App 仍保持開啟。背景續跑靠 voip 背景模式保活，警告音靠 audio 背景模式，長時間可能增加耗電與發熱，未真機量測")
            // 狀態文案單一真相 = engine.pipStatusText，
            // UI 不另造（phase 變化即時反映，failed 明示
            // 未能浮起、armed 只稱嘗試浮起）。
            Text(engine.pipStatusText)
                .font(.system(size: 14, weight: .regular, design: .rounded))
                .foregroundStyle(engine.pipPhase == .failed
                    && engine.pipEnabled
                    ? PedNativeTheme.danger
                    : PedNativeTheme.amber)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("PiP 說明") {
                Text("開啟後：偵測中切到背景，PiP 嘗試浮起視訊預覽窗（不保證浮起）；浮起且多工相機啟用成功時相機與偵測才繼續在背景運行，浮窗內顯示相機預覽與警告橫幅，警告聲震依聲音/震動開關、靜音與通道可用性（關閉或不可用的通道不會有警告）。多工相機啟用成功時鎖屏也可能繼續相機、偵測與浮窗（耗電較高）；不需要時請停止偵測或關閉本開關。收起浮窗（滑掉/關閉）即暫停偵測、不再保護你；裝置不支援多工相機、浮窗未能浮起或被系統收起時，降級暫停偵測並誠實提示，回 App 須手動重新啟動鏡頭。Entitlement 條件：iOS 18 以上本 App 的 voip 路徑不需 restricted entitlement（multitasking-camera-access），本專案不附 entitlements 檔，也不要把該 entitlement 塞入自簽 provisioning profile；裝置不支援多工相機或多工相機啟用失敗時，切背景或鎖屏降級暫停（浮窗至多顯示暫停卡片）。切背景或鎖屏前請先關閉設定 sheet 與本 PiP 面板：面板開啟時浮窗可能無法浮起，偵測可能降級暫停且無浮窗提示。持久化：本開關會保存（首次預設開），下次開啟 App 仍保持你上次的開/關，開啟狀態下啟動偵測即嘗試武裝。偵測運行中切換不即時切換多工相機旗標（避免串流凍結）：開啟延至下次啟動偵測前啟用、本輪切背景暫停；關閉立即解除武裝收窗、旗標延至停止後停用（收起完成前 anchor 暫留畫面；背景或鎖屏續跑中關閉即暫停偵測）。背景模式用途：audio 供背景/浮窗期間警告音與暫停提示音播放（非錄音、非音樂播放，即使 PiP 關閉仍宣告）；voip 供浮窗與背景續跑保活（非通話）。耗電揭露：背景相機+推論續跑靠 voip 背景模式保活，長時間浮窗明顯增加耗電/發熱，尚未真機量測；不需要時請關閉。審核風險：非通話 App 宣告 voip 上架審核高風險（Guideline 2.5.4），本功能前提是自用側載，上架版須移除 voip 並停用浮窗。")
                    .font(.system(.footnote, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .tint(PedNativeTheme.iris)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 遮罩／未偵測主畫面用的單列 PiP 開關：標題＋一行狀態，
    /// 長說明收進披露，不再鋪成橘色文字牆。
    private var pipCompactToggleRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: pipEnabledBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("PiP 背景偵測")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(PedNativeTheme.ink)
                    Text(engine.pipStatusText)
                        .font(.system(size: 13, design: .rounded))
                        .foregroundStyle(engine.pipPhase == .failed
                            && engine.pipEnabled
                            ? PedNativeTheme.danger
                            : PedNativeTheme.ink2)
                        .lineLimit(1)
                }
            }
            .tint(PedNativeTheme.iris)
            .frame(minHeight: 44)
            DisclosureGroup(isExpanded: $pipInfoDisclosureOpen) {
                Text("切到背景會嘗試浮起預覽窗，不保證浮起。收起浮窗即暫停偵測。完整條件見說明。")
                    .font(.system(.footnote, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            } label: {
                Text("PiP 說明")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(PedNativeTheme.iris)
                    .frame(minHeight: 44, alignment: .leading)
            }
            .tint(PedNativeTheme.iris)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 偵測中正常畫面的 PiP 入口 pill：WebUI 設定 sheet 無
    /// 此開關，故原生 pill 常駐左上（chip 下方，無 chip 時
    /// 佔 chip 位），不遮底部停止鈕、不攔 BEV 中央關鍵區、
    /// 不與右上預覽重疊（寬上限 150，窄寬 320 亦容得下
    /// 150+預覽124+邊距）。半透明小 pill 仍遮左上小塊
    /// BEV 遠區，取捨換偵測中可達性；sheet/遮罩/備援開啟
    /// 時隱藏（那些畫面已有開關列或緊急停止優先）。
    /// 深度模型切換（原生層）：YOLO26n-depth（預設、
    /// metric）與 DepthAnythingV2（相對深度地面錨定、
    /// 永遠降級）並存，舊模型不刪。偵測中切換下次啟動
    /// 生效，閒置立即重載。
    private var depthBackendRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("深度模型")
                .font(.system(.headline, design: .rounded))
                .foregroundStyle(PedNativeTheme.ink)
            Picker("深度模型", selection: Binding(
                get: { engine.depthBackend },
                set: { engine.depthBackend = $0 })) {
                Text("YOLO26n-depth").tag(
                    DepthEstimator.Backend.yolo26Depth)
                Text("DepthAnythingV2").tag(
                    DepthEstimator.Backend.depthAnythingV2)
            }
            .pickerStyle(.segmented)
            .frame(minHeight: 44)
            Text(engine.depthBackend == .depthAnythingV2
                 ? "DepthAnythingV2：相對深度經地面幾何錨定轉距離，非公尺校準、永遠降級；錨定失敗時誠實無深度。偵測中切換下次啟動生效。"
                 : "YOLO26n-depth：metric 公尺深度（預設）。切換 DepthAnythingV2 不刪舊模型，隨時切回。")
                .font(.system(.footnote, design: .rounded))
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 自動步速開關（原生層，預設關）：GPS＋步態融合量測
    /// 步速，警告只提前不延後；只取速度在本機算，不存軌跡。
    private var autoSpeedToggleRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { engine.autoSpeedEnabled },
                                 set: { engine.autoSpeedEnabled = $0 })) {
                Text("自動步速（GPS＋步態）")
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink)
            }
            .tint(PedNativeTheme.iris)
            .frame(minHeight: 44)
            Text(engine.autoSpeedEnabled
                 ? "偵測期間用定位速度（GPS）與步態感測估計步速調整警告時機，訊號不足退回設定步速；只取速度數值在本機計算，不儲存、不上傳位置或軌跡，停止偵測即停止定位。"
                 : "關閉：使用設定步行速度，不請求定位權限。")
                .font(.system(.footnote, design: .rounded))
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Text(engine.speedStatusText)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .foregroundStyle(PedNativeTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 雷達地圖開關（原生層，預設關）：Apple 地圖快照貼
    /// 雷達地面，只顯示不判別，絕不進警告/綠燈/方向決策；
    /// 開啟才請求定位授權，位置傳給 Apple 載入地圖圖磚，
    /// 不儲存軌跡，停止偵測即停止定位與產圖。
    private var radarMapToggleRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { engine.radarMapEnabled },
                                 set: { engine.radarMapEnabled = $0 })) {
                Text("雷達地圖（Apple 地圖）")
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink)
            }
            .tint(PedNativeTheme.iris)
            .frame(minHeight: 44)
            Text(engine.radarMapEnabled
                 ? "偵測期間把 Apple 地圖貼在雷達地面（GPS 中心點釘雷達原點、1 公尺對 1 公尺），只顯示不判別障礙、不進警告決策；位置會傳給 Apple 載入地圖圖磚，不儲存軌跡，精度或方向不足時不顯示或淡化，停止偵測即停止定位與產圖。"
                 : "關閉：雷達不顯示地圖，不請求定位權限。")
                .font(.system(.footnote, design: .rounded))
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Text(engine.mapStatusText)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .foregroundStyle(PedNativeTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Metal 雷達開關（預設開）：原生 Metal 渲染雷達
    /// 場景（地面/地圖/格線/點雲/人物），失敗自動回
    /// WebGL；顯示 only，不進警告決策。
    private var metalRadarToggleRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { engine.metalRadarEnabled },
                set: { engine.metalRadarEnabled = $0 })) {
                Text("Metal 雷達渲染")
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink)
            }
            .tint(PedNativeTheme.iris)
            .frame(minHeight: 44)
            Text(engine.metalRadarFailed
                 ? "Metal 渲染失敗，已自動回退 WebGL 雷達；重新開啟開關可再試。"
                 : engine.metalRadarEnabled
                 ? "雷達場景由原生 Metal 渲染（地面/地圖/格線/點雲/人物），文字標籤仍由介面層繪製；失敗自動回 WebGL。"
                 : "關閉：雷達由 WebGL 渲染。")
                .font(.system(.footnote, design: .rounded))
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 雲端高斯輔助（預設關）：開啟後相機幀上傳雲端伺服器
    /// 算距離場，雷達顯示障礙形體；行人追蹤與警告仍本地，
    /// 斷線自動回本地。隱私：畫面離開手機，僅在開啟時。
    @State private var cloudURLText: String =
        CloudGaussianClient.shared.serverURL
    @State private var cloudTokenText: String =
        CloudGaussianClient.shared.token
    @State private var cloudModelText: String =
        CloudGaussianClient.shared.depthModel
    /// Jupyter JWT URL 遮罩判定（與儲存分流同口徑）：
    /// 含 jupyter 或 JWT 形狀即 SecureField，不明文顯示。
    private var cloudURLIsJupyter: Bool {
        CloudGaussianClient.looksLikeJupyterSecret(cloudURLText)
    }
    /// token 欄位判定與 transport 一致（v1.97）：只認
    /// isJupyterURL（https/wss Jupyter）才停用 token；
    /// 僅 eyJ 形狀的 wss URL 走原版協議、token 照用，
    /// 不因遮罩判定誤停。
    private var cloudURLIsJupyterTransport: Bool {
        CloudGaussianClient.isJupyterURL(cloudURLText)
    }
    private var cloudGaussianRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { engine.cloudGaussianEnabled },
                set: { engine.setCloudGaussianEnabled($0) })) {
                Text("雲端高斯障礙警告（上傳畫面）")
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink)
            }
            .tint(PedNativeTheme.iris)
            .frame(minHeight: 44)
            // Jupyter JWT URL 用 SecureField 遮罩（貼上即
            // 切換遮罩、存 Keychain）；原版 wss URL 維持
            // 一般欄位。改 URL 停手 1 秒自動斷舊連線重連。
            Group {
                if cloudURLIsJupyterTransport {
                    SecureField("Jupyter proxy URL（已遮罩）",
                                text: $cloudURLText)
                } else if cloudURLIsJupyter {
                    // 僅疑似 JWT（非 Jupyter transport）：
                    // 遮罩保護不變，文案不誤稱 Jupyter。
                    SecureField("雲端 URL（已遮罩，含疑似 JWT）",
                                text: $cloudURLText)
                } else {
                    TextField("wss://伺服器/ws 或 Jupyter proxy URL",
                              text: $cloudURLText)
                }
            }
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .onChange(of: cloudURLText) { _, v in
                CloudGaussianClient.shared.serverURL = v
            }
            Text("傳輸切換：填 wss:// 走原版協議；貼 Kaggle Jupyter proxy URL（含 session JWT，須 https 或 wss，明文 http/ws 被 ATS 擋）自動走 Jupyter transport，幀與結果格式不變。Jupyter URL 遮罩顯示並存入 Keychain（不進一般設定明文）；要換新 URL 全選貼上覆蓋，改完自動斷線重連。JWT 於 session 結束即失效，屆時需重貼新 URL；URL 等同 kernel 執行權，勿外流。")
                .font(.system(.footnote, design: .rounded))
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Picker("雲端深度模型", selection: $cloudModelText) {
                Text("DA3").tag("da3")
                Text("DepthPro2").tag("depthpro2")
            }
            .pickerStyle(.segmented)
            .onChange(of: cloudModelText) { _, v in
                CloudGaussianClient.shared.depthModel = v
            }
            SecureField("token（可空）", text: $cloudTokenText)
                .textFieldStyle(.roundedBorder)
                .disabled(cloudURLIsJupyterTransport)
                .opacity(cloudURLIsJupyterTransport ? 0.45 : 1)
                .onChange(of: cloudTokenText) { _, v in
                    CloudGaussianClient.shared.token = v
                }
            Text(cloudURLIsJupyterTransport
                 ? "Jupyter 模式：token 不用填（認證在 URL 的 JWT 內），此欄忽略。"
                 : "原版 wss 模式：token 可空，依伺服器設定填寫。")
                .font(.system(.footnote, design: .rounded))
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Text("開啟後偵測期間相機畫面以 H.264 視訊流上傳到你填的伺服器，雲端高斯距離場進障礙警告並畫在雷達上；本地只做行人識別。雲端開啟時本地深度模型不載入；雲端斷線或幀齡過高時自動載入本地深度接手，載入期間僅本地行人警告、障礙物未判斷，畫面會明示。實收 fps 顯示於雷達左上。")
                .font(.system(.footnote, design: .rounded))
                .foregroundStyle(PedNativeTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var showPiPRunningPill: Bool {
        engine.isRunning && scenePhase == .active
            && !webUILoadFailed && !sceneCoverVisible
            && !engine.webSettingsOpen && !pipSheetOpen
    }

    /// pill 短文案依 phase（failed 不假稱已開啟；armed
    /// 前景當下並未在浮起，只稱已武裝未浮起，不稱嘗試
    /// 浮起誤導為正在浮/切背景必浮；idle 明示重試中，
    /// 見 pipAnchorChip 的定期補武裝）。
    private var pipPillText: String {
        guard engine.pipEnabled else { return "PiP 關" }
        if engine.pipMultitaskingDeferredForNextStart {
            return "PiP 下次啟動生效"
        }
        switch engine.pipPhase {
        case .idle: return "PiP 未武裝·重試中"
        case .armed:
            if engine.pipPossible == false { return "PiP 可能不浮起" }
            if pipMultitaskingUnsupported { return "PiP 切背景將暫停" }
            if engine.pipMultitaskingCameraSupported == nil {
                return "PiP 多工相機確認中"
            }
            return "PiP 已武裝未浮起"
        case .active: return "PiP 顯示中"
        case .failed: return "PiP 未能浮起"
        case .dismissed: return "PiP 已收起"
        }
    }

    private var pipRunningPill: some View {
        VStack {
            HStack {
                Button {
                    pipSheetOpen = true
                } label: {
                    Text(showPiPAnchor ? "PiP ⚙" : pipPillText)
                        .font(.system(.footnote, design: .rounded).weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 44, minHeight: 44)
                        .frame(maxWidth: showPiPAnchor ? 64 : 150)
                }
                .foregroundStyle(engine.pipEnabled
                    && engine.pipPhase == .failed
                    ? PedNativeTheme.danger
                    : PedNativeTheme.ink)
                .pedNativeCapsule(fill: PedNativeTheme.glassOverWeb)
                .accessibilityLabel(
                    "PiP 視訊預覽設定，\(engine.pipStatusText)")
                .accessibilityHint(
                    "開啟 PiP 開關面板；偵測運行中開啟延至下次啟動偵測前啟用多工相機、本輪切背景暫停，關閉解除武裝並收窗，背景或鎖屏續跑中關閉即暫停偵測。切背景前請先關閉面板，面板開啟時浮窗可能無法浮起")
                Spacer()
            }
            Spacer()
        }
        // chip 與 pill 同列不上下疊：chip 在時 pill 排其右，
        // 單列高度，WebUI 頂部預留此列不重疊 banner。
        .padding(.leading, showPiPAnchor
                 ? 10 + min(pipChipWidth, 120) + 8 : 10)
        // compact（橫向小高度）chip 列上移，WebUI 頂部預留
        // 同步縮小（style.css landscape），BEV 不被頂部吃掉。
        .padding(.top, 12)
    }

    /// 偵測中 PiP 面板（原生 sheet，VO 模態由系統處理，
    /// chip 已 VO 隱藏不洩漏）：開關列 + 緊急停止 + 關閉。
    /// 面板開啟期間 BEV 被遮，明示先停下；面板不改變聲震
    /// 設定（仍依通道開關/靜音/可用性，偵測續跑），停止
    /// 永遠可達。切背景/鎖屏前警告先關面板：面板開啟時
    /// 浮窗可能無法浮起、偵測可能降級暫停且無浮窗提示。
    private var pipControlSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("此面板開啟期間畫面被遮，請先停下再操作；警告聲震依聲音/震動開關、靜音與通道可用性。切到背景或鎖屏前請先關閉此面板：面板開啟時浮窗可能無法浮起，偵測可能降級暫停且無浮窗提示。")
                        .font(.system(.footnote, design: .rounded))
                        .foregroundStyle(PedNativeTheme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    pipToggleRow
                    if engine.isRunning {
                        Button {
                            lastFallbackRunTapAt = Date()
                            engine.stop()
                            pipSheetOpen = false
                        } label: {
                            Text("■ 緊急停止")
                                .font(.system(.headline, design: .rounded))
                                .frame(maxWidth: .infinity,
                                       minHeight: 50)
                        }
                        .foregroundStyle(.white)
                        .pedNativeCapsule(fill: PedNativeTheme.danger)
                        .accessibilityLabel("緊急停止偵測")
                    }
                }
                .padding(20)
            }
            .background { PedNativeAtmosphere() }
            .navigationTitle("PiP 視訊預覽")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { pipSheetOpen = false }
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.light)
        .tint(PedNativeTheme.iris)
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
            || webUILoadFailed || pipSheetOpen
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
                    // 主畫面不顯示 PiP 字，但 label 必須留非空
                    // 文案，開始當下才不會縮成零尺寸。
                    chipText: pipChipText.isEmpty ? "PiP" : pipChipText,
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
                    // 寬上限 160 收斂左上遮擋：窄寬 320 下
                    // 10+160+預覽124+20=314 不重疊；高跟隨
                    // 動態字體。壓制時整體降 alpha（見
                    // pipChipSuppressed），保留階層供武裝。
                    .frame(width: max(88, min(pipChipWidth, 120)),
                           height: max(44, pipChipHeight))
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
        // 與預覽小窗同高（safe area 起算 69；compact 橫向
        // 小高度改 12 與 WebUI 頂部預留同步），左上不蓋右上
        // 預覽、不蓋底部停止鈕。
        .padding(.top, 12)
        // PiP 就緒判定要求祖先 alpha 累乘 > 0.01。0.02 太貼近
        // 門檻，且系統對近乎全透明的 source view 會在
        // avkit_videoRectInWindow 踩空。維持不可讀，但不低於
        // 已驗證可武裝的 0.18。
        .opacity(0.18)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 18)
                        .frame(minHeight: 50)
                }
                .foregroundStyle(.white)
                .pedNativeCapsule(fill: PedNativeTheme.danger)
                .accessibilityLabel("緊急停止偵測")
                .accessibilityHint("設定開啟中也可立即停止偵測")
                Spacer()
            }
            .padding(.leading, 12)
            .padding(.bottom, 132)
        }
    }

    // MARK: - 共用狀態明細（備援/遮罩）

    /// 完整降級理由＋模型/權限＋能力上限，逐行完整顯示不截斷。
    /// 降級理由排在 PiP 開關之前：PiP 開關列文案很長，
    /// 排前面會把安全降級理由擠到捲動區下方看不到。
    private var statusDetailLines: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !degradedReasons.isEmpty {
                DisclosureGroup(isExpanded: $degradeDisclosureOpen) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(degradedReasons, id: \.self) { reason in
                            Text("• \(reason)")
                                .font(.system(size: 14, design: .rounded))
                                .foregroundStyle(PedNativeTheme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 6)
                } label: {
                    Text("降級原因（\(degradedReasons.count) 項）")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(PedNativeTheme.ink)
                        .frame(minHeight: 44, alignment: .leading)
                }
                .tint(PedNativeTheme.iris)
                .animation(ExpressiveMotion.spatial,
                           value: degradeDisclosureOpen)
                Divider().background(PedNativeTheme.hairline)
            }
            pipCompactToggleRow
            DisclosureGroup(isExpanded: $moreSettingsDisclosureOpen) {
                VStack(alignment: .leading, spacing: 12) {
                    autoSpeedToggleRow
                    radarMapToggleRow
                    metalRadarToggleRow
                    depthBackendRow
                    cloudGaussianRow
                    Text(modelText)
                        .font(.system(size: 14, design: .rounded))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(hot.statusText)
                        .font(.system(size: 14, design: .rounded))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(hot.versionIdentityText(engine: engine))
                        .font(.system(size: 14, design: .rounded))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(cameraAuthText)
                        .font(.system(size: 14, design: .rounded))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(capabilityLimitText)
                        .font(.system(size: 14, design: .rounded))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 8)
            } label: {
                Text("更多設定與狀態")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink)
                    .frame(minHeight: 44, alignment: .leading)
            }
            .tint(PedNativeTheme.iris)
            .animation(ExpressiveMotion.spatial,
                       value: moreSettingsDisclosureOpen)
        }
        .foregroundStyle(PedNativeTheme.ink2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .pedNativeGlass(radius: 18)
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
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .foregroundStyle(PedNativeTheme.ink)
                    .pedNativeCapsule(fill: PedNativeTheme.well)
                    .accessibilityHint("開啟後未送達的暫停或恢復訊號會補發")
                }
                if !engine.vibrationOn {
                    Button {
                        engine.vibrationOn = true
                    } label: {
                        Text("開啟震動")
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .foregroundStyle(PedNativeTheme.ink)
                    .pedNativeCapsule(fill: PedNativeTheme.well)
                    .accessibilityHint("開啟後未送達的暫停或恢復訊號會補發")
                }
            }
        }
    }

    private func openMapFromSettings() {
        pendingMapOpen = true
        walkingSettingsOpen = false
        engine.webSettingsOpen = false
    }

    /// 走路 HUD 啟動/停止：與備援鈕共用成對閘門與防連按。
    private func handleWalkingStartStop() {
        if engine.isRunning {
            lastFallbackRunTapAt = Date()
            coverAwaitingFreshSinceUptime = nil
            engine.stop()
        } else if Date().timeIntervalSince(lastFallbackRunTapAt) >= 0.5 {
            lastFallbackRunTapAt = Date()
            guard hot.canStartDetection(engine: engine) else { return }
            engine.start()
            syncIdleTimer()
        }
    }

    private func handleWalkingSoundToggle() {
        if engine.soundOn && !engine.vibrationOn {
            return
        }
        engine.soundOn.toggle()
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
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .frame(maxWidth: .infinity, minHeight: 56)
        }
        .foregroundStyle(Color.white)
        .buttonStyle(PedPressButtonStyle())
        .pedNativeCapsule(fill: engine.isRunning
            ? PedNativeTheme.danger : PedNativeTheme.iris)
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
    private var coverStatusTitle: String {
        engine.isRunning ? "無法確認前方是否安全" : "偵測已暫停"
    }

    private var coverTopBar: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(engine.isRunning ? "未確認" : "未保護")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(PedNativeTheme.amber)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(PedNativeTheme.glassPanel))
                .overlay(Capsule().stroke(PedNativeTheme.hairline, lineWidth: 1))
            Spacer(minLength: 8)
            versionChipLabel
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private var soundTogglePill: some View {
        Button {
            if Date().timeIntervalSince(lastFallbackMuteTapAt) >= 0.5 {
                lastFallbackMuteTapAt = Date()
                if engine.soundOn && !engine.vibrationOn {
                    // 零通道防護：震動已關時不可再關聲音。
                } else {
                    engine.soundOn.toggle()
                }
            }
        } label: {
            Text(engine.soundOn ? "警告聲音" : "開啟聲音")
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(PedPressButtonStyle())
        .foregroundStyle(!engine.soundOn
            ? PedNativeTheme.amber : PedNativeTheme.ink)
        .pedNativeCapsule(fill: PedNativeTheme.glassPanel)
        .accessibilityLabel(engine.soundOn
            ? "停用警告聲音" : "啟用警告聲音")
        .accessibilityHint("只擋警告聲音，震動不受影響，狀態會保存")
    }

    private var showInterfaceButton: some View {
        Button {
            coverAwaitingFreshSinceUptime = nil
            sceneCoverVisible = false
            syncIdleTimer()
        } label: {
            Text(engine.isRunning
                 ? (coverFreshFrameConfirmed
                    ? "顯示介面"
                    : "等待新鮮結果…")
                 : "顯示介面")
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(PedPressButtonStyle())
        .foregroundStyle(PedNativeTheme.ink)
        .pedNativeCapsule(fill: PedNativeTheme.glassPanel)
        .disabled(engine.isRunning && !coverFreshFrameConfirmed)
        .opacity(engine.isRunning && !coverFreshFrameConfirmed ? 0.45 : 1)
        .accessibilityHint(engine.isRunning
            ? (coverFreshFrameConfirmed
               ? "回到主介面，狀態以橫幅為準"
               : "新鮮偵測結果確認前不可顯示介面，"
                 + "以免露出過期畫面；可先停止偵測")
            : "回到主介面，目前沒有在偵測保護")
    }

    private var sceneCover: some View {
        ZStack {
            PedNativeAtmosphere()
            VStack(spacing: 0) {
              coverTopBar
              ScrollView {
                VStack(spacing: 20) {
                    VStack(spacing: 10) {
                        Image(systemName: engine.isRunning
                              ? "exclamationmark.triangle.fill"
                              : "pause.circle.fill")
                            .font(.system(size: 36, weight: .semibold, design: .rounded))
                            .foregroundStyle(engine.isRunning
                                ? PedNativeTheme.amber
                                : PedNativeTheme.ink)
                            .accessibilityHidden(true)
                        Text(coverStatusTitle)
                            .font(.system(size: 32, weight: .semibold, design: .rounded))
                            .tracking(-0.4)
                            .foregroundStyle(PedNativeTheme.ink)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(engine.isRunning
                             ? "畫面尚未確認新鮮結果，請先停下"
                             : "目前沒有保護，請啟動鏡頭開始偵測")
                            .font(.system(size: 17, weight: .regular, design: .rounded))
                            .foregroundStyle(PedNativeTheme.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                    Text(engine.state.bannerText)
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(PedNativeTheme.ink)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity)
                        .background(fallbackBannerColor.opacity(0.12))
                        .clipShape(RoundedRectangle(
                            cornerRadius: 18, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18,
                                             style: .continuous)
                                .strokeBorder(PedNativeTheme.hairline,
                                              lineWidth: 1)
                        }
                        .accessibilityLabel("目前狀態：\(engine.state.bannerText)")
                    statusDetailLines
                    DisclosureGroup(isExpanded: $diagnosticsDisclosureOpen) {
                        webDiagnosticsPanel
                            .padding(.top, 8)
                    } label: {
                        Text("診斷 log")
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .foregroundStyle(PedNativeTheme.ink)
                            .frame(minHeight: 44, alignment: .leading)
                    }
                    .tint(PedNativeTheme.iris)
                    .padding(.horizontal, 4)
                }
                .foregroundStyle(PedNativeTheme.ink)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 16)
              }
              VStack(spacing: 10) {
                    channelReopenButtons
                    runStopButton
                    HStack(spacing: 10) {
                        soundTogglePill
                        showInterfaceButton
                    }
              }
              .padding(.horizontal, 16)
              .padding(.top, 12)
              .padding(.bottom, 12)
              .background(.ultraThinMaterial)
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
            PedNativeAtmosphere()
            VStack(spacing: 0) {
              coverTopBar
              ScrollView {
                VStack(spacing: 16) {
                    Text("介面未就緒")
                        .font(.system(size: 32, weight: .semibold, design: .rounded))
                        .tracking(-0.4)
                        .foregroundStyle(PedNativeTheme.ink)
                    Text(engine.state.bannerText)
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(PedNativeTheme.ink)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                        .background(fallbackBannerColor.opacity(0.16))
                        .clipShape(RoundedRectangle(
                            cornerRadius: 18, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18,
                                             style: .continuous)
                                .strokeBorder(PedNativeTheme.hairline,
                                              lineWidth: 1)
                        }
                        .accessibilityLabel("目前狀態：\(engine.state.bannerText)")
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
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .foregroundStyle(PedNativeTheme.danger)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                    } else if !engine.state.nearestTitle.isEmpty {
                        VStack(spacing: 4) {
                            Text(engine.state.nearestTitle)
                                .font(.system(size: 30, weight: .medium, design: .rounded))
                                .foregroundStyle(PedNativeTheme.ink)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                            if !engine.state.nearestDistance.isEmpty {
                                Text(engine.state.nearestDistance)
                                    .font(.system(size: 26, weight: .medium, design: .rounded))
                                    .foregroundStyle(PedNativeTheme.ink)
                                    .fixedSize(horizontal: false,
                                               vertical: true)
                            }
                            if !engine.state.nearestSub.isEmpty {
                                Text(engine.state.nearestSub)
                                    .font(.system(size: 15, design: .rounded))
                                    .foregroundStyle(PedNativeTheme.ink2)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false,
                                               vertical: true)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                    Text("顯示層（WebUI）未能載入或已凍結，無法靠畫面確認前方是否安全。原生偵測不靠顯示層，警告聲震依聲音/震動開關、靜音與通道可用性；請先停下，再重新載入介面或重新開啟 App。")
                        .font(.system(size: 15, design: .rounded))
                        .foregroundStyle(PedNativeTheme.ink2)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    statusDetailLines
                    webDiagnosticsPanel
                }
                .foregroundStyle(PedNativeTheme.ink)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 16)
              }
              VStack(spacing: 10) {
                    channelReopenButtons
                    runStopButton
                    HStack(spacing: 10) {
                        Button {
                            if Date().timeIntervalSince(lastFallbackRetryTapAt) >= 0.5 {
                                lastFallbackRetryTapAt = Date()
                                hot.manualReload(engine: engine,
                                                 phase: scenePhase)
                            }
                        } label: {
                            Text("重新載入介面")
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                                .frame(maxWidth: .infinity, minHeight: 48)
                        }
                        .foregroundStyle(PedNativeTheme.ink)
                        .pedNativeCapsule(
                            fill: PedNativeTheme.glassPanel)
                        .accessibilityHint("重新載入顯示層，偵測不受影響")
                        soundTogglePill
                    }
              }
              .padding(.horizontal, 16)
              .padding(.top, 12)
              .padding(.bottom, 12)
              .background(.ultraThinMaterial)
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// 診斷 log 面板：死因/content rule 錯誤/document URL/
    /// ready/ack 狀態 + 最近 log 行，附複製/分享按鈕回報定位。
    private var webDiagnosticsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("診斷 log")
                .font(.system(size: 17, weight: .semibold, design: .rounded))
            Text("死因：\(webDiag.lastCause)")
            Text("content rule 錯誤：\(webDiag.contentRuleError)")
            Text("document URL：\(webDiag.documentURL)")
            Text("ready：\(webDiag.readyState)")
            Text("ack：\(webDiag.ackState)")
            Text("熱更新：\(webDiag.hotUpdateState)")
            ForEach(Array(webDiag.lines.suffix(12).enumerated()),
                    id: \.offset) { _, line in
                Text(line)
                    .font(.system(size: 11, design: .monospaced))
            }
            HStack(spacing: 12) {
                Button {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": webDiag.exportText()]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(3600)])
                    logCopied = true
                } label: {
                    Text(logCopied ? "已複製 log" : "複製 log")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .foregroundStyle(PedNativeTheme.ink)
                .pedNativeCapsule(fill: PedNativeTheme.glassOverWeb)
                ShareLink(item: webDiag.exportText()) {
                    // 偵測中分享 sheet 會蓋停止鈕：停用並明示先停止

                    Text("分享 log")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .foregroundStyle(PedNativeTheme.ink)
                .pedNativeCapsule(fill: PedNativeTheme.glassOverWeb)
                .disabled(engine.isRunning)
                .accessibilityHint(engine.isRunning
                    ? "偵測中請先停止再分享 log" : "分享完整診斷 log")
            }
            if engine.isRunning {
                Text("偵測中分享已停用（避免蓋住停止鈕），請先停止；複製仍可用。")
            }
        }
        .font(.system(size: 13, design: .rounded))
        .foregroundStyle(PedNativeTheme.ink2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(PedNativeTheme.glassOverWeb)
        .clipShape(RoundedRectangle(cornerRadius: 18,
                                    style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(PedNativeTheme.hairline, lineWidth: 1)
        }
        .textSelection(.enabled)
        .onChange(of: webDiag.lines.last) { _, _ in logCopied = false }
    }

    /// 備援橫幅色只由原生等級決定；clear 且閘門未開不給綠（fail-closed）。
    /// clear 但已有即時降級理由（設定剛關通道/靜音等、publish 未跟上）
    /// 亦不給綠，避免過期綠。
    private var fallbackBannerColor: Color {
        switch engine.state.level {
        case .danger: return PedNativeTheme.danger
        case .caution, .degraded: return PedNativeTheme.amber
        case .clear:
            // stateStale 明示不給綠（degradedReasons 亦含凍結
            // 理由，雙重把關，watchdog 翻旗標即降級）；閘門
            // 未開/有降級理由時以 amber 警告色呈現，不給綠。
            return engine.state.gateReady && !stateStale
                && degradedReasons.isEmpty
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
        // 空字串會讓 UILabel 在開始武裝當下失去固有尺寸。
        // 畫面不顯示字，但本體必須留下可量測的非空內容。
        let resolved = chipText.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty ? "PiP" : chipText
        if label.text != resolved { label.text = resolved }
        label.accessibilityLabel = accessibilityText
        label.numberOfLines = 2
        label.adjustsFontForContentSizeCategory = true
        label.font = UIFontMetrics(forTextStyle: .caption1)
            .scaledFont(for: .systemFont(ofSize: 12, weight: .bold))
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.75
        label.textColor = .clear
        label.backgroundColor = .clear
        label.layer.borderColor = UIColor.clear.cgColor
    }
}

// MARK: - 步行導航原生 UI（v1.83，只提示不判別障礙）

/// 導航入口 pill / 導航膠囊：控制列上方，不遮頂部
/// 警告橫幅與底部停止鈕。結束一鍵可達；語音開關在
/// 膠囊與搜尋 sheet 皆可切。目的地不儲存。
@MainActor
private struct NavigationOverlayView: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ObservedObject var manager: NavigationManager
    var sheetStopVisible: Bool
    var onOpenSearch: () -> Void

    var body: some View {
        VStack {
            Spacer()
            if manager.isActive {
                // v1.87 Howard：走路提示膠囊大小跟上個版本
                // （v1.84 全寬）一樣，撤掉 v1.85 的 210pt
                // 縮寬（文字被截斷）；位置仍在擴張區，改坐
                // 在左下 GPS 小提示上方，不蓋住它。
                capsule
            } else {
                HStack {
                    Spacer()
                    Button(action: onOpenSearch) {
                        HStack(spacing: 6) {
                            Image(systemName:
                                "location.north.line.fill")
                            Text(entryText)
                                .font(.system(size: 16,
                                              weight: .semibold, design: .rounded))
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 48)
                    }
                    .foregroundStyle(PedNativeTheme.ink)
                    .pedNativeCapsule(
                        fill: PedNativeTheme.glassOverWeb)
                    .accessibilityLabel("步行導航，開啟搜尋目的地")
                    .accessibilityHint(
                        "請先停下再操作；導航只提示方向，"
                        + "障礙警告永遠優先")
                }
            }
        }
        .padding(.horizontal, 12)
        // v1.85 Howard：走路提示往下移入雷達擴張區底部；
        // v1.87 恢復 v1.84 全寬後改坐左下 GPS 小提示
        // 上方（84+76），不蓋 GPS（5 行亦然）；距離數字本身不變。
        // sheet 緊急停止鈕在左下時再上移避開。未導航的
        // 「導航」入口 pill 維持原位（右下、控制列上方）。
        .padding(.bottom, sheetStopVisible ? 196
            : (manager.isActive
                ? (verticalSizeClass == .compact ? 124 : 160)
                : (verticalSizeClass == .compact ? 124 : 84)))
    }

    private var entryText: String {
        if case .failed = manager.state {
            return "導航失敗 · 重試"
        }
        return "導航"
    }

    private var capsule: some View {
        HStack(spacing: 12) {
            Text(manager.arrowText)
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .foregroundStyle(PedNativeTheme.ink)
                .frame(minWidth: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(headlineText)
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detailText)
                    .font(.system(.footnote, design: .rounded))
                    .foregroundStyle(PedNativeTheme.ink2)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 6) {
                Button {
                    manager.voiceEnabled.toggle()
                } label: {
                    Image(systemName: manager.voiceEnabled
                          ? "speaker.wave.2.fill"
                          : "speaker.slash.fill")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .foregroundStyle(PedNativeTheme.ink)
                .accessibilityLabel(manager.voiceEnabled
                    ? "導航語音開，點按關閉"
                    : "導航語音關，點按開啟")
                Button {
                    manager.endNavigation()
                } label: {
                    Text("結束")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                }
                .foregroundStyle(.white)
                .pedNativeCapsule(fill: PedNativeTheme.danger)
                .accessibilityLabel("結束導航")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .pedNativeGlass(radius: 24, overWeb: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            "步行導航，\(headlineText)，\(detailText)")
    }

    private var headlineText: String {
        switch manager.state {
        case .routing:
            return manager.destinationName.isEmpty
                ? "規劃步行路線中…"
                : "規劃到\(manager.destinationName)的路線中…"
        case .arrived:
            return manager.instructionText
        default:
            if let dist = manager.distanceToTurnM {
                return "\(NavigationManager.distanceText(dist))"
                    + " · \(manager.instructionText)"
            }
            return manager.instructionText
        }
    }

    private var detailText: String {
        var parts: [String] = []
        if !manager.destinationName.isEmpty,
           manager.state == .navigating {
            parts.append("往\(manager.destinationName)")
        }
        if !manager.remainingText.isEmpty {
            parts.append(manager.remainingText)
        }
        if !manager.statusText.isEmpty {
            parts.append(manager.statusText)
        }
        return parts.joined(separator: " · ")
    }
}

/// 搜尋 sheet：輸入＋建議＋開始。開啟即請求定位
/// （使用者手勢）；選建議或按搜尋開始即規劃，成功
/// 自動收 sheet 露出膠囊。目的地不儲存。偵測中比照
/// PiP sheet 留原生緊急停止，sheet 蓋住畫面時停止
/// 永遠可達。
@MainActor
private struct NavigationSearchSheet: View {
    @ObservedObject var manager: NavigationManager
    @ObservedObject var engine: WarningEngine
    @Binding var isPresented: Bool
    var onEmergencyStop: () -> Void
    @State private var query = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("請先停下再操作。導航只提示方向，"
                         + "不判別障礙；障礙警告聲震永遠優先，"
                         + "警告中導航語音會被丟棄或立即停止，"
                         + "不補播。")
                        .font(.system(.footnote, design: .rounded))
                        .foregroundStyle(PedNativeTheme.ink2)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                    if engine.isRunning {
                        Button(action: onEmergencyStop) {
                            Text("■ 緊急停止")
                                .font(.system(.headline, design: .rounded))
                                .frame(maxWidth: .infinity,
                                       minHeight: 50)
                        }
                        .foregroundStyle(.white)
                        .pedNativeCapsule(
                            fill: PedNativeTheme.danger)
                        .accessibilityLabel("緊急停止偵測")
                    }
                    if !manager.gpsStatusText.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(manager.gpsStatusText)
                                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                .foregroundStyle(PedNativeTheme.danger)
                                .fixedSize(horizontal: false,
                                           vertical: true)
                            if manager.gpsNeedsSettings {
                                Button {
                                    if let url = URL(string:
                                        UIApplication
                                            .openSettingsURLString) {
                                        UIApplication.shared
                                            .open(url)
                                    }
                                } label: {
                                    Text("開啟系統設定")
                                        .font(.system(.headline, design: .rounded))
                                        .frame(maxWidth: .infinity,
                                               minHeight: 44)
                                }
                                .foregroundStyle(.white)
                                .pedNativeCapsule(
                                    fill: PedNativeTheme.amber)
                            }
                        }
                    }
                    TextField("目的地（地點或地址）",
                              text: $query)
                        .font(.system(size: 17, design: .rounded))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 50)
                        .background(PedNativeTheme.well)
                        .clipShape(RoundedRectangle(
                            cornerRadius: 14,
                            style: .continuous))
                        .submitLabel(.search)
                        .onSubmit {
                            manager.searchAndStart(query: query)
                        }
                        .onChange(of: query) { _, newValue in
                            manager.updateQuery(newValue)
                        }
                        .accessibilityLabel("目的地搜尋欄")
                    if manager.state == .routing
                        || manager.state == .searching
                            && !manager.statusText.isEmpty {
                        Text(manager.statusText)
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .foregroundStyle(PedNativeTheme.amber)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                    }
                    if case .failed(let message) = manager.state {
                        Text(message)
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .foregroundStyle(PedNativeTheme.danger)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                    }
                    ForEach(manager.suggestions) { suggestion in
                        Button {
                            manager.selectSuggestion(
                                id: suggestion.id)
                        } label: {
                            VStack(alignment: .leading,
                                   spacing: 2) {
                                Text(suggestion.title)
                                    .font(.system(size: 17,
                                                  weight: .semibold, design: .rounded))
                                    .foregroundStyle(
                                        PedNativeTheme.ink)
                                    .multilineTextAlignment(
                                        .leading)
                                if !suggestion.subtitle.isEmpty {
                                    Text(suggestion.subtitle)
                                        .font(.system(.footnote, design: .rounded))
                                        .foregroundStyle(
                                            PedNativeTheme.ink2)
                                        .multilineTextAlignment(
                                            .leading)
                                }
                            }
                            .frame(maxWidth: .infinity,
                                   minHeight: 48,
                                   alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                        }
                        .background(PedNativeTheme.well)
                        .clipShape(RoundedRectangle(
                            cornerRadius: 14,
                            style: .continuous))
                        .accessibilityLabel(
                            "導航到\(suggestion.title)，"
                            + suggestion.subtitle)
                    }
                    Button {
                        manager.searchAndStart(query: query)
                    } label: {
                        Text("搜尋並開始導航")
                            .font(.system(size: 17,
                                          weight: .semibold, design: .rounded))
                            .frame(maxWidth: .infinity,
                                   minHeight: 50)
                    }
                    .foregroundStyle(Color.white)
                    .pedNativeCapsule(fill: PedNativeTheme.iris)
                    .disabled(query.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
                    Toggle(isOn: Binding(
                        get: { manager.voiceEnabled },
                        set: { manager.voiceEnabled = $0 })) {
                        Text("語音轉彎提示")
                            .font(.system(.headline, design: .rounded))
                            .foregroundStyle(PedNativeTheme.ink)
                    }
                    .tint(PedNativeTheme.iris)
                    .frame(minHeight: 44)
                    if manager.isActive {
                        Button {
                            manager.endNavigation()
                            isPresented = false
                        } label: {
                            Text("結束導航")
                                .font(.system(.headline, design: .rounded))
                                .frame(maxWidth: .infinity,
                                       minHeight: 50)
                        }
                        .foregroundStyle(.white)
                        .pedNativeCapsule(
                            fill: PedNativeTheme.danger)
                    }
                    Text("目的地與路線只留記憶體，不儲存、"
                         + "不進警告決策；搜尋與路線請求會"
                         + "送給 Apple。結束導航即清除。")
                        .font(.system(.footnote, design: .rounded))
                        .foregroundStyle(PedNativeTheme.ink2)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                }
                .padding(20)
            }
            .background { PedNativeAtmosphere() }
            .navigationTitle("步行導航")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { isPresented = false }
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.light)
        .tint(PedNativeTheme.iris)
        .onAppear { manager.beginSearchSession() }
        .onChange(of: manager.state) { _, newState in
            if newState == .navigating {
                isPresented = false
            }
        }
    }
}
