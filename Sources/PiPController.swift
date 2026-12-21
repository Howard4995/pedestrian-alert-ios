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

/// PiP 車路短文案等級（第25項前半）：unsafe=可能在
/// 車道上（紅底不安全標示）；degraded=waiting/側邊/
/// 降級/過期（琥珀底，同主畫面膠囊降級色）；info=
/// 精確前方入路距離（白底，永不綠——無提示/有路
/// 距離都不是安全宣稱）。
enum PiPRoadLabelKind: Sendable, Equatable {
    case unsafe, degraded, info
}

/// PiP 能力單一真相（Q7-3）：runtime 讀回決定，
/// profile entitlement 宣稱 App 內不可讀、明示
/// unknown，不矛盾宣稱「須含/不需」兩說。文案檔
/// （project.yml/Info.plist/PedestrianApp/ContentView）
/// 須統一引用 canonicalText，見回報清單。
struct PiPCapabilityState: Equatable, Sendable {
    var pipSupported: Bool
    var multitaskingSupported: Bool?
    var multitaskingEnabledReadback: Bool?
    /// profile 是否含 multitasking-camera-access：
    /// runtime 無法讀回，恆 unknown 待 Howard 簽名
    /// profile 確認，不新增 entitlement 檔。
    var profileEntitlementClaim: String = "unknown"
    static let canonicalText =
        "多工相機以 runtime 讀回為準（支援/實際啟用）；"
        + "簽名 profile 是否含 multitasking-camera-access"
        + " entitlement App 內無法驗證，待簽名 profile"
        + " 確認；讀回不支援或未啟用即降級暫停，"
        + "不宣稱背景必續跑。"
    /// 平台風險揭露（不改架構）：previewLayer hidden
    /// ＋雷達圖冒充 video-call 內容，系統/審核可能
    /// 停止浮窗或判定非通話用途，不保證浮起/續跑。
    static let platformRiskDisclosureText =
        "浮窗以視訊通話型 PiP 呈現雷達圖，相機預覽層"
        + "隱藏不顯示；非通話用途可能被系統停止浮窗"
        + "或審核拒絕，不保證切背景浮起或背景續跑。"
    var summaryText: String {
        "pipSupported=\(pipSupported)"
            + " multitaskingSupported="
            + "\(String(describing: multitaskingSupported))"
            + " multitaskingEnabledReadback="
            + "\(String(describing: multitaskingEnabledReadback))"
            + " profileEntitlement=\(profileEntitlementClaim)"
    }
}

/// PiP 雷達圖狀態：淺色底 BEV、自己在下方、3D 正方體。
struct PiPRadarState: Sendable, Equatable {
    /// 車路過期短文案（引擎與 PiP 計時器共用同一句，
    /// 同主畫面 waiting 過期膠囊語意：未提示≠無路）。
    static let roadStaleLabel = "⚠ 車路資料過期·未提示≠無路"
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
    /// 本幀雷達資料的狀態時刻（單調時鐘
    /// systemUptime 基準，引擎以 stateAge 回推；
    /// 與 road 錨點同基準，牆鐘跳動不續命/誤殺）。
    /// nil = 無時刻證明，updateRadar 不補章（補章
    /// 會把舊幀洗成即時），draw/VO 一律非即時。
    /// 雷達自身時效：超過 1.2 秒未更新即 stale。
    var updatedAtUptime: TimeInterval? = nil
    /// 左右側牆參考距離（深度 RANSAC）：nil = 無牆不畫線。
    var leftWallM: Double? = nil
    var rightWallM: Double? = nil
    /// IMU 姿態狀態（非 corrected 時牆線虛線+標註）。
    var sideWallAttitudeStatus: AttitudeStatus = .missing
    /// 前方車路：range 6 或 10，segments 多邊形 [lat,fwd]
    var roadRangeM: Double = 6
    var roadSegments: [[[Double]]] = []
    /// 車路狀態短文案（第25項前半）：onRoad/side/
    /// nearest（前方入路距離）/waiting 原因由引擎組
    /// 短句，PiP 右上膠囊顯示；nil = 車路關閉/精確
    /// 無路不顯示（同主畫面膠囊避噪音）。舊版只畫
    /// 路段幾何無文案：在車道上/側邊/等待原因在
    /// PiP 完全看不出，路段消失又像沒路（假安全）。
    var roadLabel: String? = nil
    /// 保守短句（膠囊放不下完整 label 時換用，
    /// 不縮字硬塞；完整區間/側邊/降級原因在
    /// roadFullText 供 VO）。
    var roadLabelShort: String? = nil
    /// VO 全文（statusText 語意）；nil 時 VO 用
    /// roadLabel。
    var roadFullText: String? = nil
    var roadLabelKind: PiPRoadLabelKind = .degraded
    /// 車路新鮮度到期時刻（引擎以 road 錨點＋
    /// freshnessWindowS 換算）：PiP 過期計時器到此
    /// 時刻自行把文案打回 roadStaleLabel、清路段
    /// 縮回 6m，不等引擎下一幀、也不被橫幅/雷達
    /// 心跳續命（舊版 stale 只有橫幅/雷達 1.2 秒
    /// 計時器，車路過期只默默清段像無路）。已過期
    /// 文案/關閉為 nil（無期限不重複結算）。
    var roadExpiresAtUptime: TimeInterval? = nil
    /// 接收 continuous 錨點（PiP updateRadar 蓋章，
    /// 引擎可預填）：擷取時刻 updatedAtUptime 不改，
    /// 年齡取 uptime 與 continuous 較大者，睡眠洗不
    /// 白舊 clear/舊雷達（檢查員20 P0）。
    var receivedContinuous: TimeInterval? = nil
    var receivedUptime: TimeInterval? = nil
    /// 車路期限 continuous 版（接收時換算）：
    /// roadExpiresAtUptime 的 paired 期限。
    var roadExpiresAtContinuous: TimeInterval? = nil
    /// 車路精確性/距離種類（引擎接線欄位）：integer
    /// 且 !precise 不得 info 白底（approx/range 呈現）。
    var roadPrecise: Bool? = nil
    var roadDistanceKind: String? = nil

    /// 是否帶車路內容（文案/期限/路段任一）：
    /// 關閉/精確無路為 false，stale 句不誤亮。
    var hasRoadContent: Bool {
        roadLabel != nil || roadExpiresAtUptime != nil
            || !roadSegments.isEmpty
    }
    /// 雷達即時謂詞（draw/VO 共用單一判定）：
    /// 運行中＋未 stale＋狀態時刻年齡在
    /// [-0.1, 1.2] 秒（缺章/明顯未來時刻非即時）。
    func isLiveAt(nowUptime: TimeInterval) -> Bool {
        isLiveAt(nowUptime: nowUptime,
                 nowContinuous: ContinuousClock.now())
    }
    func isLiveAt(nowUptime: TimeInterval,
                  nowContinuous: TimeInterval) -> Bool {
        guard isRunning, !stale,
              let at = updatedAtUptime else { return false }
        var age = nowUptime - at
        if let received = receivedContinuous,
           let receivedUptime {
            // paired：收到時已舊的量＋continuous 經過。
            age = max(age, max(0, receivedUptime - at)
                + (nowContinuous - received))
        }
        return age >= -0.1 && age <= 1.2
    }
    /// paired 年齡（controller 傳入接收 uptime 時用）。
    func ageSeconds(nowUptime: TimeInterval,
                    nowContinuous: TimeInterval,
                    receivedUptime: TimeInterval?) -> Double? {
        guard let at = updatedAtUptime else { return nil }
        var age = nowUptime - at
        if let received = receivedContinuous,
           let receivedUptime {
            age = max(age, max(0, receivedUptime - at)
                + (nowContinuous - received))
        }
        return age
    }
    /// 車路 stale 謂詞（draw/VO/計時器共用）：
    /// 雷達非即時或車路期限已過一律 stale，舊
    /// onRoad/距離不以新鮮色殘留。
    func roadStaleAt(nowUptime: TimeInterval) -> Bool {
        roadStaleAt(nowUptime: nowUptime,
                    nowContinuous: ContinuousClock.now())
    }
    func roadStaleAt(nowUptime: TimeInterval,
                     nowContinuous: TimeInterval) -> Bool {
        if !isLiveAt(nowUptime: nowUptime,
                     nowContinuous: nowContinuous) {
            return true
        }
        if let expires = roadExpiresAtUptime,
           nowUptime > expires { return true }
        if let expiresCont = roadExpiresAtContinuous,
           nowContinuous > expiresCont { return true }
        return false
    }
    /// info 白底誠實判定：integer 且 !precise（或文案
    /// 含誤差/可能/僅供參考）降 degraded，不給白底
    /// 冒充精確單點。
    var honestRoadLabelKind: PiPRoadLabelKind {
        guard roadLabelKind == .info else {
            return roadLabelKind
        }
        if roadDistanceKind == "integer",
           roadPrecise != true { return .degraded }
        let text = (roadLabel ?? "") + (roadLabelShort ?? "")
        if text.contains("誤差") || text.contains("可能")
            || text.contains("僅供參考")
            || text.contains("?") {
            return .degraded
        }
        return .info
    }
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
    /// 最近一次有效 updateWarning（或 arm 重置）的
    /// paired anchor（uptime＋continuous）：過期以
    /// 年齡較大者判定，睡眠/wall 跳動不洗白舊 clear。
    /// 空字串拒絕不刷新此值。
    private var lastWarningAnchor: PairedFreshnessAnchor?
    private func stampWarningAnchor() {
        let uptime = ProcessInfo.processInfo.systemUptime
        lastWarningAnchor = PairedFreshnessAnchor(
            captureUptime: uptime, receivedUptime: uptime,
            receivedContinuous: ContinuousClock.now())
    }
    /// 橫幅年齡（uptime/continuous 取大）；無錨點 inf。
    var warningAgeS: Double {
        lastWarningAnchor?.ageSecondsNow() ?? .infinity
    }
    /// 橫幅已過期自降級（下一次有效 updateWarning 清除）。
    private(set) var warningIsExpired = false
    private var warningExpiryTask: Task<Void, Never>?
    /// 節流狀態：上次實際套用 UI 的時刻/等級，與合併中
    /// 待尾緣套用的最新文案。
    private var lastAppliedWarningUptime: TimeInterval = -1e9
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

