import AVFoundation
import AVKit
import UIKit

/// PiP 事件（主執行緒回呼，見 PiPController.onEvent）。
///
/// 每個事件帶武裝 generation（每次成功 arm 遞增）：delegate
/// 回呼非同步轉送，舊 controller 的事件可能在新一輪 arm 之後
/// 才送達。本類別在送達前先過濾舊 generation（見 notify）；
/// 引擎仍應丟棄 generation 小於目前已知 generation 的事件
/// 作為第二道防線。型別定義在檔案層級（非 @MainActor 類別
/// 巢狀），nonisolated delegate 可直接建構、無隔離警告；
/// PiPController.Event 為其 typealias。
struct PiPControllerEvent: Sendable {
    let generation: Int
    let kind: Kind

    enum Kind: Sendable {
        /// 系統即將浮起浮窗——最早的浮起訊號。偵測是否在
        /// 背景繼續由 WarningEngine/CameraSession 決定，
        /// 本類別只回報，不停也不保偵測。收起進行中
        /// （stopping）遲到的 willStart 不送達、不覆寫狀態。
        case willStart
        /// 浮窗已浮起。
        case started
        /// 浮窗已收起（使用者收起、系統停止，或 disarm 的
        /// 非同步 stop 完成）。未曾浮起的 disarm 不會有此
        /// 事件，只會有 disarmed。stopped 之後必接同
        /// generation 的 disarmed（釋放完成）。
        case stopped
        /// 浮起失敗，附系統錯誤說明。failed 之後必接同
        /// generation 的 disarmed（釋放完成）。
        case failed(String)
        /// isPictureInPicturePossible 變化（arm 後以 KVO
        /// 觀察，含 arm 當下初值同步登記、非同步送達）。
        /// false = 目前系統判定不能浮起，或 anchor 已消失/
        /// 不可見（本類別監看 anchor，消失即以 false 回報
        /// 並標記 isAnchorReady=false）；引擎應誠實標待
        /// 驗證/失敗，不可宣稱切背景必浮起。true 也不保證
        /// 自動浮起成功，仍以 willStart/started 為準。
        case possibleChanged(Bool)
        /// 本地 disarm 已完成釋放 controller（未浮起立即
        /// 釋放，或浮起中 stop 完成後釋放）。stopped/failed
        /// 後一律接著送達此事件（恰一次），引擎收到後才可
        /// 安全重新 arm。retiring 逾時未收到 didStop 時不
        /// 假發此事件：slot 保留至 didStop，arm 誠實回
        /// alreadyActive，窗的實際狀態未知、不宣稱已收起。
        case disarmed
    }
}

/// arm() / anchorHosted() 結果。armed 只代表 controller
/// 已建立且 anchor 在 window 內且整條祖先鏈可見，不代表
/// 系統必能自動浮起（見 possibleChanged 與檔頭誠實邊界）。
enum PiPControllerArmResult: Sendable, Equatable {
    /// 新武裝完成，附本輪 generation。
    case armed(generation: Int)
    /// 已武裝未浮起（不重建、不覆蓋現況）。
    case alreadyArmed(generation: Int)
    /// 浮窗浮起中/浮起或收起進行中，或上一輪 retiring
    /// 逾時仍未收到 didStop（舊窗可能還在，不偷共用
    /// previewLayer 重武裝）——呼叫端不可把 active 狀態
    /// 覆蓋成 armed。
    case alreadyActive(generation: Int)
    /// anchor 尚未掛上 window（或 anchor/祖先不可見、
    /// 尺寸為零、落在 window 外）：未建立 controller、
    /// 未假裝 armed；anchor 掛上後呼叫 anchorHosted()
    /// 補武裝。另：stopped/failed 後的自動重武裝抑制期
    /// （見 isAutoRearmSuppressed）anchorHosted() 亦回
    /// 此值——代表「自動補武裝未就緒」，須引擎明確
    /// arm() 才解除抑制，不違背使用者收起/失敗降級。
    case anchorNotReady
    /// 上一輪 disarm 的非同步 stop 尚未完成（未逾時），
    /// 暫不可重新武裝；收到 disarmed 事件後再試。逾時
    /// 後改回 alreadyActive（舊窗狀態未知，見上）。
    case disarming(generation: Int)
    /// 裝置不支援 PiP。
    case unsupported
}

/// disarm() 結果。
enum PiPControllerDisarmResult: Sendable, Equatable {
    /// 未浮起，已立即釋放（disarmed 事件非同步送達）。
    case released
    /// 浮起中，已要求 stop，controller 延遲釋放到
    /// didStop（逾時亦保留 slot 不強制釋放、不偷
    /// previewLayer；期間 arm 回 disarming，逾時後
    /// 回 alreadyActive，收到 disarmed 後才可重武裝）。
    case stopping(generation: Int)
    /// 本來就未武裝。
    case notArmed
}

/// PiP 警告橫幅等級（自有型別，不依賴 WarningEngine 型別，
/// 避免循環相依；引擎把自己的等級映射到這裡）。
enum PiPWarningLevel: Sendable, Equatable {
    /// 危險（紅底白字）。
    case danger
    /// 注意（黃底黑字）。
    case caution
    /// 安全/無障礙（綠底白字）——只在偵測確實運行且
    /// 判定安全時由呼叫端送出，本類別永不自行假綠；
    /// 空字串的 clear 一律拒絕並改送 degraded 過期文案。
    case clear
    /// 降級/未知/暫停（灰底白字），含預設「等待偵測」
    /// 與過期自降級「結果已過期」。
    case degraded
}

/// PiP 雷達圖單一障礙物（引擎映射，不依賴 WarningEngine 型別）。
struct PiPRadarObstacle: Sendable, Equatable {
    var distM: Double?
    var latM: Double?
    var bearingDeg: Double
    var widthM: Double?
    /// 實測高度（ARKit 牆面 planeExtent.height）；非 nil
    /// 畫寬×高牆面薄板而非正方體。
    var heightM: Double? = nil
    /// 安全半寬（公尺）：地面半透明不確定帶半寬，與
    /// 實測 widthM 分離（右牆維修 B，PiP 同步薄盒）。
    var safetyHalfWidthM: Double? = nil
    /// 寬度被截斷（畫面/掃描邊緣）。
    var widthTruncated: Bool = false
    /// 超類別 rawValue（vehicle/person/static/unknown）：
    /// 薄盒三軸尺寸依類別封頂，與主雷達同一張表。
    var superClassRaw: String = "unknown"
    var level: PiPWarningLevel
    var tooClose: Bool
    var isTarget: Bool
}

/// PiP 雷達圖狀態：淺色底 BEV、自己在下方、3D 正方體。
struct PiPRadarState: Sendable, Equatable {
    var obstacles: [PiPRadarObstacle] = []
    var isRunning: Bool = false
    var gateReady: Bool = false
    /// 走廊覆蓋閘門（與 gateReady 分離）：gateReady 只代表
    /// 傾角閘門通過，降級中（深度關閉/過期/未掃描、盲區
    /// 過大、可見橫向範圍不足等）仍為 true。藍帶是「走廊
    /// 已偵測」宣稱，須另經此閘門（引擎併入降級清單＋
    /// 可見範圍才給 true）；false 時不畫藍帶，但障礙物
    /// 等級顏色照常（danger 不因降級變灰）。
    var coverageReady: Bool = false
    /// 近距離盲區（公尺）：藍帶自盲區前緣起畫，不畫滿到
    /// 自己腳邊冒充近處已看見。預設 6 = 無可畫區段。
    var blindZoneM: Double = 6
    /// 可見地面環 [lat, fwd]（左緣近→遠＋右緣遠→近，
    /// 封頂 6m，同 WebBridge bev.visiblePolygon）：藍帶與
    /// 距離圈裁到環內，roll 側邊未覆蓋區不塗藍、不畫弧。
    /// 空 = 可見區未知，不宣稱覆蓋（不畫藍帶/距離圈）。
    var visiblePolygon: [[Double]] = []
    var tiltDeg: Double? = nil
    var stale: Bool = true
    /// 本幀雷達資料的狀態時刻（引擎以 stateAge 回推；
    /// 未帶時 PiPController.updateRadar 以收到時刻補）。
    /// 雷達自身時效：超過 1.2 秒未更新即 stale，不靠
    /// 橫幅更新續命（橫幅心跳不能洗白舊雷達圖）。
    var updatedAt: Date? = nil
    /// 左右側牆參考距離（深度 RANSAC）：nil = 無牆不畫線。
    var leftWallM: Double? = nil
    var rightWallM: Double? = nil
    /// IMU 姿態狀態（非 corrected 時牆線虛線+標註）。
    var sideWallAttitudeStatus: AttitudeStatus = .missing
    /// 前方車路：range 6 或 10，segments 多邊形 [lat,fwd]
    var roadRangeM: Double = 6
    var roadSegments: [[[Double]]] = []
}

/// PiP 視訊通話型浮窗（運行時開關、預設關，見
/// WarningEngine.pipEnabled）：窗內全屏相機預覽
/// （AVCaptureVideoPreviewLayer）＋頂部警告狀態橫幅，
/// 切背景自動浮起（canStartPictureInPictureAutomatically
/// FromInline），讓使用者在其他 App 仍看得到即時畫面與
/// 警告等級。
///
/// 誠實邊界（不可弱化）：
/// - 背景存活靠 Info.plist 的 voip + audio 背景模式
///   （視訊通話型 PiP 路徑）。本 App 不是通話 App，
///   宣告 voip 上架審核高風險（Guideline 2.5.4）；
///   前提是自用側載（p12/Ad Hoc/TestFlight 內部），
///   上架版須移除 voip 並停用本浮窗。
/// - 偵測在背景繼續的前提不在本類別：須 CameraSession
///   啟用多工相機（isMultitaskingCameraAccessEnabled，
///   需對應 entitlement）且 session/推論在背景續跑，
///   引擎不因切背景 suspend。本類別只提供預覽層與
///   橫幅，不開相機、不跑推論、不配置 AVAudioSession
///   （警告音 WarningSound 的 .playback session 不為
///   浮窗改成通話型，以免弱化警告通道）。
/// - 預覽即時性取決於上述前提：相機停掉時 preview
///   layer 可能停在最後一幀冒充即時畫面。橫幅過期由
///   本類別自降級兜底：updateWarning 帶 timestamp，
///   內部計時器監看，超過 1.2 秒未更新即強制 degraded
///   「結果已過期」，不讓橫幅停在舊的 clear 假綠；每次
///   arm 重置計時與「等待偵測」灰底，arm 後 1.2 秒內
///   引擎未送當下狀態同樣過期降級。呼叫端在偵測停止/
///   降級時仍應主動 updateWarning 送對應文案（過期
///   文案只是兜底，不取代誠實的暫停/降級宣告）。
/// - 武裝成功 ≠ 能浮起：isPictureInPictureSupported
///   只查裝置支援。本類別 arm 當下即查
///   isPictureInPicturePossible 初值並以 possibleChanged
///   回報，之後 KVO 觀察變化；但自動浮起在此 audio
///   session 配置下未驗證，可能 silent no-start（無
///   willStart/failed）；引擎須以 possibleChanged +
///   切背景後逾時無 willStart 的 watchdog 誠實降級
///   為 failed/待驗證，不可宣稱必浮起。
///
/// 施工要點：
/// - controller 必須強引用存 property；local 變數出
///   scope 直接停。
/// - anchor 不在 window 內、或 anchor/任一祖先不可見
///   （hidden/alpha 累乘過低/尺寸為零/落在 window 外）
///   時 arm 回 .anchorNotReady，不先建 controller 假
///   armed；anchorHosted() 在 anchor 掛上後重驗，anchor
///   換 window 時重建 controller。anchor 為監看子類別
///   （didMoveToWindow/Superview、hidden/alpha/bounds/
///   frame）＋祖先 KVO：消失/不可見即標記並發
///   possibleChanged(false)，未浮起者寬限 0.3 秒仍未
///   回復即拆除武裝並發 disarmed（不假 armed）；浮起
///   中不殺窗，只標記，restore 以即時 window＋可見性
///   回 completion，不用過期快照假裝還原成功。
/// - previewLayer 由本類別持有、跨 arm/disarm 重用，
///   CameraSession attach 一次即可（session 連結不因
///   收窗解除）；呼叫端關閉 PiP 功能時應自行
///   detachPreviewLayer。注意 CameraSession 只記一個
///   預覽層，attach 本層會取代主畫面預覽層的登記，
///   整合端須協調兩者的 attach/detach 時機。舊窗未
///   確認收起（retiring 未 didStop，含逾時）前絕不
///   建立新 controller 把共用 previewLayer 從舊窗
///   偷走：arm 回 disarming/alreadyActive，slot 保留
///   至 didStop/failed 才釋放。
/// - disarm 浮起中不立即釋放：延遲到 didStop；逾時
///   只標記 isRetiringTimedOut 並保留 slot（restore
///   期間同樣不釋放還原目標），不強制釋放、不假發
///   stopped/disarmed。代價：didStop 永不到達時 PiP
///   停在 alreadyActive 無法重武裝——誠實停滯優於
///   與舊窗重疊偷 layer 假裝新窗。
/// - 使用者收起 PiP 窗 / 啟動失敗 → 本類別自動拆除
///   武裝並回報 stopped/failed 後接 disarmed（恰一次），
///   且設自動重武裝抑制 latch：anchorHosted() 不再
///   自動補武裝（回 anchorNotReady），直到引擎明確
///   arm() 才解除，防下次切背景自動重浮違背使用者。
/// - 事件送達前過濾舊 generation；phase 轉移有守衛，
///   stopping 後遲到的 willStart/started 不覆寫狀態
///   也不送達；restore 登記與 anchor 可見性讀取在
///   同一鎖內原子完成。
/// - updateWarning 節流：同文案同等級只刷新 timestamp
///   不重套 UI；等級變化立即套用；同等級文案變化
///   100ms 內合併、尾緣套用最新值。空字串（trim 後）
///   一律拒絕，改送 degraded 過期文案且不刷新
///   timestamp（空 clear 不得假綠、不得續命舊狀態）。
/// - 預設關零成本：anchor chip 與 previewLayer 皆
///   lazy，首次取用/arm 才建；開關關閉時不建
///   controller。
/// @MainActor：AVKit/UIKit 物件皆主執行緒隔離；
/// delegate 協定本身 nonisolated，方法標 nonisolated
/// 滿足協定，內部經 serial queue 轉送主執行緒觸發
/// 回呼（保序），不 assumeIsolated（delegate 回呼
/// 執行緒不保證；restore 僅在已確認主執行緒時
/// assumeIsolated 讀 anchor 即時狀態）。跨執行緒共享
/// 狀態（generation 登記、phase、restore、anchor
/// 可見性）走 NSLock 保護的 PiPControllerSharedState，
/// delegate 當下同步更新，disarm 決策不依賴非同步
/// 主執行緒任務是否已跑。唯一建立點 WarningEngine
/// （@MainActor）屬性初始化，相容。
@MainActor
final class PiPController: NSObject {
    typealias Event = PiPControllerEvent
    typealias ArmResult = PiPControllerArmResult
    typealias DisarmResult = PiPControllerDisarmResult
    typealias WarningLevel = PiPWarningLevel

