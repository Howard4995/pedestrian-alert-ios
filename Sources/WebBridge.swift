import SwiftUI
import UIKit
import WebKit
import Combine
import CryptoKit
import Foundation

/// 原生核心 + 網頁介面層（Capacitor 式，但不引第三方框架）：
/// - 原生 Swift：相機 / CoreML 雙模型 / 陀螺儀 / 警告決策（WarningEngine）
///   / 聲音 / CoreHaptics 震動。safetyGate 永遠在原生，熱更新碰不到。
/// - 網頁層（WebUI/index.html + style.css + bridge.js）：只顯示
///   WarningState（狀態帶 / BEV / 巨字 / 預覽小窗 / 設定），按鈕事件回傳原生。
///   介面就是網頁版原型 v24 的顯示層抽出，改版面不用重簽。
///
/// Bridge 協定：
/// - JS -> 原生：webkit.messageHandlers.native.postMessage({type, ...})（單一定版）
///   type: ready{gen} | ack{seq,gen,render} | start | stop | toggleMute |
///         settingsOpen | settingsClose | settings{values} | clearSettings
///   先經 WebMessageGate（本檔）：type 白名單、ack/settings/control
///   token-bucket 節流、未知 type 直接丟棄、ready 每載入世代只收一次
///   且 gen 須恰為目前世代（世代 token 由原生在該導航 didCommit
///   後 eval 注入該頁，舊頁遲到 ready 帶舊/無 gen 一律丟棄，
///   不綁新世代）；stop 永不節流、
///   載入過渡期也放行（使用者不可被困）。再由 WebMessageHandler 複查
///   主 frame 且 URL 恰為載入根目錄 index.html。
///   JS 控制邊界：JS 送的只是意圖（start/stop/設定值），警告等級、
///   顏色、聲音、震動全由原生決定；偵測中不可同時關聲音+震動、
///   不可 clearSettings（WebMessageHandler 把關）。
/// - 原生 -> JS：window.PedestrianUI.render(payload)（唯一入口，不接受
///   JS 自行定義的 onNativeState 攔截）。節流 10Hz（timer，.common
///   runloop mode，UI tracking 不停滯）+ 內容不變不重送（0.25 秒
///   心跳除外，去重以已 ack 指紋為準，未 ack 不樂觀假設送達）；
///   danger 不等 timer、繞過節流立即推送。
///   JS 處理快照後經雙 requestAnimationFrame 回
///   ack{seq,gen,render}（綁快照序號與載入世代，見 bridge.js
///   schedulePaintAck；render=ok|stale|invalid|exception|hidden，
///   缺失/白名單外 handler 解析為 unknown）。只有 render=ok
///   （renderBody 完整成功）是 paint 健康證明：paint-confirm/
///   續綠窗/認指紋/onLoaded 全只認 ok；非 ok ack 只更新存活
///   時刻，exception/invalid 連續 20 筆走 evalFailure 恢復
///   （ok 歸零）。雙 rAF 不證明 compositor 已上屏，ok ack
///   續綠窗效力以擷取錨點
///   封頂（擷取後 1.2 秒 + 1.6 秒寬限），同錨點心跳 ack 不
///   續綠窗但維持存活（靜止畫面不誤殺）。eval 回呼與
///   paint-ack 雙通道逐包監看凍結（後續
///   10Hz 推送不餵飽最舊未回呼的逾時），任一逾時走死亡恢復
///   並切原生全屏備援（ContentView 不透明全屏 + 原生
///   banner/按鈕），綠色不無限殘留。
///   凍結/ready 逾時一律單調時鐘（systemUptime）+ 背景/ inactive
///   豁免（回前景時把背景期間從年齡扣除），牆鐘跳變與切背景不誤判。
/// - 子資源邊界（原生強制，不靠頁面 CSP）：WKContentRuleList 封鎖
///   一切載入，只放行載入根目錄下三檔（每檔一條規則：content
///   blocker regex 不支援 alternation「|」，合併成
///   (index|style|bridge) 會整份編譯失敗、介面永遠載不進來）；
///   編譯失敗 fail-closed 不載入。
/// - ready 只證明 bridge.js 已執行，不證明首幀已上屏：備援遮罩
///   解除與健康確認（onLoadedVersionChange）等第一筆同世代
///   render=ok paint-ack 才發，ready 後無 ok ack（只有
///   stale/invalid/exception/hidden/unknown 存活 ack）不解除
///   遮罩、不確認健康，不假就緒/假綠。
///   導航鎖只准主 frame 以 .other/.reload 載入根目錄 index.html；
///   JS 自行 reload 視為新世代（遞增 generation、切備援、排
///   ready 逾時），失敗走死亡恢復，不繞世代與備援。
/// 預覽小窗不在網頁層：原生 PreviewOverlay 直接掛 AVCaptureVideoPreviewLayer
/// 疊在 WebView 右上（零編碼），網頁 #viewport 保持隱藏。
///
/// 熱更新（已接通、未部署推送）：介面三檔可由熱更新包換掉，載入
/// 優先序與信任檢查見 WebUILoader.swift。bridge 死亡時以實際載入
/// 版號 discard（reason 分級：只有 packFault 永久封殺，transient/
/// shellSide 只本次抑制退 bundled），絕不白畫面；偵測中自動恢復
/// 重載凍結目前生效 UI 版，不切 pending/已切槽未載入的新版。
/// 邊界（Guideline 2.5.2）：熱更新只換顯示層資源，不含警告邏輯。

/// 原生 -> JS 快照（JSON schema v1）。欄位與 bridge.js render() 一一對應，
/// 改一邊要改另一邊。頂層 hfovDeg/blindZoneM/gateReady 為 bridge.js 相容
/// 欄位，bev 巢狀物件為同一份 BEV 資料的正規位置，兩處同源同值。
struct WebUIPayload: Encodable {
    /// BEV 鳥瞰圖參數（rangeM/corridorHalfM 對齊 bridge.js 與 ContentView）。
    struct BEV: Encodable {
        var rangeM: Double = 6.0
        var corridorHalfM: Double = GroundGeometry.corridorHalfWidthM
        var hfovDeg: Double
        var blindZoneM: Double
        var gateReady: Bool
        /// 地面可見區多邊形環（[lat, dist] 公尺，左緣近→遠＋右緣
        /// 遠→近），Geometry.visibleLatRangeM 逐列保守內縮後組裝
        /// （webPayload）。nil = 算不出/閘門關，輸出明確 null，
        /// JS 退回保守重建或不宣稱覆蓋，不可假造。
        var visiblePolygon: [[Double]]? = nil
        /// Q5 覆蓋單一真相（CoverageAssessment）：
        /// coverageReady 只在完整覆蓋（幾何
        /// 1.2–6m 全平面＋深度分帶無結構性破洞）
        /// ＋新鮮＋degraded 空時 true；JS 畫實心
        /// 藍帶以此為準並複驗多邊形，false 畫
        /// visible-unconfirmed 斜紋。舊殼缺欄 JS
        /// fail-closed。maxCoveredM = 幾何與中央
        /// 深度分帶連續覆蓋最遠距離（完整=6）。
        /// 車路 rangeM=10 永不進此判定。
        var coverageReady: Bool = false
        var maxCoveredM: Double = 0
    }
    /// 結構化降級項目 DTO（Q5）：id 為封閉集合
    /// （DegradedReasonID），short 短詞、text 全文、
    /// blocksDirection 是否擋閃避方向。
    struct DegradedReasonDTO: Encodable {
        var id: String
        var severity: Int
        var short: String
        var text: String
        var blocksDirection: Bool
    }
    /// 左右側牆（深度點雲 RANSAC）：hasWall=false 時
    /// distanceM=null，JS 不畫線；距離為參考值。
    struct SideWallDTO: Encodable {
        var hasWall: Bool
        var distanceM: Double?
        var confidence: Double
    }
    struct SideWallsDTO: Encodable {
        var left: SideWallDTO
        var right: SideWallDTO
        /// IMU 姿態狀態標註（corrected/unstable/uncorrected/
        /// missing）；舊包忽略新欄，缺欄 JS 標未確認。
        var attitudeStatus: String = "missing"
        var imuDelayMs: Int? = nil
    }
    struct RoadAheadDTO: Encodable {
        var status: String
        var displayRangeM: Double
        var nearestRoadM: Double?
        /// 已在車道內（地圖估計）：與 nearestRoadM=0 分離，
        /// 路緣貼腳/走廊側邊重疊同為 0 但 onRoad=false。
        /// 舊殼缺欄，JS 視為未判定（false），文案仍由
        /// statusText 區分。
        var onRoad: Bool = false
        /// 側邊弱提示（路緣進走廊、中心線未合格）：
        /// 不報距離、不擴大雷達顯示，膠囊 rangeM=6 仍可見。
        /// 舊殼缺欄 JS 視為 false，文案仍由 statusText 區分。
        var sideRoad: Bool = false
        var accuracyM: Double?
        /// 結構化顯示語意（原生 distanceDisplay 單一
        /// 判定，見 RoadAhead.State）：displayNearestM
        /// 平滑顯示值 0.1m（nearestRoadM 保留 raw
        /// 語意不污染）、uncertaintyM 不確定度向上
        /// 捨入 0.1m、distanceKind=integer/interval/
        /// unknown/onRoad/footEdge/sideOnly（none 時
        /// 省略）、sideDirection=left/right/center、
        /// sideShallow 淺角旗標。interval lo/hi 不進
        /// DTO，Web 區間文案用 statusText；kind 非
        /// integer 時 JS 不得印單點距離，side 後綴
        /// 不得取代前方距離。同屬新鮮度全閘：過期/
        /// 關閉一併清空（省略 key，舊包忽略、缺欄
        /// JS 只看 statusText 降級）。
        var displayNearestM: Double? = nil
        var uncertaintyM: Double? = nil
        var distanceKind: String? = nil
        var sideDirection: String? = nil
        var sideShallow: Bool? = nil
        /// 最近車路路寬來源（width:carriageway/width/
        /// est_width/lanes/default/area）與採用寬度；
        /// 推估不冒充實測，文案 statusText 同步標示。
        /// 舊殼缺欄，JS 視為來源不明。
        var widthSource: String? = nil
        var nearestWidthM: Double? = nil
        /// waiting 原因分流（locating/querying/backoff/
        /// poorAccuracy/loadShed）與退避/間隔等待約略
        /// 重試秒數；非 waiting 為 nil（省略 key，舊包
        /// 忽略、缺欄 JS 只看 statusText）。
        var waitingReason: String? = nil
        var retryInS: Int? = nil
        /// 授權問題（denied/restricted/reducedAccuracy/
        /// notDetermined，第21項前半）：文案缺失時 JS
        /// 依此合成設定引導，不沉默；舊殼缺欄、舊包
        /// 忽略，JS 只看 statusText。
        var authorizationIssue: String? = nil
        var statusText: String
        var segments: [[[Double]]]  // polygon [lat,fwd]
        var attribution: String = "© OpenStreetMap contributors"
    }
    struct Settings: Encodable {
        var phoneHeightM: Double
        var longEdgeFovDeg: Double
        var depthScale: Double
        var walkSpeed: Double
        var previewOn: Bool
        var perfOn: Bool = true
        var soundOn: Bool
        var vibrationOn: Bool
        var depthOn: Bool
    }
    struct ObstacleDTO: Encodable {
        var id: String
        var label: String
        var superClass: String
        var dist: Double?
        var lat: Double?
        var bearing: Double
        var widthM: Double?
        /// 實測高度（ARKit 牆面 planeExtent.height）；非 null
        /// 時雷達畫寬×高牆面薄板。舊熱更新包忽略此欄。
        var heightM: Double?
        /// 安全半寬（公尺，Obstacle.halfWidth）：雷達地面
        /// 半透明不確定帶半寬，與實測 widthM 分離
        /// （右牆維修 B）。明確 null = 未知；舊殼缺欄，
        /// JS 對 unknown 視 widthM 為舊安全直徑縮小核心。
        var safetyHalfWidthM: Double? = nil
        /// 寬度被截斷（畫面/掃描邊緣）：明確 null =
        /// 未知；舊殼缺欄 JS 放行。
        var widthTruncated: Bool? = nil
        var level: String          // clear / caution / danger
        var levelRaw: Int          // WarningLevel.rawValue（2/3/4）
        var inCorridor: Bool
        var tooClose: Bool
        var depthUnknown: Bool
        var distText: String
        var distRangeText: String
        var ttcText: String
        var srcText: String
        var color: String          // BEV 顏色（原生決定，顯示層不判斷等級色）
    }
    var v: Int = 1                 // schema 版本
    var seq: Int = 0               // 推送序號（Coordinator 送出時蓋，單調遞增）
    // 快照世代（Coordinator 蓋 loadGeneration）：JS ack 須原樣
    // 回帶 gen，gate/Coordinator 驗證 ack 綁定該世代快照，
    // 舊頁/自行 reload 前的 ack 不得替新世代續期。
    var gen: Int = 0
    var tsMs: Int64 = 0            // 送出時刻 epoch 毫秒（Coordinator 蓋）
    // P0 #7：state 本身的年齡（毫秒，webPayload 組包時算，錨點為
    // 幀擷取時刻、單調時鐘，見 WarningEngine.stateAnchorUptime）。
    // JS 以 stateAgeMs + 傳輸時間（收到牆鐘 - tsMs）+ 收到後單調
    // 經過時間判 stale（>1.2 秒）；心跳重送舊 clear 時年齡持續
    // 長大，不被 tsMs/收到時刻洗白餵飽 stale 防線。
    var stateAgeMs: Int = 0
    var level: String              // notReady / degraded / clear / caution / danger
    var levelRaw: Int              // WarningLevel.rawValue（0–4）
    var bannerText: String
    var gateReady: Bool
    var isRunning: Bool
    var cameraReady: Bool
    var modeLabel: String
    var nearestArrow: String
    var nearestTitle: String
    var nearestDistance: String
    var nearestSub: String
    var tiltDeg: Double
    var rollDeg: Double
    var tiltValid: Bool
    var blindZoneM: Double
    var hfovDeg: Double
    var fps: Double
    var detectorReady: Bool
    var depthReady: Bool
    var gyroReady: Bool = false
    var soundReady: Bool = false
    var vibrationReady: Bool = false
    var muted: Bool
    var muteRemaining: Int
    var settingsOpen: Bool = false   // 原生 sheet 認知，JS 同步用（P1）
    // 第5輪整合D：WebUI 獨立驗證欄位（整合A 已暴露，webPayload
    // 接真值）。nil 輸出明確 null = 未知/無目標，JS fail-closed
    // 降級（近似挑目標、深度未確認、永不綠）；非 null exact 採用。
    // depthAgeMs 為組包當下即時圖齡（引擎計算），JS 以 ≤1200ms
    // 獨立複驗 depthFresh，不只信旗標。
    var warnTargetId: String? = nil
    var nearestId: String? = nil
    var depthFresh: Bool? = nil
    var depthAgeMs: Int? = nil
    /// 螢幕喚醒鎖實測（引擎 wakeLockHeld：isRunning 且系統
    /// isIdleTimerDisabled），不以意圖推測。
    var wakeLockHeld: Bool = false
    /// 校準旗標：幾何為引擎宣稱（捲尺擬合＋holdout 證據入口才
    /// 成立）、深度為有效值（綁模型版本，換模型自動不成立）；
    /// JS 獨立驗證，任一未校準（深度開啟時）永不給綠。
    var geometryCalibrated: Bool = false
    var depthScaleCalibrated: Bool = false
    /// 實際載入的深度後端顯示名（actualDepthBackend
    /// .displayName：YOLO26n-depth／DepthAnythingV2／
    /// DA3-Small）——偵測中切換待停止後生效時與所選可
    /// 不同，JS 顯示/校準文案/depthScale 停用以此為準。
    /// 未載入時 actualDepthBackend 回所選後端名，JS 以
    /// depthReady=false 呈現「尚未就緒（X）」帶名但不
    /// 宣稱實際/已載入；depthScale 依該名停用/標示亦正確
    /// （所選相對後端載入後本就不套用倍率）。
    /// 欄位可選：舊殼快照缺欄、舊熱更新包忽略新欄，JS
    /// 驗證不可因缺欄整包打回；null = 未回報，JS 標
    /// 後端未確認、不宣稱校準、不給綠。
    var depthBackend: String? = nil
    /// 主介面步速顯示：walkSpeedMps 為自動步速量測值（GPS＋
    /// 步態融合，null = 未量測/過期/自動步速關閉，JS 顯示設定
    /// 步速並標「設定」）；walkSpeedSource 為
    /// gps/pedometer/stationary/setting；effectiveWalkSpeedMps
    /// 為警告實際採用的步速（只抬升不壓低）。舊殼缺欄，JS
    /// 退回 settings.walkSpeed 顯示。
    var walkSpeedMps: Double? = nil
    var walkSpeedSource: String = "setting"
    var effectiveWalkSpeedMps: Double = 1.4
    /// 當下生效的 TTC 門檻（熱更新參數快照）：說明文案
    /// 讀此值顯示，不寫死殼預設秒數。nil = 未回報
    /// （舊殼），JS 文案標門檻待確認、不假裝預設值。
    var dangerTtcSeconds: Double? = nil
    var cautionTtcSeconds: Double? = nil
    /// 深度模型實時 fps（2 秒窗完成跨度；fps 欄位為偵測
    /// fps）。nil = 舊殼未回報，JS 顯示 — 不假裝。
    var depthFps: Double? = nil
    /// 效能監測（display-only）：CPU 程序佔用正規化 0–100%、
    /// 記憶體 MB、熱狀態字串。gpuPercent 恆 null——iOS 無
    /// 公開 GPU/ANE 佔用 API，不假造；JS 顯示「GPU —」。
    /// 舊殼缺欄 JS 同樣顯示 —。
    var cpuPercent: Double? = nil
    var gpuPercent: Double? = nil
    var memoryMB: Double? = nil
    var thermalState: String? = nil
    var settings: Settings
    var bev: BEV
    var obstacles: [ObstacleDTO]
    /// Q5：車路開關真值放頂層（JS 頂層/roadAhead
    /// 內兩處都消費，選頂層；舊殼缺欄 JS 中性
    /// fail-closed，不以 status 猜開關）。
    var roadAheadEnabled: Bool = false
    /// 結構化降級清單（severity 排序、同 id 去重）；
    /// degradedReasonTexts 為字串欄相容保留。
    var degradedReasons: [DegradedReasonDTO] = []
    var degradedReasonTexts: [String] = []
    var roadAhead: RoadAheadDTO = .init(
        status: "off", displayRangeM: 6, nearestRoadM: nil,
        accuracyM: nil, statusText: "", segments: [])
    var sideWalls: SideWallsDTO = .init(
        left: .init(hasWall: false, distanceM: nil, confidence: 0),
        right: .init(hasWall: false, distanceM: nil, confidence: 0))
    /// PDR 幽靈（display-only，舊殼/舊包缺欄=空）。
    var retainedGhosts: [GhostDTO] = []
    struct GhostDTO: Encodable {
        var id: String; var label: String
        var superClass: String
        var distM: Double; var latM: Double
        var widthM: Double?; var weight: Double
        var ageSeconds: Double; var behind: Bool
    }
}

extension WebUIPayload {
    private enum CodingKeys: String, CodingKey {
        case v, seq, gen, tsMs, stateAgeMs, level, levelRaw, bannerText
        case gateReady, isRunning, cameraReady, modeLabel
        case nearestArrow, nearestTitle, nearestDistance, nearestSub
        case tiltDeg, rollDeg, tiltValid, blindZoneM, hfovDeg, fps
        case detectorReady, depthReady, gyroReady, soundReady
        case vibrationReady, muted, muteRemaining, settingsOpen
        case warnTargetId, nearestId, depthFresh, depthAgeMs
        case wakeLockHeld, geometryCalibrated, depthScaleCalibrated
        case depthBackend
        case walkSpeedMps, walkSpeedSource, effectiveWalkSpeedMps
        case dangerTtcSeconds, cautionTtcSeconds, depthFps
        case cpuPercent, gpuPercent, memoryMB, thermalState
        case settings, bev, obstacles, sideWalls, roadAhead, retainedGhosts
        case roadAheadEnabled, degradedReasons
        case degradedReasonTexts
    }
    /// Optional 欄位輸出明確 null（合成 Encodable 會省略 key）：
    /// null = 未知/無目標，JS 維持誠實降級顯示（近似挑目標、
    /// 深度新鮮度未確認、永不綠）；非 null 才是原生真值，
    /// JS exact 採用、不近似替代。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
        try c.encode(seq, forKey: .seq)
        try c.encode(gen, forKey: .gen)
        try c.encode(tsMs, forKey: .tsMs)
        try c.encode(stateAgeMs, forKey: .stateAgeMs)
        try c.encode(level, forKey: .level)
        try c.encode(levelRaw, forKey: .levelRaw)
        try c.encode(bannerText, forKey: .bannerText)
        try c.encode(gateReady, forKey: .gateReady)
        try c.encode(isRunning, forKey: .isRunning)
        try c.encode(cameraReady, forKey: .cameraReady)
        try c.encode(modeLabel, forKey: .modeLabel)
        try c.encode(nearestArrow, forKey: .nearestArrow)
        try c.encode(nearestTitle, forKey: .nearestTitle)
        try c.encode(nearestDistance, forKey: .nearestDistance)
        try c.encode(nearestSub, forKey: .nearestSub)
        try c.encode(tiltDeg, forKey: .tiltDeg)
        try c.encode(rollDeg, forKey: .rollDeg)
        try c.encode(tiltValid, forKey: .tiltValid)
        try c.encode(blindZoneM, forKey: .blindZoneM)
        try c.encode(hfovDeg, forKey: .hfovDeg)
        try c.encode(fps, forKey: .fps)
        try c.encode(detectorReady, forKey: .detectorReady)
        try c.encode(depthReady, forKey: .depthReady)
        try c.encode(gyroReady, forKey: .gyroReady)
        try c.encode(soundReady, forKey: .soundReady)
        try c.encode(vibrationReady, forKey: .vibrationReady)
        try c.encode(muted, forKey: .muted)
        try c.encode(muteRemaining, forKey: .muteRemaining)
        try c.encode(settingsOpen, forKey: .settingsOpen)
        try c.encode(warnTargetId, forKey: .warnTargetId)
        try c.encode(nearestId, forKey: .nearestId)
        try c.encode(depthFresh, forKey: .depthFresh)
        try c.encode(depthAgeMs, forKey: .depthAgeMs)
        try c.encode(wakeLockHeld, forKey: .wakeLockHeld)
        try c.encode(geometryCalibrated, forKey: .geometryCalibrated)
        try c.encode(depthScaleCalibrated, forKey: .depthScaleCalibrated)
        // Optional overload：nil -> 明確 null（未回報），不省略 key
        try c.encode(depthBackend, forKey: .depthBackend)
        try c.encode(walkSpeedMps, forKey: .walkSpeedMps)
        try c.encode(walkSpeedSource, forKey: .walkSpeedSource)
        try c.encode(effectiveWalkSpeedMps,
                     forKey: .effectiveWalkSpeedMps)
        // Optional overload：nil -> 明確 null（未回報）
        try c.encode(dangerTtcSeconds, forKey: .dangerTtcSeconds)
        try c.encode(cautionTtcSeconds,
                     forKey: .cautionTtcSeconds)
        try c.encode(depthFps, forKey: .depthFps)
        try c.encode(cpuPercent, forKey: .cpuPercent)
        try c.encode(gpuPercent, forKey: .gpuPercent)
        try c.encode(memoryMB, forKey: .memoryMB)
        try c.encode(thermalState, forKey: .thermalState)
        try c.encode(settings, forKey: .settings)
        try c.encode(bev, forKey: .bev)
        try c.encode(obstacles, forKey: .obstacles)
        try c.encode(sideWalls, forKey: .sideWalls)
        try c.encode(retainedGhosts, forKey: .retainedGhosts)
        try c.encode(roadAhead, forKey: .roadAhead)
        try c.encode(roadAheadEnabled, forKey: .roadAheadEnabled)
        try c.encode(degradedReasons, forKey: .degradedReasons)
        try c.encode(degradedReasonTexts,
                     forKey: .degradedReasonTexts)
    }
}