    /// anchor 遮擋原因（誠實 log/診斷）：sheet 降 alpha、
    /// 祖先 hidden、無 window、bounds 空/出窗、本體
    /// alpha 非 1。ready 判定含遮擋，不假 armed。
    private(set) var anchorOcclusionReason: String?
    /// armingPending placeholder watchdog：只在
    /// pipEnabled && armingPending 未逾時存在，逾時
    /// 移除（隱藏 anchor）不永久佔位。
    private var armingPendingSinceContinuous: TimeInterval?
    private var armingPlaceholderTask: Task<Void, Never>?
    static let armingPlaceholderTimeoutS: TimeInterval = 10
    private(set) var armingPlaceholderExpired = false

    override init() {
        super.init()
        // 喚醒先失效（Q7-2）：回前景先以 continuous
        // 年齡結算舊橫幅/雷達，新鮮幀到達才解除，
        // 不閃現舊綠色。引擎新幀隨後覆寫。
        let center = NotificationCenter.default
        for name in [UIApplication
                .willEnterForegroundNotification,
                     UIApplication
                .didBecomeActiveNotification] {
            center.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reevaluateFreshnessOnWake()
                }
            }
        }
    }

    /// 喚醒結算：橫幅 paired 年齡過期先蓋過期文案；
    /// 雷達/車路過期先 stale。無 slot 亦更新狀態，
    /// 下次 arm 不回放舊 clear。
    func reevaluateFreshnessOnWake() {
        if isWarningStale(), !warningIsExpired {
            expireWarning()
            return
        }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let nowContinuous = ContinuousClock.now()
        if !radarState.isLiveAt(nowUptime: nowUptime,
                                nowContinuous: nowContinuous),
           !radarState.stale {
            expireRadar()
        } else if radarState.roadStaleAt(
            nowUptime: nowUptime,
            nowContinuous: nowContinuous),
            radarState.hasRoadContent,
            radarState.roadExpiresAtUptime != nil
                || radarState.roadExpiresAtContinuous != nil {
            expireRoad()
        }
        scheduleWarningExpiryIfNeeded()
    }

    /// 能力單一真相（runtime 讀回由引擎/CameraSession
    /// 傳入；profile 宣稱 unknown）。
    func capabilityState(
        multitaskingSupported: Bool?,
        multitaskingEnabledReadback: Bool?)
        -> PiPCapabilityState {
        PiPCapabilityState(
            pipSupported: AVPictureInPictureController
                .isPictureInPictureSupported(),
            multitaskingSupported: multitaskingSupported,
            multitaskingEnabledReadback:
                multitaskingEnabledReadback)
    }

    /// armingPending 登記（引擎/Q1 接線）：pipEnabled
    /// 且 pending 才保留 placeholder 並起 watchdog；
    /// 關閉/武裝完成即移除登記。逾時隱藏 anchor、
    /// 發 possibleChanged(false)，不永久佔 anchor。
    func setArmingPending(_ pending: Bool,
                          pipEnabled: Bool) {
        if pending, pipEnabled {
            if armingPendingSinceContinuous == nil {
                armingPendingSinceContinuous =
                    ContinuousClock.now()
                armingPlaceholderExpired = false
                scheduleArmingPlaceholderWatchdog()
            }
        } else {
            armingPendingSinceContinuous = nil
            armingPlaceholderTask?.cancel()
            armingPlaceholderTask = nil
            if !pipEnabled {
                anchorView.isHidden = true
                shared.setAnchorVisible(false)
                lastAnchorReady = false
            }
        }
    }

    private func scheduleArmingPlaceholderWatchdog() {
        armingPlaceholderTask?.cancel()
        armingPlaceholderTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(
                Self.armingPlaceholderTimeoutS * 1e9))
            guard let self, !Task.isCancelled,
                  self.armingPendingSinceContinuous != nil,
                  self.current == nil else { return }
            self.armingPlaceholderExpired = true
            self.armingPendingSinceContinuous = nil
            self.armingPlaceholderTask = nil
            self.anchorView.isHidden = true
            self.shared.setAnchorVisible(false)
            self.lastAnchorReady = false
            self.anchorOcclusionReason =
                "armingPlaceholderTimeout"
            if self.currentGeneration > 0 {
                self.notify(Event(
                    generation: self.currentGeneration,
                    kind: .possibleChanged(false)))
            }
        }
    }

    /// 診斷 log 欄位（Q7-6）：pipPhase/possible/
    /// anchorReady/遮擋/age uptime+continuous/
    /// generation/sheet（欄位先備 Q1 傳入）。
    func diagnosticText(sheetPresented: Bool? = nil,
                        appState: String? = nil) -> String {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let nowContinuous = ContinuousClock.now()
        let radarAge = radarState.ageSeconds(
            nowUptime: nowUptime,
            nowContinuous: nowContinuous,
            receivedUptime: radarState.receivedUptime)
        return "pip gen=\(currentGeneration)"
            + " armed=\(isArmed) active=\(isActive)"
            + " possible=\(isPossible)"
            + " anchorReady=\(isAnchorReady)"
            + " occlusion=\(anchorOcclusionReason ?? "-")"
            + " warningAgeCont="
            + String(format: "%.2f", warningAgeS)
            + " radarAgeCont="
            + (radarAge.map {
                String(format: "%.2f", $0) } ?? "-")
            + " radarStale=\(radarState.stale)"
            + " armingPending="
            + "\(armingPendingSinceContinuous != nil)"
            + " sheet="
            + "\(sheetPresented.map { "\($0)" } ?? "-")"
            + " appState=\(appState ?? "-")"
            + " " + AppLifecycleEpoch.shared.diagnosticText
    }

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
            lastAppliedWarningUptime = ProcessInfo.processInfo.systemUptime
            lastAppliedWarningLevel = .degraded
            applyWarningToSlots(text: warningText, level: .degraded)
            scheduleWarningExpiryIfNeeded()
            return
        }

        stampWarningAnchor()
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

        let now = ProcessInfo.processInfo.systemUptime
        let levelChanged = level != lastAppliedWarningLevel
        let elapsed = now - lastAppliedWarningUptime
        if levelChanged || elapsed >= Self.warningThrottleInterval {
            pendingWarning = nil
            warningThrottleTask?.cancel()
            warningThrottleTask = nil
            applyWarningToSlots(text: text, level: level)
            lastAppliedWarningUptime = now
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
    /// updatedAtUptime 必帶單調時刻，未帶（nil）不
    /// 補章——補收到時刻會把舊幀續命成即時；nil
    /// 幀 draw/VO 一律非即時。之後 1.2 秒無新雷達
    /// 幀，過期計時器自行把雷達打回 stale。
    func updateRadar(_ state: PiPRadarState) {
        var stamped = state
        // paired anchor 蓋章：只記接收雙時鐘，不改
        // 擷取時刻 updatedAtUptime（舊幀收到時已舊的
        // 量保留在年齡計算）。road 期限換算 continuous。
        let receivedUptime =
            ProcessInfo.processInfo.systemUptime
        let receivedContinuous = ContinuousClock.now()
        if stamped.receivedContinuous == nil {
            stamped.receivedContinuous = receivedContinuous
            stamped.receivedUptime = receivedUptime
        }
        if stamped.roadExpiresAtContinuous == nil,
           let expires = stamped.roadExpiresAtUptime {
            stamped.roadExpiresAtContinuous =
                (stamped.receivedContinuous
                    ?? receivedContinuous)
                + (expires
                   - (stamped.receivedUptime
                      ?? receivedUptime))
        }
        radarState = stamped
        current?.callVC.applyRadar(stamped)
        retiring?.callVC.applyRadar(stamped)
        // 車路期限將在計時器本輪睡眠（封頂 1.2 秒）內
        // 到期：重排計時器即時結算，不晚到下一輪醒來
        // 才打回過期句（第25項前半 stale 同步）。僅近
        // 到期才取消重建，一般幀不反覆建/取消任務。
        if let roadExpiresAt = stamped.roadExpiresAtUptime,
           roadExpiresAt
               - ProcessInfo.processInfo.systemUptime
            < Self.warningExpiryInterval {
            warningExpiryTask?.cancel()
            warningExpiryTask = nil
        }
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
            // placeholder 只在 armingPending 未逾時
            // 存在：起 watchdog，逾時移除不永久佔位。
            setArmingPending(true, pipEnabled: true)
            return .anchorNotReady
        }
        setArmingPending(false, pipEnabled: true)
        anchorOcclusionReason = nil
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
        stampWarningAnchor()
        pendingWarning = nil
        warningThrottleTask?.cancel()
        warningThrottleTask = nil
        lastAppliedWarningUptime = ProcessInfo.processInfo.systemUptime
        lastAppliedWarningLevel = .degraded

        previewLayerCreated = true
        let callVC = PiPVideoCallViewController(
            previewLayer: previewLayer)
        callVC.applyWarning(text: warningText, level: warningLevel)
        // arm residue：上一輪有車路內容時，首幀到達
        // 前 road 欄位打 stale（不沿用舊距離、也不
        // 默默消失像無路/關閉）；無車路內容維持空。
        let hadRoad = radarState.hasRoadContent
        radarState = PiPRadarState()
        if hadRoad {
            radarState.roadLabel =
                PiPRadarState.roadStaleLabel
            radarState.roadLabelShort =
                "⚠ 車路過期·未提示≠無路"
            radarState.roadFullText =
                "前方車路：資料過期，雷達顯示維持 "
                + "6 公尺，未提示不代表無路口"
            radarState.roadLabelKind = .degraded
        }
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
            lastAppliedWarningUptime = ProcessInfo.processInfo.systemUptime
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
        setArmingPending(false, pipEnabled: true)
        // disarm residue 全清：舊 warning/obstacles 不
        // 殘留到收窗期間或下一輪；車路打 stale 保留
        // 語意（不默默消失像無路），其餘清障礙/閘門。
        let hadRoad = radarState.hasRoadContent
        radarState.obstacles = []
        radarState.isRunning = false
        radarState.stale = true
        radarState.gateReady = false
        radarState.coverageReady = false
        radarState.visiblePolygon = []
        radarState.leftWallM = nil
        radarState.rightWallM = nil
        if hadRoad { markRoadStale() }
        current?.callVC.applyRadar(radarState)
        retiring?.callVC.applyRadar(radarState)
        pendingWarning = nil
        warningThrottleTask?.cancel()
        warningThrottleTask = nil
        warningText = "等待偵測"
        warningLevel = .degraded
        warningIsExpired = false
        applyWarningToSlots(text: warningText,
                            level: .degraded)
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
        // 雷達同步暫停：清障礙/牆/藍帶、關閘門；車路
        // 語意與 stale-retain 一致——有車路內容打
        // stale 保留過期句，不整包清空像無路/關閉。
        let hadRoad = radarState.hasRoadContent
        radarState = PiPRadarState()
        if hadRoad {
            radarState.roadLabel =
                PiPRadarState.roadStaleLabel
            radarState.roadLabelShort =
                "⚠ 車路過期·未提示≠無路"
            radarState.roadFullText =
                "前方車路：資料過期，雷達顯示維持 "
                + "6 公尺，未提示不代表無路口"
            radarState.roadLabelKind = .degraded
        }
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
        warningAgeS > Self.warningExpiryInterval
    }

    /// 過期計時器（單一常駐檢查任務）：橫幅與雷達各有
    /// 自身期限（皆 1.2 秒），車路另有自身新鮮度期限
    /// （roadExpiresAtUptime，單調錨點＋6 秒），睡到較早期限醒來
    /// 重算，未過期（期間有更新續命）再睡剩餘。雷達
    /// 先到期只打雷達 stale（橫幅心跳續命不洗白舊
    /// 雷達）；車路到期只打車路 stale（expireRoad，
    /// 橫幅/雷達心跳不洗白舊車路文案）；橫幅到期連
    /// 雷達一併降級（expireWarning）。已過期的橫幅
    /// 不再重複結算，任務續監看雷達/車路期限。
    /// updateWarning/updateRadar 不反覆建/取消任務。
    /// 無 slot（無窗可顯示）不啟動；arm/更新時補啟動。
    /// App 被 suspend 時計時一併凍結，回復後醒來結算；
    /// suspend 期間橫幅本就無法更新，屬誠實殘留（雷達
    /// 繪製另以 updatedAtUptime 年齡把關，resize 重畫不假活）。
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
                let nowUptime =
                    ProcessInfo.processInfo.systemUptime
                let nowContinuous = ContinuousClock.now()
                // 橫幅期限（paired 年齡）：已過期者無期限。
                let warningRemaining: TimeInterval =
                    self.warningIsExpired ? .infinity
                    : Self.warningExpiryInterval
                        - self.warningAgeS
                // 雷達期限（paired 年齡取大）：已 stale/
                // 無時刻者無期限。睡眠後 timer 醒來以
                // continuous 年齡立即結算，不洗白。
                let radarRemaining: TimeInterval
                if !self.radarState.stale,
                   let age = self.radarState.ageSeconds(
                    nowUptime: nowUptime,
                    nowContinuous: nowContinuous,
                    receivedUptime:
                        self.radarState.receivedUptime) {
                    radarRemaining =
                        Self.warningExpiryInterval - age
                } else {
                    radarRemaining = .infinity
                }
                // 車路期限（uptime/continuous 較早者）。
                let roadRemaining: TimeInterval = min(
                    self.radarState.roadExpiresAtUptime.map {
                        $0 - nowUptime
                    } ?? .infinity,
                    self.radarState
                        .roadExpiresAtContinuous.map {
                            $0 - nowContinuous
                        } ?? .infinity)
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
                if roadRemaining <= 0 {
                    self.expireRoad()
                    continue
                }
                // 三者皆無期限（橫幅已過期＋雷達已 stale
                // ＋車路已過期/關閉）：收工，下一次更新/
                // arm 再補啟動。封頂睡眠長度防未來時刻
                // （時鐘倒跳）睡過頭。
                let remaining = min(warningRemaining,
                                    radarRemaining,
                                    roadRemaining,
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

    /// 車路自身過期（第25項前半 stale 同步）：文案打回
    /// 過期句、清路段縮回 6m 並重套兩窗，不動橫幅/
    /// 雷達（偵測可能仍即時，只是地圖狀態已舊）；
    /// 不默默清段讓 PiP 看起來像沒路。原本無文案
    /// （精確無路）到期同樣亮過期句，同主畫面膠囊
    /// stale 改 waiting 過期文案。
    private func expireRoad() {
        markRoadStale()
        current?.callVC.applyRadar(radarState)
        retiring?.callVC.applyRadar(radarState)
    }

    /// 車路狀態打回過期（expireRoad/expireRadar/
    /// expireWarning 共用）：只改 radarState 不套窗，
    /// 呼叫端統一 applyRadar。無車路期限且無文案/
    /// 路段（關閉/暫停重置）不亮過期句，避免關閉
    /// 狀態被誤報成資料過期。
    private func markRoadStale() {
        guard radarState.hasRoadContent else { return }
        radarState.roadLabel = PiPRadarState.roadStaleLabel
        radarState.roadLabelShort = "⚠ 車路過期·未提示≠無路"
        radarState.roadFullText =
            "前方車路：資料過期，雷達顯示維持 6 公尺，"
            + "未提示不代表無路口"
        radarState.roadLabelKind = .degraded
        radarState.roadExpiresAtUptime = nil
        radarState.roadExpiresAtContinuous = nil
        radarState.roadSegments = []
        radarState.roadRangeM = 6
    }

    /// 雷達自身過期：只打雷達 stale/關閘門並重套兩窗，
    /// 不動橫幅（橫幅可能仍新鮮且誠實顯示降級文案）。
    /// 車路文案同步打回過期：雷達幀停更時舊 onRoad/
    /// 入路距離不得以新鮮色殘留冒充即時。
    private func expireRadar() {
        radarState.stale = true
        radarState.gateReady = false
        radarState.coverageReady = false
        markRoadStale()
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
        lastAppliedWarningUptime = ProcessInfo.processInfo.systemUptime
        lastAppliedWarningLevel = .degraded
        applyWarningToSlots(text: warningText, level: .degraded)
        radarState.stale = true
        radarState.gateReady = false
        radarState.coverageReady = false
        markRoadStale()
        current?.callVC.applyRadar(radarState)
        retiring?.callVC.applyRadar(radarState)
    }

    private func scheduleWarningThrottleFlush(after delay: TimeInterval) {
        guard warningThrottleTask == nil else { return }
        let lifecycle = AppLifecycleEpoch.shared.current
        warningThrottleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard let self, !Task.isCancelled,
                  AppLifecycleEpoch.shared
                    .isCurrent(lifecycle),
                  !self.isWarningStale() else {
                self?.warningThrottleTask = nil
                return
            }
            self.warningThrottleTask = nil
            guard let pending = self.pendingWarning,
                  !self.warningIsExpired,
                  pending.text == self.warningText,
                  pending.level == self.warningLevel else { return }
            self.pendingWarning = nil
            self.applyWarningToSlots(text: pending.text,
                                     level: pending.level)
            self.lastAppliedWarningUptime = ProcessInfo.processInfo.systemUptime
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
        // alpha 遮擋（sheet 降 alpha）只誠實標
        // possible=false＋log，不拆除已武裝：sheet
        // 關閉恢復可見即可浮起；hidden/無 window/
        // bounds 消失才走拆除寬限。
        if anchorOcclusionReason == "ancestorAlpha"
            || anchorOcclusionReason == "anchorAlpha" {
            return
        }
        let generation = slot.generation
        let lifecycle = AppLifecycleEpoch.shared.current
        anchorLossTask?.cancel()
        anchorLossTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(
                Self.anchorLossGraceInterval * 1_000_000_000))
            guard let self, !Task.isCancelled,
                  AppLifecycleEpoch.shared
                    .isCurrent(lifecycle) else { return }
            self.anchorLossTask = nil
            guard let slot = self.current,
                  slot.generation == generation,
                  !self.isBusy(slot),
                  self.readyAnchorWindow() == nil,
                  self.anchorOcclusionReason
                    != "ancestorAlpha",
                  self.anchorOcclusionReason
                    != "anchorAlpha" else { return }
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
        // chip 本體 alpha 須為 1（sheet 降 alpha 由
        // Q1 在祖先層做）；祖先累乘 <0.5 視為被遮擋
        // （sheet 壓制 0.18 不得假 ready），誠實 log
        // 原因。正常 chip 祖先 opacity 0.92 通過。
        guard let window = anchorView.window else {
            anchorOcclusionReason = "noWindow"
            return nil
        }
        guard !anchorView.bounds.isEmpty else {
            anchorOcclusionReason = "emptyBounds"
            return nil
        }
        guard anchorView.alpha >= 0.99 else {
            anchorOcclusionReason = "anchorAlpha"
            return nil
        }
        var effectiveAlpha: CGFloat = 1
        var view: UIView? = anchorView
        while let current = view {
            if current.isHidden {
                anchorOcclusionReason = "hidden"
                return nil
            }
            if current.bounds.isEmpty {
                anchorOcclusionReason = "emptyBounds"
                return nil
            }
            effectiveAlpha *= current.alpha
            if effectiveAlpha < 0.5 {
                anchorOcclusionReason = "ancestorAlpha"
                return nil
            }
            view = current.superview
        }
        let rectInWindow = anchorView.convert(anchorView.bounds,
                                              to: window)
        let visibleRect = rectInWindow.intersection(window.bounds)
        guard !visibleRect.isNull,
              visibleRect.width > 0,
              visibleRect.height > 0 else {
            anchorOcclusionReason = "outsideWindow"
            return nil
        }
        anchorOcclusionReason = nil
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

    // SDK 協定簽名無 @Sendable（ObjC 匯入）：witness
    // 須與協定完全一致，標 @Sendable 在 Swift 5 語言
    // 模式（SWIFT_VERSION 5.0）+ warnings-as-errors
    // 下可能被拒（檢查員1 P1）。同步呼叫、不捕捉
    // 隔離狀態，移除標註邏輯不變。
    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
        completionHandler: @escaping (Bool) -> Void) {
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
        view.backgroundColor = UIColor(red: 0.784, green: 0.800, blue: 0.812, alpha: 1) // #C8CCCF 雷達島（與 Web 同階）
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
        // accessibilityLabel 只由 radarView.state
        // didSet 合成（refreshAccessibilityLabel），
        // 此處不覆寫——舊法以 roadLabel 覆寫會把
        // stale/上限說明全失或標籤變 nil。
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
        // accessibilityLabel 由 radarView.state didSet
        // 合成（第23項後半 refreshAccessibilityLabel：
        // 雷達圖說明＋車路短文案＋過期/偵測上限說明），
        // 此處不可再以 roadLabel 覆寫，否則標籤只剩
        // 短文案或 nil，stale/上限說明全失。
        radarView.state = state
    }
}