    /// 橫幅過期門檻：updateWarning 超過此秒數未更新，
    /// 強制 degraded「結果已過期」。
    private static let warningExpiryInterval: TimeInterval = 1.2
    /// 同等級文案變化的 UI 套用最小間隔（節流合併窗）。
    private static let warningThrottleInterval: TimeInterval = 0.1
    /// anchor 消失後拆除未浮起武裝的寬限（容忍 SwiftUI
    /// 短暫 reparent 的 didMoveToWindow(nil) 抖動）。
    private static let anchorLossGraceInterval: TimeInterval = 0.3
    private static let expiredWarningText =
        "⚠ 結果已過期，無法確認前方是否安全"

    /// 一輪武裝的 controller 組（current 或 retiring）。
    private final class Slot {
        let generation: Int
        let pip: AVPictureInPictureController
        let callVC: PiPVideoCallViewController
        /// 武裝當下 anchor 所在 window（弱引用）；
        /// anchorHosted 重驗時 window 換了代表 source
        /// view 已換宿主，舊 controller 的浮起動畫/還原
        /// 目標失效，須重建。
        weak var anchorWindow: UIWindow?
        var possibleObservation: NSKeyValueObservation?
        var stopRequested = false
        /// retiring 逾時未 didStop：slot 保留、不釋放、
        /// 不偷 previewLayer，arm 回 alreadyActive。
        var retiringTimedOut = false
        /// disarmed 事件恰一次守衛（stopped/failed/disarm
        /// 多路徑匯入同一釋放點時不重發）。
        var disarmedNotified = false
        var restoreTimeoutExtensions = 0
        var timeoutTask: Task<Void, Never>?

        init(generation: Int,
             pip: AVPictureInPictureController,
             callVC: PiPVideoCallViewController,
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
    /// 新 arm（同 anchor/content 雙 controller 會競態，
    /// 且新窗會把共用 previewLayer 從舊窗偷走）。逾時
    /// 亦保留至 didStop/failed，不強制釋放。
    private var retiring: Slot?
    /// 目前（或最近一輪）武裝 generation；0 = 從未武裝。
    private(set) var currentGeneration = 0
    /// stopped/failed 後的自動重武裝抑制 latch：true 時
    /// anchorHosted() 不自動補武裝，引擎明確 arm() 才
    /// 解除。anchor 消失拆除不設此 latch（回宿主可補）。
    private(set) var isAutoRearmSuppressed = false
    /// 最近一輪已釋放、其 stopped/failed/disarmed 事件
    /// 仍可送達的 generation（送達過濾用）：slot 已釋
    /// 放後事件靠此登記放行；新一輪 arm 建立即清除，
    /// 舊事件送達前被過濾。
    private var terminalDeliveryGeneration: Int?

    private nonisolated let shared = PiPControllerSharedState()
    /// 事件轉送 serial queue：delegate/KVO 回呼在此依序
    /// 建立主執行緒任務，事件不亂序。
    private nonisolated let eventQueue =
        DispatchQueue(label: "PiPController.events")

    /// PiP 事件回呼（型別編碼 @MainActor 隔離）。
    var onEvent: (@MainActor (Event) -> Void)?

    /// PiP 窗全屏相機預覽層（公開唯讀）：供
    /// CameraSession.attachPreviewLayer(_:) 掛 session。
    /// 本類別持有並跨 arm/disarm 重用，收窗不解除
    /// session 連結；videoGravity 已設 resizeAspectFill。
    /// lazy：首次取用/arm 才建，開關關閉零成本。舊窗
    /// 未確認收起前不建立新 controller 偷此 layer。
    private(set) lazy var previewLayer:
        AVCaptureVideoPreviewLayer = {
        let layer = AVCaptureVideoPreviewLayer()
        layer.videoGravity = .resizeAspectFill
        layer.backgroundColor = UIColor.black.cgColor
        layer.isOpaque = true
        return layer
    }()
    private var previewLayerCreated = false

    /// 目前橫幅狀態（未武裝時 updateWarning 先存這裡，
    /// arm 後套用到新窗）。預設等待偵測、灰底不假綠；
    /// 每次 arm 重置回預設並重置過期計時，呼叫端 arm
    /// 後應立即 updateWarning 送當下狀態，1.2 秒未送
    /// 即過期自降級。
    private var warningText = "等待偵測"
    private var warningLevel: WarningLevel = .degraded
    /// 最近一次有效 updateWarning（或 arm 重置）的時刻；
    /// 過期計時器以此判定。空字串拒絕不刷新此值。
    private var lastWarningAt: Date?
    /// 橫幅已過期自降級（下一次有效 updateWarning 清除）。
    private(set) var warningIsExpired = false
    private var warningExpiryTask: Task<Void, Never>?
    /// 節流狀態：上次實際套用 UI 的時刻/等級，與合併中
    /// 待尾緣套用的最新文案。
    private var lastAppliedWarningAt = Date.distantPast
    private var lastAppliedWarningLevel: WarningLevel = .degraded
    private var pendingWarning: (text: String, level: WarningLevel)?
    private var warningThrottleTask: Task<Void, Never>?

    /// PiP source view（activeVideoCallSourceView）：
    /// 前景偵測中由 ContentView 掛在畫面上的可見 chip，
    /// 系統以此 view 的 frame 做浮起動畫與回 App 的
    /// 還原目標。不攔截觸控。lazy：引擎取用（開關開啟
    /// 顯示 chip）才建。實際型別為監看子類別
    /// PiPAnchorLabel（didMoveToWindow/Superview、
    /// hidden/alpha/bounds/frame 變化回報本類別），
    /// 對外型別維持 UILabel。
    lazy var anchorView: UILabel = {
        let label = PiPAnchorLabel()
        // 預設文案不假保證：ContentView 掛載後依 phase
        // 覆寫；覆寫前/未武裝時只稱尚未武裝、可能無浮窗，
        // 不宣稱浮窗已開啟或切背景必繼續偵測。
        label.text = "PiP 尚未武裝\n切背景可能無浮窗"
        label.numberOfLines = 2
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 12, weight: .bold)
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.8
        label.textColor = UIColor(red: 0.85, green: 1,
                                  blue: 0.88, alpha: 1)
        label.backgroundColor = UIColor(red: 0.02, green: 0.10,
                                        blue: 0.05, alpha: 0.96)
        label.layer.cornerRadius = 12
        label.layer.borderWidth = 1
        label.layer.borderColor = UIColor(red: 0.30, green: 0.85,
                                          blue: 0.45, alpha: 0.7).cgColor
        label.layer.masksToBounds = true
        label.isUserInteractionEnabled = false
        label.accessibilityLabel =
            "PiP 浮窗尚未武裝，切到背景可能沒有浮窗"
        return label
    }()
    private var anchorMonitorInstalled = false
    /// anchor 祖先鏈 hidden/alpha 的 KVO（階層變化時重建）。
    private var anchorAncestorObservations: [NSKeyValueObservation] = []
    /// 最近一次判定的 anchor 就緒狀態（轉移偵測用，避免
    /// layout 頻繁回呼重複發事件）；nil = 尚未判定。
    private var lastAnchorReady: Bool?
    private var anchorLossTask: Task<Void, Never>?

    var isArmed: Bool { current != nil }
    var isActive: Bool { current?.pip.isPictureInPictureActive ?? false }
    /// 系統目前判定能否浮起（未武裝為 false）。僅供查詢，
    /// 變化以 possibleChanged 事件為準。
    var isPossible: Bool {
        current?.pip.isPictureInPicturePossible ?? false
    }
    var isDisarming: Bool { retiring != nil }
    /// retiring 逾時仍未 didStop（舊窗可能還在，arm 回
    /// alreadyActive，slot 與 previewLayer 保留不偷）。
    var isRetiringTimedOut: Bool { retiring?.retiringTimedOut ?? false }
    /// anchor 即時就緒（在 window 內且祖先鏈可見、落在
    /// window 內）。監看回呼即時更新標記，查詢時再以
    /// 現況重算，不回過期快照。
    var isAnchorReady: Bool { readyAnchorWindow() != nil }
    /// 相容保留（舊靜態卡片入列失敗標記）：卡片入列已
    /// 移除，恆為 false；新程式勿再依賴。
    var lastCardEnqueueFailed: Bool { false }

    /// 更新 PiP 窗警告橫幅（文字＋等級顏色：danger 紅、
    /// caution 黃、clear 綠、degraded 灰）。未武裝時只
    /// 存狀態，arm 後套用；浮起中即時反映。每次有效
    /// 更新刷新 timestamp：超過 1.2 秒未更新，內部計
    /// 時器強制 degraded「結果已過期」不假綠（偵測停止
    /// 時呼叫端仍應主動送 degraded 對應文案）。節流：
    /// 同文案同等級只續命不重套 UI；等級變化立即套用；
    /// 同等級文案變化 100ms 內合併尾緣套用最新值。
    /// 空字串（trim 後）一律拒絕：改送 degraded 過期
    /// 文案且不刷新 timestamp，空 clear 不得假綠。
    /// 文字宜短（大字顯示，過長自動縮小至多兩行）。
    func updateWarning(text: String, level: WarningLevel) {
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // 空字串拒 clear（及其他等級）：立即降級過期
            // 文案，不刷新 timestamp、不續命舊狀態。
            pendingWarning = nil
            warningThrottleTask?.cancel()
            warningThrottleTask = nil
            warningText = Self.expiredWarningText
            warningLevel = .degraded
            warningIsExpired = true
            lastAppliedWarningAt = Date()
            lastAppliedWarningLevel = .degraded
            applyWarningToSlots(text: warningText, level: .degraded)
            scheduleWarningExpiryIfNeeded()
            return
        }

        lastWarningAt = Date()
        warningIsExpired = false
        scheduleWarningExpiryIfNeeded()

        // 同文案同等級且無合併待套用：UI 已顯示此狀態，
        // 只刷新 timestamp 續命，不重套。
        if text == warningText, level == warningLevel,
           pendingWarning == nil {
            return
        }
        warningText = text
        warningLevel = level

        let now = Date()
        let levelChanged = level != lastAppliedWarningLevel
        let elapsed = now.timeIntervalSince(lastAppliedWarningAt)
        if levelChanged || elapsed >= Self.warningThrottleInterval {
            pendingWarning = nil
            warningThrottleTask?.cancel()
            warningThrottleTask = nil
            applyWarningToSlots(text: text, level: level)
            lastAppliedWarningAt = now
            lastAppliedWarningLevel = level
        } else {
            // 同等級文案高頻變化：合併，尾緣套用最新值。
            pendingWarning = (text: text, level: level)
            scheduleWarningThrottleFlush(
                after: Self.warningThrottleInterval - elapsed)
        }
    }

    private var radarState = PiPRadarState()

    /// 更新 PiP 雷達圖（與橫幅同源同幀由引擎呼叫）。
    /// 未帶 updatedAt 者以收到時刻補章；之後 1.2 秒無
    /// 新雷達幀，過期計時器自行把雷達打回 stale（見
    /// scheduleWarningExpiryIfNeeded 的雷達期限），
    /// 不等橫幅過期、也不被橫幅更新續命。
    func updateRadar(_ state: PiPRadarState) {
        var stamped = state
        if stamped.updatedAt == nil { stamped.updatedAt = Date() }
        radarState = stamped
        current?.callVC.applyRadar(stamped)
        retiring?.callVC.applyRadar(stamped)
        scheduleWarningExpiryIfNeeded()
    }

    /// 武裝自動浮起：建立視訊通話型 controller 並開
    /// canStartPictureInPictureAutomaticallyFromInline，
    /// 之後使用者切到背景時由系統浮起預覽＋橫幅窗。
    /// 只在前景偵測中呼叫（WarningEngine 把關）。此為
    /// 引擎明確 arm：解除 stopped/failed 後的自動重
    /// 武裝抑制 latch。anchor 不在 window 內或祖先不
    /// 可見回 .anchorNotReady 不假 armed，anchor 掛上
    /// 後由 anchorHosted() 補武裝。armed 不保證能浮
    /// 起：arm 當下 possible 初值與後續 possibleChanged
    /// 事件、引擎 watchdog 負責誠實降級。arm 後橫幅
    /// 重置為「等待偵測」並重置過期計時，呼叫端應立即
    /// updateWarning，1.2 秒未送即過期自降級。
    func arm() -> ArmResult {
        armInternal(explicit: true)
    }