extension WebUIPayload.BEV {
    private enum CodingKeys: String, CodingKey {
        case rangeM, corridorHalfM, hfovDeg, blindZoneM, gateReady
        case visiblePolygon, coverageReady, maxCoveredM
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(rangeM, forKey: .rangeM)
        try c.encode(corridorHalfM, forKey: .corridorHalfM)
        try c.encode(hfovDeg, forKey: .hfovDeg)
        try c.encode(blindZoneM, forKey: .blindZoneM)
        try c.encode(gateReady, forKey: .gateReady)
        try c.encode(visiblePolygon, forKey: .visiblePolygon)
        try c.encode(coverageReady, forKey: .coverageReady)
        try c.encode(maxCoveredM, forKey: .maxCoveredM)
    }
}

extension WebUIPayload.ObstacleDTO {
    private enum CodingKeys: String, CodingKey {
        case id, label, superClass, dist, lat, bearing, widthM, heightM, safetyHalfWidthM, widthTruncated, level, levelRaw
        case inCorridor, tooClose, depthUnknown
        case distText, distRangeText, ttcText, srcText, color
    }
    /// dist/lat 未知時輸出明確 null（合成 Encodable 會省略 key），
    /// JS 端以 `o.dist == null` 判斷距離未知，schema 也較完整。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encode(superClass, forKey: .superClass)
        try c.encode(dist, forKey: .dist)   // Optional overload：nil -> null
        try c.encode(lat, forKey: .lat)
        try c.encode(bearing, forKey: .bearing)
        try c.encode(widthM, forKey: .widthM)
        try c.encode(heightM, forKey: .heightM)
        // Optional overload：nil -> 明確 null（不省略 key）
        try c.encode(safetyHalfWidthM, forKey: .safetyHalfWidthM)
        try c.encode(widthTruncated, forKey: .widthTruncated)
        try c.encode(level, forKey: .level)
        try c.encode(levelRaw, forKey: .levelRaw)
        try c.encode(inCorridor, forKey: .inCorridor)
        try c.encode(tooClose, forKey: .tooClose)
        try c.encode(depthUnknown, forKey: .depthUnknown)
        try c.encode(distText, forKey: .distText)
        try c.encode(distRangeText, forKey: .distRangeText)
        try c.encode(ttcText, forKey: .ttcText)
        try c.encode(srcText, forKey: .srcText)
        try c.encode(color, forKey: .color)
    }
}

/// 車路顯示段共用轉換（DTO 與 PiP 同一 helper）：
/// 座標量化 3 位小數（1mm）後去重（含首尾），
/// <3 點整段丟；同形段（旋轉/反向不變鍵）只留
/// 一段；先去重再封頂 cap——舊法先 prefix(24)
/// 再轉換，重複/退化段先吃額度、真段被擠掉不畫。
/// 丟棄計數分退化/同形/封頂回傳，呼叫端以轉換
/// 才計（逐幀同值不重複灌水，見 webPayload）。
enum RoadSegmentPolygons {
    struct Result {
        var polygons: [[[Double]]] = []
        var degenerateDrops = 0
        var duplicateDrops = 0
        var truncatedDrops = 0
    }
    static func convert(
        _ segments: [RoadAhead.Segment],
        cap: Int = 24) -> Result {
        func fin(_ x: Double) -> Double {
            guard x.isFinite else { return 0 }
            return (x * 1000).rounded() / 1000
        }
        var result = Result()
        var seen: Set<String> = []
        for seg in segments {
            var pts: [[Double]] = []
            for pt in seg.polygon {
                let q = [fin(pt.lat), fin(pt.fwd)]
                if pts.last != q { pts.append(q) }
            }
            if pts.count > 1, pts.first == pts.last {
                pts.removeLast()
            }
            guard pts.count >= 3 else {
                result.degenerateDrops += 1
                continue
            }
            let flat = pts.map { "\($0[0]),\($0[1])" }
            var key: String? = nil
            for seq in [flat, Array(flat.reversed())] {
                for start in seq.indices {
                    let rotated = Array(seq[start...])
                        + Array(seq[..<start])
                    let joined = rotated
                        .joined(separator: ";")
                    if key == nil || joined < key! {
                        key = joined
                    }
                }
            }
            guard let key, seen.insert(key).inserted
            else {
                result.duplicateDrops += 1
                continue
            }
            if result.polygons.count >= cap {
                result.truncatedDrops += 1
                continue
            }
            result.polygons.append(pts)
        }
        return result
    }
}

extension WarningEngine {
    /// 組 bridge 快照（主執行緒）。
    func webPayload() -> WebUIPayload {
        func levelName(_ l: WarningLevel) -> String {
            switch l {
            case .notReady: return "notReady"
            case .degraded: return "degraded"
            case .clear: return "clear"
            case .caution: return "caution"
            case .danger: return "danger"
            }
        }
        func color(_ l: WarningLevel) -> String {
            switch l {
            case .danger: return "#ff4545"
            case .caution: return "#ffc531"
            default: return "#2ee66b"
            }
        }
        // 非有限值（NaN/Inf）會讓 JSONEncoder 整包 throw、快照靜默停送，
        // 一律先消毒；四捨五入縮小 payload 並讓去重指紋穩定。
        func fin(_ x: Double, _ places: Double) -> Double {
            guard x.isFinite else { return 0 }
            let m = pow(10, places)
            return (x * m).rounded() / m
        }
        func finOpt(_ x: Double?, _ places: Double) -> Double? {
            guard let x, x.isFinite else { return nil }
            return fin(x, places)
        }
        // P1-1：JS validatePayload 對每欄都有範圍/長度上限，任一欄
        // 超出就整包打回 stale 並觸發原生 ack 逾時恢復迴圈。原生組包
        // 先夾進 schema 範圍（夾值只影響顯示，警告判定早已在原生完成，
        // 不可因一個顯示欄位異常就讓整個介面反覆死亡恢復）。
        func clampFin(_ x: Double, _ lo: Double, _ hi: Double,
                      _ places: Double) -> Double {
            min(max(fin(x, places), lo), hi)
        }
        func clampOpt(_ x: Double?, _ lo: Double, _ hi: Double,
                      _ places: Double) -> Double? {
            finOpt(x, places).map { min(max($0, lo), hi) }
        }
        // JS schema 以 String.length（UTF-16 code unit）計長，Swift
        // text.count 是 grapheme cluster：emoji/ZWJ/組合字元一字可占
        // 多個 UTF-16 unit，舊 trunc 會放行超長字串整包被打回。
        // 改以 UTF-16 長度截斷，且不切開 grapheme（不產生孤立代理對）。
        func trunc(_ text: String, _ maxUTF16: Int) -> String {
            guard text.utf16.count > maxUTF16 else { return text }
            var result = ""
            var used = 0
            for character in text {
                let units = String(character).utf16.count
                if used + units > maxUTF16 { break }
                result.append(character)
                used += units
            }
            return result
        }
        // JS schema 要求 bannerText/label 非空：首個 grapheme 本身
        // 超過上限時 trunc 回空字串，須退回 fail-closed 文案。
        func truncNonEmpty(_ text: String, _ maxUTF16: Int,
                           fallback: String) -> String {
            let truncated = trunc(text, maxUTF16)
            return truncated.isEmpty ? fallback : truncated
        }
        // Q5：降級/banner/sub 截斷加省略標記，
        // 不靜默截 500 讓後段降級原因消失無痕。
        func truncMarked(_ text: String,
                         _ maxUTF16: Int) -> String {
            guard text.utf16.count > maxUTF16 else {
                return text
            }
            let marker = "…（截斷）"
            return trunc(text, maxUTF16 - marker.utf16.count)
                + marker
        }
        // 障礙上限 64（JS schema）且 id 不可空/重複：超量截斷、
        // 空 id 補序號、重複 id 只留第一筆，避免整包被打回。
        var seenObstacleIDs: Set<String> = []
        let obstacleDTOs: [WebUIPayload.ObstacleDTO] = obstacles
            .prefix(64).enumerated().compactMap { index, o in
                // id 也夾 UTF-16 長度（JS 無上限但 payload 不可無界）；
                // 截斷後才查空/重複，避免截斷製造重複 id 整包被打回。
                let truncatedID = trunc(o.id, 100)
                let oid = truncatedID.isEmpty ? "obstacle-\(index)" : truncatedID
                guard seenObstacleIDs.insert(oid).inserted else { return nil }
                // 障礙等級 schema 只收 clear/caution/danger：引擎若給
                // degraded/notReady 障礙，顯示層以 caution 呈現
                // （fail-closed，不洗成 clear、也不整包打回）。
                let obstacleLevel: WarningLevel =
                    (o.level == .clear || o.level == .danger) ? o.level : .caution
                return .init(
                    id: oid,
                    label: truncNonEmpty(o.label, 100, fallback: "障礙物"),
                    // superClass schema 只收四值；未知 rawValue 降為
                    // unknown，不整包打回（fail-closed 呈現）。
                    superClass: ["vehicle", "person", "static", "unknown"]
                        .contains(o.superClass.rawValue)
                        ? o.superClass.rawValue : "unknown",
                    dist: clampOpt(o.dist, 0, 50, 3),
                    lat: clampOpt(o.lat, -20, 20, 3),
                    bearing: clampFin(o.bearing, -180, 180, 1),
                    widthM: clampOpt(o.widthM, 0.05, 12, 3),
                    heightM: clampOpt(o.heightM, 0.05, 12, 3),
                    safetyHalfWidthM: clampOpt(
                        o.halfWidth, 0, 6, 3),
                    widthTruncated: o.widthTruncated,
                    level: levelName(obstacleLevel),
                    levelRaw: obstacleLevel.rawValue,
                    inCorridor: o.inCorridor,
                    tooClose: o.tooClose, depthUnknown: o.depthUnknown,
                    distText: trunc(o.distText, 100),
                    distRangeText: trunc(o.distRangeText, 100),
                    ttcText: trunc(o.ttcText, 100),
                    srcText: trunc(o.srcText, 100),
                    color: color(obstacleLevel))
            }
        // bev.visiblePolygon（第5輪整合D）：Geometry
        // .visibleLatRangeM 含 tiltBias/roll，逐列 0.2m 保守內縮
        // （向中心縮 max(0.05m, 寬 3%)，同 bridge.js 保守重建）。
        // 幾何設定鏡像 WarningEngine.geometrySnapshot（private，
        // 直向 720×1280 假設）；引擎若改傳校準紀錄/FOV 知識，
        // 此處須同步，否則多邊形與 blindZoneM 基準漂移——JS 另以
        // blindZoneM 交叉驗證前緣，不符整區不宣稱（fail-closed）。
        // 閘門關/未運行/列數不足回 nil，不宣稱覆蓋；中段列算不出
        // 即截斷，不跨缺口橋接假可見區。
        let visiblePolygon: [[Double]]? = {
            guard isRunning, state.gateReady else { return nil }
            var geo = GroundGeometry(config: GeometryConfig(
                phoneHeightM: phoneHeightM,
                longEdgeFovDeg: longEdgeFovDeg,
                tiltBiasDeg: tiltBiasDeg,
                calibrated: geometryCalibrated,
                calibration: geometryCalibrationRecord,
                fovKnowledge: currentFovKnowledge))
            geo.streamWidth = 720
            geo.streamHeight = 1280
            var left: [[Double]] = []
            var right: [[Double]] = []
            var d = 0.2
            while d <= 6.0 + 0.001 {
                let dist = min(d, 6.0)
                guard let range = geo.visibleLatRangeM(
                    atForwardM: dist, tiltDeg: tiltDeg,
                    rollDeg: rollDeg) else {
                    if left.isEmpty { d += 0.2; continue }  // 近盲區
                    break                                   // 中段缺口截斷
                }
                let inset = max(0.05, (range.right - range.left) * 0.03)
                guard range.right - range.left > inset * 2 else {
                    if left.isEmpty { d += 0.2; continue }
                    break
                }
                left.append([fin(range.left + inset, 3), fin(dist, 3)])
                right.append([fin(range.right - inset, 3), fin(dist, 3)])
                d += 0.2
            }
            guard left.count >= 2 else { return nil }
            // JS schema 要求每點 lat ∈ [-20,20]、dist ∈ [0,20]：
            // 超出就整區不宣稱（回 nil 走保守重建），不可讓一個
            // 多邊形點把整包快照打回 invalid、ack 永不到達而
            // 介面被誤判死亡重載迴圈；也不夾值假造覆蓋範圍。
            let ring = left + right.reversed()
            guard ring.allSatisfy({
                $0[0] >= -20 && $0[0] <= 20 && $0[1] >= 0 && $0[1] <= 20
            }) else { return nil }
            return ring
        }()
        // 前方車路 DTO 新鮮度全閘（單一謂詞）：status/
        // statusText/nearestRoadM/accuracyM 與 segments/
        // onRoad/widthSource/nearestWidthM/displayRangeM
        // （含 bev.rangeM）同進同出。舊法只閘後半組，狀態
        // 過期後膠囊仍殘留舊宣稱（「最近邊約 X 公尺」/
        // onRoad/poorGPS 文案），與已清空的段/距離自相
        // 矛盾。未偵測或開關關閉（status=off）一律 off＋
        // 關閉文案、其餘欄位清空，不把 disabled 誤報成
        // waiting；偵測中且已啟用但錨點逾 freshnessWindowS
        // 改 waiting＋過期文案（膠囊可見的誠實降級），
        // 不沿用舊 status/statusText/距離/精度。
        let roadFresh = isRunning
            && roadAheadState.status != "off"
            && ProcessInfo.processInfo.systemUptime
                - roadAheadState.updatedUptime
                <= RoadAhead.Parameters.freshnessWindowS
        // consumer drop 診斷（第29項）：DTO 新鮮度閘
        // 丟棄整組 road 欄位不再沉默，轉換記 mapDrop、
        // 恢復記 mapDropRecovered，累計進 export。
        // 逐幀同狀態不重複計數（noteMapDrop 每呼叫
        // 累計，10Hz 組包會把一次 stale 灌成數百）：
        // 只在 drop key 轉換時計一次。
        let dtoDropKey = roadFresh ? nil
            : roadAheadState.status == "off" ? nil
            : isRunning ? "stale" : "notRunning"
        if dtoDropKey != lastDtoRoadDropKey {
            lastDtoRoadDropKey = dtoDropKey
            if let dtoDropKey {
                WebDiagnostics.shared.noteMapDrop(
                    consumer: "dto", reason: dtoDropKey)
            } else if roadFresh {
                WebDiagnostics.shared.noteMapConsumerOK(
                    consumer: "dto")
            }
        }
        // 結構化顯示欄位驗證（同新鮮度全閘，過期
        // 一併清空）：finite/範圍/kind 合法，且
        // display 與 raw（rawNearestRoadM，未平滑
        // 真值）差 ≤0.51m（平滑死區上限 0.5＋量化
        // 0.01）才放行，否則整組顯示欄降級清空、
        // JS 只看 statusText，不送自相矛盾的單點。
        // kind=integer 另須 uncertainty≤1.5，不符
        // 降 interval（不印單點假精確）。
        let roadDisplay: (nearest: Double?,
                          uncertainty: Double?,
                          kind: String?,
                          side: String?,
                          shallow: Bool?) = {
            guard roadFresh else {
                return (nil, nil, nil, nil, nil)
            }
            let s = roadAheadState
            var kind: String? = [
                "integer", "interval", "unknown",
                "onRoad", "footEdge", "sideOnly",
            ].contains(s.distanceKind)
                ? s.distanceKind : nil
            var uncertainty = clampOpt(
                s.uncertaintyM, 0, 1000, 1)
            if s.uncertaintyM.map({
                !$0.isFinite || $0 < 0 || $0 > 1000
            }) == true {
                uncertainty = nil
            }
            if kind == "integer",
               !(uncertainty.map { $0 <= 1.5 } ?? false) {
                kind = "interval"
            }
            var display = clampOpt(
                s.displayNearestM, 0, 30, 1)
            let raw = s.rawNearestRoadM ?? s.nearestRoadM
            if let d = s.displayNearestM {
                if !d.isFinite || d < 0 || d > 30
                    || raw.map({
                        !$0.isFinite
                            || abs(d - max($0, 0)) > 0.51
                    }) ?? true {
                    display = nil
                    if kind == "integer"
                        || kind == "interval" {
                        kind = "unknown"
                    }
                }
            }
            if kind == "onRoad" || kind == "sideOnly" {
                display = nil
            }
            let side: String? = [
                "left", "right", "center",
            ].contains(s.sideDirection ?? "")
                ? s.sideDirection : nil
            return (display, uncertainty, kind, side,
                    side == nil ? nil : s.sideShallow)
        }()
        let roadStatus = roadFresh
            ? roadAheadState.status
            : (isRunning && roadAheadState.status != "off"
                ? "waiting" : "off")
        let roadStatusText = roadFresh
            ? trunc(roadAheadState.statusText, 100)
            : (roadStatus == "waiting"
                ? "前方車路：資料過期，維持 6 公尺，未提示不代表無路口"
                : "前方車路：關閉")
        return WebUIPayload(
            // JS schema 上限 86400000：超齡狀態夾上限仍是 stale，
            // 不可因年齡欄位本身超限整包被打回、ack 停擺。
            stateAgeMs: min(max(0, stateAgeMs), 86_400_000),
            level: levelName(state.level),
            levelRaw: state.level.rawValue,
            bannerText: truncNonEmpty(
                truncMarked(state.bannerText, 500), 500,
                fallback: "⚠ 狀態不明，無法確認前方是否安全"),
            gateReady: state.gateReady,
            isRunning: isRunning,
            cameraReady: cameraReady,
            modeLabel: trunc(state.modeLabel, 100),
            nearestArrow: trunc(state.nearestArrow, 8),
            // JS schema 要求 nearestTitle 非空：空標題整包 invalid
            // 會讓 ack 永不到達、介面死亡重載迴圈，退回誠實文案。
            nearestTitle: truncNonEmpty(state.nearestTitle, 200,
                                        fallback: "無法確認前方"),
            nearestDistance: trunc(state.nearestDistance, 100),
            nearestSub: truncMarked(state.nearestSub, 500),
            tiltDeg: clampFin(tiltDeg, -180, 180, 1),
            rollDeg: clampFin(rollDeg, -180, 180, 1),
            tiltValid: tiltValid,
            blindZoneM: clampFin(blindZoneM, 0, 99, 2),
            hfovDeg: clampFin(hfovDeg, 10, 180, 1),
            fps: clampFin(fps, 0, 240, 1),
            detectorReady: detectorReady, depthReady: depthReady,
            gyroReady: gyroFresh,
            soundReady: soundChannelReady,
            vibrationReady: vibrationChannelReady,
            muted: muted,
            muteRemaining: min(max(muteRemaining, 0), 30),
            settingsOpen: webSettingsOpen,
            // 第5輪整合A 暴露真值：id 與障礙 DTO 同樣截 100
            // UTF-16，JS exact 比對才對得上；空 id 視為無目標。
            // depthAgeMs 夾 JS schema 上限，圖齡再舊也不整包打回。
            warnTargetId: warnTargetId.flatMap {
                let t = trunc($0, 100); return t.isEmpty ? nil : t
            },
            nearestId: nearestId.flatMap {
                let t = trunc($0, 100); return t.isEmpty ? nil : t
            },
            depthFresh: depthFresh,
            depthAgeMs: depthAgeMs.map { min(max($0, 0), 86_400_000) },
            wakeLockHeld: wakeLockHeld,
            geometryCalibrated: geometryCalibrated,
            // 深度校準送有效值（綁模型版本），非原始宣稱旗標：
            // 換模型後宣稱不成立，JS 不可據舊旗標給綠。
            depthScaleCalibrated: depthScaleCalibratedEffective,
            // 實際後端名（非所選）：切換待停止後生效或載入
            // 失敗卸載時與所選不同，JS 不可拿所選冒充實際。
            depthBackend: actualDepthBackend.displayName,
            walkSpeedMps: clampOpt(displayWalkSpeed.mps, 0, 6, 2),
            walkSpeedSource: displayWalkSpeed.source,
            effectiveWalkSpeedMps: clampFin(
                effectiveWalkSpeed, 0.6, 2.6, 2),
            // TTC 文案門檻讀當下生效熱參數快照（夾值只防
            // 顯示欄位異常整包被 JS 打回，判定早已完成）。
            dangerTtcSeconds: clampFin(
                hotParameters.dangerTtcSeconds, 0, 10, 2),
            cautionTtcSeconds: clampFin(
                hotParameters.cautionTtcSeconds, 0, 10, 2),
            depthFps: clampFin(depthFpsNow(), 0, 240, 1),
            cpuPercent: perfOn ? clampOpt(
                PerfMonitor.sample().cpuPercent, 0, 100, 0) : nil,
            gpuPercent: nil,
            memoryMB: perfOn ? clampOpt(
                PerfMonitor.sample().memoryMB, 0, 8192, 0) : nil,
            thermalState: perfOn
                ? PerfMonitor.sample().thermalState : nil,
            settings: .init(phoneHeightM: clampFin(phoneHeightM, 0.8, 1.4, 3),
                            longEdgeFovDeg: clampFin(longEdgeFovDeg, 40, 85, 2),
                            depthScale: clampFin(depthScale, 0.5, 2.0, 3),
                            walkSpeed: clampFin(walkSpeed, 0.6, 2.2, 2),
                            previewOn: previewOn, perfOn: perfOn,
                            soundOn: soundOn,
                            vibrationOn: vibrationOn, depthOn: depthOn),
            bev: .init(rangeM: roadFresh
                           ? roadAheadState.displayRangeM : 6.0,
                       corridorHalfM: GroundGeometry.corridorHalfWidthM,
                       hfovDeg: clampFin(hfovDeg, 10, 180, 1),
                       blindZoneM: clampFin(blindZoneM, 0, 99, 2),
                       gateReady: state.gateReady,
                       visiblePolygon: visiblePolygon,
                       // Q5 單一真相：完整+新鮮+degraded
                       // 空才 true（coverageReadyNow）；
                       // maxCoveredM 新鮮閘門內才給值，
                       // 過期/未運行回 0 不沿用舊覆蓋。
                       coverageReady: coverageReadyNow,
                       maxCoveredM: isRunning
                           && state.gateReady
                           && stateAgeMs <= 700
                           ? clampFin(
                               coverageAssessment.maxCoveredM,
                               0, 6, 2) : 0),
            obstacles: obstacleDTOs,
            roadAheadEnabled: roadAheadEnabled,
            degradedReasons: degradedReasonItems.map {
                .init(id: $0.id.rawValue,
                      severity: $0.severity,
                      short: trunc($0.short, 100),
                      text: truncMarked($0.text, 500),
                      blocksDirection: $0.blocksDirection)
            },
            degradedReasonTexts: degradedReasons.map {
                truncMarked($0, 500)
            },
            roadAhead: .init(
                status: roadStatus,
                displayRangeM: roadFresh
                    ? roadAheadState.displayRangeM : 6.0,
                // raw 語意保留（未平滑真值），精度
                // 0.1m：舊整數化抵銷顯示平滑、JS 與
                // 文案數字對不上；舊 JS isNum/Math.round
                // 相容。顯示宣稱以 displayNearestM＋
                // distanceKind 為準，不以本欄印單點。
                nearestRoadM: clampOpt(
                    roadFresh ? roadAheadState.nearestRoadM : nil,
                    0, 30, 1),
                onRoad: roadFresh && roadAheadState.onRoad,
                sideRoad: roadFresh && roadAheadState.sideRoad,
                accuracyM: clampOpt(
                    roadFresh ? roadAheadState.accuracyM : nil,
                    0, 100, 1),
                displayNearestM: roadDisplay.nearest,
                uncertaintyM: roadDisplay.uncertainty,
                distanceKind: roadDisplay.kind,
                sideDirection: roadDisplay.side,
                sideShallow: roadDisplay.shallow,
                widthSource: roadFresh
                    ? roadAheadState.widthSource : nil,
                nearestWidthM: clampOpt(
                    roadFresh ? roadAheadState.nearestWidthM : nil,
                    0, 60, 1),
                waitingReason: roadFresh
                    ? roadAheadState.waitingReason : nil,
                retryInS: roadFresh
                    ? roadAheadState.retryInS.map {
                        min(max($0, 0), 300)
                    } : nil,
                authorizationIssue: roadFresh
                    ? roadAheadState.authorizationIssue : nil,
                statusText: roadStatusText,
                // 共用 helper（RoadSegmentPolygons，
                // PiP 同一轉換）：座標 3 位小數去重、
                // 同形去重、先去重再封頂 24。段丟棄
                // 計數只在三元組轉換時計（逐幀同值
                // 不灌水）。
                segments: {
                    let converted = RoadSegmentPolygons
                        .convert(roadFresh
                            ? roadAheadState.segments : [])
                    let dropKey = "\(converted.degenerateDrops)"
                        + "/\(converted.duplicateDrops)"
                        + "/\(converted.truncatedDrops)"
                    if dropKey != lastDtoSegmentDropKey {
                        lastDtoSegmentDropKey = dropKey
                        if converted.degenerateDrops > 0 {
                            WebDiagnostics.shared.noteMapDrop(
                                consumer: "dtoSegments",
                                reason: "degenerate",
                                count: converted.degenerateDrops)
                        }
                        if converted.duplicateDrops > 0 {
                            WebDiagnostics.shared.noteMapDrop(
                                consumer: "dtoSegments",
                                reason: "duplicate",
                                count: converted.duplicateDrops)
                        }
                        if converted.truncatedDrops > 0 {
                            WebDiagnostics.shared.noteMapDrop(
                                consumer: "dtoSegments",
                                reason: "truncated24",
                                count: converted.truncatedDrops)
                        }
                    }
                    return converted.polygons
                }()),
            sideWalls: .init(
                left: .init(
                    hasWall: sideWalls.left.hasWall,
                    distanceM: sideWalls.left.hasWall
                        ? clampOpt(sideWalls.left.distanceM, 0, 20, 2)
                        : nil,
                    confidence: clampFin(
                        sideWalls.left.confidence, 0, 1, 3)),
                right: .init(
                    hasWall: sideWalls.right.hasWall,
                    distanceM: sideWalls.right.hasWall
                        ? clampOpt(sideWalls.right.distanceM, 0, 20, 2)
                        : nil,
                    confidence: clampFin(
                        sideWalls.right.confidence, 0, 1, 3)),
                attitudeStatus: sideWalls.attitudeStatus.rawValue,
                imuDelayMs: sideWalls.imuDelayMs),
            retainedGhosts: isRunning ? retainedGhosts.map {
                .init(id: trunc($0.id, 100),
                      label: trunc($0.label, 100),
                      superClass: $0.superClassRaw,
                      distM: clampFin($0.distM, -20, 20, 3),
                      latM: clampFin($0.latM, -20, 20, 3),
                      widthM: clampOpt($0.widthM, 0.05, 12, 3),
                      weight: clampFin($0.weight, 0, 1, 3),
                      ageSeconds: clampFin($0.ageSeconds, 0, 60, 1),
                      behind: $0.behind)
            } : [])
    }

}

