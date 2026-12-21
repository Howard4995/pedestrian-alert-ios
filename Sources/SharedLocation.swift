import Foundation
import CoreLocation
import UIKit

/// 連續時鐘（mach_continuous_time，含睡眠）：安全新鮮度
/// 專用分域（Q7 共識）。systemUptime/host clock 睡眠停走，
/// 裝置睡醒後舊 clear/舊幀年齡被洗白成即時（檢查員20 P0）；
/// 凡「結果是否還新鮮、授權等待是否逾時、靜音剩餘」一律
/// 以此計。擷取時刻本身不換：幀 PTS/motion timestamp/
/// CLLocation.timestamp/OSM/持久化 wall deadline 維持原
/// 基準，只在接收/publish 時另記 continuous 錨點配對
/// （PairedFreshnessAnchor），年齡取既有與 continuous
/// 較大者。cooldown/retry 逐項語意不跟著全改（退避類
/// 已由 RoadAhead 連續時鐘處理者維持）。
enum ContinuousClock {
    private static let timebase: (numer: Double, denom: Double) = {
        var info = mach_timebase_info_data_t()
        _ = mach_timebase_info(&info)
        return (Double(info.numer), max(Double(info.denom), 1))
    }()
    static func now() -> TimeInterval {
        Double(mach_continuous_time())
            * timebase.numer / timebase.denom / 1e9
    }
}

/// paired anchor：擷取時刻（captureUptime，systemUptime/
/// host 基準，不改）＋接收當下雙時鐘。captureAgeAtReceive
/// 保留「收到時已多舊」，之後年齡 = 擷取年齡與
/// captureAgeAtReceive＋continuous 經過取大者：睡眠期間
/// uptime 停走也洗不白，牆鐘跳動亦不誤殺/續命。
struct PairedFreshnessAnchor: Equatable, Sendable {
    var captureUptime: TimeInterval
    var receivedUptime: TimeInterval
    var receivedContinuous: TimeInterval
    var captureAgeAtReceive: TimeInterval {
        max(0, receivedUptime - captureUptime)
    }
    init(captureUptime: TimeInterval,
         receivedUptime: TimeInterval,
         receivedContinuous: TimeInterval) {
        self.captureUptime = captureUptime
        self.receivedUptime = receivedUptime
        self.receivedContinuous = receivedContinuous
    }
    /// 接收當下配對（capture 為狀態時刻，接收為現在）。
    static func received(captureUptime: TimeInterval)
        -> PairedFreshnessAnchor {
        PairedFreshnessAnchor(
            captureUptime: captureUptime,
            receivedUptime:
                ProcessInfo.processInfo.systemUptime,
            receivedContinuous: ContinuousClock.now())
    }
    func ageSeconds(nowUptime: TimeInterval,
                    nowContinuous: TimeInterval) -> Double {
        max(nowUptime - captureUptime,
            captureAgeAtReceive
                + (nowContinuous - receivedContinuous))
    }
    func ageSecondsNow() -> Double {
        ageSeconds(
            nowUptime: ProcessInfo.processInfo.systemUptime,
            nowContinuous: ContinuousClock.now())
    }
    /// 距期限剩餘（秒，可負）：期限以年齡窗計。
    func remainingSeconds(window: TimeInterval,
                          nowUptime: TimeInterval,
                          nowContinuous: TimeInterval) -> Double {
        window - ageSeconds(nowUptime: nowUptime,
                            nowContinuous: nowContinuous)
    }
}

/// App 生命週期 epoch：進背景/鎖屏（protected data
/// 不可用）遞增。排隊中的 timer/下載/授權/JS 回呼在
/// 排程當下捕捉 epoch，執行時不符即丟棄，睡眠/背景
/// 前排的舊工作不得在喚醒後套用舊設定/舊狀態。
/// 授權對話框造成的 inactive 不遞增（非背景/鎖屏）。
final class AppLifecycleEpoch: @unchecked Sendable {
    static let shared = AppLifecycleEpoch()
    private let lock = NSLock()
    private var epoch = 0
    private var lastBumpContinuous: TimeInterval = 0
    private var lastBumpReason = "launch"
    private init() {
        let center = NotificationCenter.default
        center.addObserver(
            forName: UIApplication
                .didEnterBackgroundNotification,
            object: nil, queue: nil) { [weak self] _ in
            self?.bump(reason: "background")
        }
        center.addObserver(
            forName: UIApplication
                .protectedDataWillBecomeUnavailableNotification,
            object: nil, queue: nil) { [weak self] _ in
            self?.bump(reason: "lock")
        }
    }
    var current: Int {
        lock.lock(); defer { lock.unlock() }
        return epoch
    }
    func isCurrent(_ captured: Int) -> Bool {
        current == captured
    }
    @discardableResult
    func bump(reason: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        epoch += 1
        lastBumpContinuous = ContinuousClock.now()
        lastBumpReason = reason
        return epoch
    }
    var diagnosticText: String {
        lock.lock(); defer { lock.unlock() }
        return "lifecycleEpoch=\(epoch)"
            + " lastBump=\(lastBumpReason)"
            + "@cont\(String(format: "%.1f", lastBumpContinuous))"
    }
}