    private func armInternal(explicit: Bool) -> ArmResult {
        if explicit { isAutoRearmSuppressed = false }
        // 上一輪 disarm 收尾完成時 anchor 本體被隱藏
        // （見 releaseSlot，chip 不留空白框）；本輪武裝
        // 意圖已由引擎把關，先取消隱藏再判就緒，否則
        // readyAnchorWindow 永遠因 hidden 回 anchorNotReady。
        if anchorView.isHidden { anchorView.isHidden = false }
        installAnchorMonitor()
        if let current {
            return isBusy(current)
                ? .alreadyActive(generation: current.generation)
                : .alreadyArmed(generation: current.generation)
        }
        if let retiring {
            // 舊窗未確認收起前不重武裝、不偷共用
            // previewLayer：未逾時回 disarming 等
            // disarmed；逾時回 alreadyActive 誠實表明
            // 舊窗可能還在。
            return retiring.retiringTimedOut
                ? .alreadyActive(generation: retiring.generation)
                : .disarming(generation: retiring.generation)
        }
        guard AVPictureInPictureController
            .isPictureInPictureSupported() else {
            return .unsupported
        }
        guard let window = readyAnchorWindow() else {
            shared.setAnchorVisible(false)
            lastAnchorReady = false
            return .anchorNotReady
        }
        shared.setAnchorVisible(true)
        lastAnchorReady = true
        rebuildAnchorAncestorObservations()

        currentGeneration += 1
        let generation = currentGeneration
        // 新一輪建立：上一輪終局事件（stopped/failed/
        // disarmed）若尚未送達即屬舊 generation，送達
        // 前過濾，不污染新一輪。
        terminalDeliveryGeneration = nil

        // 新一輪武裝不沿用上一輪警告狀態（可能已過期）：
        // 先回等待偵測灰底並重置過期計時，引擎 arm 後
        // 立即 updateWarning 送當下狀態，不假綠也不假紅；
        // 1.2 秒未送由計時器過期自降級。
        warningText = "等待偵測"
        warningLevel = .degraded
        warningIsExpired = false
        lastWarningAt = Date()
        pendingWarning = nil
        warningThrottleTask?.cancel()
        warningThrottleTask = nil
        lastAppliedWarningAt = Date()
        lastAppliedWarningLevel = .degraded

        previewLayerCreated = true
        let callVC = PiPVideoCallViewController(
            previewLayer: previewLayer)
        callVC.applyWarning(text: warningText, level: warningLevel)
        radarState = PiPRadarState()
        callVC.applyRadar(radarState)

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
        scheduleWarningExpiryIfNeeded()

        // KVO 觀察 possible 變化：回呼執行緒不保證，
        // notify 經 serial queue 轉主執行緒並在送達前
        // 過濾舊 generation。初值不靠 KVO .initial
        // （時機/送達不保證），arm 當下同步查現值並
        // 明確回報，引擎據此誠實標待驗證/失敗。
        slot.possibleObservation = pip.observe(
            \.isPictureInPicturePossible, options: [.new]
        ) { [weak self] _, change in
            guard let self, let isPossible = change.newValue
            else { return }
            self.notify(Event(generation: generation,
                              kind: .possibleChanged(isPossible)))
        }
        notify(Event(generation: generation,
                     kind: .possibleChanged(
                        pip.isPictureInPicturePossible)))

        return .armed(generation: generation)
    }

    /// anchor chip 已掛上畫面（ContentView onAppear）後呼叫：
    /// - 未武裝：補武裝（等同 arm，含 anchor 就緒檢查），
    ///   但 stopped/failed 後抑制 latch 期間不自動重武裝，
    ///   回 .anchorNotReady，須引擎明確 arm() 解除。
    /// - retiring 中：回 disarming（逾時 alreadyActive），
    ///   不偷舊窗 previewLayer。
    /// - 已武裝未浮起：重驗 anchor——被移除/不可見則拆除
    ///   舊組回 .anchorNotReady（不假 armed）；換了 window
    ///   則重建 controller（新 generation）；正常則重套
    ///   橫幅狀態（已過期者套過期降級，不回放舊 clear）
    ///   並重發 possibleChanged 現值供引擎同步。
    /// - 浮起/收起進行中：不重建（會殺窗），回 .alreadyActive。
    /// 呼叫端須先把關意圖（開關開、偵測中、非 failed/
    /// dismissed 降級保留期），本函式不判斷該不該武裝；
    /// 抑制 latch 為第二道防線。
    func anchorHosted() -> ArmResult {
        installAnchorMonitor()
        guard let slot = current else {
            if retiring != nil {
                return armInternal(explicit: false)
            }
            if isAutoRearmSuppressed {
                // 收窗/失敗後不自動重武裝：只更新 anchor
                // 標記供 restore/查詢，不建立 controller。
                let ready = readyAnchorWindow() != nil
                shared.setAnchorVisible(ready)
                lastAnchorReady = ready
                return .anchorNotReady
            }
            return armInternal(explicit: false)
        }
        if isBusy(slot) {
            let ready = readyAnchorWindow() != nil
            shared.setAnchorVisible(ready)
            lastAnchorReady = ready
            return .alreadyActive(generation: slot.generation)
        }
        guard let window = readyAnchorWindow() else {
            teardownArmedSlot(slot)
            shared.setAnchorVisible(false)
            lastAnchorReady = false
            return .anchorNotReady
        }
        if slot.anchorWindow !== window {
            teardownArmedSlot(slot)
            return armInternal(explicit: false)
        }
        shared.setAnchorVisible(true)
        lastAnchorReady = true
        rebuildAnchorAncestorObservations()
        if isWarningStale() {
            expireWarning()
        } else {
            slot.callVC.applyWarning(text: warningText,
                                     level: warningLevel)
            lastAppliedWarningAt = Date()
            lastAppliedWarningLevel = warningLevel
            scheduleWarningExpiryIfNeeded()
        }
        notify(Event(generation: slot.generation,
                     kind: .possibleChanged(
                        slot.pip.isPictureInPicturePossible)))
        return .alreadyArmed(generation: slot.generation)
    }

    /// 解除武裝並收起浮窗（關開關/手動停止/回前景/失敗降級）。
    /// 未浮起：立即釋放，不會有 didStop，合成 disarmed
    /// 事件（非同步送達）。浮起/浮起中/收起中/restore 中：
    /// 先關自動浮起、要求 stop，controller 與 callVC 延遲
    /// 釋放到 didStop（逾時保留 slot 不強制釋放、不偷
    /// previewLayer），期間 arm 回 .disarming（逾時
    /// .alreadyActive）、收到 disarmed 後才可重武裝。
    /// retiring 逾時後再呼叫 disarm 會重送 stop 要求。
    /// 不解除 previewLayer 的 session 連結（跨輪重用）；
    /// 關閉 PiP 功能時呼叫端自行 detachPreviewLayer。
    @discardableResult
    func disarm() -> DisarmResult {
        guard let slot = current else {
            if let retiring {
                if retiring.retiringTimedOut {
                    // 舊窗逾時未收：重送 stop，不釋放、
                    // 不偷 layer，等 didStop 結算。
                    retiring.pip.stopPictureInPicture()
                    scheduleRetiringTimeout(retiring)
                }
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
            shared.transitionPhase(for: slot.id, to: .stopping)
            slot.pip.stopPictureInPicture()
            scheduleRetiringTimeout(slot)
            return .stopping(generation: slot.generation)
        }

        releaseSlot(slot, notifyDisarmed: true)
        return .released
    }

    /// 相容保留（舊「切背景重入列暫停卡片」入口）：
    /// 卡片已移除，改為把橫幅誠實降為「偵測已暫停」
    /// 灰底（舊呼叫點語意即偵測停止）。新程式應直接
    /// updateWarning(text:level:) 送當下狀態。注意此
    /// 宣告同受過期計時約束：1.2 秒無後續更新，橫幅
    /// 轉為「結果已過期」灰底（同為 degraded，不假綠）。
    /// 未武裝回 false；已武裝/收起中套用後回 true。
    @discardableResult
    func refreshPausedCard() -> Bool {
        guard current != nil || retiring != nil else { return false }
        // 雷達同步暫停：只換橫幅會留下即時藍帶/障礙冒充
        // 保護中（且 updateWarning 刷新橫幅 timestamp，
        // 過期兜底還被延後）。清障礙/牆/路面、關閘門，
        // 與橫幅同幀套用到 current/retiring 兩窗。
        radarState = PiPRadarState()
        current?.callVC.applyRadar(radarState)
        retiring?.callVC.applyRadar(radarState)
        updateWarning(text: "偵測已暫停", level: .degraded)
        return true
    }

    // MARK: - 橫幅過期/節流

    private func applyWarningToSlots(text: String,
                                     level: WarningLevel) {
        current?.callVC.applyWarning(text: text, level: level)
        retiring?.callVC.applyWarning(text: text, level: level)
    }

    private func isWarningStale() -> Bool {
        guard let lastWarningAt else { return true }
        return Date().timeIntervalSince(lastWarningAt)
            > Self.warningExpiryInterval
    }

    /// 過期計時器（單一常駐檢查任務）：橫幅與雷達各有
    /// 自身期限（皆 1.2 秒），睡到較早期限醒來重算，
    /// 未過期（期間有更新續命）再睡剩餘。雷達先到期
    /// 只打雷達 stale（橫幅心跳續命不洗白舊雷達）；
    /// 橫幅到期連雷達一併降級（expireWarning）。已過期
    /// 的橫幅不再重複結算，任務續監看雷達期限。
    /// updateWarning/updateRadar 不反覆建/取消任務。
    /// 無 slot（無窗可顯示）不啟動；arm/更新時補啟動。
    /// App 被 suspend 時計時一併凍結，回復後醒來結算；
    /// suspend 期間橫幅本就無法更新，屬誠實殘留（雷達
    /// 繪製另以 updatedAt 年齡把關，resize 重畫不假活）。
    private func scheduleWarningExpiryIfNeeded() {
        guard warningExpiryTask == nil,
              current != nil || retiring != nil else { return }
        warningExpiryTask = Task { @MainActor [weak self] in
            // 每輪弱引用重算，不強持有 controller 睡眠
            // （更新持續續命時任務常駐，不得阻止釋放）。
            while !Task.isCancelled {
                guard let self else { return }
                guard self.current != nil
                        || self.retiring != nil else {
                    self.warningExpiryTask = nil
                    return
                }
                let now = Date()
                // 橫幅期限：已過期者無期限（不重複結算）。
                let warningRemaining: TimeInterval =
                    self.warningIsExpired ? .infinity
                    : self.lastWarningAt.map {
                        Self.warningExpiryInterval
                            - now.timeIntervalSince($0)
                    } ?? 0
                // 雷達期限：已 stale/無時刻者無期限。
                let radarRemaining: TimeInterval
                if !self.radarState.stale,
                   let radarAt = self.radarState.updatedAt {
                    radarRemaining = Self.warningExpiryInterval
                        - now.timeIntervalSince(radarAt)
                } else {
                    radarRemaining = .infinity
                }
                if warningRemaining <= 0 {
                    self.warningExpiryTask = nil
                    self.expireWarning()
                    // 橫幅結算後若雷達又被新幀續命，補監看。
                    self.scheduleWarningExpiryIfNeeded()
                    return
                }
                if radarRemaining <= 0 {
                    self.expireRadar()
                    continue
                }
                // 兩者皆無期限（橫幅已過期＋雷達已 stale）：
                // 收工，下一次更新/arm 再補啟動。封頂睡眠
                // 長度防未來時刻（時鐘倒跳）睡過頭。
                let remaining = min(warningRemaining,
                                    radarRemaining,
                                    Self.warningExpiryInterval)
                guard remaining.isFinite, remaining > 0 else {
                    self.warningExpiryTask = nil
                    return
                }
                try? await Task.sleep(
                    nanoseconds: UInt64(remaining * 1_000_000_000))
            }
        }
    }

    /// 雷達自身過期：只打雷達 stale/關閘門並重套兩窗，
    /// 不動橫幅（橫幅可能仍新鮮且誠實顯示降級文案）。
    private func expireRadar() {
        radarState.stale = true
        radarState.gateReady = false
        radarState.coverageReady = false
        current?.callVC.applyRadar(radarState)
        retiring?.callVC.applyRadar(radarState)
    }

    /// 強制過期自降級：灰底「結果已過期」，取消合併中
    /// 的舊文案套用，不刷新 timestamp（下一次有效
    /// updateWarning 才解除過期狀態）。
    private func expireWarning() {
        pendingWarning = nil
        warningThrottleTask?.cancel()
        warningThrottleTask = nil
        warningText = Self.expiredWarningText
        warningLevel = .degraded
        warningIsExpired = true
        lastAppliedWarningAt = Date()
        lastAppliedWarningLevel = .degraded
        applyWarningToSlots(text: warningText, level: .degraded)
        radarState.stale = true
        radarState.gateReady = false
        radarState.coverageReady = false
        current?.callVC.applyRadar(radarState)
        retiring?.callVC.applyRadar(radarState)
    }

    private func scheduleWarningThrottleFlush(after delay: TimeInterval) {
        guard warningThrottleTask == nil else { return }
        warningThrottleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.warningThrottleTask = nil
            guard let pending = self.pendingWarning,
                  !self.warningIsExpired,
                  pending.text == self.warningText,
                  pending.level == self.warningLevel else { return }
            self.pendingWarning = nil
            self.applyWarningToSlots(text: pending.text,
                                     level: pending.level)
            self.lastAppliedWarningAt = Date()
            self.lastAppliedWarningLevel = pending.level
        }
    }