/// WKWebView 宿主：載入 WebUI、收 JS 事件、10Hz 推快照。
/// 載入失敗（熱更新包壞掉等）→ 退回內建版；內建也失敗 → 原生錯誤畫面
/// （fail-closed：不假裝介面正常，警告聲音/震動仍由原生發出）。
struct WebUIView: UIViewRepresentable {
    @ObservedObject var engine: WarningEngine
    /// 原生備援「重新載入介面」計數；變化時 .id 重建 WebView，
    /// 新 Coordinator 以此 token 為初始 lastRetryToken，
    /// 不把重建誤判為第二次手動重試（雙重 load/清失效標記）。
    var retryToken: Int = 0
    /// 原生控制 pill 列實測高（safe area 起算：頂距 8＋
    /// pill 本體高，ContentView onGeometryChange 量測
    /// 回報）：Coordinator 以 inline var --chrome-h 注入
    /// WebUI 頂部預留，DT/旋轉/段數變化跟隨實測，不靠
    /// CSS fallback 公式猜。nil = 尚未量測（pill 未顯示
    /// 過），頁面維持 CSS fallback 公式；量測後 pill
    /// 暫時隱藏（原生 sheet/備援）呼叫端保留最後實測
    /// 值，不歸零讓版面跳動。
    var chromeHeight: CGFloat? = nil
    /// JS start 成對閘門（呼叫端 session 提供）：介面版與
    /// 參數版不一致時回 false 擋下 start，不進 split 偵測。
    var startGate: (() -> Bool)? = nil
    /// 載入失敗回報綁 retryToken：舊 WebView 實例的遲到
    /// async 回報由呼叫端以 token 忽略，不寫新實例狀態。
    var onLoadFailedChange: ((Bool, Int) -> Void)? = nil
    /// 首幀 render=ok paint-ack 已確認的實際載入版號與來源
    /// （健康確認用）：非 nil 表示該版 bridge 已 ready 且首幀
    /// 快照已 render 成功上屏，source == .hotUpdate 時呼叫端可
    /// HotUpdater.confirmHealthy(version:)；(nil, nil) 表示目前無
    /// 已確認介面（死亡恢復/載入失敗/重載開始/ready 未 paint），
    /// 不可據此確認。第三參數為 retryToken，舊實例遲到回報
    /// 由呼叫端忽略。載入中版號見 Coordinator.loadedVersion。
    var onLoadedVersionChange:
        ((String?, WebUILoader.Source?, Int) -> Void)? = nil
    /// Web 設定「背景與車路（原生控制）」入口請求：
    /// 呼叫端呈現統一原生控制 sheet（開關只在原生）。
    var onOpenNativeControl: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(engine: engine, initialRetryToken: retryToken)
    }

    /// 顯式尺寸（v1.44 空白修復）：UIViewRepresentable
    /// 預設以 WKWebView intrinsic size 參與 SwiftUI 版面，
    /// ZStack 內可能拿到零高 proposal——WebView 零高載入
    /// 時 CSS 高度鏈（html/body/wrap 100%）全塌、DOM 齊全
    /// 但像素全無（真機灰底+原生 pill、WebUI 全空白，
    /// paint-ack 仍 ok）。sizeThatFits 直接回傳 proposal
    /// 全尺寸；proposal 未指定（nil）時退螢幕尺寸，永不
    /// 回零/ intrinsic 小尺寸。呼叫端另加
    /// .frame(maxWidth:.infinity,maxHeight:.infinity)。
    func sizeThatFits(_ proposal: ProposedViewSize,
                      uiView: WKWebView,
                      context: Context) -> CGSize {
        let screen = UIScreen.main.bounds.size
        return CGSize(
            width: proposal.width ?? screen.width,
            height: proposal.height ?? screen.height)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // 訊息先經 gate（節流/世代綁定/白名單）再轉 WebMessageHandler；
        // handler 本身不直接註冊，避免繞過 gate。
        context.coordinator.messageGate.install(into: config.userContentController)
        // 顯示層不需要任何網路/媒體權限；相機在原生。JS 控制邊界：
        // 不准開新視窗、不准 inline 媒體、不准偵測電話/連結預覽。
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsInlineMediaPlayback = false
        config.dataDetectorTypes = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        // 顯示層不需任何持久化（localStorage/快取/cookie）：非持久
        // store 讓熱更新/重載不殘留舊頁面狀態，也少一條資料外洩面。
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        // 宿主尺寸變化（旋轉/視窗）時 WebView 跟著撐滿，
        // 不停留在 makeUIView 當下的零 frame（空白修復）。
        webView.autoresizingMask = [.flexibleWidth,
                                    .flexibleHeight]
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isFindInteractionEnabled = false
        // 不透明：凍結畫面不可透出底層；死亡時另由 ContentView
        // 不透明全屏備援（原生 banner + 啟動/停止/靜音/重載按鈕）
        // 完整覆蓋 WebView，凍結的綠色 clear 看不到也點不到。
        webView.isOpaque = true
        // 載入期底色（F4）：固定框框灰 #C8CCCF，與 Q1 全版
        // 灰底/Web --canvas 同值，不用 dynamic color——
        // 介面強制淺色（UIUserInterfaceStyle=Light +
        // preferredColorScheme .light），系統深色模式下
        // 載入期亦不閃黑、墨色字對比維持灰底設計值。
        // webView/scrollView/underPage 三層同色，任一層
        // 露出（首幀前、overscroll、頁面底色未定）皆灰。
        let canvasColor = UIColor(red: 0.784, green: 0.800,
                                  blue: 0.812, alpha: 1)
        webView.backgroundColor = canvasColor
        webView.scrollView.backgroundColor = canvasColor
        webView.underPageBackgroundColor = canvasColor
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        // safe area 由 CSS env() 處理（ContentView 全螢幕鋪滿）：
        // scrollView 不可再自動加 inset，否則版面被推兩次。
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        let token = retryToken
        context.coordinator.updateStartGate(startGate)
        context.coordinator.updateOpenNativeControlHandler(
            onOpenNativeControl)
        context.coordinator.updateLoadedVersionHandler { version, source in
            DispatchQueue.main.async {
                onLoadedVersionChange?(version, source, token)
            }
        }
        // attach 載入前先存實測 chrome 高，didCommit 的
        // ready token 注入即帶 --chrome-h，首幀不先用
        // fallback 公式排版再跳一次。
        context.coordinator.updateChromeHeight(chromeHeight)
        context.coordinator.attach(webView: webView) { failed in
            DispatchQueue.main.async {
                onLoadFailedChange?(failed, token)
            }
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // 回呼每次 update 刷新（token 不變，.id 重建才換）：
        // makeUIView 捕捉的舊回呼在 SwiftUI 重建狀態儲存後
        // 可能寫進已失效的位置，備援遮罩永遠不出現/不消失。
        let token = retryToken
        context.coordinator.updateStartGate(startGate)
        context.coordinator.updateOpenNativeControlHandler(
            onOpenNativeControl)
        context.coordinator.updateLoadFailedHandler { failed in
            DispatchQueue.main.async {
                onLoadFailedChange?(failed, token)
            }
        }
        context.coordinator.updateLoadedVersionHandler { version, source in
            DispatchQueue.main.async {
                onLoadedVersionChange?(version, source, token)
            }
        }
        // pill 實測高變化（DT/旋轉/段數）即時注入
        // --chrome-h；Coordinator 內變化才注入（<0.5pt
        // 差忽略），updateUIView 高頻呼叫不洗 eval、
        // 不與版面互相觸發迴圈。retry 觸發重載前先存
        // 最新值，新世代 didCommit 注入即用新值。
        context.coordinator.updateChromeHeight(chromeHeight)
        // 延後 load 到 bounds 非零（空白修復）：SwiftUI
        // 版面給出實際尺寸後 updateUIView 被呼叫，在此
        // 補觸發被零 bounds 延後的載入；timer 亦有同
        // 檢查兜底（updateUIView 未再呼叫時）。
        context.coordinator.loadIfBoundsReady(uiView)
        context.coordinator.retryIfRequested(token: retryToken)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.detach()
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        coordinator.messageGate.uninstall(from: uiView.configuration.userContentController)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private let engine: WarningEngine
        let messageHandler: WebMessageHandler
        fileprivate let messageGate: WebMessageGate
        private weak var webView: WKWebView?
        private var timer: Timer?
        /// 去重指紋（不含 seq/tsMs/stateAgeMs）：lastPayloadJSON 為
        /// 最近「已送」指紋，lastAckedPayloadJSON 為最近「已 ack」
        /// 指紋。去重以 acked 為準——已送未 ack 不樂觀假設送達，
        /// 超過 in-flight 寬限（danger 0.15s/一般 0.3s）即重送，
        /// 不等 0.5 秒心跳（舊寫法 danger 被去重延遲的根源）。
        private var lastPayloadJSON = ""
        private var lastAckedPayloadJSON = ""
        private var pendingFingerprints: [Int: String] = [:]  // seq -> 指紋
        private var lastSentLevel: String?
        private var lastSentSettingsOpen: Bool?
        private var lastSentIsRunning: Bool?
        /// 以下時刻全為單調時鐘 systemUptime（秒）：牆鐘跳變
        /// （NTP/手動改時間）不影響凍結/ready/節流判定。
        private var lastSentAt: TimeInterval = -.infinity
        private var seq = 0
        private var engineCancellable: AnyCancellable?
        private var jsReady = false
        /// pill 列最新實測高（--chrome-h 注入值，見
        /// updateChromeHeight）：nil = 尚未量測，頁面用
        /// CSS fallback 公式。appliedChromeHeight／
        /// Generation 記已注入值與世代，變化才注入、
        /// 新世代（重載後 inline var 遺失）必重注入。
        private var chromeHeight: CGFloat?
        private var appliedChromeHeight: CGFloat?
        private var appliedChromeGeneration = -1
        private var onLoadFailed: ((Bool) -> Void)?
        /// 實際載入（或載入中）版號與來源：discard 綁此版號（不以
        /// 當下 active 為準，競態下新裝好包不被誤記失敗），健康確認
        /// 亦以此為準。ready 後另以 onLoadedVersionChange 通知呼叫端。
        private(set) var loadedVersion: String?
        private(set) var loadedSource: WebUILoader.Source?
        private var loadedResolution: WebUILoader.Resolution?
        private var onLoadedVersionChange:
            ((String?, WebUILoader.Source?) -> Void)?
        /// 已丟棄/抑制/版號不符而失效的版號：偵測中凍結與自動重載
        /// 不得復活它（手動重試才清除，見 retryIfRequested）。
        private var invalidatedLoadedVersion: String?
        /// discard 回 busy（安裝/rollback 進行中）待退避重試：未丟棄
        /// 成功前不宣稱退回、不重載同一壞包，停原生備援。
        private var pendingDiscard: (version: String,
                                      reason: WebUILoader.DiscardReason,
                                      recordFreezeDeath: Bool)?
        /// 偵測中不可切新版且舊版不可凍結重載：停備援，timer 等
        /// 偵測停止（isDetectingActive 轉 false）後補載。
        private var loadDeferredForDetecting = false
        /// WebView bounds 為零時延後載入（空白修復）：
        /// 零高載入使 CSS 高度鏈全塌、介面全空白但
        /// ack 仍 ok。load() 入口檢查 bounds，零尺寸
        /// 只記此旗標+切備援，updateUIView/timer 見
        /// bounds 非零才真正 load。
        private var loadPendingBounds = false
        /// 最近 ack 幾何退化中（版面塌陷）：退化期間
        /// loadFailed 備援蓋住、不 paint-confirm、不
        /// confirmHealthy；幾何恢復的 ok ack 才解除。
        private var geometryDegenerate = false
        /// 連續幾何退化 ack 筆數：達上限走死亡恢復
        /// （重載可能修復暫時性零尺寸），不無限停在
        /// 塌陷畫面假裝存活。ok 且幾何正常才歸零。
        private var consecutiveDegenerateAcks = 0
        /// content-rule 編譯窗口後 resolution 過期的連續重 resolve
        /// 次數（有界，ready/實際載入/手動重試歸零）。
        private var staleResolutionReloads = 0
        /// bridge 死亡原因（discard reason 分級依據，見
        /// discardReason(for:version:)）。
        private enum DeadBridgeCause: String {
            case jsFreeze            // ready 後 eval/ack 逾時
            case evalFailure         // render 連續 throw/缺失
            case readyTimeout        // 分段 ready 逾時（未 ready）
            case navigationFailure   // 導航載入失敗
            case webContentTerminated
            case contentRuleFailure  // content rule 編譯失敗（殼端）
        }
        // P0 #11 bridge 死亡恢復：ready timeout / WebContent 終止重載。
        private var readyTimeout: DispatchWorkItem?
        private var reloadWork: DispatchWorkItem?
        private var reloadDeferred = false  // 退避到期時在背景，回前景再載
        private var loadGeneration = 0
        private var readyGeneration = -1    // ready 每世代只收一次
        /// 目前世代的導航物件身分（A4）：didCommit/didFinish/
        /// didFail 回呼只認 === 此物件者。舊導航遲到回呼（commit
        /// 開 gate、失敗觸發恢復）不得污染/誤殺新世代——phase
        /// 檢查分不出同為 .loading 的新舊導航。原生載入以
        /// loadFileURL 回傳值綁定（回 nil 或 JS 自行 reload 則
        /// 在 didStartProvisionalNavigation 綁定）；世代遞增處
        /// 一律先清空，舊物件即刻失效。
        private var currentNavigation: WKNavigation?
        /// 首幀 render=ok paint-ack 已確認的世代：ready 本身不
        /// 解除備援/不確認健康，第一筆同世代 ok ack（render
        /// 完整成功 + 雙 rAF）才算介面真的就緒；非 ok ack 不算。
        /// 世代遞增即自動未確認，不需各處重置。
        private var paintConfirmedGeneration = -1
        private var recoveryAttempts = 0  // 連續未 ready 的恢復次數，ready 後歸零
        private var detached = false
        /// 恢復進行中（已排退避重載）：didFail + WebContent 終止等
        /// 重複死亡訊號不重複計數/排程，避免一次死亡吃光恢復額度。
        private var recovering = false
        /// 載入階段（分段逾時）：compiling 規則編譯 -> loading 等
        /// didCommit -> committed 等 ready -> finished 等 ready 收尾。
        private enum LoadPhase { case idle, compiling, loading, committed, finished, ready }
        private var loadPhase: LoadPhase = .idle
        private var loadStartedAt: TimeInterval = 0
        private var phaseDeadlineAt: TimeInterval = 0
        private var hardDeadlineAt: TimeInterval = 0
        /// willResignActive 時刻（單調）：非 nil 表示 inactive/背景，
        /// 凍結與 ready 判定暫停；回前景時把這段期間從各年齡扣除。
        private var suspendedAt: TimeInterval?
        private var lifecycleObservers: [NSObjectProtocol] = []
        /// evaluateJavaScript 未回呼集合（evalID -> 送出單調時刻）。
        /// P0-1：舊寫法單一 evalPendingSince 每推一包就被覆寫成現在，
        /// 10Hz 推送把 2 秒凍結門檻永遠餵飽、永不觸發。改逐包追蹤，
        /// 以「最舊未回呼」判凍結；回呼只清自己那包。
        private var evalPending: [Int: TimeInterval] = [:]
        private var evalCounter = 0
        private var evalFailures = 0
        /// 連續 exception/invalid ack 筆數（P0-1）：ok ack 歸零，
        /// stale/hidden/unknown 不增不減；達
        /// maxConsecutiveRenderFailureAcks 走 evalFailure 恢復。
        /// ready/load/JS reload/恢復時與 evalFailures 一併歸零，
        /// 不跨世代累積誤殺新頁面。
        private var consecutiveRenderFailureAcks = 0
        /// 快照確認（P0）：JS 處理快照後經雙 rAF 回
        /// ack{seq,gen,render}，只有 render=ok 是健康證明。
        /// 雙 rAF 不證明 compositor 已上屏，故 ack 的效力以擷取
        /// 錨點封頂：paintAckDeadline 不得晚於被 ack 快照擷取後
        /// 1.2 秒 + paintAckGraceSeconds 寬限，且只有錨點前進
        /// （引擎新幀）的 ack 能續期綠窗 deadline；同錨點心跳
        /// ack 不續期 deadline/lastAckAt（舊狀態不延長綠窗，
        /// JS 端 stale 計時已把畫面打回 fail-closed），但更新
        /// lastAnyAckAt 作 JS/paint 存活證明——靜止畫面心跳
        /// ack 持續回來時不判凍結誤殺好包。eval 回呼只證明
        /// JS 引擎有回應；存活逾時走死亡恢復切原生備援。
        private var lastAckSeq = 0
        private var lastAckAt: TimeInterval = 0
        /// 最近任一合法 ack（含同錨點心跳）時刻：凍結判定以
        /// 此存活時刻為準，不以綠窗續期時刻 lastAckAt 為準。
        private var lastAnyAckAt: TimeInterval = 0
        private var paintAckDeadline: TimeInterval = .infinity
        /// 首幀 paint 確認時刻與已清除凍結記錄的世代：同世代
        /// 健康 ack 持續 60 秒後清除跨啟動凍結記錄，暫時性
        /// 失敗不累積成日後永久封殺（見 onAck）。
        private var paintConfirmedAt: TimeInterval = 0
        private var freezeDeathClearedGeneration = -1
        /// 最近一次「續期」ack 的擷取錨點：同錨點（引擎未發布
        /// 新幀）的心跳/內容變化 ack 不得再續期 deadline。
        private var lastAckedAnchorUptime: TimeInterval = -.infinity
        /// seq -> 快照綁定資訊：世代、心跳（內容已 ack 重送）、
        /// 安全相關（偵測中且非 notReady）、擷取錨點
        /// （sentUptime - stateAgeMs）。ack 查無此 seq 或世代
        /// 不符一律不認，不以寬限假設 paint 成功。
        private var pendingSnapshotInfo:
            [Int: (sentUptime: TimeInterval, stateAgeMs: Int,
                   generation: Int, isHeartbeat: Bool,
                   safetyRelevant: Bool,
                   anchorUptime: TimeInterval)] = [:]
        /// 恢復計數（P1）：60 秒窗內恢復次數上限，ready 不清零——
        /// 「ready 後立刻死亡」反覆橫跳也不能無限重載。窗外自動衰減。
        private var recoveryTimestamps: [TimeInterval] = []
        /// JS 自行 reload 時刻（60 秒窗上限，防 reload 繞過
        /// 恢復 rate limit 無限重置介面/世代）。
        private var jsReloadTimestamps: [TimeInterval] = []
        private var lastRetryToken = 0
        private var lastManualRetryAt: TimeInterval = -.infinity
        /// content rule cache 綁 controller 身分 + 規則內容 hash：
        /// 只記 rootPath 的舊寫法在 WebView/controller 重建時誤判
        /// 已掛規則，新 controller 無封鎖直接載入（fail-open）。
        private weak var ruleListController: WKUserContentController?
        private var ruleListIdentifier: String?
        /// 分段 ready 逾時：總上限 6s；編譯 3s / commit 2.5s /
        /// committed 後 ready 2.5s / finished 後 1s，任一階段
        /// 卡住提早恢復。真機冷啟（WebContent 程序啟動 + 規則
        /// 首次編譯 + 模型 prepare 同期競爭）1.5s 編譯窗太緊，
        /// 逾時會把世代作廢、編譯回呼被丟棄而反覆重來；等待
        /// 期間畫面是 boot/原生備援（非綠），放寬不假綠。
        private static let readyHardTimeoutSeconds: TimeInterval = 6
        private static let compileTimeoutSeconds: TimeInterval = 3
        private static let commitTimeoutSeconds: TimeInterval = 2.5
        private static let committedReadyTimeoutSeconds: TimeInterval = 2.5
        private static let finishedReadyTimeoutSeconds: TimeInterval = 1
        private static let maxRecoveryAttempts = 2
        private static let maxRecoveriesPerMinute = 5
        /// 綠窗/ack 逾時 1.2 秒（擷取後狀態年齡上限，與 JS
        /// stale 一致，不放寬假綠）。但 paint 寬限與存活判定
        /// 必須容納心跳間隔 + 雙 rAF + IPC 競態：舊寬限
        /// 0.65 秒僅比 0.5 秒心跳多 0.15 秒，裝置降頻/熱節流/
        /// PiP 競爭下雙 rAF 與 IPC 稍慢即誤判 jsFreeze 封殺
        /// 好包。心跳已加密至 0.25 秒，寬限放寬至 1.6 秒
        /// （deadline 仍封頂擷取後 1.2+1.6 秒，綠窗效力有界；
        /// 期間 JS stale 計時先把舊綠打回 fail-closed），
        /// 任一 ack 存活逾時 2.5 秒、eval 未回呼逾時 1.8 秒
        /// 才判凍結。inactive/背景另有豁免。
        private static let freezeTimeoutSeconds: TimeInterval = 4.0
        private static let ackTimeoutSeconds: TimeInterval = 1.2
        private static let paintAckGraceSeconds: TimeInterval = 1.6
        private static let ackLivenessTimeoutSeconds: TimeInterval = 5.0
        /// exception/invalid ack 連續上限：10Hz 推送下約 2 秒
        /// （去重重送節奏下更久）持續畫不出來即判顯示層死亡，
        /// 不靠非 ok 存活 ack 無限拖延；單發壞包/偶發例外
        /// （<20 筆且其間有 ok）不誤殺。
        private static let maxConsecutiveRenderFailureAcks = 20
        private static let heartbeatIntervalSeconds: TimeInterval = 0.25

        init(engine: WarningEngine, initialRetryToken: Int = 0) {
            self.engine = engine
            self.messageHandler = WebMessageHandler(engine: engine)
            self.messageGate = WebMessageGate(target: messageHandler)
            // .id(reloadToken) 重建的新實例：attach 的首次
            // load 就是本次重載，不再由 retryIfRequested
            // 二次 load（清 invalidated/復活壞包/雙世代）。
            self.lastRetryToken = initialRetryToken
        }

        func updateStartGate(_ gate: (() -> Bool)?) {
            messageGate.startGate = gate
        }

        func updateOpenNativeControlHandler(
            _ handler: (() -> Void)?) {
            if let handler {
                messageHandler.onOpenNativeControl = {
                    @MainActor in handler()
                }
            } else {
                messageHandler.onOpenNativeControl = nil
            }
        }

        private func nowUptime() -> TimeInterval {
            ProcessInfo.processInfo.systemUptime
        }

        func updateLoadFailedHandler(_ handler: @escaping (Bool) -> Void) {
            onLoadFailed = handler
        }

        func updateLoadedVersionHandler(
            _ handler: @escaping (String?, WebUILoader.Source?) -> Void) {
            onLoadedVersionChange = handler
        }

        func attach(webView: WKWebView, onLoadFailed: @escaping (Bool) -> Void) {
            // attach 冪等：重複 attach 不可疊第二個 timer/cancellable
            // （雙 timer 雙倍推送、凍結偵測互相干擾）。
            if self.webView === webView, timer != nil {
                self.onLoadFailed = onLoadFailed
                return
            }
            if timer != nil { detach() }
            self.webView = webView
            self.onLoadFailed = onLoadFailed
            detached = false
            installLifecycleObservers()
            messageHandler.onReady = { [weak self] in
                // ready 綁載入世代：每世代只收一次。gate 已驗
                // ready{gen} 恰為目前世代（A4 token，舊頁遲到
                // ready 在 gate 即丟棄、不到此處），且只在
                // didCommit 後（accepting）才轉交、commit 前
                // 短暫保留，frame URL 亦已把關；此處再以
                // phase 拒絕只會把已被 handler 消耗的 ready 丟掉、
                // 等不到第二個而逾時重載迴圈，故 loading（回呼
                // 順序競態）亦接受。備援解除/健康確認不在此發，
                // 等首筆 render=ok paint-ack（見 onAck），ready 不假就緒。
                guard let self, !self.detached,
                      self.readyGeneration != self.loadGeneration,
                      self.loadPhase == .loading
                        || self.loadPhase == .committed
                        || self.loadPhase == .finished else { return }
                self.readyGeneration = self.loadGeneration
                WebDiagnostics.shared.setReady(
                    "ready gen=\(self.loadGeneration) url=\(self.webView?.url?.absoluteString ?? "nil")")
                self.loadPhase = .ready
                self.jsReady = true
                // recoveryAttempts / invalidatedLoadedVersion 等
                // 首幀 paint 確認才清（onAck）：ready 後無 ack 的
                // 死亡仍計入有界恢復，不被 ready 洗掉額度。
                self.staleResolutionReloads = 0
                self.loadDeferredForDetecting = false
                self.evalPending = [:]
                self.evalFailures = 0
                self.consecutiveRenderFailureAcks = 0
                self.consecutiveDegenerateAcks = 0
                self.geometryDegenerate = false
                self.lastAckSeq = self.seq
                self.lastAckAt = self.nowUptime()
                self.lastAnyAckAt = self.lastAckAt
                self.paintAckDeadline = self.lastAckAt
                    + Self.ackTimeoutSeconds
                self.lastAckedAnchorUptime = -.infinity
                self.pendingSnapshotInfo = [:]
                self.readyTimeout?.cancel(); self.readyTimeout = nil
                self.reloadWork?.cancel(); self.reloadWork = nil
                self.reloadDeferred = false
                self.recovering = false
                self.lastPayloadJSON = ""
                self.lastAckedPayloadJSON = ""
                self.pendingFingerprints = [:]
                self.lastSentLevel = nil
                self.lastSentSettingsOpen = nil
                self.lastSentIsRunning = nil
                // 不在此解除備援/確認健康：先推首幀快照，JS
                // render 成功且雙 rAF paint-ack 回來才算就緒
                // （onAck 首筆確認）。ack 逾時走凍結恢復，
                // 備援遮罩全程保留，不露未上屏的假介面。
                self.pushSnapshot(force: true)
            }
            messageHandler.onAck = { [weak self] ackSeq, render, geo in
                guard let self, !self.detached, self.jsReady,
                      ackSeq > self.lastAckSeq, ackSeq <= self.seq,
                      // ack 綁快照世代：查無待 ack 資訊（舊世代/
                      // 已修剪/偽造 seq）或世代不符一律不認，
                      // 不以寬限假設該快照已 paint 上屏。
                      let info = self.pendingSnapshotInfo[ackSeq],
                      info.generation == self.loadGeneration
                else { return }
                self.lastAckSeq = ackSeq
                let now = self.nowUptime()
                // 任一合法 ack（含非 ok、同錨點心跳）都先證明
                // JS + 雙 rAF 還活著：更新存活時刻。靜止畫面/
                // 引擎未發布新幀時靠心跳 ack 維持存活，不因
                // 綠窗 deadline 到期被誤判凍結（畫面此時已由
                // JS stale 打回 fail-closed，非假綠）。健康效力
                // （paint-confirm/續綠窗/指紋/onLoaded）下方
                // 只給 render == .ok。
                self.lastAnyAckAt = now
                // P0-1 ack 健康證明分級：只有 .ok（renderBody
                // 完整成功 + 雙 rAF）才准 paint-confirm/續綠窗/
                // 認指紋/onLoaded。stale/invalid/exception/
                // hidden/unknown（缺欄/白名單外，含舊版包）只
                // 更新上方存活時刻與序號修剪，不動 deadline/
                // lastAckAt/錨點/指紋/健康確認——壞包、過期包、
                // hidden 包的 ack 不再冒充介面健康（指紋不認：
                // pushSnapshot 以 in-flight 寬限重送該內容，
                // 不以心跳節奏假設已送達）。exception/invalid
                // 連續 20 筆（ok 才歸零；stale/hidden/unknown
                // 不增不減）代表顯示層持續畫不出來，走
                // evalFailure 死亡恢復，不靠存活 ack 無限拖延。
                guard render == .ok else {
                    self.pendingSnapshotInfo = self.pendingSnapshotInfo
                        .filter { $0.key > ackSeq }
                    self.pendingFingerprints = self.pendingFingerprints
                        .filter { $0.key > ackSeq }
                    if render == .exception || render == .invalid {
                        self.consecutiveRenderFailureAcks += 1
                        if self.consecutiveRenderFailureAcks
                            >= Self.maxConsecutiveRenderFailureAcks {
                            self.consecutiveRenderFailureAcks = 0
                            WebDiagnostics.shared.log(
                                "連續 \(Self.maxConsecutiveRenderFailureAcks) 筆 render=\(render.rawValue) ack，走 evalFailure 恢復 gen=\(self.loadGeneration) seq=\(ackSeq)")
                            self.recoverFromDeadBridge(
                                cause: .evalFailure)
                        }
                    }
                    return
                }
                // 版面幾何退化判定（v1.44 空白修復）：
                // render=ok 但 geo 缺失/塌陷（innerH/wrap/
                // bev/actions 任一近零）= DOM 在、像素無
                // 的空白介面，不算健康——不 paint-confirm、
                // 不續綠窗、不認指紋、不回報 loaded 版號
                // （session 因此不 confirmHealthy），改走
                // loadFailed 原生備援蓋住空白。連續退化
                // 達上限走 evalFailure 死亡恢復（重載可能
                // 修復暫時性零尺寸；有界恢復後停備援，
                // 不無限假裝存活）。幾何恢復的 ok ack 在
                // 下方解除退化並還原備援/版號回報。
                guard let geo, !geo.isDegenerate else {
                    self.pendingSnapshotInfo =
                        self.pendingSnapshotInfo
                        .filter { $0.key > ackSeq }
                    self.pendingFingerprints =
                        self.pendingFingerprints
                        .filter { $0.key > ackSeq }
                    self.consecutiveDegenerateAcks += 1
                    if !self.geometryDegenerate {
                        self.geometryDegenerate = true
                        WebDiagnostics.shared.log(
                            "ack 幾何退化 gen=\(self.loadGeneration) seq=\(ackSeq) geo=\(String(describing: geo))，走 loadFailed 不確認健康")
                        self.onLoadFailed?(true)
                        if self.paintConfirmedGeneration
                            == self.loadGeneration {
                            // 已確認後才塌陷：撤回 loaded
                            // 回報，session 不得以舊 ready
                            // 證明宣稱介面健康。
                            self.onLoadedVersionChange?(nil, nil)
                        }
                    }
                    if self.consecutiveDegenerateAcks
                        >= Self.maxConsecutiveRenderFailureAcks {
                        self.consecutiveDegenerateAcks = 0
                        WebDiagnostics.shared.log(
                            "連續幾何退化 ack 達上限，走 evalFailure 恢復 gen=\(self.loadGeneration) seq=\(ackSeq)")
                        self.recoverFromDeadBridge(
                            cause: .evalFailure)
                    }
                    return
                }
                if self.geometryDegenerate {
                    // 幾何恢復：解除退化；已 paint 確認過
                    // 的世代還原備援解除+版號回報，未確認
                    // 者由下方首幀確認區塊處理。
                    self.geometryDegenerate = false
                    WebDiagnostics.shared.log(
                        "ack 幾何恢復 gen=\(self.loadGeneration) seq=\(ackSeq) innerH=\(geo.innerH) bevH=\(geo.bevH)")
                    if self.paintConfirmedGeneration
                        == self.loadGeneration {
                        self.onLoadFailed?(false)
                        self.onLoadedVersionChange?(
                            self.loadedVersion, self.loadedSource)
                    }
                }
                self.consecutiveDegenerateAcks = 0
                self.consecutiveRenderFailureAcks = 0
                if info.safetyRelevant {
                    // P0 心跳不得續綠窗：錨點未前進（同擷取幀
                    // 的心跳重送或內容變化）不動 deadline/
                    // lastAckAt，舊狀態綠窗不被延長。錨點前進
                    // （引擎新幀）才續期，deadline 為 ack 後
                    // paintAckGraceSeconds、封頂擷取後 1.2 秒
                    // + 寬限，ack 證明上屏的效力有界；寬限須
                    // 大於心跳 0.25 秒 + 雙 rAF + IPC，否則
                    // 下一心跳 ack 還在途 deadline 先到期誤殺。
                    if info.anchorUptime
                        > self.lastAckedAnchorUptime + 0.05 {
                        self.lastAckedAnchorUptime = info.anchorUptime
                        self.lastAckAt = now
                        self.paintAckDeadline = min(
                            now + Self.paintAckGraceSeconds,
                            info.anchorUptime
                                + Self.ackTimeoutSeconds
                                + Self.paintAckGraceSeconds)
                    }
                } else {
                    // 未偵測/notReady 為 fail-closed 畫面，ack
                    // 只作 paint 存活證明，可正常續期。
                    self.lastAckAt = now
                    self.paintAckDeadline = now + Self.ackTimeoutSeconds
                    self.lastAckedAnchorUptime = info.anchorUptime
                }
                self.pendingSnapshotInfo = self.pendingSnapshotInfo
                    .filter { $0.key > ackSeq }
                // 指紋只認 ok ack（非 ok 已在上方 return）。
                if let fingerprint = self.pendingFingerprints[ackSeq] {
                    self.lastAckedPayloadJSON = fingerprint
                }
                self.pendingFingerprints = self.pendingFingerprints
                    .filter { $0.key > ackSeq }
                // 首幀 paint 確認（同世代第一筆 render=ok ack）：
                // 介面真的 render 成功 + 上屏才解除備援遮罩、清
                // 恢復額度/失效標記並回報實際載入版號供健康
                // 確認。stale/invalid/exception/hidden/unknown
                // ack 已在上方 return，不解除遮罩、不確認健康。
                if self.paintConfirmedGeneration != self.loadGeneration {
                    WebDiagnostics.shared.setAck(
                        "首幀 paint-ack gen=\(self.loadGeneration) seq=\(ackSeq) innerH=\(geo.innerH) wrapH=\(geo.wrapH) bevH=\(geo.bevH) actionsH=\(geo.actionsH)")
                    self.paintConfirmedGeneration = self.loadGeneration
                    self.paintConfirmedAt = now
                    self.recoveryAttempts = 0
                    self.invalidatedLoadedVersion = nil
                    self.onLoadFailed?(false)
                    self.onLoadedVersionChange?(self.loadedVersion,
                                                self.loadedSource)
                } else if self.freezeDeathClearedGeneration
                            != self.loadGeneration,
                          now - self.paintConfirmedAt >= 60,
                          self.loadedSource == .hotUpdate,
                          let version = self.loadedVersion,
                          self.postReadyFreezeDeathCount(
                            version: version) > 0 {
                    // 同版健康 ack 持續 60 秒：先前凍結屬暫時性
                    // （卡頓/競態），清除跨啟動記錄，不讓它與
                    // 日後另一次暫時失敗累積成永久封殺。
                    self.freezeDeathClearedGeneration
                        = self.loadGeneration
                    UserDefaults.standard.removeObject(
                        forKey: Self.freezeDeathDefaultsKey)
                    WebDiagnostics.shared.log(
                        "健康運行 60s 清除凍結記錄 version=\(version)")
                }
            }
            // sheet 開/關以原生認知為真相，變更當下強制回送快照同步
            // JS，避免節流/去重讓 settingsOpen 遲到、JS 本地防打架窗
            // 過期後被舊快照把已關的 sheet 重新打開（throttle desync）。
            messageHandler.onSettingsVisibilityChange = { [weak self] _ in
                self?.pushSnapshot(force: true)
            }
            load()
            // 10Hz 快照推送（與網頁版 BEV 重繪節奏一致）；內容不變不重送，
            // 但傾角/倒數這類連續量靠 JSON 內容變化自然觸發。
            // timer 掛 .common mode：scheduledTimer 預設 .default，
            // UI tracking（捲動/手勢）期間停滯，快照中斷被 JS 誤判
            // stale、凍結偵測也跟著停擺。
            let snapshotTimer = Timer(timeInterval: 0.1, repeats: true) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // bounds 延後載入兜底：updateUIView 未
                    // 再呼叫時 timer 見尺寸非零即補載。
                    if self.loadPendingBounds {
                        self.loadIfBoundsReady()
                        if self.loadPendingBounds { return }
                    }
                    // 偵測中延後的補載：偵測停止才載新版，偵測中
                    // 絕不切換介面（見 load() 凍結邏輯）。
                    if self.loadDeferredForDetecting, !self.jsReady,
                       !HotUpdater.isDetectingActive {
                        self.loadDeferredForDetecting = false
                        self.load()
                        return
                    }
                    // P0-1 JS/paint 凍結偵測：最舊未回呼 eval 逾
                    // freezeTimeoutSeconds，或綠窗 deadline 到期
                    // 且任一 ack 存活逾 ackLivenessTimeoutSeconds
                    // 且無在途快照可等，走死亡恢復，先切原生全屏
                    // 備援遮住可能殘留的綠色畫面。deadline 到期
                    // 本身不判死：同錨點心跳 ack 持續回來（靜止
                    // 畫面，JS 已 stale 打回 fail-closed）或 ack
                    // 還在雙 rAF/IPC 途中的暫時延遲，都不是凍結，
                    // 舊寫法以 deadline/lastAckAt 1.2 秒即判死會
                    // 誤殺好包並觸發 discard 升級。逐包 eval 追蹤
                    // 不被後續推送餵飽（見 evalPending 註解）。
                    // inactive/背景豁免：JS 被系統節流/凍結不是死亡，
                    // 回前景時年齡扣除背景期間（appDidBecomeActive）。
                    if self.jsReady, self.suspendedAt == nil,
                       UIApplication.shared.applicationState == .active {
                        let now = self.nowUptime()
                        if let oldest = self.evalPending.values.min(),
                           now - oldest > Self.freezeTimeoutSeconds {
                            self.recoverFromDeadBridge(cause: .jsFreeze)
                            return
                        }
                        // 在途延後只認 deadline 前送出、尚未 ack
                        // 且送出未逾寬限的快照：deadline 後才送的
                        // 心跳不延後，JS 真凍結時在途包老化後照常
                        // 判死，不被持續推送無限餵飽。
                        let ackInFlight = self.pendingSnapshotInfo
                            .contains { seq, info in
                                seq > self.lastAckSeq
                                    && info.generation
                                        == self.loadGeneration
                                    && info.sentUptime
                                        <= self.paintAckDeadline
                                    && now - info.sentUptime
                                        < Self.paintAckGraceSeconds
                            }
                        if now > self.paintAckDeadline,
                           now - self.lastAnyAckAt
                               > Self.ackLivenessTimeoutSeconds,
                           !ackInFlight {
                            self.recoverFromDeadBridge(cause: .jsFreeze)
                            return
                        }
                    }
                    self.pushSnapshot()
                }
            }
            snapshotTimer.tolerance = 0.01
            RunLoop.main.add(snapshotTimer, forMode: .common)
            timer = snapshotTimer
            // danger 立即推送：objectWillChange 在變更前觸發，async 到下一
            // runloop 讀到的就是新 state；非 danger 直接跳過，交給 timer。
            // 已在 danger 時的更新也即時送（上限約 20Hz 合併），不等
            // 10Hz timer、不被去重/節流延遲。
            engineCancellable = engine.objectWillChange.sink { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.engine.state.level == .danger
                        else { return }
                        if self.lastSentLevel == "danger",
                           self.nowUptime() - self.lastSentAt < 0.05 {
                            return
                        }
                        self.pushSnapshot()
                    }
                }
            }
        }

        // MARK: - 生命週期（背景豁免）

        private func installLifecycleObservers() {
            guard lifecycleObservers.isEmpty else { return }
            let center = NotificationCenter.default
            lifecycleObservers = [
                center.addObserver(
                    forName: UIApplication.willResignActiveNotification,
                    object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.suspendedAt == nil else { return }
                        self.suspendedAt = self.nowUptime()
                    }
                },
                center.addObserver(
                    forName: UIApplication.didBecomeActiveNotification,
                    object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.appDidBecomeActive() }
                },
                // Dynamic Type 變更即時同步 WebUI 膠囊字級
                // (--dt-scale),不需重載頁面。--chrome-h
                // 不在此推公式值:pill 字級跟隨 DT 後實測
                // 高變化,經 ContentView onGeometryChange
                // → updateChromeHeight 注入實測值。
                center.addObserver(
                    forName: UIContentSizeCategory
                        .didChangeNotification,
                    object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.applyDynamicTypeScale()
                    }
                },
            ]
        }

        private func appDidBecomeActive() {
            guard !detached else { return }
            // suspendedAt 可能為 nil（冷啟 launch inactive 期間
            // attach，沒收到 willResignActive）：仍須重排
            // deadline/補載/同步，不可直接返回讓 ready 逾時
            // 永遠不排；且 launch inactive 期間 JS visibility
            // hidden、rAF 不跑、ready/paint 被系統壓住，這段
            // 不可計入逾時，否則一轉 active 就被 deadline
            // 立即誤殺（下方 wasSuspended == false 分支補窗）。
            let wasSuspended = suspendedAt != nil
            let delta = suspendedAt.map { max(0, nowUptime() - $0) } ?? 0
            suspendedAt = nil
            // 把 inactive/背景期間從各年齡扣除：JS 與原生同時被
            // 系統凍結，這段時間不算凍結、不算 ready 逾時。
            if delta > 0 {
                evalPending = evalPending.mapValues { $0 + delta }
                lastAckAt += delta
                lastAnyAckAt += delta
                if paintConfirmedAt > 0 { paintConfirmedAt += delta }
                if paintAckDeadline.isFinite { paintAckDeadline += delta }
                if lastAckedAnchorUptime.isFinite {
                    lastAckedAnchorUptime += delta
                }
                pendingSnapshotInfo = pendingSnapshotInfo.mapValues {
                    (sentUptime: $0.sentUptime + delta,
                     stateAgeMs: $0.stateAgeMs,
                     generation: $0.generation,
                     isHeartbeat: $0.isHeartbeat,
                     safetyRelevant: $0.safetyRelevant,
                     anchorUptime: $0.anchorUptime + delta)
                }
                if lastSentAt.isFinite { lastSentAt += delta }
                loadStartedAt += delta
                phaseDeadlineAt += delta
                hardDeadlineAt += delta
            }
            if !wasSuspended {
                // 冷啟 launch inactive 補窗（見上）：載入階段給
                // 完整階段窗、ready 未 paint 確認給完整 ack 窗。
                // 已 paint 確認的正常畫面不補窗，不延長綠窗；
                // 補窗期間畫面為 boot/備援/stale，非假綠。
                let now = nowUptime()
                if jsReady,
                   paintConfirmedGeneration != loadGeneration {
                    lastAckAt = now
                    lastAnyAckAt = now
                    paintAckDeadline = now + Self.ackTimeoutSeconds
                } else if !jsReady, loadPhase != .idle,
                          loadPhase != .ready {
                    let phaseTimeout: TimeInterval
                    switch loadPhase {
                    case .compiling:
                        phaseTimeout = Self.compileTimeoutSeconds
                    case .loading:
                        phaseTimeout = Self.commitTimeoutSeconds
                    case .committed:
                        phaseTimeout = Self.committedReadyTimeoutSeconds
                    case .finished:
                        phaseTimeout = Self.finishedReadyTimeoutSeconds
                    case .idle, .ready:
                        phaseTimeout = 0
                    }
                    phaseDeadlineAt = max(phaseDeadlineAt,
                                          now + phaseTimeout)
                    hardDeadlineAt = max(hardDeadlineAt, phaseDeadlineAt)
                }
            }
            if reloadDeferred {
                reloadDeferred = false
                if !jsReady {
                    // 背景期間延後的 discard 重試優先：未丟棄成功
                    // 前不直接 load 同一壞包。
                    if pendingDiscard != nil {
                        attemptPendingDiscardThenLoad()
                    } else {
                        load()
                    }
                    return
                }
            }
            if loadDeferredForDetecting, !jsReady,
               !HotUpdater.isDetectingActive {
                loadDeferredForDetecting = false
                load()
                return
            }
            if jsReady {
                applyDynamicTypeScale()
                // 背景期間 pill 實測變化/eval 遺失：回前景
                // 強制重注入 --chrome-h，不等下次高度變化。
                applyChromeHeight(force: true)
                pushSnapshot(force: true)   // 回前景立即同步最新狀態
            } else if loadPhase != .idle, loadPhase != .ready {
                scheduleReadyDeadline(generation: loadGeneration)
            }
        }

        func detach() {
            // 卸載時絕不靜默 discard：session 不知情下 state
            // 退 bundled、新實例載 bundled、參數仍熱更新版
            // 即 split-brain。待丟棄壞包留給新實例再次死亡
            // 恢復/session 結算/下次啟動試啟動機制處理。
            pendingDiscard = nil
            loadPendingBounds = false
            geometryDegenerate = false
            consecutiveDegenerateAcks = 0
            onLoadedVersionChange?(nil, nil)
            detached = true
            jsReady = false
            loadPhase = .idle
            loadGeneration += 1   // 在途 eval/規則編譯回呼一律失效
            currentNavigation = nil
            evalPending = [:]
            pendingFingerprints = [:]
            pendingSnapshotInfo = [:]
            paintAckDeadline = .infinity
            lastAckedAnchorUptime = -.infinity
            messageGate.invalidate()
            messageHandler.allowedRootURL = nil
            messageHandler.resetTransientState(rearmReady: true)
            recovering = false
            reloadDeferred = false
            loadDeferredForDetecting = false
            staleResolutionReloads = 0
            loadedVersion = nil
            loadedSource = nil
            loadedResolution = nil
            loadedRootURL = nil
            invalidatedLoadedVersion = nil
            suspendedAt = nil
            for observer in lifecycleObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            lifecycleObservers = []
            timer?.invalidate(); timer = nil
            engineCancellable?.cancel(); engineCancellable = nil
            readyTimeout?.cancel(); readyTimeout = nil
            reloadWork?.cancel(); reloadWork = nil
        }

        /// bounds 非零才補觸發被延後的載入（空白修復）：
        /// updateUIView（SwiftUI 版面給尺寸後）與 timer
        /// 兜底共用。webView 未掛載/bounds 仍零時不動，
        /// 備援維持顯示，不載入零高頁面假裝就緒。
        func loadIfBoundsReady(_ view: WKWebView? = nil) {
            guard loadPendingBounds, !detached else { return }
            let target = view ?? webView
            guard let target,
                  target.bounds.width > 0,
                  target.bounds.height > 0 else { return }
            loadPendingBounds = false
            WebDiagnostics.shared.log(
                "bounds 非零 \(target.bounds.size) 補載入 WebUI")
            load()
        }

        /// 原生備援「重新載入介面」：使用者手動重試才重置恢復計數，
        /// 自動路徑仍受窗口上限約束，不無限重載。手動重試亦有
        /// 2 秒最小間隔（連按不重置 rate limit 洗掉上限），且介面
        /// 已 ready 時不重載健康頁面。
        func retryIfRequested(token: Int) {
            guard token != lastRetryToken else { return }
            lastRetryToken = token
            guard !detached, !jsReady else { return }
            let now = nowUptime()
            guard now - lastManualRetryAt >= 2 else { return }
            lastManualRetryAt = now
            recoveryAttempts = 0
            recoveryTimestamps = []
            recovering = false
            reloadDeferred = false
            loadDeferredForDetecting = false
            staleResolutionReloads = 0
            reloadWork?.cancel(); reloadWork = nil
            if engine.isRunning, pendingDiscard != nil {
                // 偵測中手動重試不得 discard+退 bundled
                // （參數仍熱更新版 split）：停備援延後，
                // 停止後 timer/appDidBecomeActive 補結算。
                loadDeferredForDetecting = true
                onLoadFailed?(true)
                onLoadedVersionChange?(nil, nil)
                return
            }
            // 待丟棄壞包先重試 discard，busy 仍不重載同一壞包。
            if pendingDiscard != nil {
                attemptPendingDiscardThenLoad()
                return
            }
            // 手動重試是使用者明確意圖：清除失效標記，允許凍結
            // 重載舊版（偵測中）或載目前 active（非偵測中）。
            // 已 packFault 丟棄/本次抑制的版 resolve 不會再回傳，
            // 清除標記不會復活它。
            invalidatedLoadedVersion = nil
            load()
        }

        private var loadedRootURL: URL?

        /// resolution 根目錄三檔仍在（一般檔案、非 symlink、非空）：
        /// 偵測中凍結舊版與編譯窗口後重查用。熱更新版為已驗證
        /// 快照，bundle 版為 bundle 內建三檔。
        private func snapshotFilesExist(
            _ resolution: WebUILoader.Resolution) -> Bool {
            WebUILoader.requiredFiles.allSatisfy { name in
                let url = resolution.rootURL.appending(path: name)
                guard let values = try? url.resourceValues(
                        forKeys: [.isRegularFileKey,
                                  .isSymbolicLinkKey, .fileSizeKey])
                else { return false }
                return values.isRegularFile == true
                    && values.isSymbolicLink != true
                    && (values.fileSize ?? 0) > 0
            }
        }

        private func load() {
            // 延後 load 到 bounds 非零（空白修復）：零尺寸
            // WebView 載入時 viewport/innerHeight 為零、
            // CSS 高度鏈全塌，之後尺寸補上亦可能不重排
            // （真機全空白根源之一）。bounds 零時只記旗標
            // +切備援，等 updateUIView/timer 見非零補載；
            // ready 逾時自真正載入起算，不在此誤判死亡。
            if let webView,
               webView.bounds.width <= 0
                || webView.bounds.height <= 0 {
                loadPendingBounds = true
                onLoadFailed?(true)
                onLoadedVersionChange?(nil, nil)
                WebDiagnostics.shared.log(
                    "WebView bounds 為零，延後載入等版面尺寸")
                return
            }
            loadPendingBounds = false
            // 首次（及每次）load 一開始即切原生備援：介面尚未
            // 首幀 paint 確認前不露空白/舊頁，ready 亦不解除，
            // 只由同世代首筆 render=ok paint-ack（onAck）發 false 解除。
            onLoadFailed?(true)
            reloadWork?.cancel(); reloadWork = nil
            reloadDeferred = false
            recovering = false
            guard var resolution = WebUILoader.resolve() else {
                WebDiagnostics.shared.setCause("resolve 失敗停備援")
                WebDiagnostics.shared.setReady("未 ready（resolve 失敗）")
                readyTimeout?.cancel(); readyTimeout = nil
                loadPhase = .idle
                jsReady = false
                loadedVersion = nil
                loadedSource = nil
                loadedResolution = nil
                // P0 停止永遠可用：resolve 失敗切原生備援時保留
                // 上一頁根目錄與 gate 來源檢查（closeForRecovery
                // 只關一般訊息），舊頁 stop 仍可達 handler；
                // invalidate/清 allowedRootURL 會把停止路徑封死。
                // loadedRootURL 保留供 stop 來源比對，下次 load
                // 成功即覆寫；導航鎖仍以它為準不放行新導航。
                loadGeneration += 1
                currentNavigation = nil
                messageGate.closeForRecovery()
                messageHandler.resetTransientState(rearmReady: true)
                onLoadFailed?(true)
                onLoadedVersionChange?(nil, nil)
                return
            }
            // 待丟棄壞包（discard busy 重試中）：resolve 仍回同一
            // 版時不重載它、不宣稱已退回，停備援排 discard 重試。
            if let pending = pendingDiscard,
               resolution.source == .hotUpdate,
               resolution.version == pending.version {
                WebDiagnostics.shared.log(
                    "pendingDiscard 擋載 version=\(pending.version) 停備援")
                loadPhase = .idle
                jsReady = false
                onLoadFailed?(true)
                onLoadedVersionChange?(nil, nil)
                scheduleDiscardRetry()
                return
            }
            // 偵測中凍結目前生效 UI 版：pending 暫存不在 state，
            // resolve 本來就載不到它（loader 偵測閘門擋切槽）；
            // 但已切槽未載入的新版會被 resolve 回傳，自動恢復
            // 重載若直接載它就是偵測中換介面。此處凍結舊版
            // 快照重載；舊版已失效（discard/抑制/版號不符）且
            // 新版不可切時停原生備援，等偵測停止補載。唯一放行
            // 的切換是舊熱更新版已丟棄後退 bundled（必要備援，
            // 不是 pending 新版）。
            var frozenForDetecting = false
            // 不只信 isDetectingActive：isRunning onChange 排程
            // 窗口內閘門可能未更新，直接查 engine 與 appState。
            if HotUpdater.isDetectingActive || engine.isRunning
                || UIApplication.shared.applicationState
                    == .background {
                let pendingVersion = HotUpdater.hasPendingStagedInstall
                    ? HotUpdater.pendingStagedVersion() : nil
                let wouldSwitch = resolution.version != loadedVersion
                    || resolution.source != loadedSource
                let isPendingVersion = pendingVersion != nil
                    && resolution.version == pendingVersion
                    && resolution.version != loadedVersion
                if wouldSwitch || isPendingVersion {
                    if let previous = loadedResolution,
                       invalidatedLoadedVersion != previous.version,
                       snapshotFilesExist(previous),
                       // 凍結選版同 stillValid 標準（15c）：
                       // 熱更新快照內容雜湊不符即不可凍結，
                       // 不先選入再等編譯窗口後 stale 迴圈；
                       // bundled 該檢查回 true。
                       WebUILoader.frozenResolutionContentsValid(
                           previous) {
                        resolution = previous
                        frozenForDetecting = true
                    } else if resolution.source == .bundled,
                              engine.hotParameterVersion == nil
                                || !engine.isRunning,
                              invalidatedLoadedVersion != nil
                                || loadedResolution.map(
                                    { !snapshotFilesExist($0)
                                        || !WebUILoader
                                            .frozenResolutionContentsValid($0)
                                    }) == true {
                        // 退 bundled 放行：參數已是殼預設（成對）
                        // 或未偵測（回前景/停止後 session 同步
                        // 參數、啟動閘門擋 split 偵測）。偵測中
                        // 參數仍熱更新版時不載 bundled 造成
                        // split，停原生備援等停止後補載成對。
                    } else if loadedResolution == nil,
                              !isPendingVersion,
                              !engine.isRunning,
                              UIApplication.shared.applicationState
                                != .background {
                        // 首次載入無舊版可凍結且未偵測/非背景：
                        // 載目前 active 版（pending 暫存不在
                        // state，不會被載到；參數由 session
                        // 消費成對，成對前啟動閘門擋偵測）。
                        // 偵測中/背景首次載入（reloadToken 重建
                        // 新實例）若版號與參數不一致走下方延後，
                        // 不先載新版造成 split。
                    } else if loadedResolution == nil,
                              !isPendingVersion,
                              (resolution.source == .bundled
                                && engine.hotParameterVersion == nil)
                                || (resolution.source == .hotUpdate
                                    && resolution.version
                                        == engine.hotParameterVersion) {
                        // 首次載入且與參數已成對：偵測中/背景
                        // 重建亦可載同版，不切版。
                    } else {
                        loadDeferredForDetecting = true
                        loadPhase = .idle
                        jsReady = false
                        messageGate.closeForRecovery()
                        onLoadFailed?(true)
                        onLoadedVersionChange?(nil, nil)
                        return
                    }
                }
            }
            loadDeferredForDetecting = false
            // 重載開始即作廢舊 ready：新世代 ready 前 session
            // 不得以舊版 ready 確認健康/宣稱成對。
            onLoadedVersionChange?(nil, nil)
            loadedResolution = resolution
            loadedVersion = resolution.version
            loadedSource = resolution.source
            loadedRootURL = resolution.rootURL.standardizedFileURL
            WebDiagnostics.shared.setDocumentURL(
                resolution.indexURL.absoluteString)
            WebDiagnostics.shared.log(
                "load version=\(resolution.version) source=\(resolution.source) root=\(resolution.rootURL.absoluteString)")
            WebDiagnostics.shared.setReady("載入中（未 ready）")
            WebDiagnostics.shared.setAck("等待首幀 ack")
            jsReady = false
            lastPayloadJSON = ""
            lastAckedPayloadJSON = ""
            pendingFingerprints = [:]
            lastSentLevel = nil
            lastSentSettingsOpen = nil
            lastSentIsRunning = nil
            evalPending = [:]
            evalFailures = 0
            consecutiveRenderFailureAcks = 0
            consecutiveDegenerateAcks = 0
            geometryDegenerate = false
            pendingSnapshotInfo = [:]
            lastAckSeq = seq
            lastAckAt = nowUptime()
            lastAnyAckAt = lastAckAt
            paintAckDeadline = lastAckAt + Self.ackTimeoutSeconds
            lastAckedAnchorUptime = -.infinity
            messageHandler.resetTransientState(rearmReady: true)
            // handler/gate 來源檢查與導航鎖共用同一根目錄，載入前先設定。
            messageHandler.allowedRootURL = loadedRootURL
            loadGeneration += 1
            currentNavigation = nil   // loadFileURL 回傳時再綁新導航
            let generation = loadGeneration
            // gate 綁世代：commit 前只放行 stop，舊頁訊息不進新世代。
            if let loadedRootURL {
                messageGate.beginGeneration(generation, root: loadedRootURL)
            }
            // 分段 ready 計時自載入開始（含規則編譯）：編譯永不回呼、
            // 導航不 commit、bridge.js 不 ready 各有階段逾時，總上限
            // 6 秒；等待期間 boot/備援誠實顯示，不假綠。
            loadPhase = .compiling
            loadStartedAt = nowUptime()
            hardDeadlineAt = loadStartedAt + Self.readyHardTimeoutSeconds
            phaseDeadlineAt = min(loadStartedAt + Self.compileTimeoutSeconds,
                                  hardDeadlineAt)
            scheduleReadyDeadline(generation: generation)
            // P0-4 原生封鎖子資源：先編譯 content rule list（封鎖一切、
            // 只放行根目錄三檔）才載入；編譯失敗 fail-closed 切備援，
            // 不靠頁面自帶 CSP（熱更新包可改掉 CSP）。
            let resolutionToLoad = resolution
            installContentRules(root: resolutionToLoad.rootURL,
                                generation: generation) { [weak self] ok in
                guard let self, !self.detached,
                      self.loadGeneration == generation else { return }
                guard ok, let webView = self.webView else {
                    // 規則編譯失敗是殼端原因（shellSide，不封殺
                    // 好包），走有界恢復退避重試後停備援。
                    self.recoverFromDeadBridge(cause: .contentRuleFailure)
                    return
                }
                // content-rule 非同步編譯窗口後、實際載入前重查：
                // state 已變（discard/切槽/抑制/快照消失）就不載
                // 過期 resolution，重新 resolve（有界次數，超限
                // 停備援等手動重試）。偵測中凍結版刻意不對應目前
                // state，改重查快照三檔仍在、未失效，且熱更新版
                // 內容雜湊仍與驗證時相符（15c：只查存在會放行
                // 被換檔快照；bundled 無 fileHashes，該檢查在
                // loader 內回 true，存在性由此處把關）；偵測已
                // 停止則重新 resolve 載目前 active 版，不再凍結。
                let stillValid = frozenForDetecting
                    ? ((HotUpdater.isDetectingActive
                        || self.engine.isRunning)
                        && self.snapshotFilesExist(resolutionToLoad)
                        && WebUILoader.frozenResolutionContentsValid(
                            resolutionToLoad)
                        && self.invalidatedLoadedVersion
                            != resolutionToLoad.version)
                    : WebUILoader.isResolutionStillCurrent(
                        resolutionToLoad)
                guard stillValid else {
                    guard self.staleResolutionReloads < 2 else {
                        WebDiagnostics.shared.setCause(
                            "stale resolution 重試超限停備援")
                        self.loadPhase = .idle
                        self.jsReady = false
                        self.readyTimeout?.cancel()
                        self.readyTimeout = nil
                        self.onLoadFailed?(true)
                        self.onLoadedVersionChange?(nil, nil)
                        return
                    }
                    self.staleResolutionReloads += 1
                    self.load()
                    return
                }
                self.staleResolutionReloads = 0
                self.loadPhase = .loading
                self.phaseDeadlineAt = min(
                    self.nowUptime() + Self.commitTimeoutSeconds,
                    self.hardDeadlineAt)
                self.scheduleReadyDeadline(generation: generation)
                WebDiagnostics.shared.log(
                    "loadFileURL \(resolutionToLoad.indexURL.absoluteString)")
                // 綁定本世代導航物件身分（A4）：後續 didCommit/
                // didFinish/didFail 只認此物件。回傳 nil 時由
                // didStartProvisionalNavigation 綁定。
                self.currentNavigation = webView.loadFileURL(
                    resolutionToLoad.indexURL,
                    allowingReadAccessTo: resolutionToLoad.rootURL)
            }
        }

        /// 依目前階段 deadline 排 ready 逾時檢查。到期時若在
        /// inactive/背景（suspendedAt 非 nil）不誤判死亡，
        /// appDidBecomeActive 扣除背景期間後重排。
        private func scheduleReadyDeadline(generation: Int) {
            // didCommit/didFinish 觸發 gate flush ready 後，呼叫端
            // 仍會走到這裡：已 ready 不再排逾時。
            guard !jsReady, loadPhase != .ready, loadPhase != .idle
            else { return }
            readyTimeout?.cancel()
            let phase = loadPhase
            let delay = max(0, min(phaseDeadlineAt, hardDeadlineAt)
                            - nowUptime())
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.detached,
                          self.loadGeneration == generation,
                          self.loadPhase == phase,
                          !self.jsReady,
                          self.suspendedAt == nil,
                          UIApplication.shared.applicationState == .active
                    else { return }
                    // 子資源探針：分辨 bridge.js 被擋/未載入與 JS 自身壞。
                    let probeGen = generation
                    self.webView?.evaluateJavaScript(
                        "typeof window.PedestrianUI+'|'+document.readyState+'|css='+document.styleSheets.length+'|res='+performance.getEntriesByType('resource').map(r=>r.name.split('/').pop()+':'+Math.round(r.transferSize)).join(',')+'|gen='+window.__pedestrianLoadGeneration+'|'+location.href"
                    ) { result, error in
                        MainActor.assumeIsolated {
                            WebDiagnostics.shared.log(
                                "readyTimeout probe gen=\(probeGen) result=\(String(describing: result)) error=\(String(describing: error))")
                        }
                    }
                    self.recoverFromDeadBridge(cause: .readyTimeout)
                }
            }
            readyTimeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay,
                                          execute: work)
        }

        /// 編譯並掛上子資源封鎖規則：block 全部，僅 ignore-previous
        /// 放行根目錄下 index.html/style.css/bridge.js（恰好三檔）。
        /// allow regex 同時涵蓋 standardized 與 resolvingSymlinks
        /// 兩種根路徑寫法（/var vs /private/var）：只放行字面寫法時
        /// WebKit 正規化後的 style.css/bridge.js 請求會被自己擋下。
        /// cache 綁 controller 身分 + 規則內容 SHA-256 identifier：
        /// 同 controller 同規則才沿用，controller 重建必重掛。
        ///
        /// P0 真機介面永遠未就緒根源：WebKit content blocker 的
        /// url-filter regex 是 JS regex 的嚴格子集，不支援
        /// alternation「|」（也不支援 {n,m}、\d 類跳脫）。
        /// 舊寫法把三檔合併成 (index\.html|style\.css|bridge\.js)
        /// 單條規則，compileContentRuleList 必失敗 ->
        /// contentRuleFailure -> 從未 loadFileURL -> 恢復迴圈
        /// 停原生備援（bundled 亦然）。改每檔一條 ignore 規則；
        /// 跳脫只跳 content-blocker 支援的 meta 字元，不用
        /// NSRegularExpression.escapedPattern（會產出 \/ \- 等
        /// ICU 寫法，不在子集保證內）。
        private func installContentRules(root: URL, generation: Int,
                                         completion: @escaping @MainActor (Bool) -> Void) {
            guard let webView else { completion(false); return }
            let controller = webView.configuration.userContentController
            // A5 綁定實際 root：舊 ^file://.*/檔名$ 不綁目錄，
            // sibling 槽/快照目錄的同名三檔亦放行，可混載另一槽
            // 的 bridge.js/style.css。改每檔綁完整 root 路徑
            // （root 後必接 /檔名$，root 為前綴的 sibling 目錄
            // 亦不符）。但不重蹈單一 exact-match 擋死真機：
            // content blocker 對 canonical URL 比對（ASCII、
            // percent-encoded），root 拼法可能與字面路徑不同，
            // 故同一 root 枚舉全部 canonical 變體、每變體一條
            // 規則（regex 子集無 alternation）：
            // - standardized 與 resolvingSymlinks 兩種路徑；
            // - /var、/tmp、/etc 與 /private 前綴互換（WebKit
            //   正規化方向不保證與 loader 給的寫法一致）；
            // - percent-encode 寬式（sub-delims 保留字面）與
            //   嚴式（僅 unreserved 與 / 保留字面，其餘逐
            //   UTF-8 byte 編碼，hex 字母以 [Aa] 容忍大小寫），
            //   如 Application Support 的空格必為 %20；
            // - 純 ASCII 時另加原文式（空格等未編碼寫法），
            //   非 ASCII 原文會讓整份規則編譯失敗故不產出。
            guard root.isFileURL, !root.path.isEmpty else {
                completion(false); return
            }
            var rootPaths: [String] = []
            func addRootPath(_ rawPath: String) {
                var path = rawPath
                while path.count > 1 && path.hasSuffix("/") {
                    path.removeLast()
                }
                if path == "/" { path = "" }
                if !rootPaths.contains(path) { rootPaths.append(path) }
            }
            func addRootPathWithPrivateVariant(_ path: String) {
                addRootPath(path)
                for name in ["var", "tmp", "etc"] {
                    if path == "/private/\(name)"
                        || path.hasPrefix("/private/\(name)/") {
                        addRootPath(
                            String(path.dropFirst("/private".count)))
                    } else if path == "/\(name)"
                        || path.hasPrefix("/\(name)/") {
                        addRootPath("/private" + path)
                    }
                }
            }
            addRootPathWithPrivateVariant(
                root.standardizedFileURL.path)
            addRootPathWithPrivateVariant(
                root.resolvingSymlinksInPath().standardizedFileURL.path)
            // 只跳 content-blocker 子集支援的 meta 字元（同上方
            // 說明，不用 NSRegularExpression.escapedPattern）。
            func escapedLiteral(_ character: Character) -> String {
                "\\.+?$*^{}()[]|".contains(character)
                    ? "\\\(character)" : String(character)
            }
            func hexDigitFragment(_ nibble: UInt8) -> String {
                let upper = Array("0123456789ABCDEF")[Int(nibble)]
                return upper.isLetter
                    ? "[\(upper.lowercased())\(upper)]" : String(upper)
            }
            func percentFragment(_ byte: UInt8) -> String {
                "%" + hexDigitFragment(byte >> 4)
                    + hexDigitFragment(byte & 0x0F)
            }
            func canonicalFragment(_ path: String,
                                   encodeSubDelims: Bool) -> String {
                var fragment = ""
                for byte in path.utf8 {
                    let character = Character(UnicodeScalar(byte))
                    let isAlphanumeric =
                        (byte >= 48 && byte <= 57)
                        || (byte >= 65 && byte <= 90)
                        || (byte >= 97 && byte <= 122)
                    if isAlphanumeric
                        || "-._~/".contains(character) {
                        fragment += escapedLiteral(character)
                    } else if !encodeSubDelims
                        && "!$&'()*+,;=:@".contains(character) {
                        fragment += escapedLiteral(character)
                    } else {
                        fragment += percentFragment(byte)
                    }
                }
                return fragment
            }
            func rawFragment(_ path: String) -> String? {
                guard path.utf8.allSatisfy(
                    { $0 >= 0x20 && $0 <= 0x7E }) else { return nil }
                var fragment = ""
                for byte in path.utf8 {
                    fragment += escapedLiteral(
                        Character(UnicodeScalar(byte)))
                }
                return fragment
            }
            var rootFragments: [String] = []
            for path in rootPaths {
                for fragment in [
                    canonicalFragment(path, encodeSubDelims: false),
                    canonicalFragment(path, encodeSubDelims: true),
                    rawFragment(path),
                ].compactMap({ $0 })
                where !rootFragments.contains(fragment) {
                    rootFragments.append(fragment)
                }
            }
            // rootURL 字面 absoluteString 形式亦列為變體：
            // Foundation 對 sub-delims 的 percent-encode 取捨
            // 可能寬/嚴兩式皆不符（部分編碼、部分字面），
            // document URL 與相對子資源正是沿此字面形式解析，
            // 缺此變體時自家規則會擋下自家三檔。僅 ASCII
            // 可見字元才產出（非 ASCII 進規則會整份編譯失敗；
            // absoluteString 本應已 percent-encode）。
            if root.absoluteString.hasPrefix("file://") {
                var remainder = String(
                    root.absoluteString.dropFirst("file://".count))
                while remainder.count > 1 && remainder.hasSuffix("/") {
                    remainder.removeLast()
                }
                if remainder == "/" { remainder = "" }
                if remainder.utf8.allSatisfy(
                    { $0 >= 0x21 && $0 <= 0x7E }) {
                    var fragment = ""
                    for character in remainder {
                        fragment += escapedLiteral(character)
                    }
                    if !rootFragments.contains(fragment) {
                        rootFragments.append(fragment)
                    }
                }
            }
            var ruleObjects: [[String: Any]] = [
                ["trigger": ["url-filter": ".*"],
                 "action": ["type": "block"]],
            ]
            var allowPatternsByFile: [String: [String]] = [:]
            for fileName in ["index.html", "style.css", "bridge.js"] {
                let escaped = fileName.replacingOccurrences(
                    of: ".", with: "\\.")
                for fragment in rootFragments {
                    let pattern = "^file://\(fragment)/\(escaped)$"
                    allowPatternsByFile[fileName, default: []]
                        .append(pattern)
                    ruleObjects.append(
                        ["trigger": ["url-filter": pattern,
                                     "url-filter-is-case-sensitive": true]
                            as [String: Any],
                         "action": ["type": "ignore-previous-rules"]])
                }
            }
            // query/fragment 後綴繞過檔名白名單（version.json?x=/bridge.js）
            // 一律再擋：三檔正常引用無 query/fragment。
            for suffix in [".*\\?.*", ".*#.*"] {
                ruleObjects.append(
                    ["trigger": ["url-filter": suffix],
                     "action": ["type": "block"]])
            }
            WebDiagnostics.shared.log(
                "contentRule patterns=\(rootFragments.count * 3)x ^file://<root變體>/檔名$ 綁 root（含 /private 與 percent 變體）+ block query/fragment root=\(root.absoluteString)")
            // 實際 fragments 逐條記（log 單行截 400 字，合併
            // 一行會被截掉後段變體，真機回報看不到全貌）。
            for (index, fragment) in rootFragments.enumerated() {
                WebDiagnostics.shared.log(
                    "contentRule fragment[\(index)]=\(fragment)")
            }
            // 載入前 runtime 自檢（15b）：產出的 allow pattern
            // 至少一條須全字串命中 rootURL 三檔的 literal
            // absoluteString。pattern 產製/跳脫若有 bug，自家
            // 規則會擋下自家 bridge.js/style.css，舊路徑要等
            // readyTimeout 才以 transient 誤判包的問題；自檢
            // 不符在此即 completion(false)，呼叫端走
            // contentRuleFailure（shellSide，不封殺好包），
            // 且不 loadFileURL、不等逾時。NSRegularExpression
            // 只作本機比對工具，pattern 本身仍限 content
            // blocker 子集（見上）；單條 pattern 在 ICU 無法
            // 編譯視為不命中，不掩蓋其他變體的命中。
            let selfCheckFailedFile =
                ["index.html", "style.css", "bridge.js"].first {
                    fileName in
                    let urlString = root.appending(path: fileName)
                        .absoluteString
                    let fullRange = NSRange(
                        urlString.startIndex..., in: urlString)
                    return !(allowPatternsByFile[fileName] ?? [])
                        .contains { pattern in
                            guard let regex = try? NSRegularExpression(
                                    pattern: pattern)
                            else { return false }
                            return regex.firstMatch(
                                in: urlString, range: fullRange)?.range
                                == fullRange
                        }
                }
            if let selfCheckFailedFile {
                WebDiagnostics.shared.setContentRuleError(
                    "runtime self-check 失敗 file=\(selfCheckFailedFile) url=\(root.appending(path: selfCheckFailedFile).absoluteString) 無 allow pattern 命中")
                completion(false)
                return
            }
            WebDiagnostics.shared.log(
                "contentRule runtime self-check 通過 root=\(root.absoluteString)")
            // JSONSerialization 產生規則字串，不手寫跳脫（反斜線/
            // 引號跳脫錯誤會讓編譯必失敗、介面永遠進備援）。
            guard let rulesData = try? JSONSerialization.data(
                    withJSONObject: ruleObjects),
                  let rules = String(data: rulesData, encoding: .utf8)
            else { completion(false); return }
            // identifier 綁規則內容 hash：規則變了 identifier 必變，
            // 不會沿用 store 裡舊規則；同內容跨啟動穩定不累積。
            let digest = SHA256.hash(data: rulesData)
                .map { String(format: "%02x", $0) }.joined()
            let identifier = "pedestrian-webui-" + String(digest.prefix(32))
            if ruleListController === controller,
               ruleListIdentifier == identifier {
                WebDiagnostics.shared.setContentRuleError(
                    "無（cache hit）")
                completion(true)
                return
            }
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: identifier, encodedContentRuleList: rules)
            { [weak self, weak controller] ruleList, compileError in
                MainActor.assumeIsolated {
                    guard let self, !self.detached else { return }
                    let isCurrentGeneration =
                        self.loadGeneration == generation
                    if ruleList == nil, isCurrentGeneration {
                        let ns = compileError as NSError?
                        WebDiagnostics.shared.setContentRuleError(
                            ns.map { "\($0.domain) code=\($0.code) \($0.localizedDescription)" }
                                ?? "ruleList=nil 無 error")
                    }
                    guard let ruleList, let controller,
                          self.webView?.configuration
                            .userContentController === controller
                    else {
                        // 過期世代的失敗不打擾新世代載入。
                        if isCurrentGeneration { completion(false) }
                        return
                    }
                    // 過期世代編譯完成不得換現行 controller
                    // 規則、也不得寫 cache：新世代可能已掛上
                    // 不同根目錄的規則，舊回呼 removeAll+add
                    // 會把現行封鎖換成舊根目錄（放行錯檔/擋
                    // 現行三檔）。過期者直接丟棄、不呼叫
                    // completion；現行世代自己的 install 負責
                    // 掛規則，導航前必經該步。
                    guard isCurrentGeneration else {
                        WebDiagnostics.shared.log(
                            "contentRule 過期世代回呼丟棄 gen=\(generation)")
                        return
                    }
                    if let compileError {
                        let ns = compileError as NSError
                        WebDiagnostics.shared.setContentRuleError(
                            "\(ns.domain) code=\(ns.code) \(ns.localizedDescription)")
                    }
                    controller.removeAllContentRuleLists()
                    controller.add(ruleList)
                    WebDiagnostics.shared.setContentRuleError(
                        "無（編譯成功已掛載）")
                    self.ruleListController = controller
                    self.ruleListIdentifier = identifier
                    completion(true)
                }
            }
        }

        /// bridge 死亡統一恢復：導航失敗 / ready timeout /
        /// WebContent 終止 / JS 凍結 / eval 連續失敗 / content
        /// rule 編譯失敗共用。熱更新版先以實際載入版號 discard
        /// （reason 分級，見 discardReason(for:version:)）退
        /// bundled；DiscardOutcome 誠實處理——busy 不宣稱退回、
        /// 不重載同一壞包（退避重試 discard），versionMismatch
        /// 絕不丟棄已切換的新版。bundled 死亡則有限次退避重載，
        /// 仍不 ready 就停原生全屏備援（fail-closed，不無限
        /// 轉圈/重載迴圈；60 秒窗內恢復次數另有上限，ready
        /// 不清零；手動重試亦有最小間隔，不洗掉 rate limit）。
        /// 恢復期間只停顯示層推送，原生警告聲音/震動不受影響；
        /// gate 關閉新世代訊息但 stop 仍放行，使用者可停。
        private func recoverFromDeadBridge(cause: DeadBridgeCause) {
            guard !detached else {
                WebDiagnostics.shared.log(
                    "recover 忽略（detached）cause=\(cause.rawValue)")
                return
            }
            guard !recovering else {
                WebDiagnostics.shared.log(
                    "recover 重複忽略 cause=\(cause.rawValue)")
                onLoadFailed?(true)
                return
            }
            WebDiagnostics.shared.setCause(
                "\(cause.rawValue) phase=\(loadPhase) gen=\(loadGeneration) url=\(webView?.url?.absoluteString ?? "nil")")
            WebDiagnostics.shared.log(
                "死亡前 ready=\(WebDiagnostics.shared.readyState) ack=\(WebDiagnostics.shared.ackState)")
            recovering = true
            jsReady = false
            loadPhase = .idle
            loadGeneration += 1   // 在途 eval 回呼失效，不誤清新頁面狀態
            currentNavigation = nil   // 死導航遲到 didFail 不再觸發恢復
            messageGate.closeForRecovery()
            evalPending = [:]
            pendingFingerprints = [:]
            pendingSnapshotInfo = [:]
            paintAckDeadline = .infinity
            lastAckedAnchorUptime = -.infinity
            evalFailures = 0
            consecutiveRenderFailureAcks = 0
            messageHandler.resetTransientState(rearmReady: true)
            // 重載期間畫面凍結在最後一幀（可能殘留綠色 clear）：先切
            // 原生全屏備援（即時 bannerText），ready 成功後清除。
            onLoadFailed?(true)
            onLoadedVersionChange?(nil, nil)
            readyTimeout?.cancel(); readyTimeout = nil
            lastPayloadJSON = ""
            lastAckedPayloadJSON = ""
            lastSentLevel = nil
            lastSentSettingsOpen = nil
            lastSentIsRunning = nil
            let now = nowUptime()
            recoveryTimestamps = recoveryTimestamps.filter { now - $0 < 60 }
            recoveryTimestamps.append(now)
            if loadedSource == .hotUpdate, let deadVersion = loadedVersion {
                let graded = discardReason(for: cause, version: deadVersion)
                if engine.isRunning {
                    // 偵測中不直接 discard（8）：discard 退
                    // bundled 介面而參數仍熱更新版即 split，
                    // 與 scheduleDiscardRetry/
                    // attemptPendingDiscardThenLoad 同規則——
                    // 記 pendingDiscard + 延後補載、停原生
                    // 備援（上方已切）後 return，停止偵測後
                    // timer/appDidBecomeActive 補載時經 load()
                    // 的 pendingDiscard 擋載走 discard 結算，
                    // 再載成對版。invalidated 同步標記，延後
                    // 期間任何 load() 不得把死版當凍結版復活。
                    pendingDiscard = (version: deadVersion,
                                      reason: graded.reason,
                                      recordFreezeDeath:
                                        graded.recordFreezeDeath)
                    invalidatedLoadedVersion = deadVersion
                    loadDeferredForDetecting = true
                    onLoadFailed?(true)
                    onLoadedVersionChange?(nil, nil)
                    WebDiagnostics.shared.log(
                        "偵測中死亡延後 discard version=\(deadVersion) cause=\(cause.rawValue) 停備援待停止後結算")
                    return
                }
                let outcome = WebUILoader.discardHotUpdate(
                    expectedVersion: deadVersion, reason: graded.reason)
                switch outcome {
                case .discarded, .cleanupFailed:
                    // cleanupFailed 時狀態/抑制已生效、殘留檔案
                    // 不會被重新採用，退 bundled 成立（不宣稱
                    // 清理成功，介面無此文案）。
                    if graded.recordFreezeDeath {
                        recordPostReadyFreezeDeath(version: deadVersion)
                    }
                    invalidatedLoadedVersion = deadVersion
                    pendingDiscard = nil
                    ruleListController = nil   // 根目錄將改變，規則重編
                    ruleListIdentifier = nil
                    recoveryAttempts = 0   // 新版（bundled）重新計有界重試
                    load()
                case .alreadyBundled:
                    invalidatedLoadedVersion = deadVersion
                    pendingDiscard = nil
                    ruleListController = nil
                    ruleListIdentifier = nil
                    recoveryAttempts = 0
                    load()
                case .versionMismatch:
                    // 目前 active 已是別版（新裝/rollback）：絕不
                    // 丟棄它。load() 依偵測凍結決定載新版或停
                    // 備援等偵測停止，偵測中不切換。
                    invalidatedLoadedVersion = deadVersion
                    pendingDiscard = nil
                    ruleListController = nil
                    ruleListIdentifier = nil
                    recoveryAttempts = 0
                    load()
                case .busy:
                    // 安裝/rollback 進行中：未丟棄、未退回，不
                    // 重載同一壞包，停備援退避重試 discard。
                    pendingDiscard = (version: deadVersion,
                                      reason: graded.reason,
                                      recordFreezeDeath:
                                        graded.recordFreezeDeath)
                    scheduleDiscardRetry()
                }
                return
            }
            guard recoveryAttempts < Self.maxRecoveryAttempts,
                  recoveryTimestamps.count <= Self.maxRecoveriesPerMinute
            else {
                WebDiagnostics.shared.log(
                    "恢復額度耗盡停備援 attempts=\(recoveryAttempts)")
                onLoadFailed?(true)   // 停在原生備援，等使用者按重新載入
                return
            }
            recoveryAttempts += 1
            // 小退避（0.5s/1s）避免 WebContent 連續崩潰時重載迴圈
            // 燒 CPU；配合 6 秒分段逾時，首載全失敗有界停備援
            // （備援遮罩在第一次恢復即已顯示，非等到最後）。
            reloadWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.detached, !self.jsReady
                    else { return }
                    // 背景到期不載入（JS 會被凍結誤判 ready 逾時），
                    // 回前景由 appDidBecomeActive 補載。
                    guard self.suspendedAt == nil,
                          UIApplication.shared.applicationState == .active
                    else { self.reloadDeferred = true; return }
                    self.load()
                }
            }
            reloadWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.5 * Double(recoveryAttempts),
                execute: work)
        }

        /// discard reason 分級（只有 packFault 永久封殺）：
        /// - contentRuleFailure：殼端規則編譯失敗，shellSide。
        /// - evalFailure：ready 後 render 連續 throw/缺失，包的
        ///   JS 本身壞，packFault。
        /// - jsFreeze：ready 後凍結，前三次 transient（本次抑制
        ///   退 bundled）並記錄；同版 7 天內第四次凍結才
        ///   packFault。第二次（乃至第三次）暫時性失敗（卡頓/
        ///   ack 競態/系統壓力）不永久封殺已確認健康的好包，
        ///   健康運行 60 秒另清除記錄（見 onAck）；每啟動必凍
        ///   的壞包仍在第四次被封殺，不無限重來。
        /// - readyTimeout/navigationFailure/webContentTerminated：
        ///   transient（冷啟逾時/暫時 IO/記憶體壓力不得封殺
        ///   好包）；未 ready 的重複失敗由試啟動機制
        ///   （beginLaunchTrialCheck，3 次耗盡回退+冷卻）有界
        ///   處理。殘留：ready 後 WebContent 反覆終止只每次
        ///   本次退 bundled，不永久封殺（記憶體壓力與 JS 崩潰
        ///   無法區分，寧可每啟動退一次也不誤殺）。
        private func discardReason(for cause: DeadBridgeCause,
                                   version: String)
            -> (reason: WebUILoader.DiscardReason,
                recordFreezeDeath: Bool) {
            switch cause {
            case .contentRuleFailure:
                return (.shellSide, false)
            case .evalFailure:
                return (.packFault, false)
            case .jsFreeze:
                return postReadyFreezeDeathCount(version: version) >= 3
                    ? (.packFault, false) : (.transient, true)
            case .readyTimeout, .navigationFailure,
                 .webContentTerminated:
                return (.transient, false)
            }
        }

        // ready 後凍結死亡的跨啟動記錄（單一版號，7 天過期，
        // 只累積聚集的失敗；健康運行 60 秒亦清除，見 onAck）：
        // 格式 "version|count|epoch"。只供 jsFreeze 分級升級，
        // 不作其他判定；版號不同即視為無記錄。
        private static let freezeDeathDefaultsKey =
            "webBridge.postReadyFreezeDeath.v1"

        private func postReadyFreezeDeathCount(version: String) -> Int {
            guard let raw = UserDefaults.standard.string(
                    forKey: Self.freezeDeathDefaultsKey)
            else { return 0 }
            let parts = raw.split(separator: "|")
            guard parts.count == 3, String(parts[0]) == version,
                  let count = Int(parts[1]),
                  let epoch = Double(parts[2]),
                  Date().timeIntervalSince1970 - epoch < 7 * 24 * 3600
            else { return 0 }
            return count
        }

        private func recordPostReadyFreezeDeath(version: String) {
            let count = postReadyFreezeDeathCount(version: version) + 1
            UserDefaults.standard.set(
                "\(version)|\(count)|\(Int(Date().timeIntervalSince1970))",
                forKey: Self.freezeDeathDefaultsKey)
        }

        /// discard busy 退避重試（有界：maxRecoveryAttempts +
        /// 60 秒窗上限；耗盡停備援，pendingDiscard 保留供手動
        /// 重試/回前景再試，不無限重載同一壞包）。
        private func scheduleDiscardRetry() {
            guard pendingDiscard != nil, !detached, !jsReady else { return }
            if engine.isRunning {
                // 偵測中不 discard/不吃重試額度：延後到停止後
                // timer 補載時再走 discard 結算。
                loadDeferredForDetecting = true
                return
            }
            let now = nowUptime()
            recoveryTimestamps = recoveryTimestamps.filter { now - $0 < 60 }
            guard recoveryAttempts < Self.maxRecoveryAttempts,
                  recoveryTimestamps.count <= Self.maxRecoveriesPerMinute
            else {
                onLoadFailed?(true)
                return
            }
            recoveryAttempts += 1
            reloadWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.detached, !self.jsReady,
                          self.pendingDiscard != nil else { return }
                    guard self.suspendedAt == nil,
                          UIApplication.shared.applicationState == .active
                    else { self.reloadDeferred = true; return }
                    self.attemptPendingDiscardThenLoad()
                }
            }
            reloadWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.5 * Double(recoveryAttempts),
                execute: work)
        }

        /// 重試待丟棄壞包的 discard，成功/版號不符才 load；
        /// 仍 busy 則再排退避（有界），不載同一壞包。
        private func attemptPendingDiscardThenLoad() {
            guard let pending = pendingDiscard else {
                load()
                return
            }
            if engine.isRunning {
                // 偵測中不 discard+退 bundled（參數仍舊版
                // split）：停備援延後，停止後補結算載成對版。
                loadDeferredForDetecting = true
                onLoadFailed?(true)
                onLoadedVersionChange?(nil, nil)
                return
            }
            let outcome = WebUILoader.discardHotUpdate(
                expectedVersion: pending.version, reason: pending.reason)
            switch outcome {
            case .discarded, .cleanupFailed:
                if pending.recordFreezeDeath {
                    recordPostReadyFreezeDeath(version: pending.version)
                }
                invalidatedLoadedVersion = pending.version
                pendingDiscard = nil
                ruleListController = nil
                ruleListIdentifier = nil
                recoveryAttempts = 0
                load()
            case .alreadyBundled, .versionMismatch:
                invalidatedLoadedVersion = pending.version
                pendingDiscard = nil
                ruleListController = nil
                ruleListIdentifier = nil
                recoveryAttempts = 0
                load()
            case .busy:
                onLoadFailed?(true)
                scheduleDiscardRetry()
            }
        }

        /// 節流推送：一般快照最密 12.5Hz（timer 10Hz 為主節奏）且
        /// 已 ack 內容不變不重送（0.25 秒心跳除外，心跳帶重算的
        /// stateAgeMs 讓 JS 判 stale；同擷取錨點的心跳 ack 不
        /// 續綠窗期限但維持存活，見 onAck）。danger、settingsOpen/
        /// isRunning 轉換與 force（ready/設定變更/回前景）繞過節流
        /// 立即送；已送未 ack 的相同內容只等 in-flight 寬限就重送，
        /// 不樂觀假設送達而延遲 danger。
        private func pushSnapshot(force: Bool = false) {
            guard jsReady, let webView else { return }
            // 背景不推送：JS 被凍結，eval 只會累積；回前景 force 同步。
            guard UIApplication.shared.applicationState != .background
            else { return }
            var payload = engine.webPayload()
            let now = nowUptime()
            let danger = payload.level == "danger"
            let transition = payload.settingsOpen != lastSentSettingsOpen
                || payload.isRunning != lastSentIsRunning
                || (danger && lastSentLevel != "danger")
            let immediate = force || danger || transition
            // inactive（來電/控制中心）期間只送 danger/force，
            // 一般快照等回 active 的 force 同步，不餵 eval 佇列。
            if suspendedAt != nil, !immediate { return }
            if !immediate, now - lastSentAt < 0.08 { return }
            // 指紋不含 seq/tsMs/stateAgeMs，否則每包都不同、去重失效。
            // 心跳重送時帶的是當下重算的 stateAgeMs，JS 靠它判 stale。
            var fingerprintPayload = payload
            fingerprintPayload.seq = 0
            fingerprintPayload.gen = 0
            fingerprintPayload.tsMs = 0
            fingerprintPayload.stateAgeMs = 0
            // depthAgeMs 每包遞增，同 stateAgeMs 不入指紋，否則
            // 去重失效、靜止畫面也 10Hz 重送；depthFresh 翻轉
            // 仍改指紋即時推送，圖齡顯示靠 0.25 秒心跳更新。
            fingerprintPayload.depthAgeMs = nil
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let fpData = try? encoder.encode(fingerprintPayload),
                  let fingerprint = String(data: fpData, encoding: .utf8)
            else { return }
            if !force {
                // 已 ack 且內容相同：心跳間隔前不重送（danger
                // 亦然，畫面已確認 paint 該 danger）。心跳
                // 0.25 秒遠密於 paint 寬限 1.6 秒，雙 rAF/IPC
                // 延遲有充足餘裕；引擎新幀（錨點前進）的心跳
                // ack 續綠窗，同錨點只維持存活不續綠窗。
                if fingerprint == lastAckedPayloadJSON,
                   now - lastSentAt < Self.heartbeatIntervalSeconds {
                    return
                }
                // 已送未 ack 且內容相同：in-flight 寬限後重送，
                // 不等心跳（eval 遺失/JS 打回時 danger 不被去重困住）。
                if fingerprint == lastPayloadJSON,
                   fingerprint != lastAckedPayloadJSON,
                   now - lastSentAt < (danger ? 0.15 : 0.3) { return }
            }
            // eval 未回呼上限：JS 卡住時不無界累積推送，凍結偵測
            // 以最舊未回呼為準照常觸發；danger 仍可送。
            if evalPending.count >= 30, !danger { return }
            seq += 1
            payload.seq = seq
            payload.gen = loadGeneration
            payload.tsMs = Int64(Date().timeIntervalSince1970 * 1000)
            guard let data = try? encoder.encode(payload),
                  let json = String(data: data, encoding: .utf8) else { return }
            lastPayloadJSON = fingerprint
            lastSentLevel = payload.level
            lastSentSettingsOpen = payload.settingsOpen
            lastSentIsRunning = payload.isRunning
            lastSentAt = now
            pendingFingerprints[seq] = fingerprint
            if pendingFingerprints.count > 60 {
                pendingFingerprints = pendingFingerprints
                    .filter { $0.key > seq - 60 }
            }
            // paint-ack 綁定材料：世代、心跳（內容已 ack 重送）、
            // 安全相關、擷取錨點（送出時刻 - 組包年齡）。
            pendingSnapshotInfo[seq] = (
                sentUptime: now,
                stateAgeMs: payload.stateAgeMs,
                generation: loadGeneration,
                isHeartbeat: fingerprint == lastAckedPayloadJSON,
                safetyRelevant: payload.isRunning
                    && payload.level != "notReady",
                anchorUptime: now
                    - Double(payload.stateAgeMs) / 1000)
            if pendingSnapshotInfo.count > 60 {
                pendingSnapshotInfo = pendingSnapshotInfo
                    .filter { $0.key > seq - 60 }
            }
            // U+2028/U+2029 在 JSON 字串內合法、JS 字面值需跳脫。
            let safeJSON = json
                .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
            // 逐包追蹤（P0-1/P1 eval generation）：每包獨立 ID +
            // 載入世代；回呼只清自己那包，舊世代回呼不碰新頁面計數，
            // 後續推送不覆寫最舊未回呼時刻，凍結門檻不被餵飽。
            // PedestrianUI 缺失時主動 throw 計 eval 失敗，不靜默成功。
            evalCounter += 1
            let evalID = evalCounter
            let generation = loadGeneration
            evalPending[evalID] = nowUptime()
            webView.evaluateJavaScript(
                "(function(){if(!window.PedestrianUI"
                + "||typeof window.PedestrianUI.render!==\"function\")"
                + "{throw new Error(\"PedestrianUI missing\")};"
                + "window.PedestrianUI.render(\(safeJSON))})()")
            { [weak self] _, error in
                MainActor.assumeIsolated {
                    guard let self, !self.detached,
                          self.loadGeneration == generation else { return }
                    self.evalPending[evalID] = nil
                    if let error {
                        WebDiagnostics.shared.log(
                            "eval error gen=\(generation) \((error as NSError).domain) code=\((error as NSError).code) \(error.localizedDescription)")
                        self.evalFailures += 1
                        // 送達失敗不留去重指紋：下一 tick 立即重送，
                        // 不等心跳。
                        self.lastPayloadJSON = ""
                        self.lastAckedPayloadJSON = ""
                        if self.evalFailures >= 3 {
                            self.evalFailures = 0
                            self.recoverFromDeadBridge(cause: .evalFailure)
                        }
                    } else {
                        self.evalFailures = 0
                    }
                }
            }
        }

        // MARK: 導航鎖：只准主 frame 載入根目錄 index.html（P0-3）
        // iOS 18 SDK 簽名：decisionHandler 為 @MainActor @Sendable
        // （第3輪審查D P0-1：少 @Sendable 在新 SDK 不再符合
        // WKNavigationDelegate 要求，導航鎖會靜默失效/編譯不過）。
        // 子資源（css/js）不走導航決策，由 content rule list 封鎖；
        // 這裡連「導航到根目錄 bridge.js」也擋，只准 index.html。
        private func isAllowedIndexURL(_ url: URL?) -> Bool {
            guard let url, url.isFileURL, url.query == nil,
                  url.fragment == nil,
                  // file URL 帶 host（file://host/path）路徑相同也擋，
                  // 只認本機無 host 的載入 URL。
                  url.host == nil || url.host?.isEmpty == true,
                  let root = loadedRootURL
            else { return false }
            // P1-2：WebKit 可能把 /var 正規化成 /private/var（或反之），
            // standardizedFileURL 不解 symlink，字面路徑比對會把自己
            // 載入的 index.html 也擋下（白畫面）。兩邊都解 symlink
            // 後再比；根目錄本身已在 loader 驗過非 symlink。
            return url.standardizedFileURL.resolvingSymlinksInPath().path
                == root.appending(path: "index.html")
                    .standardizedFileURL.resolvingSymlinksInPath().path
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable
                        (WKNavigationActionPolicy) -> Void) {
            // 只准主 frame 發起、主 frame 為目標、程式載入/reload；
            // 連結點擊、表單、子 frame（含子 frame 導航主 frame 的
            // frame-busting）、前進後退一律擋（顯示層無合法導航需求）。
            guard navigationAction.sourceFrame.isMainFrame,
                  navigationAction.targetFrame?.isMainFrame == true,
                  navigationAction.navigationType == .other
                    || navigationAction.navigationType == .reload,
                  isAllowedIndexURL(navigationAction.request.url)
            else {
                WebDiagnostics.shared.log(
                    "navigation cancel url=\(navigationAction.request.url?.absoluteString ?? "nil") type=\(navigationAction.navigationType.rawValue) main=\(navigationAction.sourceFrame.isMainFrame)")
                decisionHandler(.cancel)
                return
            }
            // P0 JS 自行 reload（location.reload / location 指派
            // 同 URL）不得繞世代與備援：原生 load() 導航時
            // loadPhase 必為 .loading；其餘階段的同 URL 導航
            // 一律視為新世代重載——遞增 loadGeneration、gate
            // 重新綁世代（舊頁訊息/ack 不進新世代）、作廢舊
            // ready、切原生備援遮罩、排分段 ready 逾時；重載
            // 失敗（導航失敗/ready 逾時）走死亡恢復切備援，
            // 不停留在舊世代的 jsReady 假健康狀態。
            if loadPhase != .loading {
                let now = nowUptime()
                jsReloadTimestamps = jsReloadTimestamps
                    .filter { now - $0 < 60 }
                jsReloadTimestamps.append(now)
                guard jsReloadTimestamps.count
                        <= Self.maxRecoveriesPerMinute,
                      let root = loadedRootURL else {
                    decisionHandler(.cancel)
                    recoverFromDeadBridge(cause: .jsFreeze)
                    return
                }
                loadGeneration += 1
                // 新導航物件尚未建立（decidePolicy 無 navigation
                // 參數）：先清舊綁定，didStartProvisional 綁新者；
                // 舊導航遲到回呼在此之後一律身分不符被忽略。
                currentNavigation = nil
                let generation = loadGeneration
                WebDiagnostics.shared.log(
                    "JS 自行 reload gen=\(generation)")
                WebDiagnostics.shared.setReady("JS reload 中（未 ready）")
                WebDiagnostics.shared.setAck("JS reload 中（未 ack）")
                jsReady = false
                recovering = false
                evalPending = [:]
                evalFailures = 0
                consecutiveRenderFailureAcks = 0
                pendingFingerprints = [:]
                pendingSnapshotInfo = [:]
                lastPayloadJSON = ""
                lastAckedPayloadJSON = ""
                lastSentLevel = nil
                lastSentSettingsOpen = nil
                lastSentIsRunning = nil
                lastAckSeq = seq
                lastAckAt = now
                lastAnyAckAt = now
                paintAckDeadline = now + Self.ackTimeoutSeconds
                lastAckedAnchorUptime = -.infinity
                messageHandler.resetTransientState(rearmReady: true)
                messageGate.beginGeneration(generation, root: root)
                loadPhase = .loading
                loadStartedAt = now
                hardDeadlineAt = now + Self.readyHardTimeoutSeconds
                phaseDeadlineAt = min(
                    now + Self.commitTimeoutSeconds, hardDeadlineAt)
                onLoadedVersionChange?(nil, nil)
                onLoadFailed?(true)   // 重載期間切原生備援遮罩
                scheduleReadyDeadline(generation: generation)
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping @MainActor @Sendable
                        (WKNavigationResponsePolicy) -> Void) {
            let ok = navigationResponse.isForMainFrame
                && navigationResponse.canShowMIMEType
                && navigationResponse.response.mimeType == "text/html"
                && isAllowedIndexURL(navigationResponse.response.url)
            decisionHandler(ok ? .allow : .cancel)
        }

        /// 載入階段推進（分段逾時 + gate 世代放行）：didCommit 後
        /// 才接受該世代 ready/一般訊息；didFinish 後 ready 只剩
        /// 1 秒收尾寬限。A4 導航身分綁定：回呼只認 === 目前世代
        /// currentNavigation 者——舊導航遲到 didCommit 不得替新
        /// 世代開 gate/推進 phase，遲到 didFail 不得誤殺新世代
        /// 走死亡恢復（phase 檢查分不出同為 .loading 的新舊導航）。
        func webView(_ webView: WKWebView,
                     didStartProvisionalNavigation
                        navigation: WKNavigation!) {
            guard let navigation else { return }
            if currentNavigation == nil {
                // JS 自行 reload（decidePolicy 無 navigation 物件
                // 可綁）或 loadFileURL 回傳 nil：以本世代第一個
                // provisional 導航為準綁定。phase 非 .loading 時
                // 不綁（無進行中世代，遲到 provisional 不冒充）。
                guard loadPhase == .loading else { return }
                currentNavigation = navigation
                WebDiagnostics.shared.log(
                    "didStartProvisional 綁定導航 gen=\(loadGeneration)")
            } else if navigation !== currentNavigation {
                WebDiagnostics.shared.log(
                    "didStartProvisional 非目前導航忽略 gen=\(loadGeneration)")
            }
        }

        /// ready 世代 token 注入（A4）：只在目前導航 didCommit/
        /// didFinish 後 eval 進已 commit 的該頁，bridge.js 送
        /// ready{gen} 時原樣回帶，gate 驗 gen 恰為目前世代。
        /// 舊頁只持有舊世代值（或無值），遲到 ready 無法冒充
        /// 新世代；token 是世代識別、非秘密（同 ack gen）。
        /// bridge.js 未跑/已跑皆可：未跑時變數先到、送出時讀；
        /// 已跑時 300ms ready 重送每輪重讀。didFinish 再注入
        /// 一次，涵蓋 commit 時 eval 與文件建立競態遺失。
        ///
        /// 15a：eval 賦值後讀回驗證（completion handler 收
        /// 回傳值比對世代），error/不符寫 WebDiagnostics 並
        /// 有界重試 3 次、間隔 300ms——舊 fire-and-forget
        /// 注入若遺失，bridge.js ready 帶 undefined 被 gate
        /// 丟棄，只能等 readyTimeout 誤判包壞。重試只在
        /// 世代與 phase 皆未變時進行：phase 已推進
        /// （didFinish 會另行注入）或世代已換（新載入自有
        /// 注入）時舊重試不得把舊世代值寫進新頁。
        /// Dynamic Type 倍率(body 17pt 為 1.0):WKWebView 的
        /// CSS px 不隨系統字級縮放,膠囊字級靠此倍率乘
        /// --dt-scale(style.css/bridge.js)。封頂 2.0:AX 大字級
        /// 下膠囊堆疊(傾角/步速/車路)與操作列再大會蓋滿
        /// 雷達/擠出停止鈕,2 倍為版面可承受上限;下限跟隨
        /// 最小字級(body 14pt ≈ 0.82)。
        private static var dynamicTypeScale: Double {
            let category = UIApplication.shared
                .preferredContentSizeCategory
            let body = UIFontMetrics(forTextStyle: .body)
                .scaledFont(
                    for: .systemFont(ofSize: 17),
                    compatibleWith: UITraitCollection(
                        preferredContentSizeCategory: category))
                .pointSize
            return min(max(Double(body) / 17, 0.82), 2)
        }

        private static var dynamicTypeScaleJS: String {
            "document.documentElement.style.setProperty("
                + "'--dt-scale','"
                + String(format: "%.3f",
                         locale: Locale(
                            identifier: "en_US_POSIX"),
                         dynamicTypeScale)
                + "');"
        }

        /// 字級變更/回前景時把新倍率套進已載入頁面;未 commit
        /// 的頁面不套(ready token 注入時會帶最新值)。
        private func applyDynamicTypeScale() {
            guard !detached, let webView,
                  loadPhase == .committed
                    || loadPhase == .finished
                    || loadPhase == .ready else { return }
            webView.evaluateJavaScript(Self.dynamicTypeScaleJS)
        }

        /// --chrome-h 注入 JS（inline var 覆寫 style.css
        /// fallback 公式）：未量測（nil）回空字串，頁面
        /// 維持 fallback，不寫猜測值冒充實測。數值格式
        /// 固定 POSIX 小數點，地區格式逗號不可進 CSS。
        private var chromeHeightJS: String {
            guard let chromeHeight else { return "" }
            return "document.documentElement.style.setProperty("
                + "'--chrome-h','"
                + String(format: "%.2f",
                         locale: Locale(
                            identifier: "en_US_POSIX"),
                         Double(chromeHeight))
                + "px');"
        }

        /// ContentView pill 實測高回報入口（make/update
        /// UIView 呼叫）：只存最新值＋變化才注入——與
        /// 現值差 <0.5pt 忽略，量測抖動/updateUIView
        /// 高頻呼叫不洗 eval，注入改 Web 版面也不回頭
        /// 改變 pill 高（pill 寬由容器/預覽/chip 決定，
        /// 不讀 --chrome-h），無迴圈。非有限/非正值
        /// （版面未定量測）丟棄保留舊值；夾 44–160pt
        /// 防異常量測把頂部預留撐爆/壓扁（正常 52 起、
        /// 兩行封頂字級約 67）。nil（尚未量測）不清除
        /// 已有實測值：pill 隱藏期間呼叫端保留舊值，
        /// 此處再防一層，不讓版面跳回 fallback。
        func updateChromeHeight(_ height: CGFloat?) {
            guard let height, height.isFinite, height > 0
            else { return }
            let clamped = min(max(height, 44), 160)
            if let chromeHeight,
               abs(clamped - chromeHeight) < 0.5 {
                return
            }
            chromeHeight = clamped
            applyChromeHeight()
        }

        /// 把實測 --chrome-h 套進已 commit 頁面（比照
        /// applyDynamicTypeScale 的 phase 把關）：未
        /// commit 只存值，didCommit/didFinish 的 ready
        /// token 注入會帶最新值，首幀即實測排版。同
        /// 世代同值已注入不重送（force 除外，回前景
        /// 補遺失）；新世代 inline var 已隨舊頁遺失，
        /// 世代不符必重注入。eval 失敗清已注入標記，
        /// 下次高度變化/回前景/新世代重試，不假裝已套。
        private func applyChromeHeight(force: Bool = false) {
            guard !detached, let webView,
                  let chromeHeight,
                  loadPhase == .committed
                    || loadPhase == .finished
                    || loadPhase == .ready else { return }
            if !force,
               appliedChromeGeneration == loadGeneration,
               let appliedChromeHeight,
               abs(appliedChromeHeight - chromeHeight) < 0.5 {
                return
            }
            let sentHeight = chromeHeight
            let sentGeneration = loadGeneration
            appliedChromeHeight = sentHeight
            appliedChromeGeneration = sentGeneration
            webView.evaluateJavaScript(chromeHeightJS) {
                [weak self] _, error in
                guard error != nil else { return }
                MainActor.assumeIsolated {
                    guard let self,
                          self.appliedChromeGeneration
                            == sentGeneration,
                          self.appliedChromeHeight
                            == sentHeight else { return }
                    self.appliedChromeHeight = nil
                    self.appliedChromeGeneration = -1
                }
            }
        }

        private func deliverReadyGenerationToken(
            to webView: WKWebView, attempt: Int = 0,
            completion: ((Bool) -> Void)? = nil) {
            let generation = loadGeneration
            let phase = loadPhase
            // --dt-scale 與 --chrome-h 同批注入：首幀即
            // 實測 chrome 高排版，不先 fallback 再跳。
            // sentChromeHeight 供成功回呼標記已注入值
            // （回呼前實測又變時不誤標新值，見下）。
            let sentChromeHeight = chromeHeight
            webView.evaluateJavaScript(
                "(function(){window.__pedestrianLoadGeneration = \(generation);"
                // ack 幾何旗標（空白修復）：JS 見此旗標才
                // 於 ack 帶 geo 欄；舊殼不注入、JS 不帶，
                // 舊 gate 4 欄上限不丟 ack（見 bridge.js）。
                + "window.__pedestrianAckGeo = 1;"
                + Self.dynamicTypeScaleJS
                + chromeHeightJS
                + "return window.__pedestrianLoadGeneration;})()")
            { [weak self, weak webView] result, error in
                MainActor.assumeIsolated {
                    guard let self, !self.detached else {
                        completion?(false)
                        return
                    }
                    let readBack = (result as? NSNumber)?.intValue
                    if error == nil, readBack == generation {
                        // 同批 --chrome-h 已套入該頁：標記
                        // 已注入（值/世代），同值不重送；
                        // 注入期間實測又變則補送最新值。
                        if let sentChromeHeight {
                            self.appliedChromeHeight =
                                sentChromeHeight
                            self.appliedChromeGeneration =
                                generation
                            if self.chromeHeight
                                != sentChromeHeight {
                                self.applyChromeHeight()
                            }
                        }
                        WebDiagnostics.shared.log(
                            "ready token 注入驗證通過 gen=\(generation) attempt=\(attempt)")
                        completion?(true)
                        return
                    }
                    let nsError = error as NSError?
                    WebDiagnostics.shared.log(
                        "ready token 注入失敗 gen=\(generation) attempt=\(attempt) readBack=\(String(describing: readBack)) error=\(nsError.map { "\($0.domain) code=\($0.code) \($0.localizedDescription)" } ?? "nil")")
                    // 世代/phase 已變或已 ready：不再重試，
                    // 新 phase/世代的注入（或已成立的 ready）
                    // 自行涵蓋，舊值不得寫進新頁。
                    guard self.loadGeneration == generation,
                          self.loadPhase == phase,
                          !self.jsReady,
                          let webView,
                          self.webView === webView,
                          attempt < 3
                    else {
                        completion?(false)
                        return
                    }
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.3) { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, !self.detached,
                                  self.loadGeneration == generation,
                                  self.loadPhase == phase,
                                  !self.jsReady,
                                  self.webView === webView
                            else {
                                completion?(false)
                                return
                            }
                            self.deliverReadyGenerationToken(
                                to: webView, attempt: attempt + 1,
                                completion: completion)
                        }
                    }
                }
            }
        }

        func webView(_ webView: WKWebView,
                     didCommit navigation: WKNavigation!) {
            guard let navigation, navigation === currentNavigation,
                  loadPhase == .loading else {
                WebDiagnostics.shared.log(
                    "didCommit 非目前導航/phase 忽略 phase=\(loadPhase) gen=\(loadGeneration)")
                return
            }
            WebDiagnostics.shared.log(
                "didCommit url=\(webView.url?.absoluteString ?? "nil")")
            loadPhase = .committed
            phaseDeadlineAt = min(
                nowUptime() + Self.committedReadyTimeoutSeconds,
                hardDeadlineAt)
            messageGate.setAccepting(true, generation: loadGeneration)
            deliverReadyGenerationToken(to: webView)
            scheduleReadyDeadline(generation: loadGeneration)
        }

        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            guard let navigation, navigation === currentNavigation,
                  loadPhase == .loading || loadPhase == .committed
            else {
                WebDiagnostics.shared.log(
                    "didFinish 非目前導航/phase 忽略 phase=\(loadPhase) gen=\(loadGeneration)")
                return
            }
            WebDiagnostics.shared.log(
                "didFinish url=\(webView.url?.absoluteString ?? "nil")")
            loadPhase = .finished
            phaseDeadlineAt = min(
                nowUptime() + Self.finishedReadyTimeoutSeconds,
                hardDeadlineAt)
            messageGate.setAccepting(true, generation: loadGeneration)
            deliverReadyGenerationToken(to: webView)
            scheduleReadyDeadline(generation: loadGeneration)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
                     withError error: Error) {
            handleLoadFailure(navigation, error)
        }
        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            handleLoadFailure(navigation, error)
        }

        /// 導航鎖取消（-999）與政策中斷（102）是我們自己擋下的結果，
        /// 不是 bridge 死亡；若也走恢復，JS 試圖導航一次就觸發重載
        /// 迴圈。其餘失敗才恢復。A4：非目前導航的失敗（舊導航被
        /// 新載入取代、政策取消的 reload 等）一律忽略，不誤殺
        /// 新世代。
        private func handleLoadFailure(_ navigation: WKNavigation!,
                                       _ error: Error) {
            guard let navigation, navigation === currentNavigation
            else {
                WebDiagnostics.shared.log(
                    "navigationFailure 非目前導航忽略 gen=\(loadGeneration) error=\((error as NSError).domain) code=\((error as NSError).code)")
                return
            }
            let nsError = error as NSError
            WebDiagnostics.shared.log(
                "navigationFailure \(nsError.domain) code=\(nsError.code) \(nsError.localizedDescription) url=\(webView?.url?.absoluteString ?? "nil")")
            if nsError.code == NSURLErrorCancelled { return }
            // 102 = WebKitErrorDomain 的 frame load interrupted
            // （政策取消導航）；WKError.Code 無此 case（其值為
            // 1 起的小整數），只能以 domain＋字面值判定。
            if nsError.domain == WKError.errorDomain,
               nsError.code == 102 {
                return
            }
            recoverFromDeadBridge(cause: .navigationFailure)
        }

        /// P0 #11：WebContent 程序死亡（記憶體壓力/JS 崩潰）時畫面停在
        /// 最後一幀，可能殘留綠色 clear 且永遠不會自己恢復。立即停推
        /// 快照並重載介面；重載後 bridge.js 重新送 ready，原生 seq 續增、
        /// JS 端 lastSeq 歸零，不會被 seq 驗證擋下。連續死亡超過上限
        /// 由 recoverFromDeadBridge 切原生備援。
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            recoverFromDeadBridge(cause: .webContentTerminated)
        }
    }
}