/// 共用定位語意（第21項後半）：SpeedFusion 與
/// RoadAhead 各持一個 CLLocationManager（回呼/信箱
/// 各自獨立），但授權狀態、精度、暫停、失敗分類
/// 一律走本檔同一套，不再各寫一份漂移：
/// - 授權：SharedLocationAuthorization 是唯一狀態
///   來源（自持一個只管授權、不啟動更新的 manager，
///   狀態永遠是系統現值；舊版 SpeedFusion manager
///   未建立時假報 notDetermined、RoadAhead 已拒絕
///   仍顯示「定位中」）。任一消費者 manager 的授權
///   回呼都回報中心，中心去重後廣播兩邊，開關 A
///   取得/失去授權，B 同步反應，不靠 B 自己的
///   manager 是否已建立。授權判定沿用第21項前半
///   RoadAhead.authorizationIssue（denied/restricted/
///   reducedAccuracy/notDetermined 分流），兩邊共用。
/// - 精度/暫停：統一走 RoadAhead.loadParams 降載表
///   （中心以預設 hot 參數算表：desiredAccuracy/
///   pauses/suspended 只由熱/低電量決定、與 hot 無關；
///   查詢間隔等 hot 欄位是 RoadAhead 專屬，其 handler
///   收到廣播後以自己 hot 參數重算，不直接套中心值）
///   （nominal/fair Best、lowPower/serious
///   NearestTenMeters、critical 停更新）。舊版
///   SpeedFusion 恆 Best 且不暫停，兩開關同開時
///   RoadAhead 的降載被抵銷、critical 仍全速 GPS。
///   pausesAutomatically 一律 false、distance/
///   heading filter 一律 None（理由見 RoadAhead
///   LoadParams：抑制回呼會假過期）。熱/低電量變化
///   由中心監聽通知廣播，RoadAhead 計時器輪詢為
///   背靠（refreshLoad 去重，兩路徑不重複套用）。
/// - 失敗分類：locationUnknown 為暫時性，兩邊都
///   不 latch、靠新鮮度過期降級（舊版 RoadAhead
///   一律 latch 清定位＋朝向、SpeedFusion 全忽略，
///   同一暫時錯誤兩種下場）；denied 走授權路徑；
///   headingFailure 只影響朝向。
/// 明示差異（消費者層，非 manager 層）：RoadAhead
/// 另啟 heading、失敗 latch 清投影縮回 6m；
/// SpeedFusion 另有 pedometer（不需定位授權，
/// 定位被拒/暫停時步態仍量測，文案明示來源），
/// GPS 失效靠估計過期回設定步速。兩邊皆
/// allowsBackgroundLocationUpdates=false、
/// activityType=.fitness（步行場景）。
enum SharedLocationPolicy {
    /// 定位失敗分類（純函式，ci 鏡像測試）。
    enum FailureKind: Equatable, Sendable {
        case transient       // locationUnknown：靠過期降級
        case denied          // 走授權路徑
        case headingFailure  // 只清朝向，不清定位
        case other           // Road latch、Speed 靠過期
    }

    static func failureKind(
        code: CLError.Code) -> FailureKind {
        switch code {
        case .locationUnknown: return .transient
        case .denied: return .denied
        case .headingFailure: return .headingFailure
        default: return .other
        }
    }

    static func failureKind(
        error: Error) -> FailureKind {
        guard let code = (error as? CLError)?.code else {
            return .other
        }
        return failureKind(code: code)
    }

    /// 是否應啟動定位更新：已授權、精確定位開啟、
    /// 非 critical 降載。reducedAccuracy 粗略座標對
    /// 兩邊都不可用（Road 查 30m 車路無意義且不得
    /// 送出、Speed GPS 閘門 hAcc≤65 必擋），不啟動
    /// 省電並由文案引導開啟精確位置。
    static func shouldRunLocationUpdates(
        issue: RoadAhead.AuthorizationIssue?,
        load: RoadAhead.LoadParams) -> Bool {
        issue == nil && !load.suspended
    }

    /// 統一 manager 設定：兩消費者 ensureManager 與
    /// 降載套用都走這裡，精度/暫停/filter 不再分叉。
    @MainActor
    static func configure(
        _ manager: CLLocationManager,
        load: RoadAhead.LoadParams) {
        manager.desiredAccuracy = load.desiredAccuracyM
        manager.distanceFilter = kCLDistanceFilterNone
        manager.headingFilter = kCLHeadingFilterNone
        manager.pausesLocationUpdatesAutomatically =
            load.pausesAutomatically
        manager.activityType = .fitness
        manager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
    }

    /// 降載變化時只重套精度/暫停（filter/activity
    /// 不變），與 configure 同源同值。
    @MainActor
    static func applyLoad(
        _ manager: CLLocationManager,
        load: RoadAhead.LoadParams) {
        manager.desiredAccuracy = load.desiredAccuracyM
        manager.pausesLocationUpdatesAutomatically =
            load.pausesAutomatically
    }
}

/// 授權狀態快照：status＋accuracyAuthorization
/// 一併讀，issue 為共用判定（nil=可用）。
struct SharedLocationAuthorizationState: Equatable {
    var status: CLAuthorizationStatus
    var accuracy: CLAccuracyAuthorization
    var issue: RoadAhead.AuthorizationIssue? {
        RoadAhead.authorizationIssue(
            status: status, accuracy: accuracy)
    }
    var isAuthorized: Bool {
        status == .authorizedWhenInUse
            || status == .authorizedAlways
    }
}