    // MARK: - anchor 監看

    /// 安裝 anchor 監看回呼（冪等）：子類別回報自身
    /// window/superview/hidden/alpha/bounds/frame 變化，
    /// 祖先鏈 hidden/alpha 由 KVO 補齊（階層變化重建）。
    private func installAnchorMonitor() {
        guard !anchorMonitorInstalled,
              let anchor = anchorView as? PiPAnchorLabel else { return }
        anchorMonitorInstalled = true
        anchor.onAnchorChanged = { [weak self] hierarchyChanged in
            self?.dispatchAnchorVisibilityChanged(
                hierarchyChanged: hierarchyChanged)
        }
        rebuildAnchorAncestorObservations()
        let ready = readyAnchorWindow() != nil
        shared.setAnchorVisible(ready)
        lastAnchorReady = ready
    }

    private nonisolated func dispatchAnchorVisibilityChanged(
        hierarchyChanged: Bool) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.anchorVisibilityChanged(
                    hierarchyChanged: hierarchyChanged)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.anchorVisibilityChanged(
                    hierarchyChanged: hierarchyChanged)
            }
        }
    }

    private func rebuildAnchorAncestorObservations() {
        anchorAncestorObservations.forEach { $0.invalidate() }
        anchorAncestorObservations.removeAll()
        var view = anchorView.superview
        while let ancestor = view {
            anchorAncestorObservations.append(
                ancestor.observe(\.isHidden, options: [.new]) {
                    [weak self] _, _ in
                    self?.dispatchAnchorVisibilityChanged(
                        hierarchyChanged: false)
                })
            anchorAncestorObservations.append(
                ancestor.observe(\.alpha, options: [.new]) {
                    [weak self] _, _ in
                    self?.dispatchAnchorVisibilityChanged(
                        hierarchyChanged: false)
                })
            view = ancestor.superview
        }
    }

    /// anchor 可見性轉移處理：即時重算就緒狀態並更新
    /// shared 標記（restore 讀此標記或主執行緒即時值）。
    /// 消失/不可見：發 possibleChanged(false) 標記；
    /// 已武裝未浮起者寬限 0.3 秒仍未回復即拆除並發
    /// disarmed（不假 armed、不設抑制 latch，回宿主後
    /// anchorHosted 可補武裝）；浮起/收起中不殺窗。
    /// 回復：取消拆除排程，同 window 者重發 possible
    /// 現值同步引擎；換 window 者發 false 等 anchorHosted
    /// 重建，不自動重武裝繞過引擎意圖把關。
    private func anchorVisibilityChanged(hierarchyChanged: Bool) {
        if hierarchyChanged {
            rebuildAnchorAncestorObservations()
        }
        let readyWindow = readyAnchorWindow()
        let ready = readyWindow != nil
        shared.setAnchorVisible(ready)
        let wasReady = lastAnchorReady
        lastAnchorReady = ready

        if ready {
            anchorLossTask?.cancel()
            anchorLossTask = nil
            guard wasReady == false, let slot = current else { return }
            if slot.anchorWindow === readyWindow {
                notify(Event(generation: slot.generation,
                             kind: .possibleChanged(
                                slot.pip.isPictureInPicturePossible)))
            } else {
                notify(Event(generation: slot.generation,
                             kind: .possibleChanged(false)))
            }
            return
        }

        // 已知消失狀態的重複回呼不重發事件。
        guard wasReady != false else { return }
        if let slot = current ?? retiring {
            notify(Event(generation: slot.generation,
                         kind: .possibleChanged(false)))
        }
        guard let slot = current, !isBusy(slot) else { return }
        let generation = slot.generation
        anchorLossTask?.cancel()
        anchorLossTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(
                Self.anchorLossGraceInterval * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.anchorLossTask = nil
            guard let slot = self.current,
                  slot.generation == generation,
                  !self.isBusy(slot),
                  self.readyAnchorWindow() == nil else { return }
            self.releaseSlot(slot, notifyDisarmed: true)
            self.shared.setAnchorVisible(false)
            self.lastAnchorReady = false
        }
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

    /// anchor 就緒判定：在 window 內、anchor 與整條祖先
    /// 鏈（含 window）皆未 hidden、alpha 累乘 > 0.01、
    /// 尺寸非零，且 anchor 在 window 座標的矩形與
    /// window bounds 有交集（未被移出畫面）。
    private func readyAnchorWindow() -> UIWindow? {
        guard let window = anchorView.window,
              !anchorView.bounds.isEmpty else { return nil }
        var effectiveAlpha: CGFloat = 1
        var view: UIView? = anchorView
        while let current = view {
            if current.isHidden || current.bounds.isEmpty {
                return nil
            }
            effectiveAlpha *= current.alpha
            if effectiveAlpha <= 0.01 { return nil }
            view = current.superview
        }
        let rectInWindow = anchorView.convert(anchorView.bounds,
                                              to: window)
        let visibleRect = rectInWindow.intersection(window.bounds)
        guard !visibleRect.isNull,
              visibleRect.width > 0,
              visibleRect.height > 0 else { return nil }
        return window
    }

    /// 拆除已武裝未浮起的舊組（anchor 失效/換宿主重建前）。
    /// 未浮起無非同步 stop/restore，可立即釋放；disarmed
    /// 照發（恰一次），後續立即 arm 新 generation 時舊
    /// disarmed 會在送達前被過濾，不污染新一輪。
    private func teardownArmedSlot(_ slot: Slot) {
        releaseSlot(slot, notifyDisarmed: true)
    }

    /// 統一釋放點：關自動浮起、停 KVO/計時、移出
    /// current/retiring、解除登記、卸 previewLayer、
    /// 登記終局事件可送達 generation，並依參數發
    /// disarmed（slot 守衛保證恰一次）。stopped/failed/
    /// disarm/anchor 拆除皆匯入此處，disarmed 送達
    /// 一致。只在窗確認收起/未浮起時呼叫，retiring
    /// 逾時不走此路（保留 slot 不偷 layer）。
    private func releaseSlot(_ slot: Slot, notifyDisarmed: Bool) {
        slot.pip.canStartPictureInPictureAutomaticallyFromInline = false
        slot.possibleObservation?.invalidate()
        slot.possibleObservation = nil
        slot.timeoutTask?.cancel()
        slot.timeoutTask = nil
        anchorLossTask?.cancel()
        anchorLossTask = nil
        if current === slot { current = nil }
        if retiring === slot { retiring = nil }
        shared.unregister(id: slot.id)
        shared.setAnchorVisible(readyAnchorWindow() != nil)
        removePreviewLayer(from: slot)
        terminalDeliveryGeneration = slot.generation
        if current == nil, retiring == nil {
            warningExpiryTask?.cancel()
            warningExpiryTask = nil
            warningThrottleTask?.cancel()
            warningThrottleTask = nil
            pendingWarning = nil
        }
        if slot.stopRequested {
            // disarm 收尾已完成（未浮起立即釋放，或浮起中
            // didStop 後釋放）：隱藏 anchor 本體，關閉後
            // 保留在階層的 chip 立即消失、不留空白框等
            // 呼叫端保留上限到期。failed/dismissed 後引擎
            // 亦會 disarm 走此路，其資訊 chip 由
            // ContentView host 在非關閉保留期重繪時取消
            // 隱藏；下次 arm 亦取消隱藏（見 armInternal）。
            // 隱藏觸發 anchor 監看回呼時 slot 已移出
            // current/retiring，不會誤發 possibleChanged。
            anchorView.isHidden = true
            shared.setAnchorVisible(false)
            lastAnchorReady = false
        }
        if notifyDisarmed, !slot.disarmedNotified {
            slot.disarmedNotified = true
            notify(Event(generation: slot.generation, kind: .disarmed))
        }
    }

    /// 把共用 previewLayer 從該組 callVC 卸下（layer 本身
    /// 由本類別持有、session 連結保留，下一輪 arm 重掛）。
    /// 只在釋放點呼叫；舊窗未收起前不卸、不偷。
    private func removePreviewLayer(from slot: Slot) {
        guard previewLayerCreated,
              previewLayer.superlayer === slot.callVC.view.layer
        else { return }
        previewLayer.removeFromSuperlayer()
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

    /// didStop 逾時未到（silent stop）：不強制釋放。
    /// restore 進行中先展延（最多 2 次，共約 9 秒）；
    /// 展延耗盡/無 restore 亦只標記 retiringTimedOut
    /// 並保留 slot、登記與 previewLayer——舊窗可能還
    /// 在顯示，釋放後重 arm 會與舊窗重疊並偷走共用
    /// previewLayer。arm 誠實回 alreadyActive，不假發
    /// stopped/disarmed；didStop/failed 到達才釋放並
    /// 補發 disarmed。橫幅過期計時照常運作，舊窗不
    /// 停在假綠。
    private func retiringTimedOut(generation: Int) {
        guard let slot = retiring, slot.generation == generation
        else { return }
        if shared.isRestoring(slot.id),
           slot.restoreTimeoutExtensions < 2 {
            slot.restoreTimeoutExtensions += 1
            scheduleRetiringTimeout(slot)
            return
        }
        slot.timeoutTask = nil
        slot.retiringTimedOut = true
        if isWarningStale() { expireWarning() }
    }

    /// didStop 後釋放（stopped 事件已先送達引擎，引擎在
    /// 事件處理中呼叫 disarm 會先把 current 移入 retiring，
    /// 此處接手完成釋放）。無論引擎是否 disarm、slot 在
    /// current 或 retiring，皆釋放並補發 disarmed（恰
    /// 一次）；設自動重武裝抑制 latch，anchorHosted 不
    /// 自動重浮，須引擎明確 arm。已逾時保留的 slot 亦
    /// 在此結算。
    private func handleDidStop(id: ObjectIdentifier, generation: Int) {
        shared.endRestore(id)
        if generation == currentGeneration {
            isAutoRearmSuppressed = true
        }
        if let slot = retiring, slot.id == id {
            releaseSlot(slot, notifyDisarmed: true)
            return
        }
        if let slot = current, slot.id == id {
            releaseSlot(slot, notifyDisarmed: true)
        }
        // slot 已由引擎在 stopped 處理中立即釋放者，
        // disarmed 已由該路徑發出，此處無事可做。
    }

    /// 浮起失敗後釋放（failed 事件已先送達）：controller
    /// 未浮起，可立即釋放並補發 disarmed（恰一次）；
    /// 設抑制 latch，anchorHosted 不自動重試，須引擎
    /// 明確 arm。引擎在 failed 處理中已 disarm 釋放者，
    /// 此處只補 latch、不重發 disarmed。
    private func handleFailed(id: ObjectIdentifier, generation: Int) {
        shared.endRestore(id)
        if generation == currentGeneration {
            isAutoRearmSuppressed = true
        }
        if let slot = retiring, slot.id == id {
            releaseSlot(slot, notifyDisarmed: true)
            return
        }
        if let slot = current, slot.id == id {
            releaseSlot(slot, notifyDisarmed: true)
        }
    }

    /// 事件送達前過濾舊 generation：現行 current/retiring
    /// 的事件放行；slot 已釋放者只放行最近一輪終局事件
    /// （stopped/failed/disarmed，且 generation 仍為最
    /// 新一輪）；其餘（舊輪 willStart/started/
    /// possibleChanged、新輪已建立後的舊終局事件）丟棄。
    private func shouldDeliver(_ event: Event) -> Bool {
        if current?.generation == event.generation
            || retiring?.generation == event.generation {
            return true
        }
        guard event.generation == currentGeneration,
              event.generation == terminalDeliveryGeneration
        else { return false }
        switch event.kind {
        case .stopped, .failed, .disarmed:
            return true
        case .willStart, .started, .possibleChanged:
            return false
        }
    }
}

/// 跨執行緒共享狀態（delegate/KVO 回呼執行緒不保證）：
/// controller 身分 → generation 登記、phase、restore 進行中、
/// anchor 可見性。全部 NSLock 保護，delegate 當下同步
/// 讀寫，disarm/restore 決策不依賴非同步任務排程。
private enum PiPControllerPhase: Sendable {
    case armed, starting, active, stopping
}

private final class PiPControllerSharedState: @unchecked Sendable {
    private let lock = NSLock()
    private var generations: [ObjectIdentifier: Int] = [:]
    private var phases: [ObjectIdentifier: PiPControllerPhase] = [:]
    private var restoring: Set<ObjectIdentifier> = []
    private var anchorVisible = false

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

    /// phase 轉移守衛（原子檢查＋寫入）：只允許
    /// armed→starting/active/stopping、
    /// starting→active/stopping、active→stopping、
    /// stopping→stopping。stopping 後遲到的 willStart/
    /// started 轉移失敗，呼叫端丟棄事件、不覆寫狀態。
    /// 未登記者回 false。
    @discardableResult
    func transitionPhase(for id: ObjectIdentifier,
                         to newPhase: PiPControllerPhase) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard generations[id] != nil else { return false }
        let oldPhase = phases[id] ?? .armed
        let allowed: Bool
        switch (oldPhase, newPhase) {
        case (.armed, .starting), (.armed, .active),
             (.armed, .stopping),
             (.starting, .active), (.starting, .stopping),
             (.active, .stopping),
             (.stopping, .stopping):
            allowed = true
        default:
            allowed = false
        }
        if allowed { phases[id] = newPhase }
        return allowed
    }

    func phase(for id: ObjectIdentifier) -> PiPControllerPhase? {
        lock.lock(); defer { lock.unlock() }
        return phases[id]
    }

    /// restore 原子登記：同一鎖內驗證 controller 仍登記
    /// 中、登記 restoring、讀 anchor 可見性快照。未登記
    /// （已釋放的舊 controller）回 nil，呼叫端回
    /// completion(false)；已登記者回可見性，呼叫端以此
    /// 回 completion，不假裝還原成功。
    func beginRestore(_ id: ObjectIdentifier) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        guard generations[id] != nil else { return nil }
        restoring.insert(id)
        return anchorVisible
    }

    func endRestore(_ id: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        restoring.remove(id)
    }

    func isRestoring(_ id: ObjectIdentifier) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return restoring.contains(id)
    }

    func setAnchorVisible(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        anchorVisible = value
    }
}