/// JS -> 原生訊息閘門（註冊為 messageHandlers.native，轉交
/// WebMessageHandler 做最終來源檢查與事件處理）：
/// - type 白名單：未知 type 直接丟棄，不進 handler（flooding 防線）。
/// - token bucket 節流：ack 40/s、settings 20/s、control 10/s、
///   ready 3 burst；合法流量（ack 約 10–20Hz、settings 合併後
///   約 8Hz）遠低於上限，灌爆只丟棄超額不影響正常事件。
/// - stop 永不節流、載入過渡期（commit 前/恢復中）也放行，
///   只要求主 frame + URL 恰為目前根目錄 index.html：
///   stale/凍結/重載時使用者永遠停得掉（原生備援另有停止鈕）。
/// - 世代綁定：beginGeneration 後 accepting=false，didCommit 才
///   放行一般訊息；ready{gen} 每世代只轉交一次，gen 須恰為目前
///   世代（token 於該導航 didCommit 後注入該頁，舊頁帶舊/無
///   gen 直接丟棄不保留）。gen 相符但 commit 前到達的 ready
///   短暫保留（最多 0.5 秒）等 commit——script message 與
///   didCommit 回呼順序不保證，保留避免合法 ready 被丟棄後
///   handler readyArmed 未消耗卻等不到第二個 ready 而重載迴圈；
///   逾時未 commit 則丟棄。
/// - settingsOpen/Close 間隔不足 0.25 秒時保留最新意圖延遲轉交，
///   不被 handler 的 0.2 秒 sheet 節流丟棄——丟棄 close 會讓原生
///   認知停在 open，快照同步把 JS 已關的 sheet 重新打開（desync）。
/// 本類別只在主執行緒存取（WebKit 回呼、Coordinator、Dispatch
/// main queue 皆主執行緒），不做額外同步。
private final class WebMessageGate: NSObject, WKScriptMessageHandler {

