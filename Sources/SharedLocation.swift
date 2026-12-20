import Foundation
import CoreLocation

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

    private let manager = CLLocationManager()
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
        manager.delegate = self
        lastBroadcastState = state
        lastBroadcastLoad = currentLoadParams()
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
        case stateChanged        // 只修剪 pending/awaiting
    }

    struct Context: Equatable, Sendable {
        var isDetecting: Bool
        var appActive: Bool
        var roadEnabled: Bool
        var autoSpeedEnabled: Bool
        var locationIssue: RoadAhead.AuthorizationIssue?
        var motionState: MotionAuthorizationState
        var motionIssue: String?
    }

    struct Decision: Equatable, Sendable {
        var pendingAfter: Set<AuthorizationKind>
        var awaitingAfter: Set<AuthorizationKind>
        var requestNow: AuthorizationKind?
        var guidanceText: String?
        var needsSettings: Bool
        var needsMotionRequest: Bool
        var voiceOverText: String?
    }

    static func decide(
        trigger: Trigger, context: Context,
        pending: Set<AuthorizationKind>,
        awaiting: Set<AuthorizationKind>) -> Decision {
        let needed = neededKinds(context)
        var pendingAfter = pending.intersection(needed)
        var awaitingAfter = awaiting.intersection(needed)
        var requestNow: AuthorizationKind?
        switch trigger {
        case .coldLaunch:
            // persisted-on 冷啟動不跳框、不登記 pending
            // （didBecomeActive redeem 只兌現 pending，
            // 不會在 launch 跳框）；guidance 引導按鈕。
            pendingAfter = []
        case .consumerEnabled:
            if context.isDetecting || !context.appActive {
                pendingAfter.formUnion(needed)
            } else if let kind = firstNeeded(needed) {
                requestNow = kind
                pendingAfter.formUnion(
                    needed.subtracting([kind]))
                pendingAfter.remove(kind)
            }
        case .detectionStarted:
            pendingAfter.formUnion(needed)
        case .idleRedeem:
            if !context.isDetecting, context.appActive,
               let kind = firstNeeded(pendingAfter) {
                requestNow = kind
                pendingAfter.remove(kind)
            }
        case .explicitMotionRequest:
            if needed.contains(.motion) {
                if context.isDetecting || !context.appActive {
                    pendingAfter.insert(.motion)
                } else {
                    requestNow = .motion
                    pendingAfter.remove(.motion)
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
            voiceOverText: guidance.voiceOverText)
    }

    /// 尚待請求的授權：location 供 road/auto-speed
    /// 共用，motion 只供 auto-speed 步態。
    static func neededKinds(
        _ context: Context) -> Set<AuthorizationKind> {
        var needed: Set<AuthorizationKind> = []
        if (context.roadEnabled || context.autoSpeedEnabled),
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
            voiceOverText: String?) {
        guard context.roadEnabled
                || context.autoSpeedEnabled else {
            return (nil, false, false, nil)
        }
        var parts: [String] = []
        var needsSettings = false
        var needsMotionRequest = false
        // 授權前受影響範圍，依開啟的開關組成。
        var scope: [String] = []
        if context.roadEnabled {
            scope.append("道路層維持 6 公尺")
        }
        if context.autoSpeedEnabled {
            scope.append("步速使用設定值")
        }
        let scopeText = scope.joined(separator: "、")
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
            parts.append("精確定位已關閉：\(scopeText)，"
                + "請至系統設定開啟精確位置")
        case .notDetermined:
            if awaiting.contains(.location) {
                parts.append("等待定位授權回應：授權前"
                    + "\(scopeText)，不查詢車路")
            } else if pending.contains(.location)
                        || context.isDetecting {
                parts.append("定位授權待停止偵測後請求："
                    + "目前\(scopeText)，不查詢車路")
            } else {
                parts.append("定位授權尚未決定：重新開啟"
                    + "開關或開始偵測後於停止時請求；"
                    + "授權前\(scopeText)，不查詢車路")
            }
        case nil:
            break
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
            return (nil, false, false, nil)
        }
        let text = parts.joined(separator: "；")
        return (text, needsSettings, needsMotionRequest,
                "授權提示：" + text)
    }
}

/// 單一授權協調者：pending/awaiting 集合的唯一
/// 持有者，請求權集中於此（location 經共用中心、
/// motion 經注入的 probe），消費者不得自行
/// request。MainActor 同步執行，一次一框；request
/// 實際發出（回 true）後才清 pending 該項，未發出
/// 保留待 redeem。狀態變化以 onChange 通知 Engine
/// 重推導 guidance（prune/derive 不回呼，避免遞迴）。
@MainActor
final class AuthorizationCoordinator {
    private(set) var pending: Set<AuthorizationKind> = []
    private(set) var awaiting: Set<AuthorizationKind> = []
    /// motion probe（SpeedFusion 注入）：實際觸發
    /// 步態授權框回 true。真機行為未驗，見回報。
    var motionProbe: (() -> Bool)?
    var onChange: (() -> Void)?

    @discardableResult
    func handle(
        _ trigger: AuthorizationPlan.Trigger,
        context: AuthorizationPlan.Context)
        -> AuthorizationPlan.Decision {
        let decision = AuthorizationPlan.decide(
            trigger: trigger, context: context,
            pending: pending, awaiting: awaiting)
        if let kind = decision.requestNow {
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
            } else {
                // 未實際發出：保留該項待 redeem，
                // 不假裝已請求。
                pending = decision.pendingAfter
                    .union([kind])
                awaiting = decision.awaitingAfter
                    .subtracting([kind])
            }
        } else {
            pending = decision.pendingAfter
            awaiting = decision.awaitingAfter
        }
        onChange?()
        return decision
    }

    /// 兩開關皆關/clearSettings：取消全部 pending。
    func cancelPending() {
        pending = []
        awaiting = []
        onChange?()
    }

    /// 狀態變化修剪（授權已決定的 pending/awaiting
    /// 移除），不回呼 onChange 供 guidance 推導用。
    func prune(context: AuthorizationPlan.Context) {
        let needed = AuthorizationPlan.neededKinds(context)
        pending.formIntersection(needed)
        awaiting.formIntersection(needed)
    }
}