extension PiPController: AVPictureInPictureControllerDelegate {
    /// 事件轉送：serial queue 依序建立主執行緒任務保序；
    /// 送達前過濾舊 generation（shouldDeliver），被過濾
    /// 者不送達引擎，但 followUp 照常執行（釋放不因
    /// 事件被丟棄而卡住）。followUp 在事件送達引擎之後
    /// 同任務執行（釋放不搶在事件之前）。強捕捉僅至
    /// 執行完畢，不形成循環。
    nonisolated private func notify(
        _ event: Event,
        then followUp: (@MainActor () -> Void)? = nil) {
        eventQueue.async {
            Task { @MainActor in
                if self.shouldDeliver(event) {
                    self.onEvent?(event)
                    if case .disarmed = event.kind,
                       self.terminalDeliveryGeneration
                           == event.generation {
                        self.terminalDeliveryGeneration = nil
                    }
                }
                followUp?()
            }
        }
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ controller: AVPictureInPictureController) {
        let id = ObjectIdentifier(controller)
        guard let generation = shared.generation(for: id) else { return }
        // stopping 後遲到的 willStart：轉移守衛擋下，
        // 不覆寫 stopping、不送達事件。
        guard shared.transitionPhase(for: id, to: .starting)
        else { return }
        notify(Event(generation: generation, kind: .willStart))
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ controller: AVPictureInPictureController) {
        let id = ObjectIdentifier(controller)
        guard let generation = shared.generation(for: id) else { return }
        guard shared.transitionPhase(for: id, to: .active)
        else { return }
        notify(Event(generation: generation, kind: .started))
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(
        _ controller: AVPictureInPictureController) {
        // 只同步 phase 供 disarm 決策；對外事件以 didStop
        // 的 stopped 為準，不另發 willStop 免引擎雙重降級。
        shared.transitionPhase(
            for: ObjectIdentifier(controller), to: .stopping)
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController) {
        let id = ObjectIdentifier(controller)
        guard let generation = shared.generation(for: id) else { return }
        shared.transitionPhase(for: id, to: .stopping)
        // 窗被收起：誠實降級文案由 WarningEngine 處理，
        // 不可繼續宣稱保護中。stopped 先送達，釋放/補發
        // disarmed 在其後（恰一次，見 handleDidStop）。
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
        shared.transitionPhase(for: id, to: .stopping)
        // failed 先送達，釋放/補發 disarmed 在其後。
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
        // 使用者點 PiP 窗回 App：anchor 即時在 window 內
        // 且祖先鏈可見才誠實回 true（介面在，偵測狀態由
        // 引擎決定）；anchor 已消失/不可見回 false，不
        // 假裝還原成功。主執行緒回呼時先以即時現況刷新
        // 可見性標記，再由 beginRestore 在同一鎖內原子
        // 驗證登記＋登記 restoring＋讀可見性；非主執行緒
        // 用監看回呼維護的標記（消失即更新，非過期快照）。
        // restore 期間 disarm/逾時不釋放還原目標，
        // didStop 時解除。
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                shared.setAnchorVisible(readyAnchorWindow() != nil)
            }
        }
        let id = ObjectIdentifier(controller)
        guard let anchorVisible = shared.beginRestore(id) else {
            completionHandler(false)
            return
        }
        completionHandler(anchorVisible)
    }
}

/// anchor 監看子類別：自身 window/superview 階層與
/// hidden/alpha/bounds/frame 變化即回報 PiPController
/// （祖先鏈變化由 controller 的 KVO 補齊）。回呼在
/// UIKit 變更當下同步觸發（主執行緒），controller 以
/// 轉移偵測去重，layout 頻繁回呼不重複發事件。
private final class PiPAnchorLabel: UILabel {
    /// 參數 hierarchyChanged：window/superview 變化為
    /// true（controller 需重建祖先 KVO），其餘為 false。
    var onAnchorChanged: ((Bool) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onAnchorChanged?(true)
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        onAnchorChanged?(true)
    }

    override var isHidden: Bool {
        didSet {
            if isHidden != oldValue { onAnchorChanged?(false) }
        }
    }

    override var alpha: CGFloat {
        didSet {
            if alpha != oldValue { onAnchorChanged?(false) }
        }
    }

    override var bounds: CGRect {
        didSet {
            if bounds != oldValue { onAnchorChanged?(false) }
        }
    }

    override var frame: CGRect {
        didSet {
            if frame != oldValue { onAnchorChanged?(false) }
        }
    }
}