    /// JS start 成對閘門（Coordinator 轉交 session）：回
    /// false 時丟棄 start，介面/參數不一致不進偵測。
    var startGate: (() -> Bool)?
    private weak var target: WebMessageHandler?
    private weak var installedController: WKUserContentController?
    private var generation = -1
    private var accepting = false
    private var readySeen = false
    private var allowedIndexPath: String?
    private var allowedIndexResolvedPath: String?
    private var buckets: [String: (tokens: Double, last: TimeInterval)] = [:]
    private var lastSheetForwardAt: TimeInterval = -.infinity
    private var pendingSheetMessage: WKScriptMessage?
    private var pendingSheetWork: DispatchWorkItem?
    private var pendingReadyMessage: WKScriptMessage?
    private var pendingReadyWork: DispatchWorkItem?
    private var pendingReadyAttempts = 0
    private var pendingSettingsMessage: WKScriptMessage?
    private var pendingSettingsWork: DispatchWorkItem?

    private static let knownTypes: Set<String> = [
        "ready", "ack", "start", "stop", "toggleMute",
        "settingsOpen", "settingsClose", "settings", "clearSettings",
        "openNativeControl",
    ]

    init(target: WebMessageHandler) {
        self.target = target
        super.init()
    }

    @MainActor
    func install(into controller: WKUserContentController) {
        guard installedController !== controller else { return }
        if let installedController {
            installedController.removeScriptMessageHandler(
                forName: WebMessageHandler.handlerName)
        }
        controller.add(self, name: WebMessageHandler.handlerName)
        installedController = controller
    }