/// PiP 固定標籤佈局（純函式，輸入實測文字尺寸、
/// 輸出實際矩形）：draw 開頭 layout pass 一次算
/// tilt/corridor/roadCapsule/legend/capLabel 矩形
/// 並登記 placedLabels reserve，繪製只用登記
/// 矩形不重算（舊法 reserve 用估計矩形、繪製
/// 另算，避讓與實際位置對不上）。所有矩形夾限
/// x∈[8, w-8-寬]、y∈[banner+4, h-4-高]，不負
/// 座標不超窗；膠囊與 tilt 相撞下移、corridor
/// 避 tilt/膠囊、cap 避膠囊等固定標籤。文字
/// 量測/字級選擇在呼叫端（UIKit），本函式只做
/// 矩形數學，可鏡像測試矩陣。
struct PiPRadarLayout: Equatable {
    var tiltRect: CGRect
    var corridorRect: CGRect? = nil
    var capsuleRect: CGRect? = nil
    var legendRect: CGRect? = nil
    var capRect: CGRect? = nil
    var blindRect: CGRect? = nil
    /// 全部 reserve 矩形（placedLabels 初始登記，
    /// 含 legend/blind 廉價子集）。
    var reserveRects: [CGRect] {
        [tiltRect, corridorRect, capsuleRect,
         legendRect, capRect, blindRect].compactMap { $0 }
    }
    static func compute(
        width w: CGFloat, height h: CGFloat,
        bannerHeight: CGFloat, uiScale: CGFloat,
        tiltSize: CGSize, corridorSize: CGSize?,
        capsuleTextSize: CGSize?,
        capsulePadX: CGFloat, capsulePadY: CGFloat,
        legendTextSize: CGSize?,
        capSize: CGSize?, capTopY: CGFloat,
        blindTextSize: CGSize? = nil,
        blindOrigin: CGPoint? = nil)
        -> PiPRadarLayout {
        func clampRect(_ x: CGFloat, _ y: CGFloat,
                       _ rw: CGFloat, _ rh: CGFloat)
            -> CGRect {
            let cw = min(rw, max(1, w - 16))
            let ch = min(rh, max(1, h - bannerHeight - 8))
            return CGRect(
                x: min(max(x, 8), max(8, w - 8 - cw)),
                y: min(max(y, bannerHeight + 4),
                       max(bannerHeight + 4, h - 4 - ch)),
                width: cw, height: ch)
        }
        let tilt = clampRect(10, bannerHeight + 8,
                             tiltSize.width,
                             tiltSize.height)
        var capsule: CGRect? = nil
        if let size = capsuleTextSize {
            let cw = size.width + capsulePadX * 2
            let ch = size.height + capsulePadY * 2 + 2
            var y = bannerHeight + 8
            var rect = clampRect(w - 8 - cw, y, cw, ch)
            if rect.intersects(tilt) {
                y = tilt.maxY + 4 * uiScale
                rect = clampRect(w - 8 - cw, y, cw, ch)
            }
            capsule = rect
        }
        var corridor: CGRect? = nil
        if let size = corridorSize {
            var y = bannerHeight + 8
            var rect = clampRect(w / 2 - size.width / 2,
                                 y, size.width,
                                 size.height)
            for _ in 0..<3 {
                let blockers = [tilt, capsule]
                    .compactMap { $0 }
                    .filter { rect.intersects($0) }
                guard let lowest = blockers
                    .map({ $0.maxY }).max() else { break }
                y = lowest + 4 * uiScale
                rect = clampRect(
                    w / 2 - size.width / 2, y,
                    size.width, size.height)
            }
            corridor = rect
        }
        var cap: CGRect? = nil
        if let size = capSize {
            var y = capTopY
            var rect = clampRect(w / 2 - size.width / 2,
                                 y, size.width,
                                 size.height)
            for _ in 0..<3 {
                let blockers = [tilt, capsule, corridor]
                    .compactMap { $0 }
                    .filter { rect.intersects($0) }
                guard let lowest = blockers
                    .map({ $0.maxY }).max() else { break }
                y = lowest + 4 * uiScale
                rect = clampRect(
                    w / 2 - size.width / 2, y,
                    size.width, size.height)
            }
            cap = rect
        }
        var legend: CGRect? = nil
        if let size = legendTextSize {
            let lw = size.width + 8
            let lh = size.height + 7
            var rect = clampRect(w - 8 - lw, h - 4 - lh,
                                 lw, lh)
            // legend 避 cap/corridor/capsule：相撞上移
            // 至 blocker 上方（clamp 保不超窗）。
            for _ in 0..<3 {
                let blockers = [cap, corridor, capsule]
                    .compactMap { $0 }
                    .filter { rect.intersects($0) }
                guard let highest = blockers
                    .map({ $0.minY }).min() else { break }
                rect = clampRect(w - 8 - lw,
                                 highest - lh - 4, lw, lh)
            }
            legend = rect
        }
        var blind: CGRect? = nil
        if let size = blindTextSize,
           let origin = blindOrigin {
            blind = clampRect(origin.x, origin.y,
                              size.width, size.height)
        }
        return PiPRadarLayout(
            tiltRect: tilt, corridorRect: corridor,
            capsuleRect: capsule, legendRect: legend,
            capRect: cap, blindRect: blind)
    }
}