/// PiP 窗內容 VC：視訊通話型（AVPictureInPictureVideoCall
/// ViewController 子類），大尺寸橫式 16:9（Howard 指定如
/// 影片 PiP 滿寬橫窗，preferredContentSize 640×360pt；
/// 系統仍可縮放窗體，比例以此為準）。
/// view 內全屏 AVCaptureVideoPreviewLayer（由
/// PiPController 持有、傳入共用，resizeAspectFill），
/// 其上疊頂部警告橫幅（大字、等級顏色）。只在主執行緒
/// 建立/使用（PiPController 為 @MainActor，UIKit 類別
/// 本身主執行緒隔離），不另標隔離避免 override 推論問題。
private final class PiPVideoCallViewController:
    AVPictureInPictureVideoCallViewController {

    private let previewLayer: AVCaptureVideoPreviewLayer
    private let radarView = PiPRadarView()
    private var pendingRadar = PiPRadarState()
    private let bannerView = UIView()
    private let bannerLabel = UILabel()
    /// 橫幅高度約束（小窗等比縮小，見 viewDidLayoutSubviews）。
    private var bannerHeightConstraint: NSLayoutConstraint?
    private var bannerLabelTopConstraint: NSLayoutConstraint?
    private var bannerLabelBottomConstraint: NSLayoutConstraint?
    /// view 尚未載入時 applyWarning 先存狀態，viewDidLoad
    /// 後套用（arm 當下即呼叫 applyWarning，view 可能
    /// 還沒被系統載入）。
    private var pendingText = "等待偵測"
    private var pendingLevel: PiPWarningLevel = .degraded

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = CGSize(width: 640, height: 360)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PiPVideoCallViewController 不支援 storyboard 初始化")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.914, green: 0.922, blue: 0.933, alpha: 1)
        view.isOpaque = true

        // 預覽層全屏墊底（frame 在 viewDidLayoutSubviews
        // 跟隨 bounds）；addSublayer 會自動從舊宿主卸下。
        // 跨輪重用同一 layer 的前提是舊窗已確認收起：
        // PiPController 在 retiring 未 didStop（含逾時）
        // 前不建立新 VC/controller，故此處不會把 layer
        // 從仍顯示的舊窗偷走。
        // 相機預覽層保留掛 session（多工相機資格/attach 驗證），
        // 但不顯示：PiP 內容是雷達圖，不是相機畫面（黑屏問題）。
        previewLayer.videoGravity = .resizeAspectFill
        previewLayer.removeFromSuperlayer()
        previewLayer.isHidden = true
        view.layer.addSublayer(previewLayer)

        radarView.translatesAutoresizingMaskIntoConstraints = false
        radarView.isUserInteractionEnabled = false
        view.addSubview(radarView)
        NSLayoutConstraint.activate([
            radarView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            radarView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            radarView.topAnchor.constraint(equalTo: view.topAnchor),
            radarView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        radarView.state = pendingRadar

        bannerView.translatesAutoresizingMaskIntoConstraints = false
        bannerView.isUserInteractionEnabled = false
        view.addSubview(bannerView)

        // 字體提示在上方小一點（Howard 指定）：單行小字
        // 橫幅，不佔雷達畫面；長文先縮字、極小窗換短
        // 文案（refreshBannerText），不截斷安全語意。
        bannerLabel.numberOfLines = 1
        bannerLabel.textAlignment = .center
        bannerLabel.font = .systemFont(ofSize: 24, weight: .heavy)
        bannerLabel.adjustsFontSizeToFitWidth = true
        bannerLabel.minimumScaleFactor = 0.5
        bannerLabel.translatesAutoresizingMaskIntoConstraints = false
        bannerView.addSubview(bannerLabel)

        // 橫幅貼頂全寬（PiP 窗無 safe area 顧慮，貼
        // view 頂緣）；高度 40pt 為上限，小窗（高
        // ≤150）等比縮小不吃掉雷達（第 6 項），實際
        // 值在 viewDidLayoutSubviews 依窗高調整。
        let bannerHeight = bannerView.heightAnchor
            .constraint(equalToConstant: 40)
        bannerHeightConstraint = bannerHeight
        let labelTop = bannerLabel.topAnchor
            .constraint(equalTo: bannerView.topAnchor, constant: 5)
        let labelBottom = bannerLabel.bottomAnchor
            .constraint(equalTo: bannerView.bottomAnchor,
                        constant: -5)
        bannerLabelTopConstraint = labelTop
        bannerLabelBottomConstraint = labelBottom
        NSLayoutConstraint.activate([
            bannerView.leadingAnchor
                .constraint(equalTo: view.leadingAnchor),
            bannerView.trailingAnchor
                .constraint(equalTo: view.trailingAnchor),
            bannerView.topAnchor.constraint(equalTo: view.topAnchor),
            bannerHeight,
            bannerLabel.leadingAnchor
                .constraint(equalTo: bannerView.leadingAnchor,
                            constant: 12),
            bannerLabel.trailingAnchor
                .constraint(equalTo: bannerView.trailingAnchor,
                            constant: -12),
            labelTop,
            labelBottom,
        ])

        applyWarning(text: pendingText, level: pendingLevel)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 預覽層全屏跟隨 bounds（PiP 窗縮放/比例變化時
        // 同步）；只在仍掛在本 view 時調整，避免動到
        // 已被下一輪 VC 接走的共用 layer。
        if previewLayer.superlayer === view.layer {
            previewLayer.frame = view.bounds
        }
        // 小高度等比（第 6 項）：橫幅高 = 窗高 16%
        // （22–40pt）、字級隨之縮放；雷達圖同步拿到
        // 橫幅高算可用高度，h≤150 不再整片空白。
        let bh = min(40, max(22, view.bounds.height * 0.16))
        if let c = bannerHeightConstraint,
           abs(c.constant - bh) > 0.5 {
            c.constant = bh
        }
        bannerLabel.font = .systemFont(
            ofSize: min(24, max(11, bh * 0.6)), weight: .heavy)
        // label 上下內距隨橫幅高等比，小窗字不被裁。
        let inset = min(5, max(2, bh * 0.125))
        bannerLabelTopConstraint?.constant = inset
        bannerLabelBottomConstraint?.constant = -inset
        radarView.bannerHeight = bh
        // 窗寬變化重選橫幅文案長度（極小窗短文案優先，
        // 見 refreshBannerText）：縮窗當下就換，不等
        // 下一幀警告才解除截斷。
        refreshBannerText()
        view.bringSubviewToFront(radarView)
        view.bringSubviewToFront(bannerView)
    }

    /// 橫幅顯示文案選擇（短文案優先）：單行 label 在
    /// 極小窗會把長文案尾端截斷，而安全語意常在尾端
    /// （「…無法確認前方是否安全」「…仍請自己看路」），
    /// 截掉後只剩「偵測中，但深度…」反而像正常。全文
    /// 在字級縮到 72% 仍放得下才用全文，否則換保留
    /// 安全語意的短文案，再放不下換極短文案；寧可少
    /// 理由清單，不可截掉「前方未知/停下/看路」。
    /// accessibilityLabel 永遠是全文。
    private func refreshBannerText() {
        guard isViewLoaded else { return }
        let available = max(0, view.bounds.width - 24)
        let fontSize = bannerLabel.font.pointSize
        func fits(_ text: String) -> Bool {
            guard available > 0 else { return false }
            let width = (text as NSString).size(
                withAttributes: [.font: UIFont.systemFont(
                    ofSize: fontSize * 0.72,
                    weight: .heavy)]).width
            return width <= available
        }
        if fits(pendingText) {
            bannerLabel.text = pendingText
        } else {
            let short = Self.shortBannerText(
                pendingText, level: pendingLevel)
            bannerLabel.text = fits(short) ? short
                : Self.ultraShortBannerText(
                    pendingText, level: pendingLevel)
        }
        bannerLabel.accessibilityLabel = pendingText
    }

    /// 短文案：依等級＋關鍵字保留安全語意（方向指令、
    /// 前方未知、看路），捨棄降級理由清單等細節。
    private static func shortBannerText(
        _ text: String, level: PiPWarningLevel) -> String {
        switch level {
        case .danger:
            if text.contains("往左") { return "⚠ 危險·往左閃" }
            if text.contains("往右") { return "⚠ 危險·往右閃" }
            return "⚠ 危險·停下確認"
        case .caution:
            if text.contains("往左") { return "⚠ 注意·往左閃" }
            if text.contains("往右") { return "⚠ 注意·往右閃" }
            if text.contains("側邊") {
                return "⚠ 注意·側邊障礙·看路"
            }
            return "⚠ 注意·仍請看路"
        case .clear:
            return "✓ 無立即警告·看路"
        case .degraded:
            if text.contains("過期") { return "⚠ 已過期·前方未知" }
            if text.contains("暫停") || text.contains("已切出")
                || text.contains("沒有在保護") {
                return "⚠ 已暫停·前方未知"
            }
            if text.contains("未驗證") {
                return "⚠ 未驗證·前方未知"
            }
            if text.contains("角度") || text.contains("傾")
                || text.contains("立起來")
                || text.contains("扶正") {
                return "⚠ 角度不對·警告暫停"
            }
            if text.contains("未就緒") || text.contains("等待")
                || text.contains("啟動") {
                return "⚠ 未就緒·前方未知"
            }
            if text.contains("深度") {
                return "⚠ 深度降級·前方未知"
            }
            return "⚠ 降級·前方未知·看路"
        }
    }

    /// 極短文案（連短文案都放不下的極小窗）：只留
    /// 等級＋核心安全語意。
    private static func ultraShortBannerText(
        _ text: String, level: PiPWarningLevel) -> String {
        switch level {
        case .danger:
            if text.contains("往左") { return "⚠ 危險·左閃" }
            if text.contains("往右") { return "⚠ 危險·右閃" }
            return "⚠ 危險·停下"
        case .caution:
            return "⚠ 注意·看路"
        case .clear:
            return "✓ 無警告·看路"
        case .degraded:
            return "⚠ 前方未知"
        }
    }

    /// 套用警告橫幅狀態（主執行緒，PiPController 呼叫）。
    /// view 未載入時只存 pending，viewDidLoad 後套用。
    func applyWarning(text: String, level: PiPWarningLevel) {
        pendingText = text
        pendingLevel = level
        guard isViewLoaded else { return }
        refreshBannerText()
        switch level {
        case .danger:
            bannerView.backgroundColor = UIColor(
                red: 0.85, green: 0.10, blue: 0.10, alpha: 0.95)
            bannerLabel.textColor = .white
        case .caution:
            bannerView.backgroundColor = UIColor(
                red: 1.0, green: 0.80, blue: 0.10, alpha: 0.95)
            bannerLabel.textColor = .black
        case .clear:
            bannerView.backgroundColor = UIColor(
                red: 0.10, green: 0.65, blue: 0.25, alpha: 0.95)
            bannerLabel.textColor = .white
        case .degraded:
            bannerView.backgroundColor = UIColor(
                red: 0.35, green: 0.35, blue: 0.38, alpha: 0.95)
            bannerLabel.textColor = .white
        }
    }

    func applyRadar(_ state: PiPRadarState) {
        pendingRadar = state
        guard isViewLoaded else { return }
        radarView.state = state
    }
}

/// PiP 雷達圖（BEV）：淺色底、自己在下方、障礙物 3D 正方體
/// （邊長 = 實測 widthM）、角度左上角數字、距離圈 3/6m。
/// stale/未運行時灰化並明示，不假綠、不畫殘留障礙冒充即時。
private final class PiPRadarView: UIView {
    var state = PiPRadarState() { didSet { setNeedsDisplay() } }
    /// 頂部橫幅實際高度（VC layout 同步）：雷達可用
    /// 高度扣除它，小窗比例才正確（第 6 項）。
    var bannerHeight: CGFloat = 40 {
        didSet { if bannerHeight != oldValue { setNeedsDisplay() } }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.914, green: 0.922, blue: 0.933, alpha: 1)
        isOpaque = true
        contentMode = .redraw
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支援 storyboard") }

    /// 顯示多邊形真裁剪（Sutherland–Hodgman）：路面多邊形
    /// [lat, fwd] 裁到 2D/PiP 顯示範圍 lat ±3.8、fwd
    /// [-0.5, rangeM]。禁止逐點 clamp lat：長斜段界外遠角
    /// （lat ±10、fwd 近 -0.5）被拉到 ±3.8 同 fwd，畫成
    /// 貼腳邊大三角形；裁剪只留範圍內真交集，界邊交點由
    /// 原邊內插。與 WebUI bridge.js clipRoadPoly 同範圍
    /// 同算法，勿單邊改。任一點畸形（非 2 座標/非有限）
    /// 整段回 []（不跳點連弦造假形狀）；<3 點呼叫端不畫。
    private static func clipRoadPoly(_ poly: [[Double]],
                                     rangeM: Double) -> [[Double]] {
        clipPoly(poly, minLat: -3.8, maxLat: 3.8,
                 minFwd: -0.5, maxFwd: rangeM)
    }

    /// 通用軸對齊裁剪（同上算法）：路面以 fwd=6 切分
    /// 近深遠淡（同 bridge.js clipPolygonToRect 切分，
    /// 淡化邊界是 6m 線不是三角形對角線）。
    private static func clipPoly(_ poly: [[Double]],
                                 minLat: Double, maxLat: Double,
                                 minFwd: Double,
                                 maxFwd: Double) -> [[Double]] {
        guard poly.count >= 3,
              poly.allSatisfy({ $0.count == 2
                  && $0[0].isFinite && $0[1].isFinite })
        else { return [] }
        // axis 0=lat、1=fwd；keepLE 保留 ≤bound，否則 ≥bound
        func clipAxis(_ list: [[Double]], axis: Int,
                      keepLE: Bool, bound: Double) -> [[Double]] {
            var out: [[Double]] = []
            for j in list.indices {
                let cur = list[j]
                let prev = list[(j + list.count - 1) % list.count]
                let curIn = keepLE ? cur[axis] <= bound
                                   : cur[axis] >= bound
                let prevIn = keepLE ? prev[axis] <= bound
                                    : prev[axis] >= bound
                if curIn != prevIn {
                    let t = (bound - prev[axis])
                        / (cur[axis] - prev[axis])
                    // 交點 axis 座標 snap 到 bound，浮點
                    // 內插差不越界（與 bridge.js 同步）。
                    var pt = [prev[0] + t * (cur[0] - prev[0]),
                              prev[1] + t * (cur[1] - prev[1])]
                    pt[axis] = bound
                    out.append(pt)
                }
                if curIn { out.append(cur) }
            }
            return out
        }
        var pts = clipAxis(poly, axis: 0, keepLE: false,
                           bound: minLat)
        pts = clipAxis(pts, axis: 0, keepLE: true, bound: maxLat)
        pts = clipAxis(pts, axis: 1, keepLE: false, bound: minFwd)
        pts = clipAxis(pts, axis: 1, keepLE: true, bound: maxFwd)
        // 頂點恰在界上時交點與頂點重複，去重（含首尾）
        var dedup: [[Double]] = []
        for pt in pts {
            if let last = dedup.last,
               abs(pt[0] - last[0]) <= 1e-9,
               abs(pt[1] - last[1]) <= 1e-9 { continue }
            dedup.append(pt)
        }
        if dedup.count > 1, let first = dedup.first,
           let last = dedup.last,
           abs(first[0] - last[0]) <= 1e-9,
           abs(first[1] - last[1]) <= 1e-9 {
            dedup.removeLast()
        }
        return dedup
    }

    /// 點在 [lat,fwd] 多邊形內（ray casting，同 bridge.js
    /// pointInPolygon）：距離圈標籤裁剪用。
    private static func pointInPolygon(lat: Double, fwd: Double,
                                       poly: [[Double]]) -> Bool {
        var inside = false
        var j = poly.count - 1
        for i in poly.indices {
            let xi = poly[i][0], yi = poly[i][1]
            let xj = poly[j][0], yj = poly[j][1]
            if (yi > fwd) != (yj > fwd),
               lat < (xj - xi) * (fwd - yi) / (yj - yi) + xi {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let w = bounds.width, h = bounds.height
        // 淺色底先畫：任何窗尺寸都不留空白（第 6 項）。
        ctx.setFillColor(UIColor(red: 0.914, green: 0.922, blue: 0.933, alpha: 1).cgColor)
        ctx.fill(bounds)
        guard w > 40, h > 40 else { return }
        let rangeM = state.roadRangeM == 10 ? 10.0 : 6.0
        // 視覺偵測上限 6m（P0 假覆蓋）：rangeM=10 只為
        // 容納 6–10m 道路地圖淡化層；藍色走廊與未知
        // 距離障礙一律封頂 detectedRangeM，不得暗示
        // 6m 以外已偵測/安全。
        let detectedRangeM = min(rangeM, 6.0)
        // 小高度等比（第 6 項）：舊式 (h-150)/rangeM
        // 在 h≤150 時 scale≤0 整圖空白。改以實際可用
        // 高度算：底邊距、橫幅高、遠端盒頭部空間全隨
        // 窗高等比縮放（h=360 時與舊版同值：egoY=h-28、
        // 頂端 122、scale=(h-150)/rangeM 不變）。
        let bottomMargin = min(28, max(10, h * 0.12))
        let egoX = w / 2, egoY = h - bottomMargin
        let headroom = min(82, max(6, h * 0.23))
        let topY = bannerHeight + headroom
        let rawScale = min(w / 10.5, (egoY - topY) / rangeM)
        // 極小窗可用高度趨近 0 時退微小比例，仍畫
        // 自己/標籤誠實標示，不整片空白。
        let scale = (rawScale > 0 && rawScale.isFinite)
            ? rawScale : 0.01
        // 字級/偏移等比因子（h≥300 為 1，下限 0.65
        // 保可讀）。
        let uiScale = min(1, max(0.65, h / 300))
        // 雷達自身時效：updatedAt 年齡 >1.2 秒（或缺章/
        // 明顯未來時刻）即非即時——計時器到期前 resize
        // 重畫、suspend 回復首幀都不把舊圖當即時。
        let radarAge = state.updatedAt.map {
            Date().timeIntervalSince($0)
        }
        let live = state.isRunning && !state.stale
            && (radarAge.map { $0 >= -0.1 && $0 <= 1.2 }
                ?? false)
        // 可見地面環驗證：形狀/範圍/前緣與盲區交叉驗證
        // （同 bridge.js nativeVisiblePolygon 語意，簡化版：
        // 偶數點、座標有限、fwd 0–6、前緣與 blindZoneM
        // 差在 [-0.35,+0.45]、面積非退化）。不合規整區
        // 不宣稱：不畫藍帶/距離圈，標籤降級。
        let blindM = state.blindZoneM
        let visRing: [[Double]]? = {
            let poly = state.visiblePolygon
            guard poly.count >= 4, poly.count % 2 == 0,
                  poly.count <= 128,
                  blindM.isFinite, blindM > 0, blindM < 90,
                  poly.allSatisfy({ $0.count == 2
                      && $0[0].isFinite && abs($0[0]) <= 20
                      && $0[1].isFinite
                      && $0[1] >= 0 && $0[1] <= 6.01 }),
                  let first = poly.first, let last = poly.last,
                  abs(first[1] - last[1]) <= 0.01,
                  first[1] >= blindM - 0.35,
                  first[1] <= blindM + 0.45,
                  first[0] < last[0]
            else { return nil }
            var area2 = 0.0
            for i in poly.indices {
                let cur = poly[i]
                let nxt = poly[(i + 1) % poly.count]
                area2 += cur[0] * nxt[1] - nxt[0] * cur[1]
            }
            guard abs(area2) > 0.1 else { return nil }
            return poly
        }()
        func visPath() {
            guard let visRing else { return }
            ctx.beginPath()
            for (i, q) in visRing.enumerated() {
                let pt = CGPoint(x: egoX + q[0] * scale,
                                 y: egoY - q[1] * scale)
                if i == 0 { ctx.move(to: pt) }
                else { ctx.addLine(to: pt) }
            }
            ctx.closePath()
        }
        // 藍帶只在即時＋閘門就緒＋覆蓋閘門通過＋可見環
        // 有效才畫：gateReady 在降級中（深度關閉/過期等）
        // 仍為 true，只看它會畫滿 6m 藍帶暗示走廊已全
        // 偵測；coverageReady 由引擎併入降級清單與可見
        // 範圍。藍帶再裁到可見環內（近盲區/roll 側邊未
        // 覆蓋區不塗藍），封頂 6m。不畫藍帶時改由下方
        // 標籤誠實標示。
        let corridorReady = live && state.gateReady
            && state.coverageReady && visRing != nil
            && blindM.isFinite && blindM >= 0
            && blindM < detectedRangeM
        // 統一堆疊序（同 bridge.js 2D/3D）：地面底/暗區
        // → 路面（≤6m 深、6–10m 淡）→ 近盲區 → 藍帶 →
        // 距離圈 → 不確定帶/障礙。舊 PiP 藍帶先畫、路面
        // 後畫蓋藍帶，與主雷達相反。
        if live {
            // 未覆蓋暗區：可見環外壓暗（even-odd）；環
            // 無效時全暗不宣稱（標籤另明示降級）。
            ctx.setFillColor(UIColor(red: 0.35, green: 0.39,
                blue: 0.44, alpha: 0.42).cgColor)
            ctx.beginPath()
            ctx.addRect(bounds)
            if visRing != nil {
                for (i, q) in visRing!.enumerated() {
                    let pt = CGPoint(x: egoX + q[0] * scale,
                                     y: egoY - q[1] * scale)
                    if i == 0 { ctx.move(to: pt) }
                    else { ctx.addLine(to: pt) }
                }
                ctx.closePath()
            }
            ctx.fillPath(using: .evenOdd)
        }
        // 車行路面（盲區/藍帶下層）；6-10m 未偵測淡化
        if live, rangeM > 6 {
            for poly in state.roadSegments.prefix(24) {
                // 真裁剪到顯示範圍（clipRoadPoly），不逐點
                // clamp lat——長斜段遠角拉回 ±3.8 會成貼腳
                // 大三角形；與 WebUI 2D 同範圍同算法。再以
                // fwd=6 切分近深遠淡，邊界是 6m 線。
                let clipped = Self.clipRoadPoly(poly, rangeM: rangeM)
                guard clipped.count >= 3 else { continue }
                let parts: [([[Double]], CGFloat)] = [
                    (Self.clipPoly(clipped, minLat: -3.8,
                                   maxLat: 3.8, minFwd: -0.5,
                                   maxFwd: 6), 0.45),
                    (Self.clipPoly(clipped, minLat: -3.8,
                                   maxLat: 3.8, minFwd: 6,
                                   maxFwd: rangeM), 0.28),
                ]
                for (part, alpha) in parts where part.count >= 3 {
                    ctx.beginPath()
                    for (i, q) in part.enumerated() {
                        let pt = CGPoint(x: egoX + q[0] * scale,
                                         y: egoY - q[1] * scale)
                        if i == 0 { ctx.move(to: pt) }
                        else { ctx.addLine(to: pt) }
                    }
                    ctx.closePath()
                    ctx.setFillColor(UIColor(red: 0.29, green: 0.31,
                        blue: 0.35, alpha: alpha).cgColor)
                    ctx.fillPath()
                }
            }
        }
        // 近盲區扇形（路面之上、藍帶之下）：ego 到可見
        // 環前緣，roll 時不對稱；標籤明示盲區公尺。
        if live, let visRing, let nearL = visRing.first,
           let nearR = visRing.last, nearL[1] > 0.3 {
            ctx.beginPath()
            ctx.move(to: CGPoint(x: egoX, y: egoY))
            ctx.addLine(to: CGPoint(
                x: egoX + nearL[0] * scale,
                y: egoY - nearL[1] * scale))
            ctx.addLine(to: CGPoint(
                x: egoX + nearR[0] * scale,
                y: egoY - nearR[1] * scale))
            ctx.closePath()
            ctx.setFillColor(UIColor(red: 0.95, green: 0.79,
                blue: 0.48, alpha: blindM > 1.2 ? 0.45 : 0.30)
                .cgColor)
            ctx.fillPath()
            if blindM.isFinite, blindM > 0, blindM < 90 {
                drawText(String(format: "近盲區約 %.1fm", blindM),
                         at: CGPoint(x: egoX + 10 * uiScale,
                                     y: egoY - nearL[1] * scale
                                         + 6 * uiScale),
                         size: 11 * uiScale, bold: true,
                         color: UIColor(red: 0.49, green: 0.33,
                                        blue: 0.08, alpha: 1))
            }
        }
        if corridorReady {
            // 藍帶裁到可見環：矩形走廊 ∩ 可見地面
            ctx.saveGState()
            visPath()
            ctx.clip()
            ctx.setFillColor(UIColor(red: 0.43, green: 0.67, blue: 0.88, alpha: 0.30).cgColor)
            ctx.fill(CGRect(x: egoX - GroundGeometry.corridorHalfWidthM * scale,
                            y: egoY - detectedRangeM * scale,
                            width: GroundGeometry.corridorWidthM * scale,
                            height: detectedRangeM * scale))
            ctx.restoreGState()
        }
        // 距離圈裁到可見環內（同 2D clip / 3D 逐段）：
        // 環無效不畫弧不標籤，不暗示該範圍已偵測。
        if live, visRing != nil {
            ctx.saveGState()
            visPath()
            ctx.clip()
            ctx.setStrokeColor(UIColor(red: 0.31, green: 0.37,
                blue: 0.43,
                alpha: corridorReady ? 0.7 : 0.35).cgColor)
            ctx.setLineWidth(1.4)
            for d in [3.0, 6.0] where d <= detectedRangeM {
                ctx.addArc(center: CGPoint(x: egoX, y: egoY),
                           radius: d * scale,
                           startAngle: .pi, endAngle: 2 * .pi,
                           clockwise: false)
                ctx.strokePath()
            }
            ctx.restoreGState()
            for d in [3.0, 6.0] where d <= detectedRangeM {
                // 標籤點 (0.15m, d) 在環內才標（同 bridge）
                guard Self.pointInPolygon(
                    lat: 0.15, fwd: d - 0.01, poly: visRing!)
                else { continue }
                drawText("\(Int(d))m",
                         at: CGPoint(x: egoX + 6 * uiScale,
                                     y: egoY - d * scale
                                         - 8 * uiScale),
                         size: 13 * uiScale,
                         color: UIColor(red: 0.2, green: 0.24,
                                        blue: 0.29, alpha: 0.95))
            }
        }
        if live, rangeM > 6 {
            ctx.setStrokeColor(UIColor(red: 0.85, green: 0.60,
                blue: 0.17, alpha: 0.95).cgColor)
            ctx.setLineWidth(2)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: egoX - 3.4 * scale,
                                 y: egoY - 6 * scale))
            ctx.addLine(to: CGPoint(x: egoX + 3.4 * scale,
                                    y: egoY - 6 * scale))
            ctx.strokePath()
            drawText("6–10m 未偵測",
                     at: CGPoint(x: egoX,
                                 y: egoY - 6 * scale - 28 * uiScale),
                     size: 12 * uiScale, bold: true,
                     color: UIColor(red: 0.55, green: 0.35,
                                    blue: 0.04, alpha: 1),
                     centered: true)
        }
        // 角度左上角數字（橫幅下方，位置隨橫幅高）
        let tiltText = state.tiltDeg.map { "\(Int($0.rounded()))°" } ?? "—°"
        drawText(tiltText, at: CGPoint(x: 10, y: bannerHeight + 8),
                 size: 18 * uiScale, bold: true,
                 color: UIColor(red: 0.1, green: 0.12, blue: 0.15, alpha: 1))
        // 誠實標示：不畫藍帶的每種狀態都明示——過期/
        // 未運行如舊，即時但閘門未就緒「未就緒 · 前方
        // 未知」，閘門就緒但降級/可見不足「降級 · 前方
        // 未全覆蓋」，不留無標示的空白走廊誤讀為安全。
        // 小窗置中標籤會壓到左上角度數字：寬度相撞時
        // 標籤下移一列，兩者都完整可讀（drawText 另做
        // 邊界夾限/縮字，不裁切）。
        if !corridorReady {
            let label = !live
                ? (state.isRunning ? "結果已過期"
                                   : "未偵測 · 前方未知")
                : state.gateReady ? "降級 · 前方未全覆蓋"
                                  : "未就緒 · 前方未知"
            let tiltW = textSize(tiltText, size: 18 * uiScale,
                                 bold: true).width
            let labelW = textSize(label, size: 15 * uiScale,
                                  bold: true).width
            let collides = egoX - labelW / 2
                < 10 + tiltW + 6 * uiScale
            drawText(label,
                     at: CGPoint(x: egoX,
                                 y: bannerHeight + 8
                                     + (collides
                                        ? 22 * uiScale : 0)),
                     size: 15 * uiScale, bold: true,
                     color: UIColor(red: 0.35, green: 0.35, blue: 0.38, alpha: 1),
                     centered: true)
        }
        // 障礙物正方體（遠先畫、目標最後）
        if live {
            let sorted = state.obstacles.sorted {
                if $0.isTarget != $1.isTarget { return !$0.isTarget }
                return ($0.distM ?? 99) > ($1.distM ?? 99)
            }
            for o in sorted {
                var x: CGFloat, y: CGFloat
                if o.tooClose {
                    let br = min(max(o.bearingDeg, -60), 60) * .pi / 180
                    x = egoX + sin(br) * scale * 0.9
                    y = egoY - cos(br) * scale * 0.9
                } else if let dist = o.distM {
                    let lat = o.latM ?? sin(min(max(o.bearingDeg, -60), 60) * .pi / 180) * dist
                    // 夾限隨窗等比（第 6 項）：固定 44/96
                    // 在小窗會把障礙全壓到自己附近。
                    let xMargin = min(44, max(18, w * 0.16))
                    x = min(max(egoX + lat * scale, xMargin),
                            w - xMargin)
                    y = min(max(egoY - min(dist, 6.0) * scale,
                                topY),
                            egoY - 12 * uiScale)
                } else {
                    // 未知距離：只知方位，封頂在 6m 偵測
                    // 邊界內側，不得推到 rangeM（10m）冒充
                    // 已定位在未偵測區。半徑夾限 ≥0：極小窗
                    // scale<14/6≈2.33 時 detectedRangeM*scale
                    // -14 為負，sin/cos 乘負半徑把左右方位
                    // 鏡像、y 落到自己下方。內縮隨半徑等比
                    // （至多 20%），小窗仍保留方位方向。
                    let a = min(max(o.bearingDeg * .pi / 180, -1.05), 1.05)
                    let ringR = detectedRangeM * scale
                    let radius = max(0, ringR
                        - min(14 * uiScale, ringR * 0.2))
                    x = egoX + sin(a) * radius
                    y = egoY - cos(a) * radius
                }
                // 三軸薄盒（右牆維修 B，與主雷達同表）：
                // unknown w=clamp(widthM,.15,4) nil->0.45、
                // h=1.25、d=0.30；vehicle h1.55 d0.55；
                // person w<=0.6 h1.7；static h<=1.9；
                // wall（heightM 非 nil）h clamp<=3 d0.15。
                // 近面錨定：盒中心前移 d/2，近面落在
                // dist 平面（y 已是 dist 的投影，向下
                // 移 d/2×scale）。地面半透明不確定帶
                // 半寬 safetyHalfWidthM 先畫在盒下。
                let dims = Self.thinBoxDims(o)
                if let safety = o.safetyHalfWidthM,
                   safety > 0 {
                    ctx.setFillColor(UIColor(
                        red: 0.16, green: 0.2, blue: 0.24,
                        alpha: 0.16).cgColor)
                    let bandW = min(max(safety, 0), 3.4)
                        * 2 * scale
                    ctx.fill(CGRect(
                        x: x - bandW / 2,
                        y: y - 0.15 * scale,
                        width: bandW,
                        height: max(0.30 * scale, 4)))
                }
                let cyNear = y + dims.d / 2 * scale
                if o.heightM != nil {
                    drawWall(ctx, cx: x, cy: cyNear,
                             widthM: dims.w,
                             heightM: dims.h,
                             scale: scale, level: o.level,
                             isTarget: o.isTarget)
                } else if o.superClassRaw == "person" {
                    drawPerson(ctx, cx: x, cy: cyNear,
                               widthM: dims.w, heightM: dims.h,
                               scale: scale, level: o.level,
                               isTarget: o.isTarget)
                } else {
                    drawThinBox(ctx, cx: x, cy: cyNear,
                                widthM: dims.w, heightM: dims.h,
                                depthM: dims.d,
                                scale: scale, level: o.level,
                                isTarget: o.isTarget)
                }
                if let dist = o.distM, o.isTarget {
                    drawText(String(format: "%.1fm", dist),
                             at: CGPoint(x: x,
                                         y: max(bannerHeight + 2,
                                                y - 58 * uiScale)),
                             size: 15 * uiScale, bold: true,
                             color: .black, centered: true)
                }
            }
        }
        // 左右側牆細線（與主雷達一致）：有牆才畫，距離參考值
        if live {
            for (distM, sign, label) in
                [(state.leftWallM, -1.0, "左牆"),
                 (state.rightWallM, 1.0, "右牆")] {
                guard let distM else { continue }
                let xw = egoX + sign * min(max(distM, 0.1), 3.4) * scale
                ctx.setStrokeColor(UIColor(
                    red: 0.17, green: 0.37, blue: 0.55, alpha: 0.95).cgColor)
                ctx.setLineWidth(2.4)
                if state.sideWallAttitudeStatus != .corrected {
                    ctx.setLineDash(phase: 0, lengths: [6, 5])
                }
                ctx.beginPath()
                ctx.move(to: CGPoint(x: xw, y: egoY - 0.2 * scale))
                ctx.addLine(to: CGPoint(
                    x: xw, y: egoY - min(rangeM, 3.2) * scale))
                ctx.strokePath()
                ctx.setLineDash(phase: 0, lengths: [])
                let suffix: String
                switch state.sideWallAttitudeStatus {
                case .corrected: suffix = ""
                case .unstable: suffix = " 姿態不穩"
                case .uncorrected: suffix = " 未修正"
                case .missing: suffix = " 姿態未確認"
                }
                // 標籤位置夾限：左牆以實測文字寬右對齊牆
                // 線（舊固定 118 偏移在小窗/長後綴時左端
                // 出界裁切），右牆貼線右側；drawText 再做
                // 邊界夾限與超寬縮字。小窗左右標籤同列必
                // 相撞，右牆下移一列錯開。
                let wallText = String(
                    format: "%@ %.1fm 參考%@", label, distM, suffix)
                let wallTextW = textSize(
                    wallText, size: 14 * uiScale,
                    bold: true).width
                drawText(wallText,
                         at: CGPoint(x: sign < 0
                                        ? xw - 6 * uiScale - wallTextW
                                        : xw + 6 * uiScale,
                                     y: egoY - 1.6 * scale
                                        - 8 * uiScale
                                        + (sign > 0 && w < 360
                                           ? 18 * uiScale : 0)),
                         size: 14 * uiScale, bold: true,
                         color: UIColor(red: 0.17, green: 0.37,
                                        blue: 0.55, alpha: 1))
            }
        }
        // 自己：下方平面原點（與主雷達一致，白外圈＋
        // 深色內點；半徑隨窗等比，第 6 項）
        let egoR = 10 * uiScale, egoInnerR = 6 * uiScale
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: egoX - egoR, y: egoY - egoR,
                                   width: egoR * 2, height: egoR * 2))
        ctx.setStrokeColor(UIColor(red: 0.45, green: 0.48, blue: 0.52, alpha: 1).cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: CGRect(x: egoX - egoR, y: egoY - egoR,
                                     width: egoR * 2, height: egoR * 2))
        ctx.setFillColor(UIColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1).cgColor)
        ctx.fillEllipse(in: CGRect(x: egoX - egoInnerR, y: egoY - egoInnerR,
                                   width: egoInnerR * 2, height: egoInnerR * 2))
    }

    /// 牆面薄板：寬/高 = planeExtent 實測公尺 × 雷達比例。
    private func drawWall(_ ctx: CGContext, cx: CGFloat, cy: CGFloat,
                          widthM: Double, heightM: Double,
                          scale: CGFloat, level: PiPWarningLevel,
                          isTarget: Bool) {
        // 最小像素隨窗高等比（第 6 項）：固定 10px
        // 在小窗等於放大數倍公尺，比例失真。
        let minPx = min(10, max(4, bounds.height * 0.05))
        let wpx = min(max(widthM * scale, minPx), bounds.width - 16)
        let hpx = min(max(heightM * scale, minPx), bounds.height * 0.6)
        let dx = min(hpx * 0.18, 18), dy = -min(hpx * 0.18, 18)
        let x0 = cx - wpx / 2 - dx / 2, y0 = cy - hpx - dy / 2
        let faces: [UIColor]
        if !state.gateReady {
            faces = [UIColor(red: 0.89, green: 0.91, blue: 0.92, alpha: 1),
                     UIColor(red: 0.83, green: 0.85, blue: 0.87, alpha: 1),
                     UIColor(red: 0.75, green: 0.78, blue: 0.80, alpha: 1)]
        } else {
            switch level {
            case .danger:
                faces = [UIColor(red: 0.91, green: 0.64, blue: 0.60, alpha: 1),
                         UIColor(red: 0.85, green: 0.48, blue: 0.42, alpha: 1),
                         UIColor(red: 0.76, green: 0.27, blue: 0.18, alpha: 1)]
            case .caution:
                faces = [UIColor(red: 0.95, green: 0.83, blue: 0.58, alpha: 1),
                         UIColor(red: 0.91, green: 0.71, blue: 0.36, alpha: 1),
                         UIColor(red: 0.71, green: 0.47, blue: 0.12, alpha: 1)]
            case .clear:
                faces = [UIColor(red: 0.62, green: 0.91, blue: 0.71, alpha: 1),
                         UIColor(red: 0.37, green: 0.84, blue: 0.54, alpha: 1),
                         UIColor(red: 0.18, green: 0.62, blue: 0.34, alpha: 1)]
            case .degraded:
                faces = [UIColor(red: 0.79, green: 0.81, blue: 0.83, alpha: 1),
                         UIColor(red: 0.68, green: 0.71, blue: 0.75, alpha: 1),
                         UIColor(red: 0.54, green: 0.58, blue: 0.62, alpha: 1)]
            }
        }
        ctx.setFillColor(UIColor(red: 0.16, green: 0.2, blue: 0.24, alpha: 0.22).cgColor)
        ctx.fillEllipse(in: CGRect(x: cx - wpx * 0.55, y: cy + 4 - 6,
                                    width: wpx * 1.1, height: 12))
        func poly(_ pts: [CGPoint], _ color: UIColor) {
            ctx.beginPath(); ctx.move(to: pts[0])
            for pt in pts.dropFirst() { ctx.addLine(to: pt) }
            ctx.closePath(); ctx.setFillColor(color.cgColor); ctx.fillPath()
        }
        poly([CGPoint(x: x0, y: y0), CGPoint(x: x0 + dx, y: y0 + dy),
              CGPoint(x: x0 + wpx + dx, y: y0 + dy),
              CGPoint(x: x0 + wpx, y: y0)], faces[0])
        poly([CGPoint(x: x0 + wpx, y: y0),
              CGPoint(x: x0 + wpx + dx, y: y0 + dy),
              CGPoint(x: x0 + wpx + dx, y: y0 + hpx + dy),
              CGPoint(x: x0 + wpx, y: y0 + hpx)], faces[1])
        ctx.setFillColor(faces[2].cgColor)
        ctx.fill(CGRect(x: x0, y: y0, width: wpx, height: hpx))
        ctx.setStrokeColor(isTarget && state.gateReady
            ? UIColor.black.cgColor
            : UIColor(red: 0.22, green: 0.25, blue: 0.29, alpha: 0.65).cgColor)
        ctx.setLineWidth(isTarget ? 2.2 : 1.2)
        ctx.stroke(CGRect(x: x0, y: y0, width: wpx, height: hpx))
    }

    /// 三軸薄盒尺寸表（右牆維修 B，與 bridge.js
    /// thinBoxDims 同一張表，static_checks 鎖兩邊）：
    /// unknown w=clamp(widthM,0.15,4) nil->0.45、
    /// h=1.25 固定、d=0.30；vehicle h=1.55、d=0.55；
    /// person w<=0.6、h=1.7；static h<=1.9；
    /// wall h=clamp(heightM,0.15,3)、d=0.15。
    /// widthM 是實測跨度，不是安全直徑。
    static func thinBoxDims(_ o: PiPRadarObstacle)
        -> (w: Double, h: Double, d: Double) {
        if let heightM = o.heightM {
            return (min(max(o.widthM ?? 0.3, 0.15), 8.0),
                    min(max(heightM, 0.15), 3.0), 0.15)
        }
        switch o.superClassRaw {
        case "vehicle":
            return (min(max(o.widthM ?? 0.45, 0.15), 4.0),
                    1.55, 0.55)
        case "person":
            return (min(max(o.widthM ?? 0.45, 0.15), 0.6),
                    1.7, 0.30)
        case "static":
            let w = min(max(o.widthM ?? 0.45, 0.15), 4.0)
            return (w, min(max(w, 0.15), 1.9), 0.30)
        default:  // unknown
            return (o.widthM.map {
                        min(max($0, 0.15), 4.0)
                    } ?? 0.45,
                    1.25, 0.30)
        }
    }

    private func facesForLevel(_ level: PiPWarningLevel)
        -> [UIColor] {
        if !state.gateReady {
            return [UIColor(red: 0.89, green: 0.91, blue: 0.92, alpha: 1),
                    UIColor(red: 0.83, green: 0.85, blue: 0.87, alpha: 1),
                    UIColor(red: 0.75, green: 0.78, blue: 0.80, alpha: 1)]
        }
        switch level {
        case .danger:
            return [UIColor(red: 0.91, green: 0.64, blue: 0.60, alpha: 1),
                    UIColor(red: 0.85, green: 0.48, blue: 0.42, alpha: 1),
                    UIColor(red: 0.76, green: 0.27, blue: 0.18, alpha: 1)]
        case .caution:
            return [UIColor(red: 0.95, green: 0.83, blue: 0.58, alpha: 1),
                    UIColor(red: 0.91, green: 0.71, blue: 0.36, alpha: 1),
                    UIColor(red: 0.71, green: 0.47, blue: 0.12, alpha: 1)]
        case .clear:
            return [UIColor(red: 0.62, green: 0.91, blue: 0.71, alpha: 1),
                    UIColor(red: 0.37, green: 0.84, blue: 0.54, alpha: 1),
                    UIColor(red: 0.18, green: 0.62, blue: 0.34, alpha: 1)]
        case .degraded:
            return [UIColor(red: 0.79, green: 0.81, blue: 0.83, alpha: 1),
                    UIColor(red: 0.68, green: 0.71, blue: 0.75, alpha: 1),
                    UIColor(red: 0.54, green: 0.58, blue: 0.62, alpha: 1)]
        }
    }

    /// 三軸薄盒（2D 投影）：寬 widthM、高 heightM、
    /// 深 depthM 皆公尺×雷達比例，斜移只反映深度，
    /// 不再邊長=widthM 正方體。
    private func drawThinBox(_ ctx: CGContext, cx: CGFloat,
                             cy: CGFloat, widthM: Double,
                             heightM: Double, depthM: Double,
                             scale: CGFloat,
                             level: PiPWarningLevel,
                             isTarget: Bool) {
        let minPx = min(10, max(4, bounds.height * 0.05))
        let wpx = min(max(widthM * scale, minPx),
                      bounds.width - 16)
        let hpx = min(max(heightM * scale, minPx),
                      bounds.height * 0.6)
        let dx = min(max(depthM * scale * 0.5, 3), 18)
        let dy = -dx
        let x0 = cx - wpx / 2 - dx / 2, y0 = cy - hpx - dy / 2
        let faces = facesForLevel(level)
        ctx.setFillColor(UIColor(red: 0.16, green: 0.2, blue: 0.24, alpha: 0.22).cgColor)
        ctx.fillEllipse(in: CGRect(x: cx - wpx * 0.55, y: cy + 4 - 6,
                                    width: wpx * 1.1, height: 12))
        func poly(_ pts: [CGPoint], _ color: UIColor) {
            ctx.beginPath(); ctx.move(to: pts[0])
            for pt in pts.dropFirst() { ctx.addLine(to: pt) }
            ctx.closePath(); ctx.setFillColor(color.cgColor); ctx.fillPath()
        }
        poly([CGPoint(x: x0, y: y0), CGPoint(x: x0 + dx, y: y0 + dy),
              CGPoint(x: x0 + wpx + dx, y: y0 + dy),
              CGPoint(x: x0 + wpx, y: y0)], faces[0])
        poly([CGPoint(x: x0 + wpx, y: y0), CGPoint(x: x0 + wpx + dx, y: y0 + dy),
              CGPoint(x: x0 + wpx + dx, y: y0 + hpx + dy),
              CGPoint(x: x0 + wpx, y: y0 + hpx)], faces[1])
        ctx.setFillColor(faces[2].cgColor)
        ctx.fill(CGRect(x: x0, y: y0, width: wpx, height: hpx))
        ctx.setStrokeColor(isTarget && state.gateReady
            ? UIColor.black.cgColor
            : UIColor(red: 0.22, green: 0.25, blue: 0.29, alpha: 0.65).cgColor)
        ctx.setLineWidth(isTarget ? 2.2 : 1.2)
        ctx.stroke(CGRect(x: x0, y: y0, width: wpx, height: hpx))
    }

    /// 路人圖示（PiP）：寬封頂 0.6m、高 1.7m 比例。
    private func drawPerson(_ ctx: CGContext, cx: CGFloat,
                            cy: CGFloat, widthM: Double,
                            heightM: Double, scale: CGFloat,
                            level: PiPWarningLevel,
                            isTarget: Bool) {
        let faces = facesForLevel(level)
        // 最小像素隨窗高等比（第 6 項，同薄盒）。
        let wpx = min(max(widthM * scale,
                          min(12, max(5, bounds.height * 0.06))), 48)
        let hpx = min(max(heightM * scale,
                          min(24, max(10, bounds.height * 0.13))),
                      bounds.height * 0.6)
        ctx.setFillColor(UIColor(red: 0.16, green: 0.2, blue: 0.24, alpha: 0.22).cgColor)
        ctx.fillEllipse(in: CGRect(x: cx - wpx * 0.6, y: cy + 4 - 6,
                                    width: wpx * 1.2, height: 12))
        ctx.setFillColor(faces[2].cgColor)
        // 雙腿 + 軀幹 + 頭（比例同主雷達 2D 備援）
        ctx.fill(CGRect(x: cx - wpx * 0.42, y: cy - hpx * 0.47,
                        width: wpx * 0.3, height: hpx * 0.47))
        ctx.fill(CGRect(x: cx + wpx * 0.12, y: cy - hpx * 0.47,
                        width: wpx * 0.3, height: hpx * 0.47))
        ctx.fill(CGRect(x: cx - wpx * 0.55, y: cy - hpx * 0.85,
                        width: wpx * 1.1, height: hpx * 0.38))
        let headR = wpx * 0.34
        ctx.fillEllipse(in: CGRect(
            x: cx - headR, y: cy - hpx,
            width: headR * 2, height: headR * 2))
        if isTarget && state.gateReady {
            ctx.setStrokeColor(UIColor.black.cgColor)
            ctx.setLineWidth(2)
            ctx.stroke(CGRect(x: cx - wpx * 0.62, y: cy - hpx,
                              width: wpx * 1.24, height: hpx))
        }
    }

    /// 文字實測尺寸（標籤佈局/相撞判定用，與 drawText
    /// 同字型設定）。
    private func textSize(_ text: String, size: CGFloat,
                          bold: Bool = false) -> CGSize {
        (text as NSString).size(withAttributes: [
            .font: bold
                ? UIFont.systemFont(ofSize: size, weight: .bold)
                : UIFont.systemFont(ofSize: size),
        ])
    }

    /// 畫標籤並夾限在雷達可見區內：x 夾 [2, w-2-文字寬]、
    /// y 夾 [橫幅下緣+2, h-2-文字高]，文字寬超過窗寬時
    /// 等比縮字（下限 8pt）而非裁切——小窗側牆/狀態
    /// 標籤不再被切掉尾端語意。centered 先以中心換算
    /// 左緣再夾限，靠邊目標的距離標籤不出一半。
    private func drawText(_ text: String, at point: CGPoint, size: CGFloat,
                          bold: Bool = false, color: UIColor, centered: Bool = false) {
        var fontSize = size
        var sz = textSize(text, size: fontSize, bold: bold)
        let maxWidth = max(10, bounds.width - 4)
        if sz.width > maxWidth, sz.width > 0 {
            fontSize = max(8, fontSize * maxWidth / sz.width)
            sz = textSize(text, size: fontSize, bold: bold)
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: bold ? UIFont.systemFont(ofSize: fontSize, weight: .bold)
                        : UIFont.systemFont(ofSize: fontSize),
            .foregroundColor: color,
        ]
        let rawX = centered ? point.x - sz.width / 2 : point.x
        let x = min(max(rawX, 2),
                    max(2, bounds.width - 2 - sz.width))
        let y = min(max(point.y, bannerHeight + 2),
                    max(bannerHeight + 2,
                         bounds.height - 2 - sz.height))
        (text as NSString).draw(at: CGPoint(x: x, y: y),
                                withAttributes: attrs)
    }
}