    @MainActor
    func uninstall(from controller: WKUserContentController) {
        controller.removeScriptMessageHandler(
            forName: WebMessageHandler.handlerName)
        if installedController === controller { installedController = nil }
        invalidate()
    }

    /// 新載入世代：關閉一般訊息直到 didCommit，ready 重新武裝。
    func beginGeneration(_ generation: Int, root: URL) {
        self.generation = generation
        accepting = false
        readySeen = false
        lastSheetForwardAt = -.infinity
        let index = root.standardizedFileURL.appending(path: "index.html")
        allowedIndexPath = index.standardizedFileURL.path
        allowedIndexResolvedPath =
            index.standardizedFileURL.resolvingSymlinksInPath().path
        cancelPendingSheet()
        cancelPendingReady()
        cancelPendingSettings()
    }

    func setAccepting(_ value: Bool, generation: Int) {
        guard generation == self.generation else { return }
        accepting = value
        if value { flushPendingReady() }
    }

    /// 死亡恢復：關閉一般訊息，但保留根目錄讓 stop 仍可放行。
    /// A4：gate 世代一併失效，恢復窗口舊頁 ready{舊 gen}/ack
    /// 直接世代不符丟棄，不被保留等下個世代 commit flush；
    /// 下次 beginGeneration 才重新綁定。
    func closeForRecovery() {
        accepting = false
        generation = -1
        cancelPendingSheet()
        cancelPendingReady()
        cancelPendingSettings()
    }