/// 唯一授權狀態來源＋降載廣播中心。消費者在 init
/// 註冊 handler（與 engine 同壽命，不解除註冊）；
/// handler 在 MainActor 執行。中心 manager 不啟動
/// 定位/朝向更新，只接收授權變化回呼與發出
/// requestWhenInUse（系統授權框全 App 只跳一次，
/// 兩開關共用同一請求路徑）。
@MainActor
final class SharedLocationAuthorization:
    NSObject, CLLocationManagerDelegate {
    static let shared = SharedLocationAuthorization()

    /// CLLocationManager 延後建立（v1.42）：init 與
    /// handler 註冊不建 manager，首幀後
    /// activateIfNeeded 或首次讀 state/請求授權才建，
    /// 冷啟動首幀前主執行緒不碰 CoreLocation。
    private var managerStorage: CLLocationManager?
    private var manager: CLLocationManager {
        if let managerStorage { return managerStorage }
        let created = CLLocationManager()
        created.delegate = self
        managerStorage = created
        if lastBroadcastState == nil {
            lastBroadcastState = SharedLocationAuthorizationState(
                status: created.authorizationStatus,
                accuracy: created.accuracyAuthorization)
        }
        if lastBroadcastLoad == nil {
            lastBroadcastLoad = currentLoadParams()
        }
        return created
    }

    /// 首幀後啟用：建立 manager 並種下廣播基準，
    /// 之後授權變化回呼去重廣播（冪等）。
    func activateIfNeeded() {
        _ = manager
    }
    private var authorizationHandlers:
        [UUID: @MainActor (SharedLocationAuthorizationState)
            -> Void] = [:]
    private var loadHandlers:
        [UUID: @MainActor (RoadAhead.LoadParams) -> Void] = [:]
    private var lastBroadcastState:
        SharedLocationAuthorizationState?
    private var lastBroadcastLoad: RoadAhead.LoadParams?

    private override init() {
        super.init()
        // 不建 CLLocationManager、不讀授權現值（延後
        // 到 activateIfNeeded/首次使用，v1.42）；熱/
        // 低電量觀察者註冊本身輕量，保留。
        let center = NotificationCenter.default
        center.addObserver(
            forName: ProcessInfo
                .thermalStateDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshLoad()
            }
        }
        center.addObserver(
            forName: Notification.Name
                .NSProcessInfoPowerStateDidChange,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshLoad()
            }
        }
    }

    /// 系統現值，永遠可讀（不依賴消費者 manager
    /// 是否已建立）。
    var state: SharedLocationAuthorizationState {
        SharedLocationAuthorizationState(
            status: manager.authorizationStatus,
            accuracy: manager.accuracyAuthorization)
    }

    /// 系統定位服務全域開關（設定＞隱私權＞定位服務）：
    /// 關閉時 requestWhenInUse 不跳框、guidance 須引導
    /// 開啟服務本身，不得誤稱等授權。
    var locationServicesEnabled: Bool {
        CLLocationManager.locationServicesEnabled()
    }

    /// 診斷 log 欄位（Q7-6）：授權現值/服務/epoch。
    var diagnosticText: String {
        let st = state
        return "locAuth=\(st.status.rawValue)"
            + " accuracy=\(st.accuracy.rawValue)"
            + " issue=\(String(describing: st.issue))"
            + " services=\(locationServicesEnabled)"
            + " " + AppLifecycleEpoch.shared.diagnosticText
    }

    func currentLoadParams() -> RoadAhead.LoadParams {
        RoadAhead.loadParams(
            thermal: ProcessInfo.processInfo.thermalState,
            lowPower: ProcessInfo.processInfo
                .isLowPowerModeEnabled)
    }

    /// 唯一授權請求點：只有 AuthorizationCoordinator
    /// 可呼叫（消費者不得自行 request）；notDetermined
    /// 才請求，其餘狀態系統不再跳框，由 guidance
    /// 引導至設定。回 true 表示請求實際發出，
    /// 協調者才可清 pending 該項。
    @discardableResult
    func requestAuthorization() -> Bool {
        guard manager.authorizationStatus == .notDetermined
        else { return false }
        manager.requestWhenInUseAuthorization()
        return true
    }

    func registerAuthorizationHandler(
        _ handler: @escaping @MainActor
            (SharedLocationAuthorizationState) -> Void) {
        authorizationHandlers[UUID()] = handler
    }

    func registerLoadHandler(
        _ handler: @escaping @MainActor
            (RoadAhead.LoadParams) -> Void) {
        loadHandlers[UUID()] = handler
    }

    /// 消費者 manager 的授權回呼回報：重讀現值、
    /// 有變化才廣播（中心自己 manager 的回呼亦走
    /// 此路，去重防兩邊回呼重複觸發消費者）。
    func noteAuthorizationChange() {
        ProbeLog.hit("noteAuthChange")
        let current = state
        guard current != lastBroadcastState else { return }
        lastBroadcastState = current
        for handler in authorizationHandlers.values {
            handler(current)
        }
    }

    /// 熱/低電量刷新：通知與 RoadAhead 計時器輪詢
    /// 共用，參數未變不廣播。
    func refreshLoad() {
        let load = currentLoadParams()
        guard load != lastBroadcastLoad else { return }
        lastBroadcastLoad = load
        for handler in loadHandlers.values {
            handler(load)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(
        _ manager: CLLocationManager) {
        Task(priority: .utility) { @MainActor [weak self] in
            self?.noteAuthorizationChange()
        }
    }

    /// 羅盤校正對話框永不在偵測中跳（Q7-4）：朝向品質
    /// 由 headingAccuracy 把關降級，不以系統校正框打斷
    /// 行走警告。消費者 manager（SpeedFusion 本檔範圍；
    /// RoadAhead 由 Q4 同步）一律回 false。
    nonisolated func locationManagerShouldDisplayHeadingCalibration(
        _ manager: CLLocationManager) -> Bool {
        false
    }
}

/// 授權種類：pending 為集合，location 與 motion
/// 共用同一 redeem 點、一次只跳一個系統框。
enum AuthorizationKind: Hashable, Sendable {
    case location, motion
}

/// 步態授權狀態（CMPedometer.authorizationStatus
/// 的映射，SpeedFusion 負責轉換；unavailable =
/// 裝置不支援步數計量）。
enum MotionAuthorizationState: Equatable, Sendable {
    case notDetermined, denied, restricted
    case authorized, unavailable
}

/// 授權決策純函式（ci/test_shared_location.py 矩陣
/// 鏡像）：單一協調者/gate 的全部判定在此，消費者
/// 不得自行 request。偵測中一律只登記 pending、
/// 不跳框（road 與 auto-speed 同一 defer 入口）；
/// idle redeem（停止偵測尾段＋didBecomeActive）
/// 一次兌現一項，request 實際發出後協調者才清
/// 該項；兩開關皆關時 pending 全取消。冷啟動
/// persisted-on 不自動跳框，motion 以明確按鈕
/// （explicitMotionRequest）打破跨 session 迴圈。
/// guidance 為純推導（center 狀態＋motion＋開關＋
/// pending/awaiting），不是保留的舊 snapshot。
enum AuthorizationPlan {
    enum Trigger: Equatable, Sendable {
        case coldLaunch          // 不跳框、不登記
        case consumerEnabled     // 開關關→開明確手勢
        case detectionStarted    // 偵測啟動：一律 defer
        case idleRedeem          // 停止尾段/didBecomeActive
        case explicitMotionRequest  // 「授權步態」按鈕
        case explicitLocationRequest  // 「授權定位」按鈕
        case stateChanged        // 只修剪 pending/awaiting
    }

    /// awaiting 寬限：回 .active 後仍 notDetermined 超過
    /// 此秒數（continuous 計）視為對話框已消失未決，
    /// 退回 pending 可再兌現，不永久卡 awaiting。
    static let awaitingGraceAfterActiveS: TimeInterval = 15
    /// stop-tail redeem 沉降窗：停止後此窗內立即 start，
    /// 授權框不得打斷（協調者延後實際發出，見下）。
    static let redeemSettleS: TimeInterval = 0.8

    struct Context: Equatable, Sendable {
        var isDetecting: Bool
        var appActive: Bool
        var roadEnabled: Bool
        var autoSpeedEnabled: Bool
        var locationIssue: RoadAhead.AuthorizationIssue?
        var motionState: MotionAuthorizationState
        var motionIssue: String?
        /// 系統定位服務全域開關（預設 true 相容既有
        /// 建構點；協調者以中心現值覆寫）。
        var locationServicesEnabled: Bool = true
        /// motion probe 已失敗/未跳框：pending 保留但
        /// 不自動 redeem，guidance 恢復「授權步態」
        /// 按鈕由使用者明確重試（防 redeem 迴圈）。
        var motionProbeFailed: Bool = false
    }

    struct Decision: Equatable, Sendable {
        var pendingAfter: Set<AuthorizationKind>
        var awaitingAfter: Set<AuthorizationKind>
        var requestNow: AuthorizationKind?
        var guidanceText: String?
        var needsSettings: Bool
        var needsMotionRequest: Bool
        /// 冷啟動 persisted-on＋notDetermined 的明確
        /// 「授權定位」按鈕欄位（不自動跳框）。
        var needsLocationRequest: Bool = false
        var voiceOverText: String?
        /// 本輪逾時退回 pending 的 awaiting 項（診斷）。
        var expiredAwaiting: Set<AuthorizationKind> = []
    }

    static func decide(
        trigger: Trigger, context: Context,
        pending: Set<AuthorizationKind>,
        awaiting: Set<AuthorizationKind>,
        awaitingIssuedContinuous:
            [AuthorizationKind: TimeInterval] = [:],
        nowContinuous: TimeInterval = 0,
        appBecameActiveContinuous: TimeInterval? = nil)
        -> Decision {
        let needed = neededKinds(context)
        var pendingAfter = pending.intersection(needed)
        var awaitingAfter = awaiting.intersection(needed)
        // awaiting 逾時退 pending：已回 .active 且仍
        // notDetermined（needed 內）超過寬限，對話框
        // 視為已消失未決；inactive（框還開著）不逾時。
        var expiredAwaiting: Set<AuthorizationKind> = []
        if context.appActive, let becameActive =
            appBecameActiveContinuous {
            for kind in awaitingAfter {
                let issued = awaitingIssuedContinuous[kind]
                    ?? becameActive
                if nowContinuous - max(issued, becameActive)
                    > awaitingGraceAfterActiveS {
                    expiredAwaiting.insert(kind)
                }
            }
            awaitingAfter.subtract(expiredAwaiting)
            pendingAfter.formUnion(expiredAwaiting)
        }
        var requestNow: AuthorizationKind?
        // single-flight：awaiting 非空（未逾時）一律
        // 不再發第二框，needed 其餘項留 pending。
        let singleFlightBlocked = !awaitingAfter.isEmpty
        switch trigger {
        case .coldLaunch:
            // persisted-on 冷啟動不跳框、不登記 pending
            // （didBecomeActive redeem 只兌現 pending，
            // 不會在 launch 跳框）；guidance 引導按鈕。
            pendingAfter = []
        case .consumerEnabled:
            if context.isDetecting || !context.appActive
                || singleFlightBlocked {
                pendingAfter.formUnion(
                    needed.subtracting(awaitingAfter))
            } else if let kind = firstNeeded(needed) {
                requestNow = kind
                pendingAfter.formUnion(
                    needed.subtracting([kind]))
                pendingAfter.remove(kind)
            }
        case .detectionStarted:
            pendingAfter.formUnion(needed)
        case .idleRedeem:
            // pending 只在停止偵測＋回前景兌現一框
            // （location 先於 motion）；awaiting 未決
            // 不疊框；probe 失敗的 motion 不自動 redeem
            // （等明確按鈕，防失敗迴圈），location 照常。
            let redeemable = context.motionProbeFailed
                ? pendingAfter.subtracting([.motion])
                : pendingAfter
            if !context.isDetecting, context.appActive,
               !singleFlightBlocked,
               let kind = firstNeeded(redeemable) {
                requestNow = kind
                pendingAfter.remove(kind)
            }
        case .explicitMotionRequest:
            if needed.contains(.motion) {
                if context.isDetecting || !context.appActive
                    || singleFlightBlocked {
                    pendingAfter.insert(.motion)
                } else {
                    requestNow = .motion
                    pendingAfter.remove(.motion)
                }
            }
        case .explicitLocationRequest:
            if needed.contains(.location) {
                if context.isDetecting || !context.appActive
                    || singleFlightBlocked {
                    pendingAfter.insert(.location)
                } else {
                    requestNow = .location
                    pendingAfter.remove(.location)
                }
            }
        case .stateChanged:
            break
        }
        if let requestNow {
            awaitingAfter.insert(requestNow)
        }
        let guidance = guidance(
            context: context, pending: pendingAfter,
            awaiting: awaitingAfter)
        return Decision(
            pendingAfter: pendingAfter,
            awaitingAfter: awaitingAfter,
            requestNow: requestNow,
            guidanceText: guidance.text,
            needsSettings: guidance.needsSettings,
            needsMotionRequest: guidance.needsMotionRequest,
            needsLocationRequest:
                guidance.needsLocationRequest,
            voiceOverText: guidance.voiceOverText,
            expiredAwaiting: expiredAwaiting)
    }

    /// 尚待請求的授權：location 供 road/auto-speed
    /// 共用，motion 只供 auto-speed 步態。
    static func neededKinds(
        _ context: Context) -> Set<AuthorizationKind> {
        var needed: Set<AuthorizationKind> = []
        if (context.roadEnabled || context.autoSpeedEnabled),
           context.locationServicesEnabled,
           context.locationIssue == .notDetermined {
            needed.insert(.location)
        }
        if context.autoSpeedEnabled,
           context.motionState == .notDetermined {
            needed.insert(.motion)
        }
        return needed
    }

    /// 一次一框的優先序：location 先於 motion。
    private static func firstNeeded(
        _ kinds: Set<AuthorizationKind>)
        -> AuthorizationKind? {
        if kinds.contains(.location) { return .location }
        if kinds.contains(.motion) { return .motion }
        return nil
    }

    /// guidance 純推導：任一相關開關開啟且授權有
    /// 問題才有文案；授權未給絕不宣稱會查詢車路。
    static func guidance(
        context: Context,
        pending: Set<AuthorizationKind>,
        awaiting: Set<AuthorizationKind>)
        -> (text: String?, needsSettings: Bool,
            needsMotionRequest: Bool,
            needsLocationRequest: Bool,
            voiceOverText: String?) {
        guard context.roadEnabled
                || context.autoSpeedEnabled else {
            return (nil, false, false, false, nil)
        }
        var parts: [String] = []
        var needsSettings = false
        var needsMotionRequest = false
        var needsLocationRequest = false
        // 授權前受影響範圍四象限（road×autoSpeed）與
        // 實際量測一致：autoSpeed 且步態已授權時步態
        // 仍量測，不得宣稱使用設定值；road 關閉時不
        // 提查詢車路。scope 只描述定位不可用後果。
        var scope: [String] = []
        if context.roadEnabled {
            scope.append("道路層維持 6 公尺")
        }
        if context.autoSpeedEnabled {
            scope.append(
                context.motionState == .authorized
                ? "GPS 步速不可用、步態量測仍可用"
                : "步速使用設定值")
        }
        let scopeText = scope.joined(separator: "、")
        let queryClause = context.roadEnabled
            ? "，不查詢車路" : ""
        // 系統定位服務全域關閉：請求不跳框，引導開啟
        // 服務本身（與 denied/restricted 分流）。
        if !context.locationServicesEnabled {
            needsSettings = true
            parts.append("系統定位服務已關閉：\(scopeText)，"
                + "請至系統設定開啟定位服務")
        } else {
        switch context.locationIssue {
        case .denied:
            needsSettings = true
            parts.append("定位未授權：\(scopeText)，"
                + "請至系統設定開啟定位授權")
        case .restricted:
            needsSettings = true
            parts.append("定位受系統限制：\(scopeText)，"
                + "請至系統設定檢查定位限制")
        case .reducedAccuracy:
            needsSettings = true
            // precise-off 只有設定路徑：系統不再跳框，
            // 不給授權按鈕假裝可就地開啟。
            parts.append("精確定位已關閉：\(scopeText)，"
                + "請至系統設定開啟精確位置"
                + "（App 內無法開啟）")
        case .notDetermined:
            if awaiting.contains(.location) {
                parts.append("等待定位授權回應：授權前"
                    + "\(scopeText)\(queryClause)")
            } else if pending.contains(.location)
                        || context.isDetecting {
                parts.append("定位授權待停止偵測後請求："
                    + "目前\(scopeText)\(queryClause)")
            } else {
                // 冷啟動 persisted-on：明確按鈕欄位，
                // 不自動跳框、不要求重切開關。
                needsLocationRequest = true
                parts.append("定位授權尚未決定：請按"
                    + "「授權定位」；授權前\(scopeText)"
                    + queryClause)
            }
        case nil:
            break
        }
        }
        if context.autoSpeedEnabled {
            switch context.motionState {
            case .denied, .restricted:
                needsSettings = true
                parts.append("步態授權未開啟：步態量測"
                    + "不可用，請至系統設定開啟"
                    + "「健身與運動」")
            case .unavailable:
                parts.append("此裝置不支援步數計量："
                    + "步態量測不可用")
            case .notDetermined:
                if awaiting.contains(.motion) {
                    parts.append("等待步態授權回應："
                        + "授權前使用設定步速")
                } else if context.motionProbeFailed,
                          !context.isDetecting {
                    // probe 完成/錯誤仍未授權：退回
                    // pending 並恢復明確按鈕，不自動重試。
                    needsMotionRequest = true
                    parts.append("步態授權未完成：請按"
                        + "「授權步態」重試，目前使用設定步速")
                } else if pending.contains(.motion)
                            || context.isDetecting {
                    parts.append("步態授權待停止偵測後"
                        + "請求：目前使用設定步速")
                } else {
                    needsMotionRequest = true
                    parts.append("步態授權尚未決定："
                        + "請按「授權步態」")
                }
            case .authorized:
                break
            }
            if let motionIssue = context.motionIssue,
               context.motionState != .denied,
               context.motionState != .restricted,
               context.motionState != .unavailable {
                parts.append(motionIssue)
            }
        }
        guard !parts.isEmpty else {
            return (nil, false, false, false, nil)
        }
        let text = parts.joined(separator: "；")
        return (text, needsSettings, needsMotionRequest,
                needsLocationRequest,
                "授權提示：" + text)
    }
}

/// 授權健康快照（idle/cold-start 主畫面可見欄位先備，
/// Q7-4）：road auth issue 不只在偵測中 guidance，
/// 閒置/冷啟動亦可讀；start 永不被授權擋（核心偵測
/// 照常、輔助降級），startBlockedByAuthorization 恆
/// false 明示，不做 awaiting gate、不自動補 start。
struct AuthorizationHealth: Equatable {
    var roadAuthorizationIssue:
        RoadAhead.AuthorizationIssue?
    var motionState: MotionAuthorizationState
    var locationServicesEnabled: Bool
    var pending: Set<AuthorizationKind>
    var awaiting: Set<AuthorizationKind>
    var awaitingAgeContinuousS: Double?
    var guidanceText: String?
    var needsSettings: Bool
    var needsMotionRequest: Bool
    var needsLocationRequest: Bool
    var voiceOverText: String?
    var lifecycleEpoch: Int
    var startBlockedByAuthorization: Bool = false
}

/// 單一授權協調者：pending/awaiting 集合的唯一
/// 持有者，請求權集中於此（location 經共用中心、
/// motion 經注入的 probe），消費者不得自行
/// request。MainActor 同步執行，一次一框
/// （single-flight：awaiting 非空不重發）；request
/// 實際發出（回 true）後才清 pending 該項並記
/// awaiting 發出 continuous 時刻，未發出保留待
/// redeem。狀態變化以 onChange 通知 Engine
/// 重推導 guidance（prune/derive 不回呼，避免遞迴）。
/// stop-tail redeem 沉降：idleRedeem 決定發框後延
/// redeemSettleS 才實際發出，窗內 detectionStarted
/// （立即再 start）取消發出、退回 pending 延到下次
/// 停止，授權框不打斷新一輪偵測。
@MainActor
final class AuthorizationCoordinator {
    private(set) var pending: Set<AuthorizationKind> = []
    private(set) var awaiting: Set<AuthorizationKind> = []
    /// awaiting 發出時刻（continuous）：逾時判定用。
    private(set) var awaitingIssuedContinuous:
        [AuthorizationKind: TimeInterval] = [:]
    /// 最近回 .active 的 continuous 時刻（逾時寬限起點）。
    private var appBecameActiveContinuous: TimeInterval?
    /// motion probe 失敗 latch（按鈕恢復、不自動 redeem）。
    private(set) var motionProbeFailed = false
    /// 偵測世代：start 遞增，沉降中 redeem 以此取消。
    private(set) var detectionEpoch = 0
    private var redeemSettleTask: Task<Void, Never>?
    private var redeemSettleKind: AuthorizationKind?
    /// motion probe（SpeedFusion 注入）：實際觸發
    /// 步態授權框回 true。真機行為未驗，見回報。
    var motionProbe: (() -> Bool)?
    var onChange: (() -> Void)?

    init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appBecameActiveContinuous =
                    ContinuousClock.now()
            }
        }
    }

    /// context 正規化：定位服務全域開關與 probe 失敗
    /// 以協調者/中心現值覆寫，引擎建構點不需改。
    private func normalized(
        _ context: AuthorizationPlan.Context)
        -> AuthorizationPlan.Context {
        var context = context
        context.locationServicesEnabled =
            SharedLocationAuthorization.shared
                .locationServicesEnabled
        context.motionProbeFailed = motionProbeFailed
        if context.appActive,
           appBecameActiveContinuous == nil {
            appBecameActiveContinuous = ContinuousClock.now()
        }
        return context
    }

    @discardableResult
    func handle(
        _ trigger: AuthorizationPlan.Trigger,
        context rawContext: AuthorizationPlan.Context)
        -> AuthorizationPlan.Decision {
        let context = normalized(rawContext)
        if trigger == .detectionStarted {
            detectionEpoch += 1
            cancelRedeemSettle(restorePending: true)
        }
        if trigger == .explicitMotionRequest {
            motionProbeFailed = false
        }
        let decision = AuthorizationPlan.decide(
            trigger: trigger, context: normalized(context),
            pending: pending, awaiting: awaiting,
            awaitingIssuedContinuous:
                awaitingIssuedContinuous,
            nowContinuous: ContinuousClock.now(),
            appBecameActiveContinuous:
                appBecameActiveContinuous)
        for kind in decision.expiredAwaiting {
            awaitingIssuedContinuous[kind] = nil
        }
        if let kind = decision.requestNow {
            if trigger == .idleRedeem {
                // 沉降延後實際發出：先登記 awaiting
                // （single-flight 擋第二框），窗內 start
                // 取消並退回 pending。
                pending = decision.pendingAfter
                awaiting = decision.awaitingAfter
                awaitingIssuedContinuous[kind] =
                    ContinuousClock.now()
                scheduleRedeemSettle(kind: kind)
            } else {
                issue(kind, decision: decision)
            }
        } else {
            pending = decision.pendingAfter
            awaiting = decision.awaitingAfter
            pruneIssuedTimestamps()
        }
        onChange?()
        return decision
    }

    private func issue(
        _ kind: AuthorizationKind,
        decision: AuthorizationPlan.Decision) {
        let issued: Bool
        switch kind {
        case .location:
            issued = SharedLocationAuthorization.shared
                .requestAuthorization()
        case .motion:
            issued = motionProbe?() ?? false
        }
        if issued {
            pending = decision.pendingAfter
            awaiting = decision.awaitingAfter
            awaitingIssuedContinuous[kind] =
                ContinuousClock.now()
        } else {
            // 未實際發出：保留該項待 redeem，
            // 不假裝已請求。motion probe 未發出視為
            // probe 失敗，恢復按鈕不自動重試。
            pending = decision.pendingAfter.union([kind])
            awaiting = decision.awaitingAfter
                .subtracting([kind])
            awaitingIssuedContinuous[kind] = nil
            if kind == .motion { motionProbeFailed = true }
        }
        pruneIssuedTimestamps()
    }

    private func scheduleRedeemSettle(
        kind: AuthorizationKind) {
        redeemSettleTask?.cancel()
        redeemSettleKind = kind
        let epoch = detectionEpoch
        let lifecycle = AppLifecycleEpoch.shared.current
        redeemSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(
                AuthorizationPlan.redeemSettleS * 1e9))
            guard let self, !Task.isCancelled else { return }
            self.redeemSettleTask = nil
            self.redeemSettleKind = nil
            // 窗內 start（epoch 變）或進背景/鎖屏
            // （lifecycle epoch 變）：不發框，退回
            // pending 延到下次停止+回前景。
            guard self.detectionEpoch == epoch,
                  AppLifecycleEpoch.shared
                    .isCurrent(lifecycle),
                  self.awaiting.contains(kind) else {
                if self.awaiting.contains(kind) {
                    self.awaiting.remove(kind)
                    self.pending.insert(kind)
                    self.awaitingIssuedContinuous[kind] = nil
                    self.onChange?()
                }
                return
            }
            let issued: Bool
            switch kind {
            case .location:
                issued = SharedLocationAuthorization.shared
                    .requestAuthorization()
            case .motion:
                issued = self.motionProbe?() ?? false
            }
            if issued {
                self.awaitingIssuedContinuous[kind] =
                    ContinuousClock.now()
            } else {
                self.awaiting.remove(kind)
                self.pending.insert(kind)
                self.awaitingIssuedContinuous[kind] = nil
                if kind == .motion {
                    self.motionProbeFailed = true
                }
            }
            self.onChange?()
        }
    }

    private func cancelRedeemSettle(restorePending: Bool) {
        guard redeemSettleTask != nil else { return }
        redeemSettleTask?.cancel()
        redeemSettleTask = nil
        if restorePending, let kind = redeemSettleKind,
           awaiting.contains(kind) {
            awaiting.remove(kind)
            pending.insert(kind)
            awaitingIssuedContinuous[kind] = nil
        }
        redeemSettleKind = nil
    }

    /// motion probe 完成/錯誤（SpeedFusion 回報）：
    /// 仍 notDetermined 一律退回 pending＋probeFailed，
    /// guidance 恢復「授權步態」按鈕；已授權/已拒絕
    /// 清 awaiting/pending 該項（prune 同步）。
    func noteMotionProbeFinished(
        context rawContext: AuthorizationPlan.Context) {
        let context = normalized(rawContext)
        awaiting.remove(.motion)
        awaitingIssuedContinuous[.motion] = nil
        if context.motionState == .notDetermined,
           context.autoSpeedEnabled {
            pending.insert(.motion)
            motionProbeFailed = true
        } else {
            pending.remove(.motion)
            motionProbeFailed = false
        }
        onChange?()
    }

    /// 明確「授權定位」按鈕（冷啟動 persisted-on）。
    @discardableResult
    func requestLocationAuthorizationFromUser(
        context: AuthorizationPlan.Context)
        -> AuthorizationPlan.Decision {
        handle(.explicitLocationRequest, context: context)
    }

    /// 健康快照（idle/cold-start 可見欄位）：純推導，
    /// 不跳框、不登記 pending。
    func health(
        context rawContext: AuthorizationPlan.Context)
        -> AuthorizationHealth {
        let context = normalized(rawContext)
        let guidance = AuthorizationPlan.guidance(
            context: context, pending: pending,
            awaiting: awaiting)
        let now = ContinuousClock.now()
        let age = awaitingIssuedContinuous.values
            .map { now - $0 }.max()
        return AuthorizationHealth(
            roadAuthorizationIssue: context.locationIssue,
            motionState: context.motionState,
            locationServicesEnabled:
                context.locationServicesEnabled,
            pending: pending, awaiting: awaiting,
            awaitingAgeContinuousS: age,
            guidanceText: guidance.text,
            needsSettings: guidance.needsSettings,
            needsMotionRequest: guidance.needsMotionRequest,
            needsLocationRequest:
                guidance.needsLocationRequest,
            voiceOverText: guidance.voiceOverText,
            lifecycleEpoch:
                AppLifecycleEpoch.shared.current)
    }

    /// VO 文案接通點：引擎 authorizationVoiceOverText
    /// 應改讀此（或 health.voiceOverText），不再死碼。
    func voiceOverText(
        context: AuthorizationPlan.Context) -> String? {
        health(context: context).voiceOverText
    }

    /// 診斷 log 欄位（Q7-6）：pending/awaiting/age/
    /// epoch/generation/sheet（欄位先備，Q1 傳入）。
    func diagnosticText(
        context: AuthorizationPlan.Context,
        sheetPresented: Bool? = nil,
        appState: String? = nil) -> String {
        let h = health(context: context)
        func kinds(_ set: Set<AuthorizationKind>) -> String {
            set.map { "\($0)" }.sorted().joined(separator: ",")
        }
        return "auth pending=[\(kinds(h.pending))]"
            + " awaiting=[\(kinds(h.awaiting))]"
            + " awaitingAgeCont="
            + (h.awaitingAgeContinuousS.map {
                String(format: "%.1f", $0) } ?? "-")
            + " motionProbeFailed=\(motionProbeFailed)"
            + " detectionEpoch=\(detectionEpoch)"
            + " sheet=\(sheetPresented.map { "\($0)" } ?? "-")"
            + " appState=\(appState ?? "-")"
            + " " + AppLifecycleEpoch.shared.diagnosticText
            + " " + SharedLocationAuthorization.shared
                .diagnosticText
    }

    /// 兩開關皆關/clearSettings：取消全部 pending。
    func cancelPending() {
        cancelRedeemSettle(restorePending: false)
        pending = []
        awaiting = []
        awaitingIssuedContinuous = [:]
        motionProbeFailed = false
        onChange?()
    }

    /// 狀態變化修剪（授權已決定的 pending/awaiting
    /// 移除），不回呼 onChange 供 guidance 推導用。
    func prune(context rawContext: AuthorizationPlan.Context) {
        let context = normalized(rawContext)
        let needed = AuthorizationPlan.neededKinds(context)
        pending.formIntersection(needed)
        awaiting.formIntersection(needed)
        if context.motionState != .notDetermined {
            motionProbeFailed = false
        }
        pruneIssuedTimestamps()
    }

    private func pruneIssuedTimestamps() {
        awaitingIssuedContinuous =
            awaitingIssuedContinuous.filter {
                awaiting.contains($0.key)
            }
    }
}