/// PiP 雷達圖（BEV）：淺色底、自己在下方、障礙物 3D 正方體
/// （邊長 = 實測 widthM）、角度左上角數字、距離圈 3/6m。
/// stale/未運行時灰化並明示，不假綠、不畫殘留障礙冒充即時。
private final class PiPRadarView: UIView {
    var state = PiPRadarState() {
        didSet {
            setNeedsDisplay()
            refreshAccessibilityLabel()
        }
    }
    /// VoiceOver 雷達圖標籤（唯一合成點）：與 draw
    /// 共用新鮮度謂詞 roadStaleAt/isLiveAt（單調
    /// 時鐘）——road 過期或雷達非即時一律 stale
    /// 句，舊全文不冒充即時；range10 說明只在未
    /// 過期時加。未過期帶 roadFullText 全文（完整
    /// 區間/側邊/降級原因），膠囊短句只是縮寫。
    /// 只在標籤變化時寫，避免每幀重設打斷 VO。
    private var lastAnnouncedLive: Bool?
    private func refreshAccessibilityLabel() {
        let now = ProcessInfo.processInfo.systemUptime
        let nowContinuous = ContinuousClock.now()
        let live = state.isLiveAt(
            nowUptime: now, nowContinuous: nowContinuous)
        let roadStale = state.roadStaleAt(
            nowUptime: now, nowContinuous: nowContinuous)
        // VO freshness 變化主動播報（不只 didSet
        // label）：live↔stale 轉移且 VO 開啟時公告。
        if let last = lastAnnouncedLive, last != live,
           UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(
                notification: .announcement,
                argument: live
                    ? "雷達結果恢復即時，仍請自己看路"
                    : "雷達結果已過期，前方未知，請停下確認")
        }
        lastAnnouncedLive = live
        var label: String
        if !live {
            label = "雷達圖：未偵測或結果已過期，前方未知"
            if state.hasRoadContent {
                label += "。" + PiPRadarState.roadStaleLabel
            }
        } else {
            label = "雷達圖：障礙物相對你的位置與距離，"
                + "障礙偵測上限 6 公尺"
            if roadStale {
                if state.hasRoadContent {
                    label += "。"
                        + PiPRadarState.roadStaleLabel
                }
            } else {
                if let road = state.roadFullText
                    ?? state.roadLabel {
                    label += "。" + road
                }
                if state.roadRangeM == 10 {
                    label += "。雷達顯示擴大至 10 公尺僅為地圖"
                        + "道路層，6 到 10 公尺未偵測，不代表安全"
                }
            }
        }
        if accessibilityLabel != label {
            accessibilityLabel = label
        }
    }
    /// 頂部橫幅實際高度（VC layout 同步）：雷達可用
    /// 高度扣除它，小窗比例才正確（第 6 項）。
    var bannerHeight: CGFloat = 40 {
        didSet { if bannerHeight != oldValue { setNeedsDisplay() } }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.784, green: 0.800, blue: 0.812, alpha: 1) // #C8CCCF 雷達島（與 Web 同階）
        isOpaque = true
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = [.updatesFrequently]
        refreshAccessibilityLabel()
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

    /// PiP 路面段逐段驗證（鏡像 bridge.js
    /// sanitizeRoadSegments，第 25 項後半）：畸形段
    /// （點數不在 3–8、座標非 2 值/非有限、lat 超出
    /// ±10、fwd 超出 [-0.5,10]、去重後 <3 點或零
    /// 面積共線）只丟該段，好段照畫；界外 1e-9 內
    /// 容忍並 snap 回界上（clip 交點浮點差不整段丟）。
    /// 舊 PiP 只靠 clipPoly 形狀/有限檢查：lat=1e9 等
    /// 畸形段被裁成貼邊假路面、超長點列逐幀全掃、
    /// prefix(24) 先截斷使前段畸形擠掉後段好段。
    /// 掃描上限 256 段、有效段上限 24（引擎本就
    /// ≤24，畸形輸入不無界掃描）。
    private static func sanitizedRoadSegments(
        _ segments: [[[Double]]]) -> [[[Double]]] {
        let eps = 1e-9
        var out: [[[Double]]] = []
        for poly in segments.prefix(256) {
            if out.count >= 24 { break }
            guard poly.count >= 3, poly.count <= 8
            else { continue }
            var pts: [[Double]] = []
            var ok = true
            for q in poly {
                guard q.count == 2,
                      q[0].isFinite,
                      q[0] >= -10 - eps, q[0] <= 10 + eps,
                      q[1].isFinite,
                      q[1] >= -0.5 - eps, q[1] <= 10 + eps
                else { ok = false; break }
                let pt = [min(max(q[0], -10), 10),
                          min(max(q[1], -0.5), 10)]
                if let last = pts.last,
                   abs(pt[0] - last[0]) <= eps,
                   abs(pt[1] - last[1]) <= eps { continue }
                pts.append(pt)
            }
            guard ok else { continue }
            if pts.count > 1, let first = pts.first,
               let last = pts.last,
               abs(first[0] - last[0]) <= eps,
               abs(first[1] - last[1]) <= eps {
                pts.removeLast()
            }
            guard pts.count >= 3 else { continue }
            var area2 = 0.0
            for i in pts.indices {
                let cur = pts[i]
                let nxt = pts[(i + 1) % pts.count]
                area2 += cur[0] * nxt[1] - nxt[0] * cur[1]
            }
            if abs(area2) > 1e-9 { out.append(pts) }
        }
        return out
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

    /// 短語安全 token 保留判定：全文含 side 方向/
    /// uncertainty/行動 token 時短語須同含，否則
    /// 不可換用（截斷 token＝假精確/丟方向）。
    static func shortPreservesSafetyTokens(
        full: String, short: String) -> Bool {
        let tokens = ["左緣", "右緣", "側緣", "誤差",
                      "可能", "僅供參考", "約", "留意",
                      "看車", "去設定", "未提示≠無路",
                      "腳邊"]
        for token in tokens
        where full.contains(token) && !short.contains(token) {
            return false
        }
        return true
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let w = bounds.width, h = bounds.height
        // 淺色底先畫：任何窗尺寸都不留空白（第 6 項）。
        // #C8CCCF 雷達島（與 Web 同階）
        ctx.setFillColor(UIColor(red: 0.784, green: 0.800, blue: 0.812, alpha: 1).cgColor)
        ctx.fill(bounds)
        guard w > 40, h > 40 else { return }
        // 新鮮度共用謂詞（draw/VO/計時器同源，單調
        // 時鐘）：計時器到期前 resize 重畫、suspend
        // 回復首幀，road 過期或雷達非即時即縮回 6m
        // 不畫舊路段、文案改過期句，不靠計時器先跑。
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let nowContinuous = ContinuousClock.now()
        let live = state.isLiveAt(
            nowUptime: nowUptime,
            nowContinuous: nowContinuous)
        let roadStale = state.roadStaleAt(
            nowUptime: nowUptime,
            nowContinuous: nowContinuous)
        let rangeM = !roadStale
            && state.roadRangeM == 10 ? 10.0 : 6.0
        // 視覺偵測上限 6m（P0 假覆蓋）：rangeM=10 只為
        // 容納 6–10m 道路地圖淡化層；藍色走廊與未知
        // 距離障礙一律封頂 detectedRangeM，不得暗示
        // 6m 以外已偵測/安全。
        let detectedRangeM = min(rangeM, 6.0)
        // 佈局利用空間（第 25 項後半）：舊式頂部預留
        // 橫幅 40＋headroom 82＋底 28＝150pt，640×360
        // 窗雷達地面只佔 58% 高（約四成空白），縮小窗
        // 預留占比更高。改以公尺計遠端盒頭部空間：
        // scale＝可用高/(rangeM＋0.75m)，遠端盒身大部
        // 可見、標籤 pill 夾在橫幅下；底邊距/頂 pad
        // 隨窗高縮。640×360 range6 scale 35→約 43
        //（+23%）、range10 21→約 27；256×144 約 +37%。
        // 寬度上限改 8.4m（lat 裁剪 ±3.8＋盒半寬/邊
        // 距），窄窗不再被 10.5m 假寬壓小。小高度仍
        // 等比不整圖空白（第 6 項）。
        let bottomMargin = min(20, max(8, h * 0.055))
        let egoX = w / 2, egoY = h - bottomMargin
        let topPad = min(10, max(4, h * 0.025))
        // headroom 維持 0.75m（上限 1.0）：不依最高
        // 障礙動態放大，scale 跳動破壞距離感；盒頂
        // 進橫幅/膠囊 reserve 時裁切盒頂、保地面
        // 落點（見障礙繪製 clip）。
        let headroomM = 0.75
        let rawScale = min(w / 8.4,
                           (egoY - bannerHeight - topPad)
                               / (rangeM + headroomM))
        // 極小窗可用高度趨近 0 時退微小比例，仍畫
        // 自己/標籤誠實標示，不整片空白。
        let scale = (rawScale > 0 && rawScale.isFinite)
            ? rawScale : 0.01
        // 遠端地面線（rangeM 處）：障礙 y 夾限下界；
        // 高度受限時恰在橫幅＋topPad＋0.75m 盒頭之下。
        let topY = egoY - rangeM * scale
        // 字級/偏移等比因子（h≥300 為 1，下限 0.65
        // 保可讀）。
        let uiScale = min(1, max(0.65, h / 300))
        // 標籤避讓登記（第26項後半，同 bridge.js
        // placedLabels）：固定標籤先 reserve，障礙/側牆
        // 標籤逐一 drawPlacedText 找不撞位，舊法各自
        // drawText 錨點互蓋（目標距離/側牆/上限標籤）。
        var placedLabels: [CGRect] = []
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
        // --- layout pass（繪製前一次算固定標籤實際
        // 矩形並登記 reserve，繪製只用登記矩形）---
        // 路面段先裁剪並收集實際畫出邊等級，圖例
        // 依等級組文案（沒畫出的等級不寫進圖例）。
        let clippedRoadPolys: [[[Double]]] =
            (live && rangeM > 6)
            ? Self.sanitizedRoadSegments(state.roadSegments)
                .map {
                    Self.clipRoadPoly($0, rangeM: rangeM)
                }
                .filter { $0.count >= 3 }
            : []
        let roadDrawn = !clippedRoadPolys.isEmpty
        var drawnEdgeGrades: Set<Int> = []
        for clipped in clippedRoadPolys {
            for i in clipped.indices {
                let a = clipped[i]
                let b = clipped[(i + 1) % clipped.count]
                func onBound(_ axis: Int,
                             _ bound: Double) -> Bool {
                    abs(a[axis] - bound) <= 1e-9
                        && abs(b[axis] - bound) <= 1e-9
                }
                if onBound(0, -3.8) || onBound(0, 3.8)
                    || onBound(1, -0.5)
                    || onBound(1, rangeM) { continue }
                let dx = b[0] - a[0], dy = b[1] - a[1]
                let len2 = dx * dx + dy * dy
                guard len2 > 1e-12 else { continue }
                let t = min(max(
                    -(a[0] * dx + a[1] * dy) / len2, 0), 1)
                let nearM = hypot(a[0] + t * dx,
                                  a[1] + t * dy)
                drawnEdgeGrades.insert(
                    nearM <= 3 ? 0 : nearM <= 6 ? 1 : 2)
            }
        }
        let legendText: String? = roadDrawn ? {
            var parts = ["深灰面=車路"]
            if drawnEdgeGrades.contains(0) {
                parts.append("深邊=近邊")
            }
            if drawnEdgeGrades.contains(1) {
                parts.append("虛邊=中邊")
            }
            if drawnEdgeGrades.contains(2) {
                parts.append("淡邊=遠邊")
            }
            return parts.joined(separator: "·")
                + " © OpenStreetMap contributors"
        }() : nil
        // 字級選擇：先以基準字級量測，超寬縮到下限
        // 8pt（膠囊另先換保守短句不縮字，見下）。
        func fitted(_ text: String, base: CGFloat,
                    bold: Bool, maxWidth: CGFloat)
            -> (size: CGSize, font: CGFloat) {
            var font = base
            var size = textSize(text, size: font,
                                bold: bold)
            if size.width > maxWidth, size.width > 0 {
                font = max(8, font * maxWidth / size.width)
                size = textSize(text, size: font,
                                bold: bold)
            }
            return (size, font)
        }
        let tiltText = state.tiltDeg.map {
            "\(Int($0.rounded()))°"
        } ?? "—°"
        let tiltFit = fitted(tiltText, base: 18 * uiScale,
                             bold: true, maxWidth: w - 16)
        let corridorText: String? = corridorReady ? nil
            : !live
            ? (state.isRunning ? "結果已過期"
                               : "未偵測 · 前方未知")
            : state.gateReady ? "降級 · 前方未全覆蓋"
                              : "未就緒 · 前方未知"
        let corridorFit = corridorText.map {
            fitted($0, base: 15 * uiScale, bold: true,
                   maxWidth: w - 16)
        }
        // 車路膠囊文案：stale 一律過期句（reserve
        // 觸發條件含過期句顯示條件）；放不下先換
        // 保守短句（不縮字），短句仍超寬才縮到
        // 字級下限，不截安全語意。
        let capsulePadX = 8 * uiScale
        let capsulePadY = 3 * uiScale
        let capsuleFull: String? = roadStale
            ? (state.hasRoadContent
                ? PiPRadarState.roadStaleLabel : nil)
            : state.roadLabel
        let capsuleShort: String? = roadStale
            ? (state.hasRoadContent
                ? "⚠ 車路過期·未提示≠無路" : nil)
            : state.roadLabelShort
        let capsuleKind: PiPRoadLabelKind = roadStale
            ? .degraded : state.honestRoadLabelKind
        var capsuleText = capsuleFull
        var capsuleFit: (size: CGSize, font: CGFloat)? = nil
        if let full = capsuleFull {
            let maxTextW = max(10, w - 16 - capsulePadX * 2)
            var fit = fitted(full, base: 12 * uiScale,
                             bold: true, maxWidth: .infinity)
            if fit.size.width > maxTextW,
               let short = capsuleShort, short != full,
               Self.shortPreservesSafetyTokens(
                   full: full, short: short) {
                // 短語保留 side 方向＋uncertainty token
                // 才可換用（小窗常態）；丟 token 的短語
                // 不用，改縮字顯示全文，不截斷語意。
                capsuleText = short
                fit = fitted(short, base: 12 * uiScale,
                             bold: true, maxWidth: .infinity)
            }
            if fit.size.width > maxTextW {
                fit = fitted(capsuleText ?? full,
                             base: 12 * uiScale, bold: true,
                             maxWidth: maxTextW)
            }
            capsuleFit = fit
        }
        let legendFit = legendText.map {
            fitted($0, base: 10 * uiScale, bold: false,
                   maxWidth: w - 24)
        }
        let capText = (live && rangeM > 6)
            ? "6–10m 未偵測" : nil
        let capFit = capText.map {
            fitted($0, base: 12 * uiScale, bold: true,
                   maxWidth: w - 16)
        }
        // blind 標籤 reserve（廉價子集）：以盲區前緣
        // 估計位置登記，障礙標籤避讓不蓋盲區說明。
        let blindTextEstimate: String? =
            (live && blindM.isFinite && blindM > 0
             && blindM < 90)
            ? String(format: "近盲區約 %.1fm", blindM)
            : nil
        let blindFit = blindTextEstimate.map {
            fitted($0, base: 11 * uiScale, bold: true,
                   maxWidth: w - 16)
        }
        let layout = PiPRadarLayout.compute(
            width: w, height: h,
            bannerHeight: bannerHeight, uiScale: uiScale,
            tiltSize: tiltFit.size,
            corridorSize: corridorFit?.size,
            capsuleTextSize: capsuleFit?.size,
            capsulePadX: capsulePadX,
            capsulePadY: capsulePadY,
            legendTextSize: legendFit?.size,
            capSize: capFit?.size,
            capTopY: egoY - 6 * scale - 28 * uiScale,
            blindTextSize: blindFit?.size,
            blindOrigin: blindFit.map { _ in
                CGPoint(x: egoX + 10 * uiScale,
                        y: egoY - blindM * scale
                            + 6 * uiScale)
            })
        placedLabels = layout.reserveRects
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
            // 段已在 layout pass 真裁剪（clipRoadPoly，
            // 不逐點 clamp lat）並收集邊等級；此處只
            // 以 fwd=6 切分近深遠淡繪製。
            for clipped in clippedRoadPolys {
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
                // 路緣分級（第31項後半，同 bridge.js
                // roadEdgesOf 門檻/色）：每邊以邊上離自己
                // 最近點分級，近邊（≤3m）深色粗實線、遠邊
                // （>6m）淡色細虛線；裁剪界上的邊是顯示
                // 邊界非真路緣，不畫。只用明暗/粗細，
                // 不借紅黃警告色。
                for i in clipped.indices {
                    let a = clipped[i]
                    let b = clipped[(i + 1) % clipped.count]
                    func onBound(_ axis: Int,
                                 _ bound: Double) -> Bool {
                        abs(a[axis] - bound) <= 1e-9
                            && abs(b[axis] - bound) <= 1e-9
                    }
                    if onBound(0, -3.8) || onBound(0, 3.8)
                        || onBound(1, -0.5)
                        || onBound(1, rangeM) { continue }
                    let dx = b[0] - a[0], dy = b[1] - a[1]
                    let len2 = dx * dx + dy * dy
                    guard len2 > 1e-12 else { continue }
                    let t = min(max(
                        -(a[0] * dx + a[1] * dy) / len2, 0), 1)
                    let nearM = hypot(a[0] + t * dx,
                                      a[1] + t * dy)
                    let grade: (UIColor, CGFloat, [CGFloat]) =
                        nearM <= 3
                        ? (UIColor(red: 0.08, green: 0.11,
                                   blue: 0.14, alpha: 0.95),
                           3, [])
                        : nearM <= 6
                        ? (UIColor(red: 0.29, green: 0.31,
                                   blue: 0.35, alpha: 0.8),
                           2, [6, 4])
                        : (UIColor(red: 0.54, green: 0.58,
                                   blue: 0.62, alpha: 0.55),
                           1.5, [4, 4])
                    ctx.setStrokeColor(grade.0.cgColor)
                    ctx.setLineWidth(
                        max(1, grade.1 * uiScale))
                    ctx.setLineDash(phase: 0, lengths: grade.2)
                    ctx.beginPath()
                    ctx.move(to: CGPoint(
                        x: egoX + a[0] * scale,
                        y: egoY - a[1] * scale))
                    ctx.addLine(to: CGPoint(
                        x: egoX + b[0] * scale,
                        y: egoY - b[1] * scale))
                    ctx.strokePath()
                    ctx.setLineDash(phase: 0, lengths: [])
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
                let blindText = String(
                    format: "近盲區約 %.1fm", blindM)
                let blindPt = CGPoint(
                    x: egoX + 10 * uiScale,
                    y: egoY - nearL[1] * scale + 6 * uiScale)
                drawText(blindText, at: blindPt,
                         size: 11 * uiScale, bold: true,
                         color: UIColor(red: 0.49, green: 0.33,
                                        blue: 0.08, alpha: 1))
                placedLabels.append(labelRect(
                    blindText, at: blindPt,
                    size: 11 * uiScale, bold: true))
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
                let distPt = CGPoint(
                    x: egoX + 6 * uiScale,
                    y: egoY - d * scale - 8 * uiScale)
                drawText("\(Int(d))m", at: distPt,
                         size: 13 * uiScale,
                         color: UIColor(red: 0.2, green: 0.24,
                                        blue: 0.29, alpha: 0.95))
                placedLabels.append(labelRect(
                    "\(Int(d))m", at: distPt,
                    size: 13 * uiScale))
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
            // cap 標籤用 layout 登記矩形（已避膠囊/
            // tilt/corridor），繪製不重算。
            if let capText, let capFit,
               let capRect = layout.capRect {
                drawTextInRect(
                    capText, rect: capRect,
                    fontSize: capFit.font, bold: true,
                    color: UIColor(red: 0.55, green: 0.35,
                                   blue: 0.04, alpha: 1))
            }
        }
        // 角度左上角數字（layout 矩形）
        drawTextInRect(
            tiltText, rect: layout.tiltRect,
            fontSize: tiltFit.font, bold: true,
            color: UIColor(red: 0.1, green: 0.12,
                           blue: 0.15, alpha: 1))
        // 誠實標示：不畫藍帶的每種狀態都明示（layout
        // 已避 tilt/膠囊），不留無標示空白走廊。
        if let corridorText, let corridorFit,
           let corridorRect = layout.corridorRect {
            drawTextInRect(
                corridorText, rect: corridorRect,
                fontSize: corridorFit.font, bold: true,
                color: UIColor(red: 0.35, green: 0.35,
                               blue: 0.38, alpha: 1))
        }
        // 固定標籤 reserve 已在 layout pass 登記
        // placedLabels（實際矩形，含過期膠囊與圖例
        // 實測寬），障礙標籤避讓不被蓋。
        // 障礙物正方體（遠先畫、目標最後）。盒頂進
        // 橫幅/膠囊 reserve 時裁切盒頂（even-odd
        // clip 排除橫幅帶與膠囊矩形）、保地面落點，
        // headroom 不放大、scale 不跳動。
        if live {
            ctx.saveGState()
            ctx.beginPath()
            ctx.addRect(bounds)
            ctx.addRect(CGRect(
                x: 0, y: 0, width: w,
                height: bannerHeight))
            if let capsuleRect = layout.capsuleRect {
                ctx.addRect(capsuleRect.insetBy(
                    dx: -2, dy: -2))
            }
            ctx.clip(using: .evenOdd)
            let sorted = state.obstacles.sorted {
                if $0.isTarget != $1.isTarget { return !$0.isTarget }
                return ($0.distM ?? 99) > ($1.distM ?? 99)
            }
            // 障礙標籤排隊（第26項後半）：盒全畫完後依
            // 目標→danger→caution→clear 避讓放置。
            var labelQueue: [(prio: Double, text: String,
                              point: CGPoint, size: CGFloat,
                              color: UIColor)] = []
            for o in sorted {
                var x: CGFloat, y: CGFloat
                // placeholder=佔位標記（未知距離/>cap/
                // 界外側邊）：半透明＋虛線＋不畫安全帶，
                // 不與真定位同樣實心；offSide 收窄盒寬，
                // 橫向 clamp 後不侵走廊（同 bridge）。
                var placeholder = false, offSide = false
                var rawX: CGFloat = egoX
                if o.tooClose {
                    let br = min(max(o.bearingDeg, -60), 60) * .pi / 180
                    x = egoX + sin(br) * scale * 0.9
                    y = egoY - cos(br) * scale * 0.9
                } else if let dist = o.distM {
                    // >6m 封頂邊緣（第 25 項後半）：y 釘
                    // 6m 線、lat 缺失時以 6m 投影（不用
                    // 實際 dist 把 x 推到窗邊冒充定位）；
                    // 盒後另加邊緣標記（虛線圈＋「>6m ↑」
                    // pill，同 Web 2D），不讓釘住位置被
                    // 讀成恰好 6m（舊 PiP 無任何標記）。
                    let lat = o.latM ?? sin(min(max(o.bearingDeg, -60), 60) * .pi / 180) * min(dist, detectedRangeM)
                    // 夾限隨窗等比（第 6 項）：固定 44/96
                    // 在小窗會把障礙全壓到自己附近。
                    let xMargin = min(44, max(18, w * 0.16))
                    rawX = egoX + lat * scale
                    x = min(max(rawX, xMargin), w - xMargin)
                    offSide = abs(rawX - x) > 0.5
                    placeholder = offSide
                        || dist > detectedRangeM
                    y = min(max(egoY
                                    - min(dist, detectedRangeM)
                                        * scale,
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
                    rawX = egoX + sin(a) * radius
                    let xMargin = min(44, max(18, w * 0.16))
                    x = min(max(rawX, xMargin), w - xMargin)
                    offSide = abs(rawX - x) > 0.5
                    placeholder = true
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
                // 地面帶遠緣截在 cap 線（第26項後半）：
                // 舊法 y-0.15*scale，dist 近/>6m 時帶伸進
                // 6–10m 未偵測區；佔位標記不畫帶（假定位）。
                if !placeholder,
                   let safety = o.safetyHalfWidthM,
                   safety > 0 {
                    ctx.setFillColor(UIColor(
                        red: 0.16, green: 0.2, blue: 0.24,
                        alpha: 0.16).cgColor)
                    let bandW = min(max(safety, 0), 3.4)
                        * 2 * scale
                    let bandTop = max(
                        y - 0.15 * scale,
                        egoY - detectedRangeM * scale)
                    let bandBottom = y - 0.15 * scale
                        + max(0.30 * scale, 4)
                    if bandBottom > bandTop {
                        ctx.fill(CGRect(
                            x: x - bandW / 2, y: bandTop,
                            width: bandW,
                            height: bandBottom - bandTop))
                    }
                }
                let cyNear = y + dims.d / 2 * scale
                let capY = egoY - detectedRangeM * scale
                if o.heightM != nil {
                    drawWall(ctx, cx: x, cy: cyNear,
                             widthM: dims.w,
                             heightM: dims.h,
                             scale: scale, level: o.level,
                             isTarget: o.isTarget,
                             placeholder: placeholder,
                             offSide: offSide, capY: capY)
                } else if o.superClassRaw == "person" {
                    drawPerson(ctx, cx: x, cy: cyNear,
                               widthM: dims.w, heightM: dims.h,
                               scale: scale, level: o.level,
                               isTarget: o.isTarget,
                               placeholder: placeholder,
                               offSide: offSide)
                } else {
                    drawThinBox(ctx, cx: x, cy: cyNear,
                                widthM: dims.w, heightM: dims.h,
                                depthM: dims.d,
                                scale: scale, level: o.level,
                                isTarget: o.isTarget,
                                placeholder: placeholder,
                                offSide: offSide, capY: capY)
                }
                if let dist = o.distM, !o.tooClose,
                   dist > detectedRangeM {
                    drawBeyondCapMarker(
                        ctx, cx: x, cy: y,
                        boxHeightM: dims.h, scale: scale,
                        uiScale: uiScale,
                        labelBelow: o.isTarget,
                        placed: &placedLabels)
                }
                let prio: Double = o.isTarget ? 0
                    : o.level == .danger ? 1
                    : o.level == .caution ? 2 : 3
                if let dist = o.distM, o.isTarget {
                    labelQueue.append((
                        prio: prio,
                        text: String(format: "%.1fm", dist),
                        point: CGPoint(
                            x: x,
                            y: max(bannerHeight + 2,
                                   y - 58 * uiScale)),
                        size: 15 * uiScale, color: .black))
                }
                // 未知距離標籤（舊 PiP 完全沒標，實心盒
                // 釘在 6m 邊緣冒充定位）；界外側邊箭頭
                // 明示真位置在界外（同 bridge）。
                if o.distM == nil, !o.tooClose {
                    labelQueue.append((
                        prio: prio,
                        text: offSide
                            ? (rawX < egoX ? "←距離未知"
                                           : "距離未知→")
                            : "距離未知",
                        point: CGPoint(x: x,
                                       y: y + 10 * uiScale),
                        size: 13 * uiScale,
                        color: UIColor(red: 0.2, green: 0.2,
                                       blue: 0.2, alpha: 1)))
                } else if offSide {
                    labelQueue.append((
                        prio: prio,
                        text: rawX < egoX ? "←側邊" : "側邊→",
                        point: CGPoint(x: x,
                                       y: y + 10 * uiScale),
                        size: 12 * uiScale,
                        color: UIColor(red: 0.2, green: 0.2,
                                       blue: 0.2, alpha: 1)))
                }
                if o.latM == nil, o.distM != nil {
                    labelQueue.append((
                        prio: prio + 0.5, text: "左右未知",
                        point: CGPoint(x: x,
                                       y: y + 10 * uiScale),
                        size: 12 * uiScale,
                        color: UIColor(red: 0.2, green: 0.2,
                                       blue: 0.2, alpha: 1)))
                }
            }
            for entry in labelQueue.sorted(
                by: { $0.prio < $1.prio }) {
                drawPlacedText(entry.text, at: entry.point,
                               size: entry.size, bold: true,
                               color: entry.color,
                               centered: true,
                               placed: &placedLabels,
                               uiScale: uiScale)
            }
            ctx.restoreGState()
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
                drawPlacedText(wallText,
                         at: CGPoint(x: sign < 0
                                        ? xw - 6 * uiScale - wallTextW
                                        : xw + 6 * uiScale,
                                     y: egoY - 1.6 * scale
                                        - 8 * uiScale
                                        + (sign > 0 && w < 360
                                           ? 18 * uiScale : 0)),
                         size: 14 * uiScale, bold: true,
                         color: UIColor(red: 0.17, green: 0.37,
                                        blue: 0.55, alpha: 1),
                         placed: &placedLabels,
                         uiScale: uiScale)
            }
        }
        // 車路狀態膠囊：layout 登記矩形繪製（文案/
        // 字級已在 layout pass 選定，stale 過期句
        // 琥珀底、onRoad 紅底、精確 info 白底、
        // 永不綠；降級/過期永不白底）。
        if let capsuleText, let capsuleFit,
           let capsuleRect = layout.capsuleRect {
            let fill: UIColor
            let ink: UIColor
            switch capsuleKind {
            case .unsafe:
                fill = UIColor(red: 0.85, green: 0.10,
                               blue: 0.10, alpha: 0.95)
                ink = .white
            case .degraded:
                fill = UIColor(red: 1.0, green: 0.95,
                               blue: 0.84, alpha: 0.94)
                ink = UIColor(red: 0.42, green: 0.29,
                              blue: 0.03, alpha: 1)
            case .info:
                fill = UIColor(red: 0.784, green: 0.800, blue: 0.812, alpha: 0.88)
                ink = UIColor(red: 0.20, green: 0.23,
                              blue: 0.27, alpha: 1)
            }
            ctx.setFillColor(fill.cgColor)
            UIBezierPath(
                roundedRect: capsuleRect,
                cornerRadius: 6 * uiScale).fill()
            drawTextInRect(
                capsuleText,
                rect: capsuleRect.insetBy(
                    dx: capsulePadX, dy: capsulePadY),
                fontSize: capsuleFit.font, bold: true,
                color: ink)
        }
        // 自己：下方平面原點（與主雷達一致，白外圈＋
        // 深色內點；半徑隨窗等比，第 6 項）
        let egoR = 10 * uiScale, egoInnerR = 6 * uiScale
        ctx.setFillColor(UIColor(red: 0.784, green: 0.800, blue: 0.812, alpha: 1).cgColor)
        ctx.fillEllipse(in: CGRect(x: egoX - egoR, y: egoY - egoR,
                                   width: egoR * 2, height: egoR * 2))
        ctx.setStrokeColor(UIColor(red: 0.45, green: 0.48, blue: 0.52, alpha: 1).cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: CGRect(x: egoX - egoR, y: egoY - egoR,
                                     width: egoR * 2, height: egoR * 2))
        ctx.setFillColor(UIColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1).cgColor)
        ctx.fillEllipse(in: CGRect(x: egoX - egoInnerR, y: egoY - egoInnerR,
                                   width: egoInnerR * 2, height: egoInnerR * 2))
        // 灰面圖例＋OSM 歸屬：文案依實際畫出邊
        // 等級組（layout pass），矩形用實測寬登記
        // 值；沒畫路面不顯示、不冒充有地圖資料。
        if let legendText, let legendFit,
           let legendRect = layout.legendRect {
            ctx.setFillColor(UIColor(
                red: 0.784, green: 0.800, blue: 0.812, alpha: 0.82).cgColor)
            ctx.fill(legendRect)
            drawTextInRect(
                legendText,
                rect: legendRect.insetBy(dx: 4, dy: 3),
                fontSize: legendFit.font, bold: false,
                color: UIColor(red: 0.24, green: 0.27,
                               blue: 0.31, alpha: 0.95))
        }
    }

    /// >6m 邊緣標記（第 25 項後半，同 Web 2D
    /// 「>6m ↑」）：釘在 6m 線的地面點加琥珀虛線圈，
    /// 盒頂上方加白底 pill 明示實際更遠；pill 夾在
    /// 橫幅下緣與窗內，壓盒身/橫幅下仍可讀。目標
    /// 另有距離標籤在上方且兩者同被夾到橫幅下緣會
    /// 相撞，目標時 pill 改放地面點下方錯開。
    private func drawBeyondCapMarker(
        _ ctx: CGContext, cx: CGFloat, cy: CGFloat,
        boxHeightM: Double, scale: CGFloat,
        uiScale: CGFloat, labelBelow: Bool,
        placed: inout [CGRect]) {
        let accent = UIColor(red: 0.55, green: 0.35,
                             blue: 0.04, alpha: 0.95)
        let r = max(13 * uiScale,
                    min(22 * uiScale,
                        boxHeightM * scale * 0.45))
        ctx.saveGState()
        ctx.setStrokeColor(accent.cgColor)
        ctx.setLineWidth(1.8)
        ctx.setLineDash(phase: 0, lengths: [4, 3])
        ctx.strokeEllipse(in: CGRect(x: cx - r, y: cy - r,
                                     width: r * 2,
                                     height: r * 2))
        ctx.restoreGState()
        let text = ">6m ↑"
        let fontSize = 12 * uiScale
        let sz = textSize(text, size: fontSize, bold: true)
        let padX = 6 * uiScale, padY = 2.5 * uiScale
        let pw = min(sz.width + padX * 2,
                     max(10, bounds.width - 4))
        let ph = sz.height + padY * 2
        let px = min(max(cx - pw / 2, 2),
                     max(2, bounds.width - 2 - pw))
        let rawY = labelBelow
            ? cy + 10 * uiScale
            : cy - boxHeightM * scale - ph - 4 * uiScale
        // pill 避讓已登記標籤（多個 >6m pill/固定標籤
        // 互蓋，第26項後半）：上下候選找不撞位並登記。
        var py = min(max(rawY, bannerHeight + 2),
                     max(bannerHeight + 2,
                          bounds.height - 2 - ph))
        for dy in [0, -20, 20, -40, 40] as [CGFloat] {
            let candY = min(
                max(rawY + dy * uiScale, bannerHeight + 2),
                max(bannerHeight + 2,
                    bounds.height - 2 - ph))
            let cand = CGRect(x: px, y: candY,
                              width: pw, height: ph)
            if !placed.contains(where: { $0.intersects(cand) }) {
                py = candY
                break
            }
        }
        let rect = CGRect(x: px, y: py, width: pw, height: ph)
        placed.append(rect)
        let path = UIBezierPath(roundedRect: rect,
                                cornerRadius: ph / 2)
        ctx.setFillColor(UIColor(red: 0.784, green: 0.800, blue: 0.812, alpha: 0.88).cgColor)
        ctx.addPath(path.cgPath)
        ctx.fillPath()
        ctx.setStrokeColor(accent.withAlphaComponent(0.7)
            .cgColor)
        ctx.setLineWidth(1)
        ctx.addPath(path.cgPath)
        ctx.strokePath()
        drawText(text, at: CGPoint(x: px + padX, y: py + padY),
                 size: fontSize, bold: true, color: accent)
    }

    /// 牆面薄板：寬/高 = planeExtent 實測公尺 × 雷達比例。
    private func drawWall(_ ctx: CGContext, cx: CGFloat, cy: CGFloat,
                          widthM: Double, heightM: Double,
                          scale: CGFloat, level: PiPWarningLevel,
                          isTarget: Bool,
                          placeholder: Bool = false,
                          offSide: Bool = false,
                          capY: CGFloat = 0) {
        // 最小像素隨窗高等比（第 6 項）：固定 10px
        // 在小窗等於放大數倍公尺，比例失真。
        let minPx = min(10, max(4, bounds.height * 0.05))
        var wpx = min(max(widthM * scale, minPx), bounds.width - 16)
        if offSide { wpx = min(wpx, 18) }
        let hpx = min(max(heightM * scale, minPx), bounds.height * 0.6)
        // 斜移遠緣不越 cap 線（同 bridge 2D dx 截斷）
        let dx = min(hpx * 0.18, 18,
                     CGFloat(2) * max(cy - capY, 0)), dy = -dx
        let x0 = cx - wpx / 2 - dx / 2, y0 = cy - hpx - dy / 2
        var faces: [UIColor]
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
        if placeholder {
            faces = faces.map {
                $0.withAlphaComponent(0.35)
            }
        } else {
            ctx.setFillColor(UIColor(red: 0.16, green: 0.2, blue: 0.24, alpha: 0.22).cgColor)
            ctx.fillEllipse(in: CGRect(x: cx - wpx * 0.55, y: cy + 4 - 6,
                                        width: wpx * 1.1, height: 12))
        }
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
        if placeholder {
            ctx.setLineDash(phase: 0, lengths: [4, 3])
        }
        ctx.stroke(CGRect(x: x0, y: y0, width: wpx, height: hpx))
        ctx.setLineDash(phase: 0, lengths: [])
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
                             isTarget: Bool,
                             placeholder: Bool = false,
                             offSide: Bool = false,
                             capY: CGFloat = 0) {
        let minPx = min(10, max(4, bounds.height * 0.05))
        var wpx = min(max(widthM * scale, minPx),
                      bounds.width - 16)
        if offSide { wpx = min(wpx, 18) }
        let hpx = min(max(heightM * scale, minPx),
                      bounds.height * 0.6)
        // 斜移遠緣不越 cap 線（同 bridge 2D）
        let dx = min(max(depthM * scale * 0.5, 3), 18,
                     CGFloat(2) * max(cy - capY, 0))
        let dy = -dx
        let x0 = cx - wpx / 2 - dx / 2, y0 = cy - hpx - dy / 2
        let faces = facesForLevel(level).map {
            placeholder ? $0.withAlphaComponent(0.35) : $0
        }
        if !placeholder {
            ctx.setFillColor(UIColor(red: 0.16, green: 0.2, blue: 0.24, alpha: 0.22).cgColor)
            ctx.fillEllipse(in: CGRect(x: cx - wpx * 0.55, y: cy + 4 - 6,
                                        width: wpx * 1.1, height: 12))
        }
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
        if placeholder {
            ctx.setLineDash(phase: 0, lengths: [4, 3])
        }
        ctx.stroke(CGRect(x: x0, y: y0, width: wpx, height: hpx))
        ctx.setLineDash(phase: 0, lengths: [])
    }

    /// 路人圖示（PiP）：寬封頂 0.6m、高 1.7m 比例。
    private func drawPerson(_ ctx: CGContext, cx: CGFloat,
                            cy: CGFloat, widthM: Double,
                            heightM: Double, scale: CGFloat,
                            level: PiPWarningLevel,
                            isTarget: Bool,
                            placeholder: Bool = false,
                            offSide: Bool = false) {
        let faces = facesForLevel(level).map {
            placeholder ? $0.withAlphaComponent(0.35) : $0
        }
        // 最小像素隨窗高等比（第 6 項，同薄盒）。
        var wpx = min(max(widthM * scale,
                          min(12, max(5, bounds.height * 0.06))), 48)
        if offSide { wpx = min(wpx, 18) }
        let hpx = min(max(heightM * scale,
                          min(24, max(10, bounds.height * 0.13))),
                      bounds.height * 0.6)
        if !placeholder {
            ctx.setFillColor(UIColor(red: 0.16, green: 0.2, blue: 0.24, alpha: 0.22).cgColor)
            ctx.fillEllipse(in: CGRect(x: cx - wpx * 0.6, y: cy + 4 - 6,
                                        width: wpx * 1.2, height: 12))
        }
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
        if (isTarget && state.gateReady) || placeholder {
            ctx.setStrokeColor(UIColor.black.cgColor)
            ctx.setLineWidth(2)
            if placeholder {
                ctx.setLineDash(phase: 0, lengths: [4, 3])
            }
            ctx.stroke(CGRect(x: cx - wpx * 0.62, y: cy - hpx,
                              width: wpx * 1.24, height: hpx))
            ctx.setLineDash(phase: 0, lengths: [])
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

    /// 標籤實際矩形（與 drawText 同夾限/縮字邏輯）：
    /// 標籤避讓登記用（第26項後半）。
    private func labelRect(_ text: String, at point: CGPoint,
                           size: CGFloat, bold: Bool = false,
                           centered: Bool = false) -> CGRect {
        var fontSize = size
        var sz = textSize(text, size: fontSize, bold: bold)
        let maxWidth = max(10, bounds.width - 4)
        if sz.width > maxWidth, sz.width > 0 {
            fontSize = max(8, fontSize * maxWidth / sz.width)
            sz = textSize(text, size: fontSize, bold: bold)
        }
        let rawX = centered ? point.x - sz.width / 2 : point.x
        let x = min(max(rawX, 2),
                    max(2, bounds.width - 2 - sz.width))
        let y = min(max(point.y, bannerHeight + 2),
                    max(bannerHeight + 2,
                         bounds.height - 2 - sz.height))
        return CGRect(x: x, y: y,
                      width: sz.width, height: sz.height)
    }

    /// 避讓放置標籤（第26項後半，同 bridge.js
    /// placeLabelCenter）：候選位原位→上下→左右斜移，
    /// 第一個不撞已登記矩形者採用並登記；全撞維持原位。
    private func drawPlacedText(_ text: String,
                                at point: CGPoint,
                                size: CGFloat,
                                bold: Bool = false,
                                color: UIColor,
                                centered: Bool = false,
                                placed: inout [CGRect],
                                uiScale: CGFloat) {
        let offsets: [(CGFloat, CGFloat)] = [
            (0, 0), (0, -16), (0, 16), (0, -32), (0, 32),
            (-40, -16), (40, -16), (-40, 16), (40, 16),
            (0, -48), (0, 48),
        ]
        for (dx, dy) in offsets {
            let cand = CGPoint(x: point.x + dx * uiScale,
                               y: point.y + dy * uiScale)
            let rect = labelRect(text, at: cand, size: size,
                                 bold: bold,
                                 centered: centered)
            if !placed.contains(
                where: { $0.intersects(rect) }) {
                placed.append(rect)
                drawText(text, at: cand, size: size,
                         bold: bold, color: color,
                         centered: centered)
                return
            }
        }
        placed.append(labelRect(text, at: point, size: size,
                                bold: bold,
                                centered: centered))
        drawText(text, at: point, size: size, bold: bold,
                 color: color, centered: centered)
    }

    /// 以 layout 登記矩形繪製固定標籤：位置/字級
    /// 已在 layout pass 決定，此處不重算不夾限，
    /// reserve 與實際繪製永遠一致。
    private func drawTextInRect(
        _ text: String, rect: CGRect,
        fontSize: CGFloat, bold: Bool, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: bold
                ? UIFont.systemFont(ofSize: fontSize,
                                    weight: .bold)
                : UIFont.systemFont(ofSize: fontSize),
            .foregroundColor: color,
        ]
        (text as NSString).draw(
            at: rect.origin, withAttributes: attrs)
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