    func invalidate() {
        accepting = false
        generation = -1
        allowedIndexPath = nil
        allowedIndexResolvedPath = nil
        cancelPendingSheet()
        cancelPendingReady()
        cancelPendingSettings()
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == WebMessageHandler.handlerName,
              message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any], body.count <= 5,
              let type = body["type"] as? String, type.count <= 32
        else { return }
        // stop 優先：不節流、不等 commit，只驗來源（見類別註解）。
        if type == "stop" {
            if isAllowedFrame(message) { forward(message) }
            return
        }
        guard Self.knownTypes.contains(type) else { return }
        switch type {
        case "ack":
            // P0 ack 綁快照世代：gen 必須恰為目前載入世代，
            // 缺 gen（舊版 bridge.js）/舊世代 ack 直接丟棄，
            // 不替目前世代續期 paint deadline；舊包因此走
            // ack 逾時恢復退 bundled，不假裝 paint 健康。
            guard let genNumber = body["gen"] as? NSNumber,
                  CFGetTypeID(genNumber) != CFBooleanGetTypeID(),
                  genNumber.doubleValue == Double(generation),
                  generation >= 0,
                  consumeBucket("ack", capacity: 40, refillPerSecond: 40)
            else {
                MainActor.assumeIsolated {
                    WebDiagnostics.shared.log(
                        "gate ack 丟棄 gen=\(String(describing: body["gen"])) 目前世代=\(generation)")
                }
                return
            }
        case "settings":
            if !consumeBucket("settings", capacity: 20, refillPerSecond: 20) {
                // 超額不直接丟棄最終值：保留最新一筆延遲轉交，
                // 避免滑桿放開的最終值遺失造成設定 desync。
                if isAllowedFrame(message), accepting {
                    holdSettings(message)
                }
                return
            }
        case "ready":
            // A4 ready 綁世代：gen 必須恰為目前載入世代（token
            // 由原生在該導航 didCommit 後注入該頁，見
            // deliverReadyGenerationToken）。舊頁遲到 ready 帶
            // 舊 gen、無 gen（舊版 bridge.js）一律丟棄，不保留
            // 等 commit、不吃 bucket、不消耗 readySeen——舊寫法
            // commit 前 ready 被保留並在新世代 commit 後 flush，
            // 舊頁即可冒充新世代 ready。gen 驗證在 readySeen/
            // bucket 之前，舊頁重送灌爆也不餓死新頁合法 ready。
            guard let genNumber = body["gen"] as? NSNumber,
                  CFGetTypeID(genNumber) != CFBooleanGetTypeID(),
                  genNumber.doubleValue == Double(generation),
                  generation >= 1
            else {
                MainActor.assumeIsolated {
                    WebDiagnostics.shared.log(
                        "gate ready 世代不符丟棄 gen=\(String(describing: body["gen"])) 目前世代=\(generation)")
                }
                return
            }
            // bridge.js 在首幀快照前每 300ms 重送 ready（首送
            // 可能在 commit 前被保留逾時丟棄，單送會等不到
            // 第二個而 ready 逾時迴圈）。已收/保留中的重複
            // ready 直接丟棄且不吃 bucket，合法重送不被節流
            // 誤殺；每世代仍只轉交一次（readySeen 把關）。
            guard !readySeen, pendingReadyMessage == nil,
                  consumeBucket("ready", capacity: 3, refillPerSecond: 1)
            else {
                MainActor.assumeIsolated {
                    WebDiagnostics.shared.log(
                        "gate ready 丟棄 readySeen=\(readySeen) pending=\(pendingReadyMessage != nil) gen=\(generation)")
                }
                return
            }
        default:
            guard consumeBucket("control", capacity: 10, refillPerSecond: 10)
            else { return }
        }
        guard isAllowedFrame(message) else {
            MainActor.assumeIsolated {
                WebDiagnostics.shared.log(
                    "gate frame URL 不符丟棄 type=\(type) url=\(message.frameInfo.request.url?.absoluteString ?? "nil")")
            }
            return
        }
        if type == "ready" {
            guard !readySeen else { return }
            if accepting {
                readySeen = true
                forward(message)
            } else {
                holdReady(message)
            }
            return
        }
        guard accepting else { return }
        if type == "start", let startGate, !startGate() {
            return
        }
        if type == "settingsOpen" || type == "settingsClose" {
            forwardSheet(message)
            return
        }
        forward(message)
    }

    /// 主 frame URL 恰為目前根目錄 index.html（handler 會再複查）。
    /// 先比 standardized 路徑（合法流量免 symlink 解析成本，
    /// flooding 時不做檔案系統存取），不符才比 resolved 路徑。
    private func isAllowedFrame(_ message: WKScriptMessage) -> Bool {
        guard let frameURL = message.frameInfo.request.url,
              frameURL.isFileURL,
              frameURL.query == nil, frameURL.fragment == nil,
              frameURL.host == nil || frameURL.host?.isEmpty == true,
              let allowedIndexPath, let allowedIndexResolvedPath
        else { return false }
        let standardized = frameURL.standardizedFileURL.path
        if standardized == allowedIndexPath { return true }
        return frameURL.standardizedFileURL.resolvingSymlinksInPath().path
            == allowedIndexResolvedPath
    }

    private func forward(_ message: WKScriptMessage) {
        guard let target, let installedController else { return }
        target.userContentController(installedController, didReceive: message)
    }

    private func consumeBucket(_ key: String, capacity: Double,
                               refillPerSecond: Double) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        var bucket = buckets[key] ?? (tokens: capacity, last: now)
        bucket.tokens = min(capacity, bucket.tokens
            + max(0, now - bucket.last) * refillPerSecond)
        bucket.last = now
        guard bucket.tokens >= 1 else {
            buckets[key] = bucket
            return false
        }
        bucket.tokens -= 1
        buckets[key] = bucket
        return true
    }

    // MARK: - sheet 延遲轉交（最新意圖不遺失）

    private func forwardSheet(_ message: WKScriptMessage) {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastSheetForwardAt
        if elapsed >= 0.25 {
            cancelPendingSheet()
            lastSheetForwardAt = now
            forward(message)
            return
        }
        pendingSheetMessage = message
        pendingSheetWork?.cancel()
        let capturedGeneration = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == capturedGeneration, self.accepting,
                  let pending = self.pendingSheetMessage else { return }
            self.pendingSheetMessage = nil
            self.pendingSheetWork = nil
            self.lastSheetForwardAt =
                ProcessInfo.processInfo.systemUptime
            self.forward(pending)
        }
        pendingSheetWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (0.25 - elapsed + 0.02), execute: work)
    }

    private func cancelPendingSheet() {
        pendingSheetWork?.cancel()
        pendingSheetWork = nil
        pendingSheetMessage = nil
    }

    // MARK: - ready 保留等 commit

    private func holdReady(_ message: WKScriptMessage) {
        guard pendingReadyMessage == nil else { return }
        pendingReadyMessage = message
        pendingReadyAttempts = 0
        schedulePendingReadyRetry()
    }

    private func schedulePendingReadyRetry() {
        let capturedGeneration = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == capturedGeneration,
                  self.pendingReadyMessage != nil else { return }
            if self.accepting {
                self.flushPendingReady()
                return
            }
            self.pendingReadyAttempts += 1
            if self.pendingReadyAttempts >= 10 {
                self.cancelPendingReady()   // 0.5 秒未 commit：丟棄
                return
            }
            self.schedulePendingReadyRetry()
        }
        pendingReadyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private func flushPendingReady() {
        guard accepting, !readySeen, let pending = pendingReadyMessage
        else { return }
        cancelPendingReady()
        readySeen = true
        forward(pending)
    }

    private func cancelPendingReady() {
        pendingReadyWork?.cancel()
        pendingReadyWork = nil
        pendingReadyMessage = nil
        pendingReadyAttempts = 0
    }

    // MARK: - settings 超額保留最新值

    private func holdSettings(_ message: WKScriptMessage) {
        pendingSettingsMessage = message
        guard pendingSettingsWork == nil else { return }
        let capturedGeneration = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == capturedGeneration,
                  self.accepting,
                  let pending = self.pendingSettingsMessage else { return }
            self.pendingSettingsMessage = nil
            self.pendingSettingsWork = nil
            self.forward(pending)
        }
        pendingSettingsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func cancelPendingSettings() {
        pendingSettingsWork?.cancel()
        pendingSettingsWork = nil
        pendingSettingsMessage = nil
    }
}
