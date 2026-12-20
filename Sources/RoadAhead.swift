import Foundation
import CoreLocation
import Darwin
import Network

/// Overpass 前方車行路面（階段0：只查、只畫、視覺提醒膠囊）。
/// 安全紅線：本層 display-only，永不影響警告等級/方向/綠燈，
/// 永不壓制視覺警告；6–10m 為未偵測區，空白≠安全。
/// 開關預設關；開啟且偵測中才定位與連網，座標四捨五入
/// 小數5位（約1.1m）送 Overpass 主站 overpass-api.de 或
/// 備援站；移動中查詢中心可沿移動方向前移最多10m
/// （prefetch，見 prefetchShiftM），仍是同一量級座標，
/// 不附帳號/裝置ID，App
/// 不存軌跡；伺服器端可能依其政策記錄 IP 位址、
/// User-Agent 與查詢內容，App 無法控制該記錄。
enum RoadAhead {
    enum Parameters {
        static let queryRadiusM = 30.0
        static let displayRoadM = 10.0
        // 顯示多邊形裁剪範圍（與 JS 契約 lat/fwd 上下限同值）：
        // 真多邊形裁剪到此矩形，禁止逐點 clamp——長斜段遠角
        // 被逐點拉回界內會畫成貼腳邊大三角形/退化線。
        static let displayLatM = 10.0
        static let displayFwdMinM = -0.5
        static let visionRangeM = 6.0
        // 降頻：常態最小間隔12s（上限5次/分）、移動觸發
        // 15m。查詢半徑30m，移動15m時前方仍有15m覆蓋
        // >顯示10m；靜止靠 cacheTTL 60s重查（1次/分）。
        // 覆蓋缺口：步速>1.25m/s 時15m觸發早於12s間隔，
        // fair 降載18s 更必跨20m空間有效半徑盲等。故移動
        // 中依速度封頂間隔（effectiveQueryIntervalS）＋
        // 查詢中心前移 prefetch＋預測空間失效提前觸發；
        // 間隔下限8s防429（serious 降載下限12s，見
        // LoadParams.queryIntervalFloorS），退避永遠優先。
        static let queryMoveTriggerM = 15.0
        static let queryMoveTriggerMaxM = 18.0
        static let queryMinIntervalS = 12.0
        static let queryMinIntervalFloorS = 8.0
        // 查詢延遲預算：預測 dist+徑向速度×此秒數跨20m
        // 即提前查，響應回來前不先盲掉。
        static let queryLatencyBudgetS = 3.0
        // prefetch 中心前移：速度×6s、上限10m（速度≥1
        // 才移；靜止/慢行不移，中心不離人）。
        static let prefetchLeadS = 6.0
        static let prefetchMaxShiftM = 10.0
        static let prefetchMinSpeedMps = 1.0
        // 計時器重查定位年齡上限15s：舊版容忍60s，計時器
        // 拿舊座標查掉最小間隔預算，新定位進來被擋12–18s。
        // 定位停更>15s 顯示早已 poorGPS（5s過期），查舊
        // 座標救不回顯示，只吃預算；新 fix 進來立即查。
        static let queryLocMaxAgeS = 15.0
        // 靜止判定與跳點門檻：Doppler 速度上界<0.5 視為
        // 靜止，移動觸發放大到25m（>空間半徑20m，15–20m
        // 跳點不查）、須後續新 fix 持續3s 確認、移動查詢
        // 冷卻30s，靜止跳點不再5次/分。速度下界≥0.35 且
        // 速度≥0.7 視為移動確認，不等確認直接查。
        static let stationarySpeedMaxMps = 0.5
        static let movingSpeedMinMps = 0.7
        static let movingSpeedLowerBoundMps = 0.35
        static let stationaryMoveTriggerM = 25.0
        static let moveConfirmS = 3.0
        static let stationaryQueryMinIntervalS = 30.0
        // 失敗退避/熔斷：指數退避10→20→40…上限300s，
        // 連敗≥3熔斷（等待至少60s，之後單次探測，
        // 成功才閉合）。全域退避夾300s 只是我方節流；
        // Retry-After 是對該站的承諾，另以 per-endpoint
        // deadline 原值保留（上限30天防天文數字），
        // 不得夾成300s 後打回原站違反伺服器要求。
        static let backoffBaseS = 10.0
        static let backoffMaxS = 300.0
        static let retryAfterMaxS = 300.0
        static let retryAfterEndpointMaxS = 30.0 * 86_400.0
        static let circuitOpenStreak = 3
        static let circuitOpenMinS = 60.0
        // 網路傳輸上限：單次請求閒置8s（伺服器端查詢
        // timeout 5s）、總期限15s（含 DNS/連線/重導向/
        // 串流，delegate timer 硬取消）；重導向只准
        // 同 host https 307/308 且至多3次。
        static let requestTimeoutS = 8.0
        static let totalDeadlineS = 15.0
        static let maxRedirects = 3
        // 資料新鮮度：osm3s.timestamp_osm_base 超過
        // 24h 視為該站複寫落後/過舊，整筆視失敗不
        // 黏住；時間戳缺失/不可解析/未來偏差>1h 視
        // 未知，可用但不黏備援站、盡快回主站探測。
        // 在備援站時每15分鐘定期回主站探測一次。
        static let maxDataAgeS = 24.0 * 3_600.0
        static let dataFutureSkewS = 3_600.0
        static let primaryProbeIntervalS = 900.0
        // 懲罰衰減：距上次嘗試>1h（關閉開關/睡眠/
        // 無定位皆然，連續時鐘計）重置 streak 並回
        // 主站偏好；per-endpoint Retry-After deadline
        // 不衰減（伺服器承諾）。離線失敗不累積熔斷，
        // 30s 後重試＋路徑恢復時立即探測。
        static let streakDecayS = 3_600.0
        static let offlineRetryS = 30.0
        static let roadEnterM = 9.5
        static let roadExitM = 10.5
        static let roadHoldS = 3.0
        static let corridorHalfM = 0.9
        // 擦邊門檻：中心線與路面交集長度至少0.5m才
        // 觸發，只擦到路面角落（交集更短）不報；真正
        // 橫跨的路交集至少約路寬（≥2m），不被此擋下。
        static let centerlineMinOverlapM = 0.5
        // 中心線交集遲滯：進0.5m、已觸發路段前方交集
        // 退到0.25m才解除（綁路段鍵，見 TriggerState），
        // 交集長在0.5m邊抖動不閃爍。交集長只計 fwd≥0
        // 部分、hi 須 >1e-9，身後路面止於腳邊不誤報。
        static let centerlineExitOverlapM = 0.25
        // onRoad 遲滯：深入路面 >0.3m 才進、出到邊緣外
        // （signed depth <0）才退；淺入/貼邊不宣稱在車道。
        static let onRoadEnterDepthM = 0.3
        // 側邊弱提示：路緣進走廊 ±0.9m 且在前方、但中心線
        // 未合格時至少提示（不報距離、不進 nearest）。
        // 進走廊面積/侵入深度下限擋微擦；淺角（<15°，
        // 人行道偏航9–10°平行路）文案降級為「可能…僅供
        // 參考」。進/退距離沿用 roadEnterM/roadExitM。
        static let sideHintMinAreaM2 = 0.25
        // 側邊提示退出面積門檻（遲滯）：已觸發者交集
        // 面積退到0.05才解除，遠端 fwd 進9.5/退10.5
        // 不被面積門檻先擋下而失效。
        static let sideHintExitAreaM2 = 0.05
        static let sideHintMinPenetrationM = 0.1
        static let sideHintShallowDeg = 15.0
        // 角度遲滯（5°帶）：朝向抖動跨35°/55°硬邊界
        // 不再閃爍。淺角（<35°）已觸發者角度升到40°才
        // 解除；橫切（≥55°）已觸發者退到50°才解除。
        static let shallowMaxDeg = 35.0
        static let shallowExitDeg = 40.0
        static let crossEnterDeg = 55.0
        static let crossExitDeg = 50.0
        // 斜交入廊放寬：原要求多邊形完整橫跨走廊±0.9m，
        // 短段/T字路口/節點切段只進到走廊中線就被漏掉。
        // 改為與走廊重疊≥0.9m（半個走廊寬，即自任一側
        // 至少觸及中線）即入廊；只擦邊（重疊<0.9）仍不觸發。
        // 已入廊者重疊退到0.45m才解除（遲滯）。
        static let diagonalEnterOverlapM = 0.9
        static let diagonalExitOverlapM = 0.45
        // 精度門檻與幾何尺度匹配：走廊半寬0.9m、顯示10m，
        // GPS誤差>5m或朝向誤差>15°時多邊形位置不可信，
        // 只給方向性提示、不畫精確多邊形。門檻帶遲滯：
        // 進入用 5m/15°（原定案不變），退出放寬到
        // 6.5m/20°，避免誤差在門檻邊抖動時多邊形與
        // 膠囊逐幀閃爍；車路同理進入9.5m、退出10.5m。
        static let gpsExtendMaxAccuracyM = 5.0
        static let gpsExitAccuracyM = 6.5
        static let headingExtendMaxAccuracyDeg = 15.0
        static let headingExitAccuracyDeg = 20.0
        static let gpsQueryMaxAccuracyM = 20.0
        // 距離文案不確定度分級：≤1.5m 才報整數公尺；
        // >6m 區間寬 >12m、已超過顯示範圍10.5m，
        // 定位意義不足，只說無法定距（舊門檻10m 會給出
        // 0–18m 假區間，且10.0/10.1 懸崖落差大；新門檻
        // 配合 hi 夾 roadExitM、lo=0 明示可能在腳邊，
        // 門檻前後語意接近）。入路邊夾角放大 1/sinθ
        // 下限 sin10°，避免近平行時除以近零爆值。
        static let distanceIntegerMaxUncertaintyM = 1.5
        static let distanceMaxUncertaintyM = 6.0
        static let distanceMinAngleDeg = 10.0
        static let locExpiryS = 5.0
        static let headingExpiryS = 5.0
        // 統一新鮮度窗：State.updatedUptime 是最舊輸入
        // （定位/朝向）錨點、不是發布時刻，下游（WebBridge/
        // PiP）一律以本常數自錨點起算。輸入過期5s只留1s
        // 傳遞寬限在同一窗內，總壽命≤6s，不再5+6疊加11s。
        // 地圖快取60s（cacheTTLS）是靜態地圖另一層，
        // 投影位置仍由錨點把關。
        static let freshnessWindowS = 6.0
        // course↔羅盤遲滯（courseStep）：進=速度下界
        // （speed−speedAccuracy）≥1.0 m/s 持續1s，且
        // courseAccuracy ≤25° 或優於羅盤（舊門檻下界
        // 1.2 正常步行進不去、45° 粗 course 拖垮精確
        // 羅盤）；退=速度上界 <0.8、速度/course 無效，
        // 或 course 劣於羅盤且 >25°，容忍連續2筆/2s
        // 才退（單筆異常不瞬退、舊退出<0.7 又卡死）。
        // speedAccuracy>0.8 視為速度不可信；45° 為
        // course 值硬上限（容忍期顯示/比較用）。
        static let courseEnterSpeedMps = 1.0
        static let courseExitSpeedMps = 0.8
        static let courseEnterSustainS = 1.0
        static let courseMaxSpeedAccuracyMps = 0.8
        static let courseEnterMaxAccuracyDeg = 25.0
        static let courseMaxAccuracyDeg = 45.0
        static let courseExitToleranceSamples = 2
        static let courseExitToleranceS = 2.0
        // 樣本 timestamp 容許超前回呼牆鐘的秒數；超過
        // 視為未來時間戳忽略（watermarkStep），不進
        // 水位、不清舊值，下一筆正常樣本立即自癒。
        static let sampleFutureSkewS = 1.0
        // 只有磁北（trueHeading 無效）時未做磁偏修正：
        // 磁偏全球可達數十度，把不確定度灌入 heading
        // accuracy，確保不進精確多邊形/距離門檻（進15°/
        // 退20°皆跨不過），只剩方向性提示。真北不加。
        static let magneticDeclinationUncertaintyDeg = 25.0
        // 統一快取 TTL：顯示可用期限與靜止重查期限同一個值，
        // 不再有 60s 已過期、120s 才准重查的死區。
        static let cacheTTLS = 60.0
        // 空間有效半徑 = 查詢半徑30 - 顯示範圍10：離查詢中心
        // 超過此距離，前方10m已超出查詢覆蓋，舊幾何判 noRoad
        // 是假的（沒查過那裡），須判過期等待重查。
        static let cacheValidRadiusM = 20.0
        // 空間遲滯：離中心>20m 判失效（fail-closed，
        // 前方10m已出查詢覆蓋不放寬），失效後須回到
        // ≤18m 才恢復有效，20m邊界抖動不閃爍 waiting/
        // 幾何；新查詢成功以新中心距離≤20m 直接入閂。
        static let cacheValidEnterRadiusM = 18.0
        static let maxSegments = 24
        // 同路雙表示關聯去重：中心線段落入 area 路面
        // 的長度比例 ≥0.8 視為同一路面，只採 area 真
        // 幾何（推估寬四邊形不得壓過真實 area 搶
        // nearest/onRoad/段額度）；比例 ≥0.5 且同
        // highway 等級、方向與 area 主軸對齊（≤35°，
        // 非細長 area 主軸不可信時不擋）亦同路。段大
        // 部分伸出 area 者是另一條路/延伸段，照常評估。
        static let areaCoverInsideFraction = 0.8
        static let areaCoverAlignedFraction = 0.5
        // 長中心線段穿過同路 area 段落入比例可低至
        // 0.25（節點間距長於 area 描繪段）：同等級＋
        // 對齊＋段上離原點最近點落在 area 內（area
        // 覆蓋與使用者相關的那截）亦只採 area；area
        // 在遠處另一截、最近點不在 area 內者不抑制，
        // 近處中心線提示不被遠處 area 吃掉。
        static let areaCoverLocalFraction = 0.25
        // 資源上限（第18項）：Overpass 回應/幾何不得無界
        // 進 MainActor。maxsize 已限 2MiB，本地再驗一次
        // （備援站/代理不保證守 maxsize）；elements/ways/
        // 每way點數/總點數全封頂，parse 在背景佇列做，
        // evaluate 只掃封頂後的幾何。截斷優先保留離使用者
        // 近的 way（parse 以使用者位置排序後才套上限，
        // 近的大 way 截窗保留、不跳過改留遠的小 way），
        // 被截的只可能是遠處幾何，display-only 降級。
        // 封頂前的放大迴圈另有界：relation members 總掃描
        // 量、單 way 原始幾何點、parse 全程幾何點總量，
        // 不讓 2MiB 內的海量 members/點列在封頂前先放大
        // merge/正規化/轉換成本（父 relation 只併本地
        // way 交集，正規化走快取＋手寫掃描不用 regex）。
        static let maxResponseBytes = 2_097_152
        static let maxElements = 512
        static let maxWays = 256
        static let maxPointsPerWay = 256
        static let maxTotalPoints = 8_192
        static let maxRelationMembers = 4_096
        // relation 元素獨立額度：父 relation 不吃
        // maxElements 的 way 額度（原 prefix 截斷會把
        // 路面 way 擠掉、假判 noRoad）；way/relation
        // 分開依距離排序截斷，截到可用幾何即標
        // incomplete，查無路時降 waiting 不判 noRoad。
        static let maxRelationElements = 128
        // 父 relation 膨脹（out body 成員清單把回應
        // 撐爆 maxsize/逾時）降級 way-only 查詢的
        // 冷卻：冷卻內直接查 way-only 不重試完整查詢
        // 撐爆整層，到期才探測完整查詢是否恢復。
        static let degradedWayOnlyCooldownS = 300.0
        static let maxRawPointsPerWay = 1_024
        static let maxGeometryPoints = 65_536
        // 幾何保留半徑：查詢30m＋快取空間有效20m 內
        // 前方10m 覆蓋所需；半徑外點只留進出邊界鄰點，
        // 長 way 全程點列不整串留著反覆投影。進出半徑
        // 切子路徑、不拼接：出口鄰點直連再入鄰點的假段
        // 可能穿過使用者，誤判 onRoad/最近邊 0。
        static let keepRadiusM = 60.0
        // evaluate 候選段上限：收集途中定期只留最近
        // maxSegments 段，候選陣列與排序成本有界。
        static let maxCandidateSegments = 512
        // area 工作量預算（MainActor 有界）：clean 自交檢查
        // 全範圍做（空間分格找候選邊對），但每輪 evaluate
        // 候選邊對總量封頂，超支該 ring fail-closed 隔離，
        // 不跳過檢查放行 bowtie 偽造 nearest。simplify 是
        // display-only，預算超支只不畫該段（nearest 已計），
        // 單段子預算防一條巨環吃光整輪、餓死其他段。
        static let areaCleanWorkBudget = 300_000
        static let areaSimplifyWorkBudget = 180_000
        static let areaSimplifyWorkPerSegment = 60_000
        // 抽稀弦偏差上限：弦與原折線鏈最大偏差 >0.3m 的
        // 移除不准（凹口弦填假覆蓋封頂 0.3m 深）；減不到
        // 8 點就整段不畫，不拿假覆蓋換顯示。
        static let simplifyMaxDeviationM = 0.3
        // multipolygon inner 洞上限：超限整 way 隔離
        // （fail-closed），不丟洞把交通島誤判成路面。
        static let maxHolesPerWay = 8
        static let maxHolePointsPerWay = 256
    }

    /// 熱/低電量降載參數（第18項）：本層 display-only，
    /// 降載順序先砍自己的 GPS 精度/查詢頻率/recompute
    /// 頻率，把熱預算留給偵測警告；critical 直接停
    /// 定位與查詢、縮回 6m 並明示，不默默凍結舊投影。
    /// headingFilter 維持 None（羅盤便宜、filter 會假
    /// 過期，見 ensureManager），CPU 靠 recompute 節流；
    /// distanceFilter 維持 None（抑制回呼會假定位過期），
    /// GPS 耗電靠 desiredAccuracy 分級＋critical 停更。
    /// pausesAutomatically 一律 false：iOS 靜止自動暫停
    /// 會停更定位回呼，靜止使用者投影被 locExpiry 誤殺
    /// 縮回 6m；省電靠精度分級，不靠暫停（同
    /// distanceFilter 的假過期理由）。
    /// desiredAccuracy 下限 NearestTenMeters，不用
    /// HundredMeters：百米級誤差讓查詢門檻（20m）與
    /// 精確門檻（5m）永遠過不了，道路層形同關閉卻
    /// 看不出是降載所致。砍精度的降載同步放寬查詢
    /// 門檻至 30m（queryMaxAccuracyM，查詢半徑同值），
    /// 精確門檻不放寬（誤差 10m 畫精確多邊形是假精確），
    /// 改以 note 明示降載 label 與精確條件；label 另進
    /// queryStatus log，降載狀態文案/log 都看得到。
    struct LoadParams: Equatable, Sendable {
        var recomputeIntervalS: Double
        var queryMinIntervalS: Double
        // 覆蓋封頂/空間失效繞過降載間隔時的下限：
        // 一般8s防429、serious 12s、critical 無限（停查）。
        var queryIntervalFloorS: Double =
            Parameters.queryMinIntervalFloorS
        var desiredAccuracyM: Double  // CLLocationAccuracy 值
        var pausesAutomatically: Bool
        var suspended: Bool           // critical：停定位/查詢
        var label: String
        var queryMaxAccuracyM: Double
        var note: String  // 降載文案後綴，nominal 為空
    }

    static func loadParams(
        thermal: ProcessInfo.ThermalState,
        lowPower: Bool) -> LoadParams {
        switch thermal {
        case .critical:
            return LoadParams(
                recomputeIntervalS: 2.0,
                queryMinIntervalS: .infinity,
                queryIntervalFloorS: .infinity,
                desiredAccuracyM:
                    kCLLocationAccuracyNearestTenMeters,
                pausesAutomatically: false,
                suspended: true, label: "thermal-critical",
                queryMaxAccuracyM: Parameters.queryRadiusM,
                note: "（降載 thermal-critical）")
        case .serious:
            let label = lowPower
                ? "thermal-serious+lowpower"
                : "thermal-serious"
            return LoadParams(
                recomputeIntervalS: 1.0,
                queryMinIntervalS: max(
                    Parameters.queryMinIntervalS
                        * (lowPower ? 4 : 3),
                    lowPower ? 45 : 30),
                queryIntervalFloorS: 12.0,
                desiredAccuracyM:
                    kCLLocationAccuracyNearestTenMeters,
                pausesAutomatically: false,
                suspended: false, label: label,
                queryMaxAccuracyM: Parameters.queryRadiusM,
                note: "（降載 \(label)：定位精度降低，"
                    + "精確投影需誤差≤5公尺）")
        case .fair where !lowPower:
            // fair 常態出現（相機＋推論）：GPS 精度不砍
            // （精確門檻5m），只降 recompute/查詢頻率。
            return LoadParams(
                recomputeIntervalS: 0.35,
                queryMinIntervalS:
                    Parameters.queryMinIntervalS * 1.5,
                desiredAccuracyM: kCLLocationAccuracyBest,
                pausesAutomatically: false,
                suspended: false, label: "thermal-fair",
                queryMaxAccuracyM:
                    Parameters.gpsQueryMaxAccuracyM,
                note: "（降載 thermal-fair：查詢/重算已降頻）")
        default:
            if lowPower {
                return LoadParams(
                    recomputeIntervalS: 0.5,
                    queryMinIntervalS: max(
                        Parameters.queryMinIntervalS * 2, 20),
                    desiredAccuracyM:
                        kCLLocationAccuracyNearestTenMeters,
                    pausesAutomatically: false,
                    suspended: false, label: "lowpower",
                    queryMaxAccuracyM: Parameters.queryRadiusM,
                    note: "（降載 lowpower：定位精度降低，"
                        + "精確投影需誤差≤5公尺）")
            }
            return LoadParams(
                recomputeIntervalS: 0.2,
                queryMinIntervalS: Parameters.queryMinIntervalS,
                desiredAccuracyM: kCLLocationAccuracyBest,
                pausesAutomatically: false,
                suspended: false, label: "nominal",
                queryMaxAccuracyM:
                    Parameters.gpsQueryMaxAccuracyM,
                note: "")
        }
    }

    /// 主站 + 備援站（皆全球覆蓋的公開 Overpass 實例）。
    /// 失敗輪替、成功黏住當前站（備援站定期回主站
    /// 探測，見 chooseEndpoint）；全域退避先行、再加
    /// per-endpoint Retry-After deadline，被封的站
    /// 到期前不選，不是拿備援站繞 429 限流。
    static let endpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
    ]

    /// GPS 抖動門檻：位移須超過定位誤差半徑才算真的
    /// 移動（誤差20m時原12m門檻靜止抖動就狂查）。
    /// 上限18m < cacheValidRadiusM 20m，保證在快取
    /// 空間失效前就觸發重查。靜止（Doppler 上界<0.5）
    /// 放大到25m：15–20m 跳點快取仍空間有效，不查；
    /// 真偏移>25m 再靠持續確認＋30s冷卻把關。
    static func effectiveMoveTriggerM(
        accuracyM: Double, stationary: Bool = false) -> Double {
        let base: Double
        if accuracyM.isFinite, accuracyM >= 0 {
            base = min(max(Parameters.queryMoveTriggerM,
                           accuracyM),
                       Parameters.queryMoveTriggerMaxM)
        } else {
            base = Parameters.queryMoveTriggerM
        }
        return stationary
            ? max(base, Parameters.stationaryMoveTriggerM)
            : base
    }

    /// 速度可信：有限、非負、speedAccuracy ≤0.8
    /// （同 course 把關）；不可信回 nil，排程不拿它
    /// 判靜止/移動（fail toward 覆蓋，不抑制查詢）。
    static func trustedSpeedMps(
        speedMps: Double?, speedAccuracyMps: Double?)
        -> Double? {
        guard let speedMps, let speedAccuracyMps,
              speedMps.isFinite, speedMps >= 0,
              speedAccuracyMps.isFinite,
              speedAccuracyMps >= 0,
              speedAccuracyMps
                <= Parameters.courseMaxSpeedAccuracyMps
        else { return nil }
        return speedMps
    }

    static func isStationary(
        speedMps: Double?, speedAccuracyMps: Double?) -> Bool {
        guard let speed = trustedSpeedMps(
                speedMps: speedMps,
                speedAccuracyMps: speedAccuracyMps),
              let acc = speedAccuracyMps else { return false }
        return speed + acc
            < Parameters.stationarySpeedMaxMps
    }

    static func isMovingConfirmed(
        speedMps: Double?, speedAccuracyMps: Double?) -> Bool {
        guard let speed = trustedSpeedMps(
                speedMps: speedMps,
                speedAccuracyMps: speedAccuracyMps),
              let acc = speedAccuracyMps else { return false }
        return speed >= Parameters.movingSpeedMinMps
            && speed - acc
                >= Parameters.movingSpeedLowerBoundMps
    }

    /// prefetch 中心前移量：速度×6s、上限10m，速度
    /// <1m/s 或不可信不移。前移後觸發距離以新中心計，
    /// 等效多走 shift 公尺才觸發/失效，fair 18s 在
    /// 步速1.4 時觸發約16.7s、失效約20s，不再必盲。
    static func prefetchShiftM(
        speedMps: Double?, speedAccuracyMps: Double?) -> Double {
        guard let speed = trustedSpeedMps(
                speedMps: speedMps,
                speedAccuracyMps: speedAccuracyMps),
              speed >= Parameters.prefetchMinSpeedMps
        else { return 0 }
        return min(Parameters.prefetchMaxShiftM,
                   speed * Parameters.prefetchLeadS)
    }

    /// 依速度封頂最小間隔：移動中（≥1m/s）間隔不得
    /// 超過「走到空間失效的預估時間－延遲預算」，
    /// (shift+20)/速度－3s；fair 18s/低電量24s/serious
    /// 36s 都被封到覆蓋安全值，下限 loadFloor 防429。
    /// 慢行/靜止/速度不可信不封頂，降載間隔照舊
    /// （靜止靠 TTL、慢行觸發時間本就晚於間隔）。
    static func effectiveQueryIntervalS(
        loadIntervalS: Double, loadFloorS: Double,
        speedMps: Double?, speedAccuracyMps: Double?,
        centerShiftM: Double) -> Double {
        guard loadIntervalS.isFinite else { return .infinity }
        guard let speed = trustedSpeedMps(
                speedMps: speedMps,
                speedAccuracyMps: speedAccuracyMps),
              speed >= Parameters.prefetchMinSpeedMps
        else { return loadIntervalS }
        let shift = centerShiftM.isFinite
            ? min(max(centerShiftM, 0),
                  Parameters.prefetchMaxShiftM) : 0
        let coverageCap = (shift
            + Parameters.cacheValidRadiusM) / speed
            - Parameters.queryLatencyBudgetS
        return min(loadIntervalS,
                   max(loadFloorS, coverageCap))
    }

    struct QuerySchedule: Equatable {
        var shouldQuery: Bool
        var effectiveIntervalS: Double
        var moveTriggerM: Double
        var stationary: Bool
        var movingConfirmed: Bool
    }

    /// 查詢排程判定（定位回呼與計時器共用，純函式鏡像
    /// ci/test_road_ahead.py should_query）：到期條件=
    /// 無快取/TTL到期、移動達觸發、或預測延遲預算內
    /// 跨空間半徑；閘門=精度、定位年齡≤15s、退避、
    /// 在途、降載停查、有效間隔（速度封頂＋空間失效
    /// 繞過至下限，靜止移動查詢冷卻30s）。移動觸發
    /// 未確認移動者須後續新 fix 持續3s（跳點確認，
    /// 計時器拿同一 fix 重算不算確認）。
    static func queryScheduleDecision(
        now: TimeInterval, lastAttemptAt: TimeInterval,
        lastSuccessAt: TimeInterval, movedM: Double?,
        accuracyM: Double, queryMaxAccuracyM: Double,
        locAgeS: Double, backoffUntil: TimeInterval,
        taskRunning: Bool, suspended: Bool,
        loadIntervalS: Double, loadFloorS: Double,
        speedMps: Double?, speedAccuracyMps: Double?,
        radialSpeedMps: Double?, centerShiftM: Double,
        moveCandidateAgeS: Double,
        moveCandidateNewFix: Bool) -> QuerySchedule {
        let stationary = isStationary(
            speedMps: speedMps,
            speedAccuracyMps: speedAccuracyMps)
        let moving = isMovingConfirmed(
            speedMps: speedMps,
            speedAccuracyMps: speedAccuracyMps)
        let trigger = effectiveMoveTriggerM(
            accuracyM: accuracyM, stationary: stationary)
        let fresh = movedM != nil
            && now - lastSuccessAt <= Parameters.cacheTTLS
        let moved = movedM ?? .infinity
        let dueByMove = fresh && moved >= trigger
        let radial = radialSpeedMps
            ?? trustedSpeedMps(speedMps: speedMps,
                               speedAccuracyMps:
                                   speedAccuracyMps) ?? 0
        let dueByPrediction = fresh && moving && radial > 0.5
            && moved + radial * Parameters.queryLatencyBudgetS
                >= Parameters.cacheValidRadiusM
        let due = !fresh || dueByMove || dueByPrediction
        var interval = effectiveQueryIntervalS(
            loadIntervalS: loadIntervalS, loadFloorS: loadFloorS,
            speedMps: speedMps,
            speedAccuracyMps: speedAccuracyMps,
            centerShiftM: centerShiftM)
        // 已空間失效：繞過降載間隔至下限（靜止跳點除外，
        // 靜止走確認＋冷卻，不拿跳點繞降載）。
        if fresh, moved > Parameters.cacheValidRadiusM,
           !stationary {
            interval = min(interval, loadFloorS)
        }
        if stationary, dueByMove {
            interval = max(
                interval,
                Parameters.stationaryQueryMinIntervalS)
        }
        let confirmed = moving || !dueByMove
            || (moveCandidateNewFix
                && moveCandidateAgeS >= Parameters.moveConfirmS)
        let gates = !suspended && !taskRunning
            && accuracyM >= 0
            && accuracyM <= queryMaxAccuracyM
            && locAgeS <= Parameters.queryLocMaxAgeS
            && now >= backoffUntil
            && now - lastAttemptAt >= interval
        return QuerySchedule(
            shouldQuery: due && confirmed && gates,
            effectiveIntervalS: interval,
            moveTriggerM: trigger,
            stationary: stationary, movingConfirmed: moving)
    }

    /// 空間有效遲滯閂：有效時 >20m 才失效，失效後
    /// ≤18m 才恢復（見 cacheValidEnterRadiusM）。
    static func updateSpatialLatch(
        previous: Bool, distFromCenterM: Double) -> Bool {
        guard distFromCenterM.isFinite else { return false }
        return previous
            ? distFromCenterM
                <= Parameters.cacheValidRadiusM
            : distFromCenterM
                <= Parameters.cacheValidEnterRadiusM
    }

    /// waiting 原因（DTO waitingReason rawValue）：
    /// 查詢中/退避中/定位精度不足/降載/定位中分流，
    /// 文案與 DTO 同源，不再一律「過期或查詢中」。
    enum WaitingReason: String, Equatable, Sendable {
        case locating, querying, backoff, poorAccuracy, loadShed
    }

    /// waiting 分類：降載停查>在途查詢>精度不足（查了
    /// 也被精度閘門擋，根因先講）>退避（帶 retryIn）>
    /// 降載間隔>查詢間隔等待（帶 retryIn）。
    static func waitingClassification(
        taskRunning: Bool, backoffInS: Double,
        accuracyM: Double, queryMaxAccuracyM: Double,
        suspended: Bool, loadShedBlocked: Bool,
        nextQueryInS: Double)
        -> (reason: WaitingReason, retryInS: Int?) {
        func ceilS(_ v: Double) -> Int? {
            v.isFinite && v > 0
                ? min(Int(v.rounded(.up)), 300) : nil
        }
        if suspended { return (.loadShed, nil) }
        if taskRunning { return (.querying, nil) }
        if !(accuracyM >= 0)
            || accuracyM > queryMaxAccuracyM {
            return (.poorAccuracy, nil)
        }
        if backoffInS > 0 {
            return (.backoff, ceilS(backoffInS))
        }
        if loadShedBlocked {
            return (.loadShed, ceilS(nextQueryInS))
        }
        return (.querying, ceilS(nextQueryInS))
    }

    static func waitingText(
        base: String, reason: WaitingReason,
        retryInS: Int?, accuracyM: Double) -> String {
        switch reason {
        case .locating:
            return base + "，定位中，維持 6 公尺"
        case .querying:
            return retryInS.map {
                base + "，查詢間隔等待中，約 \($0) 秒後重查，維持 6 公尺"
            } ?? base + "，地圖查詢中，維持 6 公尺"
        case .backoff:
            return base + "，地圖查詢退避中，約 "
                + "\(retryInS ?? 0) 秒後重試，維持 6 公尺"
        case .poorAccuracy:
            let acc = accuracyM.isFinite && accuracyM >= 0
                ? Int(accuracyM.rounded()) : 0
            return base + "，定位精度不足（誤差約 \(acc) 公尺），"
                + "暫不查詢，維持 6 公尺"
        case .loadShed:
            return retryInS.map {
                base + "，裝置降載，查詢間隔拉長，約 \($0) 秒後重查，維持 6 公尺"
            } ?? base + "，裝置降載，道路層已暫停，維持 6 公尺"
        }
    }

    /// Retry-After 解析：delta-seconds 與 HTTP-date
    /// （IMF-fixdate / RFC850 / asctime）都收；負值、
    /// NaN、inf、亂字串回 nil；過去的日期回 0。
    /// 回傳原值只夾30天（per-endpoint deadline 用），
    /// 不夾300s——全域退避的300s 上限由
    /// failureWaitS 另行把關，兩者不可混同，否則
    /// 伺服器要求等1小時、我方300s 後打回原站。
    static func parseRetryAfterS(_ value: String?,
                                 now: Date = Date()) -> Double? {
        guard let raw = value?.trimmingCharacters(
                in: .whitespaces), !raw.isEmpty else { return nil }
        if let secs = Double(raw) {
            guard secs.isFinite, secs >= 0 else { return nil }
            return min(secs, Parameters.retryAfterEndpointMaxS)
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        for pattern in ["EEE, dd MMM yyyy HH:mm:ss zzz",
                        "EEEE, dd-MMM-yy HH:mm:ss zzz",
                        "EEE MMM d HH:mm:ss yyyy"] {
            fmt.dateFormat = pattern
            if let date = fmt.date(from: raw) {
                return min(max(date.timeIntervalSince(now), 0),
                           Parameters.retryAfterEndpointMaxS)
            }
        }
        return nil
    }

    /// 全域失敗等待秒數（任一站查詢前先等完）：指數
    /// 退避（10×2^(streak-1)，夾300s）+ 0–25% 抖動
    /// 避免多裝置同步重試；連敗≥3熔斷至少等60s。
    /// 429 下限60s（沒給 Retry-After 也等60）；給了
    /// Retry-After 時全域等待取其300s 內部分，超出
    /// 部分由 per-endpoint deadline 繼續封該站，
    /// 不因全域等待結束就打回原站。jitter01 由
    /// 呼叫端注入隨機值，純函式可測。
    static func failureWaitS(code: Int, retryAfterS: Double?,
                             streak: Int,
                             jitter01: Double) -> Double {
        let n = max(streak, 1)
        var wait = min(Parameters.backoffMaxS,
                       Parameters.backoffBaseS
                           * pow(2.0, Double(min(n, 6) - 1)))
        if n >= Parameters.circuitOpenStreak {
            wait = max(wait, Parameters.circuitOpenMinS)
        }
        let j = jitter01.isFinite
            ? min(max(jitter01, 0), 1) : 0
        wait += wait * 0.25 * j
        if code == 429 {
            wait = max(wait, min(max(retryAfterS ?? 60, 60),
                                 Parameters.retryAfterMaxS))
        } else if let retryAfterS, retryAfterS.isFinite {
            wait = max(wait, min(max(retryAfterS, 0),
                                 Parameters.retryAfterMaxS))
        }
        return min(wait, Parameters.backoffMaxS)
    }

    /// 失敗分類：offline=裝置無網路（非該站之過，
    /// 不輪替、不累積熔斷、路徑恢復探測）；content=
    /// 200 但內容不可用（remark/解析失敗/資料過舊/
    /// 超量，該站過載或落後）；endpoint=其餘一切
    /// HTTP 失敗（含 3xx 重導向被拒、4xx、5xx）與
    /// 非離線傳輸錯誤（DNS/連線/TLS/逾時）。4xx 多
    /// 為站別問題（403 IP/UA 封鎖、404 路徑下線、
    /// 405/410/413 站別限制、400 站別查詢限制），
    /// 即使真是查詢問題，全域退避仍封頂總頻率、
    /// 輪替只把負載分攤兩站，故一律輪替。
    enum FailureKind: Equatable, Sendable {
        case offline, endpoint, content
    }
    /// NSURLError 離線類：notConnectedToInternet
    /// (-1009)、networkConnectionLost (-1005)、
    /// internationalRoamingOff (-1018)、callIsActive
    /// (-1019)、dataNotAllowed (-1020)。
    static let offlineURLErrorCodes: Set<Int> = [
        -1009, -1005, -1018, -1019, -1020]
    static func failureKind(code: Int,
                            urlErrorCode: Int?) -> FailureKind {
        if code == 0, let urlErrorCode,
           offlineURLErrorCodes.contains(urlErrorCode) {
            return .offline
        }
        return code == 200 ? .content : .endpoint
    }
    static func shouldRotateEndpoint(
        kind: FailureKind) -> Bool { kind != .offline }
    static func countsTowardCircuit(
        kind: FailureKind) -> Bool { kind != .offline }

    /// 完整查詢（含父 relation out body）失敗是否改查
    /// way-only 降級：200 但內容不可用（remark/maxsize
    /// 撐爆/串流超量/解析失敗）、400（站別查詢限制）、
    /// 408/504（查詢逾時）多半是 relation 成員清單
    /// 膨脹，拿掉 relation 的小查詢可能成功，整層不
    /// 被父 relation 打死。429 限流絕不降級重打（尊重
    /// Retry-After）、離線/傳輸/其餘 5xx 是站或網路
    /// 問題，小查詢也救不了，走原退避/輪替。已是
    /// way-only 不再降級（防迴圈）。降級成功只代表
    /// way 路面可用，multipolygon 路面與父 relation
    /// 限制缺席，queryStatus 明示 degraded=wayOnly。
    static func shouldDegradeToWayOnly(
        code: Int, parseFailed: Bool,
        alreadyWayOnly: Bool,
        urlErrorCode: Int? = nil) -> Bool {
        if alreadyWayOnly { return false }
        if code == 200 { return parseFailed }
        // transport 總期限逾時（-1001）同 408/504：
        // 可能是成員清單膨脹拖爆，小查詢可能成功。
        if urlErrorCode == NSURLErrorTimedOut { return true }
        return code == 400 || code == 408 || code == 504
    }

    /// 資料新鮮度（osm3s.timestamp_osm_base）：
    /// stale=超過 maxDataAgeS，整筆視失敗；unknown=
    /// 缺失/不可解析/未來偏差過大，可用但不黏站；
    /// 其餘 fresh。裝置牆鐘錯誤時可能誤判 stale，
    /// 兩站皆然、退避後重試，不畫舊資料冒充即時。
    enum DataFreshness: Equatable, Sendable {
        case fresh, stale, unknown
    }
    static func dataFreshness(osmBase: Date?,
                              now: Date) -> DataFreshness {
        guard let osmBase else { return .unknown }
        let age = now.timeIntervalSince(osmBase)
        if age > Parameters.maxDataAgeS { return .stale }
        if age < -Parameters.dataFutureSkewS { return .unknown }
        return .fresh
    }
    /// osm3s 時間戳（ISO8601，如 2026-12-21T01:02:03Z，
    /// 容忍小數秒）；不可解析回 nil（unknown）。
    static func parseOSMBaseTimestamp(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        if let date = fmt.date(from: raw) { return date }
        fmt.formatOptions = [.withInternetDateTime,
                             .withFractionalSeconds]
        return fmt.date(from: raw)
    }

    /// 選站（純函式）：偏好站未被 per-endpoint
    /// deadline 封住就用偏好站；在備援站且回主站
    /// 探測到期、主站未封，探測主站（不永久黏
    /// 備援）；偏好站被封改用其他未封站；全封回
    /// nil（呼叫端等待最早到期，不打回被封的站）。
    /// now/blockedUntil/nextPrimaryProbeAt 皆連續
    /// 時鐘（continuousNow，含睡眠）。
    static func chooseEndpoint(
        preferred: Int, blockedUntil: [TimeInterval],
        now: TimeInterval,
        nextPrimaryProbeAt: TimeInterval) -> Int? {
        let count = endpoints.count
        guard count > 0 else { return nil }
        func free(_ i: Int) -> Bool {
            now >= (i < blockedUntil.count
                    ? blockedUntil[i] : 0)
        }
        let pref = ((preferred % count) + count) % count
        if pref != 0, now >= nextPrimaryProbeAt, free(0) {
            return 0
        }
        for offset in 0..<count {
            let i = (pref + offset) % count
            if free(i) { return i }
        }
        return nil
    }

    /// 懲罰衰減判定：距上次嘗試超過 streakDecayS
    /// （連續時鐘，睡眠也計）即重置 streak/回主站
    /// 偏好。開關快速來回切不衰減（防繞退避），
    /// 隔夜/隔小時重開不背舊懲罰。
    static func shouldDecayPenalty(
        lastAttemptAt: TimeInterval,
        now: TimeInterval) -> Bool {
        now - lastAttemptAt > Parameters.streakDecayS
    }

    /// User-Agent：版號讀殼的 CFBundleShortVersionString
    /// （MARKETING_VERSION），升殼自動同步、不再手寫
    /// 過期版號；只留 ASCII 英數與 . - 防 header
    /// 注入，讀不到時 fallback 現行殼版。
    static func userAgent(bundleVersion: String?) -> String {
        let clean = (bundleVersion ?? "").filter {
            ($0.isASCII && ($0.isLetter || $0.isNumber))
                || $0 == "." || $0 == "-"
        }
        return "PedestrianAlert/\(clean.isEmpty ? "0.1.3" : clean)"
            + " (personal)"
    }

    /// 連續時鐘（mach_continuous_time，含睡眠）：
    /// 網路懲罰/快取/定位朝向年齡一律以此計，裝置
    /// 睡眠期間 systemUptime 停走、醒來舊退避/舊
    /// 定位不得冒充未過期。State.updatedUptime 錨點
    /// 仍是 systemUptime 基準（下游以此比對），
    /// 發布時以連續年齡回推錨點（見 recomputeNow）。
    private static let timebase: (numer: Double, denom: Double) = {
        var info = mach_timebase_info_data_t()
        _ = mach_timebase_info(&info)
        return (Double(info.numer),
                max(Double(info.denom), 1))
    }()
    static func continuousNow() -> TimeInterval {
        Double(mach_continuous_time())
            * timebase.numer / timebase.denom / 1e9
    }

    struct Pt: Equatable, Sendable {
        var lat: Double; var fwd: Double
    }
    /// 相對查詢中心 ENU 公尺。具名 struct（非 tuple）
    /// 才能 Sendable：parse 在背景佇列產出、回 MainActor。
    struct ENU: Hashable, Sendable {
        var e: Double; var n: Double
    }
    /// 路寬來源：文案/log 誠實標示，不把推估冒充實測。
    /// rawValue 即 log/DTO 欄位值。
    enum WidthSource: String, Equatable, Hashable, Sendable {
        case carriageway = "width:carriageway"
        case width
        case estWidth = "est_width"
        case lanes
        case `default`
        case area
        // 膠囊寬度有限、截斷先砍尾端：註記縮短，
        // 但推估來源仍須可見，不冒充實測。
        var note: String {
            switch self {
            case .carriageway, .width: return "（寬依地圖）"
            case .estWidth: return "（寬推估）"
            case .lanes: return "（寬依車道推估）"
            case .default: return "（寬依等級推估）"
            case .area: return "（路面範圍）"
            }
        }
        /// 路寬相對誤差係數（display-only 啟發值，
        /// 非校準量測）：近緣誤差 = 寬×係數/2，再除
        /// sin(入路邊夾角)。地圖標示仍有描繪誤差；
        /// est_width 明示推估；車道數×法規寬忽略路肩/
        /// 停車帶；等級預設取法規下限與原預設較大者，
        /// 實寬可差更多；area 為真多邊形無寬度推估。
        var widthErrorCoeff: Double {
            switch self {
            case .carriageway, .width: return 0.05
            case .estWidth: return 0.20
            case .lanes: return 0.25
            case .default: return 0.35
            case .area: return 0
            }
        }
    }
    struct WidthEstimate: Equatable {
        var widthM: Double
        var source: WidthSource
    }
    struct Segment: Equatable {
        var polygon: [Pt]      // lat右正、fwd前（公尺）
        var nearestM: Double
        var widthSource: WidthSource = .default
        var widthM: Double? = nil  // area 多邊形無單一寬度
        /// 入路邊與前向夾角（度，0=平行、90=橫切）：
        /// 距離不確定度以 1/sinθ 放大（見 distanceText）。
        var angleDeg: Double = 90
        /// 路寬來源誤差係數（WidthSource.widthErrorCoeff）。
        var widthErrorCoeff: Double = 0
    }
    /// 最近車路身分：遲滯閂綁路段用。OSM id＋isArea
    /// 區分 way/relation 同號；最近路段換成另一條時舊
    /// 閂/hold 不得轉移（roadDisplayStep），新路段須
    /// 重新進 9.5m 進入門檻，不得借舊閂用 10.5m 退出帶。
    struct RoadIdentity: Equatable, Hashable, Sendable {
        var id: Int64
        var isArea: Bool
    }
    /// evaluate 最近車路資訊：距離文案不確定度所需
    /// 夾角/路寬/來源係數與 nearest 同源回傳，不靠
    /// 顯示段反推（最近段可能被裁剪/封頂未顯示，
    /// 拿次近段的寬度來源會標錯）。
    struct NearestInfo: Equatable {
        var distanceM: Double
        var angleDeg: Double = 90
        var widthM: Double? = nil
        var widthSource: WidthSource = .default
        /// 貢獻者 way id（歸屬核對/log；0=未標）。
        /// onRoad 來源另以 evaluate 的 onRoadInfo 回傳，
        /// 與 nearest 貢獻者分離：人在 A 路上、最近邊
        /// 卻是 B 路路緣時，文案/寬度來源不得混用。
        var wayId: Int64 = 0
        /// 貢獻者是否 area 路面（與 wayId 合成
        /// RoadIdentity 供遲滯閂綁路段）。
        var isArea: Bool = false
        var widthErrorCoeff: Double {
            widthSource.widthErrorCoeff
        }
    }
    struct State: Equatable {
        // off/waiting/ok/onRoad/sideRoad/noRoad/poorGPS/
        // headingUnknown/error
        var status: String = "off"
        /// 使用者原點在車路面多邊形內（地圖估計）。
        /// 與 nearestRoadM 分離：nearest=0 混同在路上、
        /// 路緣貼腳、斜交走廊側邊重疊三狀態，靠本欄區分；
        /// 平行沿路走（角度過濾不觸發）也靠本欄判定。
        var onRoad: Bool = false
        /// 側邊弱提示（路緣進走廊但中心線未合格）：與
        /// onRoad/nearest 分離，不報距離、不延伸雷達；
        /// statusText 區分側邊/前方，膠囊靠本欄/status
        /// 在 rangeM=6 時仍可見。
        var sideRoad: Bool = false
        var displayRangeM: Double = Parameters.visionRangeM
        var segments: [Segment] = []
        var nearestRoadM: Double? = nil
        /// 最近車路的路寬來源（WidthSource rawValue）與
        /// 採用寬度；無車路/area 多邊形時 widthM 為 nil。
        var widthSource: String? = nil
        var nearestWidthM: Double? = nil
        var accuracyM: Double? = nil
        var headingDeg: Double? = nil
        var headingAccuracyDeg: Double? = nil
        var queryStatus: String = "idle"
        /// waiting 原因分流（WaitingReason rawValue）與
        /// 退避/間隔等待的約略重試秒數；非 waiting 為 nil。
        /// DTO 同名欄位帶出，JS 驗證後顯示/降級。
        var waitingReason: String? = nil
        var retryInS: Int? = nil
        // 新鮮度錨點：算出本狀態的最舊輸入時刻（定位/朝向
        // 取小者；純事件狀態如失敗/等待為事件時刻）。
        // 發布、節流補送都不得重蓋章，否則舊投影被洗成新鮮。
        var updatedUptime: TimeInterval = 0
        var statusText: String = "前方車路：關閉"
        static let off = State()
    }

    struct Way: Hashable, Sendable {
        var id: Int64
        var highway: String
        var widthM: Double
        var enu: [ENU]  // 相對查詢中心公尺，點數 parse 封頂
        var isArea: Bool = false  // area:highway 路面多邊形真寬度
        var widthSource: WidthSource = .default
        // multipolygon inner 環（交通島等洞）：保留至
        // evaluate 扣除，洞內不算 onRoad、中心線交集
        // 扣掉洞段；點數 parse 封頂（maxHolePointsPerWay）。
        var holes: [[ENU]] = []
    }

    /// parse 產出：封頂後幾何＋資料庫時間戳
    /// （osm3s.timestamp_osm_base，新鮮度判定用）。
    struct ParsedResponse: Sendable {
        var ways: [Way]
        var osmBaseTimestamp: Date?
        /// 截斷/預算超支丟掉可用幾何或限制：查無路
        /// 時不得判 noRoad（假沒路），降 waiting；
        /// 有路時照顯示（正證據），queryStatus 標示。
        var incomplete: Bool = false
    }

    /// 角度遲滯狀態：每中心線路段一筆。鍵含 OSM id、段序與
    /// 端點指紋（相對查詢中心，量化0.1m）：使用者移動/轉向
    /// 不變鍵；重查換中心或幾何改變即新鍵、重新以進門檻判定。
    struct SegmentKey: Hashable {
        var id: Int64
        var index: Int
        var ax: Int; var ay: Int; var bx: Int; var by: Int
    }
    enum AngleMode { case shallow, diagonal, cross }

    /// 側邊弱提示：路緣進走廊 ±0.9m 且在前方、但中心線
    /// 交集未合格（平行側路 lat0.2、T字出口止於側邊）。
    /// direction=left/right/center（走廊內重心側）；
    /// shallow=與前向夾角 <15°（平行路/人行道偏航），
    /// 文案降級；edgeLatM 為走廊內最靠中心線的路緣 lat
    /// （帶號），frontFwdM 為走廊內最近 fwd——兩者只供
    /// 排序/除錯，文案不報距離（不假報）。
    struct SideHint: Equatable {
        var direction: String
        var shallow: Bool
        var edgeLatM: Double
        var frontFwdM: Double
    }

    /// 幾何觸發遲滯狀態（呼叫端跨輪持有、stop 時清）：
    /// 角度模式、中心線交集已觸發路段（進0.5/退0.25）、
    /// 側邊提示已觸發路段（進9.5/退10.5）、onRoad 閂
    /// （深入>0.3進、出邊緣外退）。每輪修剪未見路段。
    struct TriggerState {
        var angleModes: [SegmentKey: AngleMode] = [:]
        var centerlineLatched: Set<SegmentKey> = []
        var sideLatched: Set<SegmentKey> = []
        var onRoadLatched = false
        /// 輸入失效（定位/朝向/快取過期、失敗）時清觸發
        /// 閂但保留角度模式：不拿舊閂在恢復時復活提示。
        mutating func resetTriggerLatches() {
            centerlineLatched = []
            sideLatched = []
            onRoadLatched = false
        }
    }

    /// evaluateDetailed 結果：segments/nearest/onRoad 與
    /// 舊 evaluate 同義；nearestInfo 與 nearest 同源；
    /// onRoadDepthM 為原點 signed depth（正=深入路面、
    /// 0=邊緣、負=路面外，封頂 -2）；sideHint 為側邊
    /// 弱提示（與前方 nearest 並存時供文案附加側緣迫近）。
    struct Evaluation {
        var segments: [Segment]
        var nearest: Double?
        var nearestInfo: NearestInfo?
        var onRoadInfo: NearestInfo?
        var onRoad: Bool
        var onRoadDepthM: Double
        var sideHint: SideHint?
    }

    /// 遲滯轉移：回傳本輪模式，nil=不入廊。overlapM 為路面
    /// 多邊形與走廊 ±0.9m 的 lat 重疊寬（<0=未入廊）。
    /// shallow（<35°）：重疊≥0 即入候選（最近邊由中心線交集把關），
    /// 已入廊者角度升至40°才解除，不因跨35°被斜交規則踢掉。
    /// diagonal（35–55°）：進須重疊≥0.9m，已入廊者重疊
    /// 退到0.45m才解除。
    /// cross（≥55°）：重疊≥0 即入廊，已入廊者退到50°才
    /// 解除；退下時重疊達0.9m則降 diagonal 繼續，否則
    /// 解除（須重新達55°或重疊0.9才再進，形成遲滯環）。
    static func nextAngleMode(prev: AngleMode?, angleDeg: Double,
                              overlapM: Double) -> AngleMode? {
        let eps = 1e-9
        if angleDeg >= Parameters.crossEnterDeg, overlapM >= -eps {
            return .cross
        }
        if prev == .cross,
           angleDeg >= Parameters.crossExitDeg, overlapM >= -eps {
            return .cross
        }
        if angleDeg < Parameters.shallowMaxDeg, overlapM >= -eps {
            return .shallow
        }
        if prev == .shallow,
           angleDeg < Parameters.shallowExitDeg, overlapM >= -eps {
            return .shallow
        }
        if prev == .diagonal,
           overlapM >= Parameters.diagonalExitOverlapM - eps {
            return .diagonal
        }
        if overlapM >= Parameters.diagonalEnterOverlapM - eps {
            return .diagonal
        }
        return nil
    }

    /// 無標籤時的等級預設寬：原預設與法規下限推估取最大值
    /// （Howard 定案）。法規下限：trunk 13（2車道×2向×3.25）、
    /// primary 12（4×3.0）、secondary 10（(3.0+2.0)×2）、
    /// tertiary/unclassified/service 5.6（2×2.8）、
    /// residential/living_street 3.5–4。_link 是匝道非主線，
    /// 取所屬等級半寬、下限 4.5m，避免主線全寬高估。
    static func defaultWidth(highway: String) -> Double {
        switch highway {
        case "trunk": return 13
        case "primary": return 12
        case "secondary": return 10
        case "tertiary": return 7
        case "unclassified", "service": return 5.6
        case "residential": return 4.5
        case "living_street": return 4
        case "trunk_link": return 6.5
        case "primary_link": return 6
        case "secondary_link": return 5
        case "tertiary_link": return 4.5
        case "cycleway", "path": return 3
        case "track": return 3.5
        default: return 4.5
        }
    }

    /// 法規車道寬下限：快速 3.25m、主要/次要 3.0m、
    /// 服務 2.8m；未明定等級（tertiary 以下）取 2.8m。
    static func laneWidth(highway: String) -> Double {
        switch highway {
        case "trunk", "trunk_link": return 3.25
        case "primary", "primary_link",
             "secondary", "secondary_link",
             "tertiary", "tertiary_link": return 3.0
        default: return 2.8
        }
    }

    // 路寬合理範圍：超出視為標籤錯誤往下 fallback，
    // 不再 clamp 到 25m 靜默低估寬路（近緣報太遠）、
    // 也不把 1m/600m 這類錯誤值夾成假寬度。
    static let minPlausibleWidthM = 1.8
    static let maxPlausibleWidthM = 60.0
    static let maxPlausibleLanes = 16

    /// 車道數等級上限：超過視為標籤錯誤（residential
    /// lanes=16 乘出 44.8m 假寬路、近緣報太近），整組
    /// lanes 拒絕往下 fallback，不 clamp 到上限冒充
    /// 真值。trunk 保留全域上限 16（10 車道 32.5m
    /// 合法寬路不封頂），低等級逐級收緊。
    static func maxLanes(highway: String) -> Int {
        switch highway {
        case "trunk": return 16
        case "primary": return 12
        case "secondary": return 10
        case "tertiary", "trunk_link": return 8
        case "unclassified", "residential",
             "primary_link", "secondary_link": return 6
        case "service", "tertiary_link": return 4
        case "living_street": return 3
        default: return 8
        }
    }

    /// 單一車道面證據：分隔雙向各自一條 way
    /// （dual_carriageway/divided）、圓環環道，或
    /// oneway 且有（等級上限內）車道數——lanes 是
    /// 這條 way 的實際車道數，單行＋車道數才證明
    /// 預設寬的另一半不在這條 way 上。oneway 本身
    /// 不是分隔證據：台灣整條單行道（無分隔島、
    /// 路面全寬）被砍半會低估路寬、近緣報太遠
    /// （tertiary 單行 3.5m 甚至窄於 residential）。
    static func isSingleCarriageway(
        tags: [String: String]) -> Bool {
        func val(_ k: String) -> String {
            (tags[k] ?? "").trimmingCharacters(in: .whitespaces)
                .lowercased()
        }
        if ["yes", "true", "1"].contains(val("dual_carriageway"))
            || ["yes", "true", "1"].contains(val("divided")) {
            return true
        }
        if val("junction") == "roundabout" { return true }
        guard ["yes", "true", "1", "-1"]
            .contains(val("oneway")) else { return false }
        let highway = enumTokens(tags["highway"]).first
            ?? enumTokens(tags["area:highway"]).first ?? ""
        return totalLanes(tags: tags, highway: highway) != nil
    }

    /// 等級預設寬（單一車道面版）：trunk/primary/
    /// secondary/tertiary 的雙向預設含兩方向車道，
    /// 單一車道面取半，但下限 4.5m 不低於
    /// residential 預設，維持等級排序（tertiary
    /// 減半 3.5m 窄於住宅巷不合理）；_link 本就是
    /// 單一匝道面、unclassified 以下預設是單一
    /// 路面實寬，不減半以免低估巷道。
    static func defaultWidth(highway: String,
                             singleCarriageway: Bool) -> Double {
        let base = defaultWidth(highway: highway)
        guard singleCarriageway else { return base }
        switch highway {
        case "trunk", "primary", "secondary", "tertiary":
            return max(base / 2, 4.5)
        default: return base
        }
    }

    /// 全形 ASCII（０-９、．，－；ｃｍ 等）轉半形、
    /// 全形空白轉一般空白：全形數字標籤（５.５、
    /// ５５０ｃｍ）與半形同義，不因字形被拒絕。
    static func normalizeFullwidth(_ s: String) -> String {
        String(s.unicodeScalars.map { scalar -> Character in
            if scalar.value == 0x3000 { return " " }
            if (0xFF01...0xFF5E).contains(scalar.value),
               let ascii = UnicodeScalar(scalar.value - 0xFEE0) {
                return Character(ascii)
            }
            return Character(scalar)
        })
    }

    /// 長度標籤解析（公尺）：無單位=公尺；支援
    /// m/metre(s)/meter(s)/cm/mm、ft/feet/foot/in/
    /// inch(es)、12'6" 與 12ft6in 複合英制、小數逗號
    /// （5,5）、約值前綴 ~、全形數字/單位、範圍/多值
    /// （5-6、5;6 取最大者，寬估計使近緣較早提示）。
    /// 範圍單位繼承：裸數字端繼承相鄰明示單位
    /// （18-20ft=20ft 非 18m、550-600cm=6m 非拒絕、
    /// 20-18ft=20ft、13-12ft6in 裸端繼承 ft）；
    /// 各端自帶單位者各用各的。全字串須吻合，
    /// 尾隨雜字（5abc、5m6）、負值、指數、nan/inf
    /// 一律拒絕往下 fallback，不做部分解析。
    static func parseLengthM(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        var s = normalizeFullwidth(raw)
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        s.removeAll { $0 == " " || $0 == "\t" }
        if s.hasPrefix("~") || s.hasPrefix("≈") { s.removeFirst() }
        guard !s.isEmpty, !s.hasPrefix("-"),
              !s.hasPrefix("+") else { return nil }
        for sep in [";", "–", "—", "-"] where s.contains(sep) {
            var parts = s.split(
                separator: Character(sep),
                omittingEmptySubsequences: false)
                .map(String.init)
            guard parts.count >= 2 else { return nil }
            // 明示單位（複合 ft/in 的裸端繼承 ft）；
            // 裸數字端取右側最近明示單位，無則左側。
            func explicitUnit(_ part: String) -> String? {
                var p = part
                if p.hasPrefix("~") || p.hasPrefix("≈") {
                    p.removeFirst()
                }
                if p.contains("'") || p.contains("ft") {
                    return "ft"
                }
                for suffix in ["millimeters", "millimetres",
                               "centimeters", "centimetres",
                               "metres", "meters", "metre",
                               "meter", "inches", "inch",
                               "feet", "foot", "mm", "cm",
                               "in", "m", "\""]
                where p.hasSuffix(suffix) { return suffix }
                return nil
            }
            func isBare(_ part: String) -> Bool {
                var p = part
                if p.hasPrefix("~") || p.hasPrefix("≈") {
                    p.removeFirst()
                }
                let t = p.replacingOccurrences(
                    of: ",", with: ".")
                return !t.isEmpty
                    && t.filter({ $0 == "." }).count <= 1
                    && t.allSatisfy({
                        ("0"..."9").contains($0) || $0 == "." })
                    && t.contains(where: {
                        ("0"..."9").contains($0) })
            }
            let units = parts.map(explicitUnit)
            for i in parts.indices where isBare(parts[i]) {
                let inherited = units[(i + 1)...]
                    .compactMap { $0 }.first
                    ?? units[..<i].compactMap { $0 }.last
                if let inherited { parts[i] += inherited }
            }
            var vals: [Double] = []
            for part in parts {
                guard let v = parseLengthM(part)
                else { return nil }
                vals.append(v)
            }
            return vals.max()
        }
        s = s.replacingOccurrences(of: ",", with: ".")
        func plain(_ t: String) -> Double? {
            guard !t.isEmpty,
                  t.filter({ $0 == "." }).count <= 1,
                  t.allSatisfy({
                      ("0"..."9").contains($0) || $0 == "." }),
                  t.contains(where: { ("0"..."9").contains($0) })
            else { return nil }
            return Double(t)
        }
        func inchesPart(_ rest0: String) -> Double? {
            var rest = rest0
            for suffix in ["inches", "inch", "in", "\""] {
                if rest.hasSuffix(suffix) {
                    rest = String(rest.dropLast(suffix.count))
                    break
                }
            }
            guard let v = plain(rest), v < 12 else { return nil }
            return v
        }
        if let i = s.firstIndex(of: "'") {
            guard let feet = plain(String(s[..<i]))
            else { return nil }
            let rest = String(s[s.index(after: i)...])
            if rest.isEmpty { return feet * 0.3048 }
            guard let inches = inchesPart(rest) else { return nil }
            return feet * 0.3048 + inches * 0.0254
        }
        if let r = s.range(of: "ft") {
            guard let feet = plain(String(s[..<r.lowerBound]))
            else { return nil }
            let rest = String(s[r.upperBound...])
            if rest.isEmpty { return feet * 0.3048 }
            guard let inches = inchesPart(rest) else { return nil }
            return feet * 0.3048 + inches * 0.0254
        }
        let units: [(String, Double)] = [
            ("millimeters", 0.001), ("millimetres", 0.001),
            ("centimeters", 0.01), ("centimetres", 0.01),
            ("mm", 0.001), ("cm", 0.01),
            ("metres", 1), ("meters", 1),
            ("metre", 1), ("meter", 1),
            ("inches", 0.0254), ("inch", 0.0254),
            ("feet", 0.3048), ("foot", 0.3048),
            ("ft", 0.3048), ("in", 0.0254),
            ("m", 1), ("\"", 0.0254)]
        for (suffix, factor) in units where s.hasSuffix(suffix) {
            guard let v = plain(String(s.dropLast(suffix.count)))
            else { return nil }
            return v * factor
        }
        return plain(s)
    }

    /// 車道數解析：只收整數且 ≤16（全形數字同義）；
    /// 2.5/20/abc 視為錯誤標籤拒絕，不再乘出寬度
    /// 後 clamp 25 掩蓋。
    static func parseLaneCount(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let s = normalizeFullwidth(raw)
            .trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty,
              s.allSatisfy({ ("0"..."9").contains($0) }),
              let v = Int(s), v <= maxPlausibleLanes
        else { return nil }
        return v
    }

    /// 總車道數：lanes 總數優先，但須在等級上限內
    /// （maxLanes）；總數超限/無效時改看方向分項
    /// 合計（同受等級上限），分項可救援錯誤總數；
    /// 都超限/無效回 nil 往下 fallback，不 clamp。
    static func totalLanes(tags: [String: String],
                           highway: String) -> Int? {
        let cap = maxLanes(highway: highway)
        if let total = parseLaneCount(tags["lanes"]),
           total > 0, total <= cap {
            return total
        }
        let parts = ["lanes:forward", "lanes:backward",
                     "lanes:both_ways"]
            .compactMap { parseLaneCount(tags[$0]) }
        guard !parts.isEmpty else { return nil }
        let sum = parts.reduce(0, +)
        return (sum > 0 && sum <= cap) ? sum : nil
    }

    /// 路寬＋來源：width:carriageway/width 實測標示
    /// 優先（合理範圍 1.8–60m，真值不與預設取大，
    /// 寬路不再被 clamp 25 低估），但須與參考寬
    /// （max(lanes 推估, 等級預設)）同量級：寬鬆
    /// 0.25–5 倍外視為標籤錯誤拒絕往下 fallback
    /// （residential width=60、primary width=2），
    /// trunk width=60 仍在 5 倍內接受。est_width
    /// 是推估，收緊為參考寬 0.5–2 倍，且不得窄於
    /// lanes/預設候選寬——lanes 證據優先，est 只能
    /// 加寬（含路肩等）不能把矛盾窄值放行；無
    /// lanes 時 est 可窄至預設一半。次 lanes ×
    /// 法規車道寬與（單一車道面調整後）等級預設
    /// 取較大者；都沒有才依等級預設。來源全程
    /// 保留供 log/文案。
    static func widthEstimateWithSource(
        tags: [String: String]) -> WidthEstimate {
        widthEstimateWithSourceNormalized(normalizedTags(tags))
    }

    /// 已正規化版（parse 快取路徑）：不重跑 normalizedTags，
    /// members/ways 放大迴圈內同一 tags 只正規化一次。
    static func widthEstimateWithSourceNormalized(
        _ tags: [String: String]) -> WidthEstimate {
        let highway = enumTokens(tags["highway"]).first
            ?? enumTokens(tags["area:highway"]).first ?? ""
        let fallback = defaultWidth(
            highway: highway,
            singleCarriageway: isSingleCarriageway(tags: tags))
        let byLanes = totalLanes(tags: tags, highway: highway)
            .map { Double($0) * laneWidth(highway: highway) }
        let reference = max(byLanes ?? 0, fallback)
        let measured: [(String, WidthSource)] = [
            ("width:carriageway", .carriageway), ("width", .width)]
        for (key, source) in measured {
            if let w = parseLengthM(tags[key]),
               w >= minPlausibleWidthM, w <= maxPlausibleWidthM,
               w >= reference * 0.25, w <= reference * 5 {
                return WidthEstimate(widthM: w, source: source)
            }
        }
        if let w = parseLengthM(tags["est_width"]),
           w >= minPlausibleWidthM, w <= maxPlausibleWidthM,
           w >= reference * 0.5, w <= reference * 2,
           byLanes == nil || w >= reference {
            return WidthEstimate(widthM: w, source: .estWidth)
        }
        if let byLanes {
            return WidthEstimate(
                widthM: max(byLanes, fallback),
                source: byLanes >= fallback ? .lanes : .default)
        }
        return WidthEstimate(widthM: fallback, source: .default)
    }

    static func widthEstimate(tags: [String: String]) -> Double {
        widthEstimateWithSource(tags: tags).widthM
    }

    /// 查詢結果路寬來源計數（log 用，固定順序）。
    static func widthSourceSummary(ways: [Way]) -> String {
        let order: [WidthSource] = [.carriageway, .width,
                                    .estWidth, .lanes,
                                    .default, .area]
        return order.map { src in
            let n = ways.filter {
                ($0.isArea ? WidthSource.area : $0.widthSource)
                    == src
            }.count
            return "\(src.rawValue)=\(n)"
        }.joined(separator: ",")
    }

    // 機車可走的車行道路；高速公路與行人專用道不顯示。
    // road（未分類道路）直接納入；cycleway/path/track/
    // pedestrian 屬條件型，須有明確機車證據才納入
    // （highwayTokenAcceptable，台灣機慢車道等）。
    static let carHighways: Set<String> = [
        "trunk","trunk_link","primary",
        "primary_link","secondary","secondary_link","tertiary",
        "tertiary_link","unclassified","residential",
        "living_street","service","road"]

    // --- OSM 過濾矩陣（第19項＋台灣組）---
    // 正規化：key 去空白/小寫/全形冒號/連字號與空白轉底線；
    // 列舉值小寫、空白與連字號轉底線。正規化後重複 key 以
    // ";" 合併，下游一律限制優先，不靠字典順序覆寫。
    private static let accessRanks = [
        "access", "vehicle", "motor_vehicle", "motorcycle"]
    private static let accessAllow: Set<String> = [
        "yes", "permissive", "designated", "official", "public",
        "discouraged", "allowed", "true", "1", "open"]
    private static let groundNo: Set<String> = [
        "no", "false", "0", "none"]
    private static let enumKeys: Set<String> = [
        "highway", "area:highway", "service", "amenity", "bridge",
        "tunnel", "covered", "indoor", "location", "motorroad",
        "expressway", "type", "route", "man_made", "area",
        "disused", "abandoned", "razed", "demolished", "destroyed",
        "removed"]
    private static let filterKeys: Set<String> = [
        "bridge", "tunnel", "covered", "indoor", "location",
        "layer", "level", "motorroad", "expressway", "service",
        "amenity", "man_made", "disused", "abandoned", "razed",
        "demolished", "destroyed", "removed"]

    private static func isAccessKey(_ k: String) -> Bool {
        accessRanks.contains { k == $0 || k.hasPrefix($0 + ":") }
    }
    // 正規化手寫單趟掃描，不用 regex：舊版每 key/value
    // 三次 replacingOccurrences(.regularExpression) 逐次
    // 編譯，parse 的 members merge 放大迴圈內成本爆炸。
    // 語意與舊 regex 相同：冒號兩側空白去除、[\s-]+ 與
    // _+ 併成單一底線、頭尾底線（key 另含冒號）去除。
    private static func collapseUnderscores(
        _ chars: [Character]) -> [Character] {
        var out: [Character] = []
        for ch in chars {
            if ch.isWhitespace || ch == "-" || ch == "_" {
                if out.last != "_" { out.append("_") }
            } else {
                out.append(ch)
            }
        }
        return out
    }
    private static func normKey(_ k: String) -> String {
        let t = k.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "：", with: ":")
        // \s*:\s* -> ":"：空白後接冒號者丟空白，冒號後
        // 空白一併跳過；其餘空白留給底線合併。
        let chars = Array(t)
        var spaced: [Character] = []
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace {
                var j = i
                while j < chars.count, chars[j].isWhitespace {
                    j += 1
                }
                if j < chars.count, chars[j] == ":" {
                    i = j  // 空白丟棄，冒號下一輪處理
                } else {
                    spaced.append(ch); i += 1
                }
            } else if ch == ":" {
                spaced.append(ch); i += 1
                while i < chars.count, chars[i].isWhitespace {
                    i += 1
                }
            } else {
                spaced.append(ch); i += 1
            }
        }
        var out = collapseUnderscores(spaced)
        while let f = out.first, f == "_" || f == ":" {
            out.removeFirst()
        }
        while let l = out.last, l == "_" || l == ":" {
            out.removeLast()
        }
        var key = String(out)
        // 連字號 key 變體：motor-cycle→motorcycle、
        // area-highway→area:highway（motor-vehicle 已由
        // 底線合併成 motor_vehicle，不需別名）
        if key == "motor_cycle" || key.hasPrefix("motor_cycle:") {
            key = "motorcycle" + String(key.dropFirst(11))
        }
        if key == "area_highway" { key = "area:highway" }
        return key
    }
    private static func normEnum(_ v: String) -> String {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        var out = collapseUnderscores(Array(t))
        while out.first == "_" { out.removeFirst() }
        while out.last == "_" { out.removeLast() }
        return String(out)
    }
    static func normalizedTags(
        _ tags: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in tags {
            let nk = normKey(k)
            guard !nk.isEmpty else { continue }
            let nv: String
            if enumKeys.contains(nk) || isAccessKey(nk) {
                // conditional 值含 @ 與括號條件，只小寫去頭尾
                // 空白，token 正規化在解析條件時做。
                nv = nk.hasSuffix(":conditional")
                    ? v.trimmingCharacters(
                        in: .whitespacesAndNewlines).lowercased()
                    : normEnum(v)
            } else {
                nv = v.trimmingCharacters(
                    in: .whitespacesAndNewlines)
            }
            guard !nv.isEmpty else { continue }
            out[nk] = out[nk].map { $0 + ";" + nv } ?? nv
        }
        return out
    }
    static func enumTokens(_ v: String?) -> [String] {
        (v ?? "").split(separator: ";")
            .map { normEnum(String($0)) }.filter { !$0.isEmpty }
    }
    /// nil=未標/無資訊；true=一般可走；false=受限。
    /// 受限含 no/private/destination/delivery/customers/permit/
    /// agricultural/forestry/emergency/dismount/use_sidepath
    /// 與一切不在 allow 清單的值；多 token 任一受限即受限。
    /// unknown=mapper 無資訊，直接忽略、不覆蓋其他階層
    /// 標籤（access=yes+motorcycle=unknown 仍收；
    /// unknown;no 仍受限）。
    private static func accessValueAllows(_ v: String?) -> Bool? {
        let toks = enumTokens(v).filter { $0 != "unknown" }
        guard !toks.isEmpty else { return nil }
        return toks.allSatisfy { accessAllow.contains($0) }
    }
    /// 條件值切分：括號內 ";" 是時段分隔，不切。
    /// 回傳 (value token, condition)；unknown 值忽略。
    private static func conditionalEntries(
        _ v: String) -> [(token: String, condition: String?)] {
        var parts: [String] = []
        var depth = 0
        var cur = ""
        for ch in v {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth = max(0, depth - 1) }
            if ch == ";" && depth == 0 {
                parts.append(cur); cur = ""
            } else {
                cur.append(ch)
            }
        }
        parts.append(cur)
        return parts.compactMap { part in
            guard !part.trimmingCharacters(
                in: .whitespaces).isEmpty else { return nil }
            let pieces = part.split(
                separator: "@", maxSplits: 1,
                omittingEmptySubsequences: false)
            let tok = normEnum(String(pieces.first ?? ""))
            guard !tok.isEmpty, tok != "unknown" else { return nil }
            let cond = pieces.count > 1
                ? String(pieces[1]).trimmingCharacters(
                    in: .whitespaces)
                : nil
            return (token: tok, condition: cond)
        }
    }
    private static let weekdayNums: [String: Int] = [
        "mo": 0, "tu": 1, "we": 2, "th": 3,
        "fr": 4, "sa": 5, "su": 6]
    /// 基本時段評估：星期（Mo-Fr、Sa,Su）/時間範圍
    /// （07:00-09:00、跨夜 22:00-06:00）/24/7，多規則
    /// 以 ";" 分隔。回 true=現在生效、false=未生效、
    /// nil=無法解析（日期/PH/sunrise 等，呼叫端降級）。
    /// 同規則內星期與時間取聯集（基本評估，非完整
    /// opening_hours）；時間起含、迄不含，跨夜迄段屬前一日。
    /// weekday 為週一=0…週日=6，minutes 為當地午夜起分鐘。
    private static func timeConditionState(
        _ s: String, weekday: Int, minutes: Int) -> Bool? {
        if s.replacingOccurrences(of: " ", with: "") == "24/7" {
            return true
        }
        var states: [Bool] = []
        for rule0 in s.split(separator: ";",
                             omittingEmptySubsequences: false) {
            let rule = String(rule0).trimmingCharacters(
                in: .whitespaces)
            guard !rule.isEmpty else { return nil }
            var weekdays: Set<Int> = []
            var ranges: [(Int, Int)] = []
            for token in rule.split(
                whereSeparator: { $0.isWhitespace }) {
                for item0 in token.split(
                    separator: ",",
                    omittingEmptySubsequences: false) {
                    let item = String(item0)
                    if item.isEmpty { continue }
                    if item.contains(":") {
                        let ends = item.split(
                            separator: "-",
                            omittingEmptySubsequences: false)
                        guard ends.count == 2 else { return nil }
                        var vals: [Int] = []
                        for end in ends {
                            let hm = end.split(
                                separator: ":",
                                omittingEmptySubsequences: false)
                            guard hm.count == 2,
                                  hm[0].count >= 1,
                                  hm[0].count <= 2,
                                  hm[1].count == 2,
                                  hm.allSatisfy({
                                      !$0.isEmpty && $0.allSatisfy(
                                          { $0.isNumber })
                                  }),
                                  let h = Int(hm[0]),
                                  let m = Int(hm[1])
                            else { return nil }
                            vals.append(h); vals.append(m)
                        }
                        let (h1, m1, h2, m2) =
                            (vals[0], vals[1], vals[2], vals[3])
                        guard h1 <= 23, m1 <= 59, h2 <= 24,
                              m2 <= 59, !(h2 == 24 && m2 != 0)
                        else { return nil }
                        let start = h1 * 60 + m1
                        let end = h2 * 60 + m2
                        guard start != end else { return nil }
                        ranges.append((start, end))
                    } else {
                        let days = item.split(
                            separator: "-",
                            omittingEmptySubsequences: false)
                        guard days.count == 1 || days.count == 2,
                              let a = weekdayNums[String(days[0])],
                              let b = weekdayNums[
                                  String(days[days.count - 1])]
                        else { return nil }
                        var d = a
                        while true {
                            weekdays.insert(d)
                            if d == b { break }
                            d = (d + 1) % 7
                        }
                    }
                }
            }
            guard !weekdays.isEmpty || !ranges.isEmpty
            else { return nil }
            if ranges.isEmpty {
                states.append(weekdays.contains(weekday))
                continue
            }
            var active = false
            for (start, end) in ranges {
                if start < end {
                    if (weekdays.isEmpty
                        || weekdays.contains(weekday)),
                       minutes >= start, minutes < end {
                        active = true
                    }
                } else {  // 跨夜
                    if (weekdays.isEmpty
                        || weekdays.contains(weekday)),
                       minutes >= start {
                        active = true
                    }
                    if (weekdays.isEmpty
                        || weekdays.contains((weekday + 6) % 7)),
                       minutes < end {
                        active = true
                    }
                }
            }
            states.append(active)
        }
        if states.contains(true) { return true }
        return states.isEmpty ? nil : false
    }
    /// 與一般機車無關的車輛屬性條件關鍵字：尺寸/重量
    /// 門檻（>）一般機車不會觸發；hazmat/trailer 非一般
    /// 機車屬性（conditionState 另行處理）。
    private static let dimensionKeys = [
        "weight", "height", "length", "width",
        "axleload", "axles", "wheels"]
    /// 條件現在是否生效：true/false/nil（無法解析）。
    /// or 任一生效即生效、and 任一不生效即不生效；尺寸/
    /// 重量門檻條件（weight>3.5 等）對一般機車不生效，
    /// 含 "<" 或無運算子者無法判定回 nil。
    private static func conditionState(
        _ cond: String?, weekday: Int, minutes: Int) -> Bool? {
        guard let cond else { return true }
        var s = cond.trimmingCharacters(in: .whitespaces)
            .lowercased()
            .replacingOccurrences(of: "\t", with: " ")
        // 去一層外括號（須整串被同一對括號包住）
        if s.hasPrefix("("), s.hasSuffix(")") {
            var depth = 0
            var outer = true
            for (i, ch) in s.enumerated() {
                if ch == "(" { depth += 1 }
                if ch == ")" {
                    depth -= 1
                    if depth == 0, i < s.count - 1 { outer = false }
                }
            }
            if outer, depth == 0 {
                s = String(s.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        guard !s.isEmpty else { return nil }
        // ")or(" / ")and(" 鄰接括號也切（鏡像 Python \bor\b）
        s = s.replacingOccurrences(of: ")or(", with: ") or (")
            .replacingOccurrences(of: ")and(", with: ") and (")
        let orParts = s.replacingOccurrences(of: "||", with: " or ")
            .components(separatedBy: " or ")
        if orParts.count > 1 {
            let states = orParts.map {
                conditionState($0, weekday: weekday,
                               minutes: minutes)
            }
            if states.contains(true) { return true }
            return states.contains(nil) ? nil : false
        }
        let andParts = s.replacingOccurrences(of: "&&", with: " and ")
            .components(separatedBy: " and ")
        if andParts.count > 1 {
            let states = andParts.map {
                conditionState($0, weekday: weekday,
                               minutes: minutes)
            }
            if states.contains(false) { return false }
            return states.contains(nil) ? nil : true
        }
        if s.contains("hazmat") || s.contains("trailer") {
            return false
        }
        if dimensionKeys.contains(where: { s.contains($0) }) {
            return s.contains(">") && !s.contains("<")
                ? false : nil
        }
        return timeConditionState(s, weekday: weekday,
                                  minutes: minutes)
    }
    /// 一個 conditional 標籤現在的有效值：true=許可生效、
    /// false=限制生效、nil=無條目生效（含無法解析條件，
    /// 降級：限制型不殺、許可型不救援）。同標籤多條目
    /// 同時生效時限制優先。
    private static func conditionalActiveAllow(
        _ raw: String, weekday: Int, minutes: Int) -> Bool? {
        let active: [Bool] =
            conditionalEntries(raw).compactMap { entry -> Bool? in
                conditionState(entry.condition, weekday: weekday,
                               minutes: minutes) == true
                    ? accessAllow.contains(entry.token) : nil
            }
        return active.isEmpty ? nil : active.allSatisfy { $0 }
    }
    /// access 階層：access<vehicle<motor_vehicle<motorcycle，
    /// 最特定者決定有效機車權限；方向標籤逐向判定（同階層
    /// 方向標籤較特定），任一向一般可走即收。條件標籤逐向
    /// 判定（:forward:conditional 只影響該向）、同階層
    /// conditional 生效（condRank>=無條件決定階層才覆蓋，
    /// 更特定的無條件標籤仍覆蓋一般條件）；基本時段以本機
    /// 時間評估，不全天殺；無法解析/尺寸條件降級不生效。
    /// 階層外 conditional（hgv/bus/maxweight 等）與舊式
    /// date_on/hour_on 等不參與判定（降級不殺、不救援；
    /// 公車專用組合不開例外）。
    private static func motorcycleGeneral(
        tags: [String: String], now: Date) -> Bool {
        let comp = Calendar.current.dateComponents(
            [.weekday, .hour, .minute], from: now)
        // Calendar weekday 週日=1…週六=7，轉週一=0…週日=6
        let weekday = ((comp.weekday ?? 2) + 5) % 7
        let minutes = (comp.hour ?? 0) * 60 + (comp.minute ?? 0)
        for direction in ["forward", "backward"] {
            var bestRank = -1.0
            var best: Bool? = nil
            for (rank, key) in accessRanks.enumerated() {
                for (suffix, bonus) in [("", 0.0),
                                        (":" + direction, 0.5)] {
                    if let val = accessValueAllows(
                        tags[key + suffix]),
                       Double(rank) + bonus > bestRank {
                        bestRank = Double(rank) + bonus
                        best = val
                    }
                }
            }
            var condRank = -1.0
            var condAllow: Bool? = nil
            for (rank, key) in accessRanks.enumerated() {
                for (suffix, bonus) in [
                    (":conditional", 0.0),
                    (":" + direction + ":conditional", 0.5)] {
                    guard let raw = tags[key + suffix],
                          let allow = conditionalActiveAllow(
                              raw, weekday: weekday,
                              minutes: minutes)
                    else { continue }
                    let r = Double(rank) + bonus
                    if r > condRank {
                        condRank = r
                        condAllow = allow
                    } else if r == condRank {
                        condAllow = (condAllow ?? true) && allow
                    }
                }
            }
            if let condAllow, condRank >= bestRank {
                if condAllow { return true }
            } else if best ?? true {
                return true
            }
        }
        return false
    }
    /// 地面判定（台灣組放寬）：bridge/tunnel/indoor/
    /// motorroad/expressway 非 no 值（含 viaduct/
    /// building_passage/room 等變體）與 location 非地面
    /// 值、man_made=bridge/tunnel 仍為強證據排除。單
    /// layer -1/0/1 不排除（橋下地面路 layer=-1、短橋/
    /// 高架下 layer=1 常無 bridge 標籤，單 layer 不是
    /// 非地面證據；絕對值≥2 或不可解析才排除）；level
    /// 0/1 為地面層（台灣 1F）不排除，其他值排除；
    /// covered=arcade（騎樓）不排除，covered 其他值
    /// （yes/building_passage 等）仍排除。bridge/tunnel
    /// 強證據與 layer 並存時強證據優先，仍排除。
    private static func groundLevel(tags: [String: String]) -> Bool {
        for key in ["bridge", "tunnel", "indoor",
                    "motorroad", "expressway"] {
            if enumTokens(tags[key]).contains(
                where: { !groundNo.contains($0) }) { return false }
        }
        if enumTokens(tags["covered"]).contains(where: {
            !groundNo.contains($0) && $0 != "arcade"
        }) { return false }
        if enumTokens(tags["location"]).contains(where: {
            !["surface", "on_ground", "ground", "outdoor",
              "outside"].contains($0)
        }) { return false }
        if enumTokens(tags["man_made"]).contains(
            where: { $0 == "bridge" || $0 == "tunnel" }) {
            return false
        }
        for (key, allowed) in [("layer", [-1.0, 0.0, 1.0]),
                               ("level", [0.0, 1.0])] {
            guard let raw = tags[key] else { continue }
            for tok in raw.split(whereSeparator: {
                $0 == ";" || $0 == ","
            }) {
                let t = String(tok).trimmingCharacters(in: .whitespaces)
                guard !t.isEmpty else { continue }
                guard let num = Double(t), num.isFinite,
                      allowed.contains(num)
                else { return false }
            }
        }
        return true
    }
    /// 單一 highway token 是否為機車車路：一般車路直接收；
    /// cycleway/path 須 motorcycle=designated（機慢車道，
    /// 含方向標籤）；track/pedestrian 須 motor_vehicle=yes
    /// （含方向標籤）；其餘（footway/steps/高速公路等）拒。
    /// tags 須已正規化。
    static func highwayTokenAcceptable(
        _ token: String, tags: [String: String]) -> Bool {
        if carHighways.contains(token) { return true }
        if token == "cycleway" || token == "path" {
            return ["motorcycle", "motorcycle:forward",
                    "motorcycle:backward"].contains {
                enumTokens(tags[$0]).contains("designated")
            }
        }
        if token == "track" || token == "pedestrian" {
            return ["motor_vehicle", "motor_vehicle:forward",
                    "motor_vehicle:backward"].contains {
                enumTokens(tags[$0]).contains("yes")
            }
        }
        return false
    }
    /// relation 限制標籤併入成員 way：只併過濾相關 key，
    /// 衝突以 ";" 合併讓限制優先；relation 的名稱/編號/
    /// 分類不併入，不覆寫成員分類。是否併入由呼叫端以
    /// relationInheritsRestrictions 把關（type/role），
    /// 本函式只做標籤合併。
    static func mergeFilterTags(
        base: [String: String],
        extra: [String: String]) -> [String: String] {
        mergeNormalizedFilterTags(
            base: normalizedTags(base),
            extra: normalizedTags(extra))
    }
    /// 正規化後 key 是否屬 merge 併入範圍（parse 先切
    /// filter 子集逐 member 重用，不逐筆重掃全 tags）。
    static func isFilterOrAccessKey(_ k: String) -> Bool {
        filterKeys.contains(k) || isAccessKey(k)
    }
    /// 已正規化版（parse 快取路徑）：base/extra 皆已
    /// normalizedTags，迴圈內不重跑正規化；extra 可先
    /// 過濾成 filter/access 子集再逐 member 重用。
    static func mergeNormalizedFilterTags(
        base: [String: String],
        extra: [String: String]) -> [String: String] {
        var out = base
        for (k, v) in extra
        where filterKeys.contains(k) || isAccessKey(k) {
            if let old = out[k], old != v {
                out[k] = old + ";" + v
            } else {
                out[k] = v
            }
        }
        return out
    }
    /// relation 本體成路只限 multipolygon 路面；route 等
    /// 其他 relation 不當路面（成員 way 各自判定＋限制標籤
    /// 併入），轉彎限制 relation 不刪路。
    static func relationIsRoad(tags: [String: String]) -> Bool {
        enumTokens(normalizedTags(tags)["type"]) == ["multipolygon"]
    }
    static func relationIsRoadNormalized(
        _ tags: [String: String]) -> Bool {
        enumTokens(tags["type"]) == ["multipolygon"]
    }
    /// 父 relation 限制標籤是否繼承給成員 way：只認
    /// multipolygon 的 outer（或空 role）成員——該
    /// relation 的標籤描述這塊面積本身，成員是其
    /// 輪廓，面積受限時輪廓 way 不得繞過。route
    /// （路線集合，限制是對路線而非路面）、bridge/
    /// tunnel 等結構集合、restriction（轉彎限制）、
    /// boundary/site 等其他 type 一律不繼承，成員
    /// way 以自身標籤判定；inner 是洞的邊界、不在
    /// 面積內，不繼承。QL 父 relation 查詢同步收緊
    /// 為 type=multipolygon，parse 再把關一次。
    static func relationInheritsRestrictions(
        normalizedTags tags: [String: String],
        role: String) -> Bool {
        guard enumTokens(tags["type"]) == ["multipolygon"]
        else { return false }
        let r = role.trimmingCharacters(in: .whitespaces)
            .lowercased()
        return r.isEmpty || r == "outer"
    }

    /// now 供 conditional 基本時段評估（預設本機現在時間）。
    static func accept(tags: [String: String],
                       now: Date = Date()) -> Bool {
        acceptNormalized(normalizedTags(tags), now: now)
    }

    /// 已正規化版（parse 快取路徑），語意同 accept。
    static func acceptNormalized(
        _ tags: [String: String], now: Date = Date()) -> Bool {
        // highway / area:highway 雙標籤任一非車路即拒；
        // 多 token 須全為車路（條件型 token 須有機車證據，
        // 見 highwayTokenAcceptable）。
        var seen = false
        for key in ["highway", "area:highway"] {
            let toks = enumTokens(tags[key])
            if !toks.isEmpty {
                seen = true
                if toks.contains(where: {
                    !highwayTokenAcceptable($0, tags: tags)
                }) { return false }
            }
        }
        guard seen else { return false }
        if tags["area:highway"] != nil,
           enumTokens(tags["area"]).contains(
               where: { groundNo.contains($0) }) { return false }
        // 生命週期：已停用/拆除的路不顯示。
        for key in ["disused", "abandoned", "razed", "demolished",
                    "destroyed", "removed"] {
            if enumTokens(tags[key]).contains(
                where: { !groundNo.contains($0) }) { return false }
        }
        for k in tags.keys where k.contains(":") {
            let head = k.split(separator: ":").first.map(String.init) ?? ""
            let rest = String(k.dropFirst(head.count + 1))
            if ["disused", "abandoned", "razed", "demolished"]
                .contains(head),
               rest == "highway" || rest == "area:highway" {
                return false
            }
        }
        // service 只收一般巷道/社區道路，停車場內部不顯示。
        if enumTokens(tags["service"]).contains(where: {
            ["parking_aisle", "driveway", "emergency_access",
             "drive_through", "parking", "parking_space"]
                .contains($0)
        }) { return false }
        if enumTokens(tags["amenity"]).contains(where: {
            ["parking", "parking_space", "parking_entrance"]
                .contains($0)
        }) { return false }
        guard groundLevel(tags: tags) else { return false }
        return motorcycleGeneral(tags: tags, now: now)
    }

    /// ENU（相對使用者）→ lat/fwd，headingDeg 北=0 順時針。
    static func toUser(e: Double, n: Double,
                       headingDeg: Double) -> Pt {
        let h = headingDeg * .pi / 180
        // 前向單位向量 (sin h, cos h)；右向 (cos h, -sin h)
        return Pt(lat: e * cos(h) - n * sin(h),
                  fwd: e * sin(h) + n * cos(h))
    }

    /// Sutherland–Hodgman 單邊裁剪：保留 axis 座標
    /// （lat 或 fwd）≤ bound（keepLE）或 ≥ bound 的半平面，
    /// 跨界邊以線性內插求交點——形狀是原多邊形與半平面
    /// 的真交集，不是逐點 clamp 拉角。
    private static func clipAxis(_ poly: [Pt], fwdAxis: Bool,
                                 keepLE: Bool, bound: Double) -> [Pt] {
        guard !poly.isEmpty else { return [] }
        func coord(_ p: Pt) -> Double { fwdAxis ? p.fwd : p.lat }
        var out: [Pt] = []
        for i in poly.indices {
            let cur = poly[i], prev = poly[(i + poly.count - 1) % poly.count]
            let curIn = keepLE ? coord(cur) <= bound : coord(cur) >= bound
            let prevIn = keepLE ? coord(prev) <= bound : coord(prev) >= bound
            if curIn != prevIn {
                let t = (bound - coord(prev)) / (coord(cur) - coord(prev))
                // 交點 axis 座標 snap 到 bound：浮點內插會
                // 差 1e-16 量級越界，下游 JS sanitize 嚴格
                // 界檢查曾因此整段丟棄（少畫）；snap 後
                // 交點恰在界上，另一軸仍由原邊內插。
                var pt = Pt(
                    lat: prev.lat + t * (cur.lat - prev.lat),
                    fwd: prev.fwd + t * (cur.fwd - prev.fwd))
                if fwdAxis { pt.fwd = bound } else { pt.lat = bound }
                out.append(pt)
            }
            if curIn { out.append(cur) }
        }
        return out
    }

    /// Sutherland–Hodgman：多邊形裁剪到 lat ∈ [lo, hi]。
    static func clipLat(_ poly: [Pt], lo: Double, hi: Double) -> [Pt] {
        clipAxis(clipAxis(poly, fwdAxis: false, keepLE: false, bound: lo),
                 fwdAxis: false, keepLE: true, bound: hi)
    }

    /// 顯示多邊形真裁剪：Sutherland–Hodgman 依序裁到
    /// lat ∈ ±displayLatM、fwd ∈ [displayFwdMinM, displayRoadM]。
    /// 逐點 clamp 會把界外遠角拉回界邊、長斜段畫成貼腳邊
    /// 大三角形（或退化成線）；裁剪只保留範圍內的真交集，
    /// 界邊交點 fwd/lat 由原邊內插。頂點恰在界上時交點與
    /// 頂點重複，去重避免佔 JS 契約每段 ≤8 點額度；
    /// 結果 <3 點 = 與顯示範圍無面積交集，呼叫端不畫該段
    /// （nearest 不受影響，仍由中心線交集決定）。
    static func clipDisplay(_ poly: [Pt]) -> [Pt] {
        var pts = clipLat(poly, lo: -Parameters.displayLatM,
                          hi: Parameters.displayLatM)
        pts = clipAxis(pts, fwdAxis: true, keepLE: false,
                       bound: Parameters.displayFwdMinM)
        pts = clipAxis(pts, fwdAxis: true, keepLE: true,
                       bound: Parameters.displayRoadM)
        var out: [Pt] = []
        for p in pts {
            if let last = out.last,
               abs(p.lat - last.lat) <= 1e-9,
               abs(p.fwd - last.fwd) <= 1e-9 { continue }
            out.append(p)
        }
        if out.count > 1, let first = out.first, let last = out.last,
           abs(first.lat - last.lat) <= 1e-9,
           abs(first.fwd - last.fwd) <= 1e-9 {
            out.removeLast()
        }
        return out
    }

    /// 段多邊形到原點（使用者）距離：原點在段內為 0，
    /// 否則到最近邊距離。段排序次鍵用（見下）。
    static func segmentOriginDistanceM(_ poly: [Pt]) -> Double {
        guard poly.count >= 3 else {
            return poly.map { hypot($0.lat, $0.fwd) }.min()
                ?? .infinity
        }
        if containsOrigin(poly) { return 0 }
        var best = Double.infinity
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            let dx = b.lat - a.lat, dy = b.fwd - a.fwd
            let len2 = dx * dx + dy * dy
            let t = len2 > 0
                ? min(max(-(a.lat * dx + a.fwd * dy) / len2,
                          0), 1) : 0
            best = min(best,
                       hypot(a.lat + t * dx, a.fwd + t * dy))
        }
        return best
    }

    /// 重複段鍵：座標量化 0.1m（bridge 顯示精度）後
    /// 取旋轉/反向不變的字典序最小序列。同形段（雙
    /// 表示殘留、重複 way、relation/way 重出）只留
    /// 一段，不擠 maxSegments 封頂額度。
    private static func segmentPolygonKey(_ poly: [Pt]) -> [Int] {
        let pts = poly.map {
            [Int(($0.lat * 10).rounded()),
             Int(($0.fwd * 10).rounded())]
        }
        guard !pts.isEmpty else { return [] }
        var best: [Int]? = nil
        for seq in [pts, Array(pts.reversed())] {
            for start in seq.indices {
                let rotated = Array(seq[start...])
                    + Array(seq[..<start])
                let flat = rotated.flatMap { $0 }
                if best == nil
                    || flat.lexicographicallyPrecedes(best!) {
                    best = flat
                }
            }
        }
        return best ?? []
    }

    /// 顯示段封頂：先全掃收集全部候選、重複段去重
    /// （同形只留 nearestM 最小者，同距 area 真幾何
    /// 優先於中心線推估），再依最近邊距離排序取最近
    /// maxSegments 段。不可掃描途中按 Overpass 順序
    /// 先到先截，否則最近的路面可能被擠掉不畫。
    /// 次鍵＝段自身到原點距離、再 min fwd：同一 way
    /// 多段共享同一 nearestM（合格區間近端）或多路
    /// 同距時，離使用者最近的段先入選，不被同距遠段
    /// （掃描序在前）擠出封頂；全同才保持掃描序
    /// （sorted 穩定排序）。
    static func nearestSegments(_ segs: [Segment]) -> [Segment] {
        var deduped: [Segment] = []
        var indexByKey: [[Int]: Int] = [:]
        for seg in segs {
            let key = segmentPolygonKey(seg.polygon)
            if let idx = indexByKey[key] {
                let kept = deduped[idx]
                if seg.nearestM < kept.nearestM - 1e-9
                    || (abs(seg.nearestM - kept.nearestM) <= 1e-9
                        && seg.widthSource == .area
                        && kept.widthSource != .area) {
                    deduped[idx] = seg
                }
            } else {
                indexByKey[key] = deduped.count
                deduped.append(seg)
            }
        }
        func sortKey(_ seg: Segment)
            -> (Double, Double, Double) {
            (seg.nearestM,
             segmentOriginDistanceM(seg.polygon),
             seg.polygon.map(\.fwd).min() ?? .infinity)
        }
        return Array(deduped.sorted {
            let a = sortKey($0), b = sortKey($1)
            if a.0 != b.0 { return a.0 < b.0 }
            if a.1 != b.1 { return a.1 < b.1 }
            return a.2 < b.2
        }.prefix(Parameters.maxSegments))
    }

    /// 走廊中心線（lat=0）與多邊形交集區間（fwd 範圍）。
    /// 邊跨 lat=0 處線性內插交點，排序後兩兩配對
    /// （even-odd，非凸 area 多邊形可有多段）。只擦邊界
    /// （頂點/邊恰在中心線）交點重合或不成對，區間長
    /// 度≈0，後續擦邊門檻擋下。
    static func centerlineIntervals(_ poly: [Pt])
        -> [(lo: Double, hi: Double)] {
        guard poly.count >= 3 else { return [] }
        var crossings: [Double] = []
        for i in poly.indices {
            let prev = poly[(i + poly.count - 1) % poly.count]
            let cur = poly[i]
            if (prev.lat < 0) != (cur.lat < 0) {
                let t = (0 - prev.lat) / (cur.lat - prev.lat)
                crossings.append(
                    prev.fwd + t * (cur.fwd - prev.fwd))
            }
        }
        crossings.sort()
        var out: [(lo: Double, hi: Double)] = []
        var j = 0
        while j + 1 < crossings.count {
            out.append((lo: crossings[j], hi: crossings[j + 1]))
            j += 2
        }
        return out
    }

    /// 中心線交集合格區間（前方入路判定）：全部候選
    /// 多邊形（跨 way/area 亦然）交集先合併（節點切段、
    /// 相鄰 way 各自交集短都不誤判擦邊），再套門檻——
    /// 前方交集長（只計 fwd≥0 部分）進
    /// ≥centerlineMinOverlapM、已觸發路段退
    /// centerlineExitOverlapM（keys/latched 綁路段遲滯，
    /// 只擦角落不觸發、門檻邊不閃爍）、多邊形須嚴格跨
    /// 中心線兩側（邊恰壓中心線不觸發，左右對稱）、
    /// 區間須伸到前方（hi>1e-9，身後止於腳邊不誤報）
    /// 且近端 ≤maxM。回傳合格區間的入路距離（入路點在
    /// 身後 clamp 0）與貢獻多邊形索引。
    static func centerlineQualifying(
        polys: [[Pt]], maxM: Double,
        keys: [SegmentKey]? = nil,
        latched: Set<SegmentKey> = [],
        holesList: [[[Pt]]]? = nil)
        -> [(near: Double, lo: Double, hi: Double,
             polyIdx: [Int])] {
        struct Hit { var lo: Double; var hi: Double; var idx: Int }
        var hits: [Hit] = []
        for (idx, poly) in polys.enumerated() {
            let holes = holesList.flatMap {
                idx < $0.count ? $0[idx] : nil
            } ?? []
            for iv in centerlineIntervals(poly, holes: holes) {
                hits.append(Hit(lo: iv.lo, hi: iv.hi, idx: idx))
            }
        }
        hits.sort { $0.lo < $1.lo }
        var merged: [(lo: Double, hi: Double, idx: [Int])] = []
        for hit in hits {
            if var last = merged.last,
               hit.lo <= last.hi + 1e-9 {
                last.hi = max(last.hi, hit.hi)
                if !last.idx.contains(hit.idx) {
                    last.idx.append(hit.idx)
                }
                merged[merged.count - 1] = last
            } else {
                merged.append((hit.lo, hit.hi, [hit.idx]))
            }
        }
        var out: [(near: Double, lo: Double, hi: Double,
                   polyIdx: [Int])] = []
        for m in merged {
            guard m.hi > 1e-9, m.lo <= maxM else { continue }
            // 節點恰在中心線時相鄰段邊壓中心線、本身無
            // 交集，但它是同一路面跨到另一側的證據，也
            // 要畫：邊在區間 fwd 範圍內觸及 lat=0 者併入。
            var idx = m.idx
            for (i, poly) in polys.enumerated()
            where !idx.contains(i) {
                var touches = false
                for j in poly.indices {
                    let a = poly[j]
                    let b = poly[(j + 1) % poly.count]
                    if a.lat == 0, b.lat == 0 {
                        if min(a.fwd, b.fwd) <= m.hi,
                           max(a.fwd, b.fwd) >= m.lo {
                            touches = true
                        }
                    } else if (a.lat <= 0) != (b.lat <= 0)
                        || (a.lat >= 0) != (b.lat >= 0) {
                        let t = (0 - a.lat) / (b.lat - a.lat)
                        let f = a.fwd + t * (b.fwd - a.fwd)
                        if f >= m.lo - 1e-9,
                           f <= m.hi + 1e-9 { touches = true }
                    }
                }
                if touches { idx.append(i) }
            }
            let lats = idx.flatMap { polys[$0].map(\.lat) }
            guard let latLo = lats.min(),
                  let latHi = lats.max(),
                  latLo < 0, latHi > 0 else { continue }
            // 前方交集長只計 fwd≥0；任一貢獻路段已觸發
            // 用退門檻，否則進門檻（遲滯綁路段）。
            let forwardOverlap = m.hi - max(m.lo, 0)
            let wasLatched = keys.map { ks in
                idx.contains {
                    $0 < ks.count && latched.contains(ks[$0])
                }
            } ?? false
            guard forwardOverlap >= (wasLatched
                ? Parameters.centerlineExitOverlapM
                : Parameters.centerlineMinOverlapM) - 1e-9
            else { continue }
            out.append((near: max(0, m.lo), lo: m.lo, hi: m.hi,
                        polyIdx: idx))
        }
        return out
    }

    /// 點是否在多邊形內部。邊界上不算在內：路緣恰在
    /// 腳邊與已在車道內是不同狀態，前者 nearest=0 但
    /// onRoad=false。inclusive=true 時邊界算在內（洞
    /// 邊緣屬交通島、不算路面，用 inclusive 排除）。
    static func pointInPolygon(_ p: Pt, _ poly: [Pt],
                               inclusive: Bool = false) -> Bool {
        guard poly.count >= 3 else { return false }
        var inside = false
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            let dx = b.lat - a.lat, dy = b.fwd - a.fwd
            let len2 = dx * dx + dy * dy
            if len2 > 0 {
                let t = min(max(((p.lat - a.lat) * dx
                                 + (p.fwd - a.fwd) * dy) / len2,
                                0), 1)
                if hypot(p.lat - (a.lat + t * dx),
                         p.fwd - (a.fwd + t * dy)) < 1e-9 {
                    return inclusive
                }
            }
            if (a.fwd > p.fwd) != (b.fwd > p.fwd),
               p.lat < (b.lat - a.lat) * (p.fwd - a.fwd)
                   / (b.fwd - a.fwd) + a.lat {
                inside.toggle()
            }
        }
        return inside
    }

    /// 原點（使用者）是否在路面多邊形內部（邊界不算）。
    static func containsOrigin(_ poly: [Pt]) -> Bool {
        pointInPolygon(Pt(lat: 0, fwd: 0), poly)
    }

    /// 含洞判定：原點在 outer 內且不在任一 inner 洞
    /// 內（含洞邊界）才算在路面；站在交通島上不誤判
    /// onRoad。洞只在 outer 內的才有意義，parse 已把
    /// 洞歸屬到包含它的 outer，未歸屬洞不進來。
    static func containsOrigin(_ poly: [Pt],
                               holes: [[Pt]]) -> Bool {
        containsOrigin(poly) && !holes.contains {
            pointInPolygon(Pt(lat: 0, fwd: 0), $0,
                           inclusive: true)
        }
    }

    /// 環是否有實質面積（非共線退化）：對稱 bowtie
    /// signed area 兩葉抵銷為 0，不能用 signedArea2
    /// 判洞是否可丟——以包圍盒＋非共線點判定。
    static func ringHasArea(_ poly: [Pt]) -> Bool {
        guard poly.count >= 3, let p0 = poly.first
        else { return false }
        let lats = poly.map(\.lat), fwds = poly.map(\.fwd)
        guard let latLo = lats.min(), let latHi = lats.max(),
              let fwdLo = fwds.min(), let fwdHi = fwds.max(),
              (latHi - latLo) * (fwdHi - fwdLo) > 1e-6
        else { return false }
        guard let p1 = poly.max(by: {
            hypot($0.lat - p0.lat, $0.fwd - p0.fwd)
                < hypot($1.lat - p0.lat, $1.fwd - p0.fwd)
        }) else { return false }
        return poly.contains {
            abs(cross(p0, p1, $0)) > 1e-6
        }
    }

    /// 中心線交集扣洞：outer 區間減去每個 inner 洞的
    /// 中心線區間（交通島段不算路面，島後路面區間
    /// 保留、nearest 取島後入路點）。回傳排序區間。
    static func centerlineIntervals(
        _ poly: [Pt], holes: [[Pt]])
        -> [(lo: Double, hi: Double)] {
        var ivs = centerlineIntervals(poly)
        for hole in holes {
            for cut in centerlineIntervals(hole) {
                var next: [(lo: Double, hi: Double)] = []
                for iv in ivs {
                    if cut.hi <= iv.lo || cut.lo >= iv.hi {
                        next.append(iv)
                        continue
                    }
                    if cut.lo > iv.lo {
                        next.append((lo: iv.lo, hi: cut.lo))
                    }
                    if cut.hi < iv.hi {
                        next.append((lo: cut.hi, hi: iv.hi))
                    }
                }
                ivs = next
            }
        }
        return ivs.sorted { $0.lo < $1.lo }
    }

    /// 原點 signed depth：正=深入路面（到最近邊距離）、
    /// 0=邊緣上、負=路面外/洞內（到最近邊距離取負，
    /// 封頂 -2m）。onRoad 遲滯用；凹多邊形/洞以
    /// containsOrigin 定號，深入量取到 outer 與洞邊
    /// 的最小距離。
    static func signedDepthOrigin(_ poly: [Pt],
                                  holes: [[Pt]] = []) -> Double {
        guard poly.count >= 3 else { return -2 }
        func edgeDist(_ ring: [Pt]) -> Double {
            var dist = Double.infinity
            for i in ring.indices {
                let a = ring[i], b = ring[(i + 1) % ring.count]
                let dx = b.lat - a.lat, dy = b.fwd - a.fwd
                let len2 = dx * dx + dy * dy
                let t = len2 > 0
                    ? min(max(-(a.lat * dx + a.fwd * dy) / len2,
                              0), 1) : 0
                dist = min(dist,
                           hypot(a.lat + t * dx, a.fwd + t * dy))
            }
            return dist
        }
        let lats = poly.map(\.lat), fwds = poly.map(\.fwd)
        guard let latLo = lats.min(), let latHi = lats.max(),
              let fwdLo = fwds.min(), let fwdHi = fwds.max()
        else { return -2 }
        // 包圍盒離原點 >2m：必在路面外且 depth 封頂，
        // 不逐邊掃（長 way/大 area 每輪重算成本有界）。
        if hypot(max(latLo, -latHi, 0),
                 max(fwdLo, -fwdHi, 0)) > 2 { return -2 }
        var dist = edgeDist(poly)
        for hole in holes where hole.count >= 3 {
            dist = min(dist, edgeDist(hole))
        }
        if dist < 1e-9 { return 0 }
        return containsOrigin(poly, holes: holes)
            ? dist : -min(dist, 2)
    }

    /// onRoad 遲滯一步：深入 >onRoadEnterDepthM 才進、
    /// 出到邊緣外（depth<0）才退；淺入/貼邊維持原狀態，
    /// 路緣邊抖動不閃爍 onRoad。文案依 accuracy 分級
    /// （distanceText），進門檻不隨 acc 放大以免誤差大
    /// 時永遠判不到、只剩假 noRoad。
    static func updateOnRoadLatch(previous: Bool,
                                  depthM: Double) -> Bool {
        guard depthM.isFinite else { return false }
        if depthM > Parameters.onRoadEnterDepthM { return true }
        if depthM < 0 { return false }
        return previous
    }

    /// 側邊弱提示候選：多邊形與前方走廊矩形（lat
    /// ±corridorHalfM、fwd [0, roadExitM]）真裁剪交集
    /// 面積（扣洞）≥sideHintMinAreaM2、侵入走廊深度
    /// ≥sideHintMinPenetrationM、最近 fwd 進
    /// ≤roadEnterM/已觸發退 ≤roadExitM，才回 SideHint。
    /// 中心線已合格者由呼叫端排除（前方提示優先）；
    /// 身後/走廊外不提示。
    static func sideHintCandidate(poly: [Pt], angleDeg: Double,
                                  wasLatched: Bool,
                                  holes: [[Pt]] = [])
        -> SideHint? {
        func corridorClip(_ ring: [Pt]) -> [Pt] {
            var clipped = clipLat(
                ring, lo: -Parameters.corridorHalfM,
                hi: Parameters.corridorHalfM)
            clipped = clipAxis(clipped, fwdAxis: true,
                               keepLE: false, bound: 0)
            return clipAxis(clipped, fwdAxis: true,
                            keepLE: true,
                            bound: Parameters.roadExitM)
        }
        let clipped = corridorClip(poly)
        guard clipped.count >= 3 else { return nil }
        var area = abs(signedArea2(clipped)) / 2
        for hole in holes where hole.count >= 3 {
            let holeClip = corridorClip(hole)
            if holeClip.count >= 3 {
                area -= abs(signedArea2(holeClip)) / 2
            }
        }
        guard area >= (wasLatched
            ? Parameters.sideHintExitAreaM2
            : Parameters.sideHintMinAreaM2)
        else { return nil }
        let lats = clipped.map(\.lat), fwds = clipped.map(\.fwd)
        guard let latLo = lats.min(), let latHi = lats.max(),
              let fwdLo = fwds.min() else { return nil }
        // 最靠中心線的路緣 lat（帶號）：交集跨中心線時 0。
        let edgeLat = latLo <= 0 && latHi >= 0 ? 0
            : (abs(latLo) < abs(latHi) ? latLo : latHi)
        let penetration = Parameters.corridorHalfM - abs(edgeLat)
        guard penetration
                >= Parameters.sideHintMinPenetrationM - 1e-9
        else { return nil }
        guard fwdLo <= (wasLatched ? Parameters.roadExitM
                                   : Parameters.roadEnterM)
        else { return nil }
        // 方向以走廊內交集重心 lat 判定，貼中心算 center。
        var cx = 0.0, crossSum = 0.0
        for i in clipped.indices {
            let p = clipped[i]
            let q = clipped[(i + 1) % clipped.count]
            let cr = p.lat * q.fwd - q.lat * p.fwd
            cx += (p.lat + q.lat) * cr
            crossSum += cr
        }
        let centroidLat = abs(crossSum) > 1e-12
            ? cx / (3 * crossSum) : (latLo + latHi) / 2
        let direction = centroidLat > 0.1 ? "right"
            : centroidLat < -0.1 ? "left" : "center"
        return SideHint(
            direction: direction,
            shallow: angleDeg < Parameters.sideHintShallowDeg,
            edgeLatM: edgeLat, frontFwdM: fwdLo)
    }

    /// 淺角側路只給側邊弱提示、不進前方判定：夾角
    /// <15°、原點在路面外、且路面在 fwd=0 平面整段
    /// 位於中心線一側（路在身旁平行延伸）時，中心線
    /// 交集只是淺角投影在前方跨線——人行道朝向偏航
    /// 9–10° 時平行路會被誤報成前方入路。降級為側邊
    /// 弱提示（文案「可能…接近平行」）；真正淺角穿越
    /// （原點在路面內）與前方同向車道（路面在 fwd>0
    /// 才開始、fwd=0 平面無交集）不受影響。
    static func shallowSideOnly(poly: [Pt], angleDeg: Double,
                                inside: Bool) -> Bool {
        guard !inside,
              angleDeg < Parameters.sideHintShallowDeg
        else { return false }
        var latsAtZero: [Double] = []
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            if (a.fwd < 0) != (b.fwd < 0) {
                let t = (0 - a.fwd) / (b.fwd - a.fwd)
                latsAtZero.append(a.lat + t * (b.lat - a.lat))
            } else if a.fwd == 0 {
                latsAtZero.append(a.lat)
            }
        }
        guard let lo = latsAtZero.min(),
              let hi = latsAtZero.max() else { return false }
        return lo > 0 || hi < 0
    }

    // MARK: area 多邊形（第20項：抽稀保最近邊/平行過濾/
    // 退化隔離）。area 無中心線方向，舊法均勻 stride 抽稀
    // 會切掉最近邊的凸出部、凹多邊形在 JS fan 三角化溢出
    // 凹口、退化環（自交/共線/NaN）混入 nearest/onRoad，
    // 且一段畸形就被 JS 驗證殺掉整層道路顯示。

    private static func cross(_ a: Pt, _ b: Pt, _ c: Pt) -> Double {
        (b.lat - a.lat) * (c.fwd - a.fwd)
            - (b.fwd - a.fwd) * (c.lat - a.lat)
    }

    private static func signedArea2(_ poly: [Pt]) -> Double {
        var sum = 0.0
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            sum += a.lat * b.fwd - b.lat * a.fwd
        }
        return sum
    }

    private static func pointOnSegment(_ p: Pt, _ a: Pt,
                                       _ b: Pt) -> Bool {
        abs(cross(a, b, p)) <= 1e-9
            && p.lat >= min(a.lat, b.lat) - 1e-9
            && p.lat <= max(a.lat, b.lat) + 1e-9
            && p.fwd >= min(a.fwd, b.fwd) - 1e-9
            && p.fwd <= max(a.fwd, b.fwd) + 1e-9
    }

    private static func segmentsIntersect(_ a: Pt, _ b: Pt,
                                          _ c: Pt, _ d: Pt) -> Bool {
        let d1 = cross(c, d, a), d2 = cross(c, d, b)
        let d3 = cross(a, b, c), d4 = cross(a, b, d)
        if ((d1 > 1e-12 && d2 < -1e-12)
            || (d1 < -1e-12 && d2 > 1e-12))
            && ((d3 > 1e-12 && d4 < -1e-12)
                || (d3 < -1e-12 && d4 > 1e-12)) {
            return true
        }
        return (abs(d1) <= 1e-12 && pointOnSegment(a, c, d))
            || (abs(d2) <= 1e-12 && pointOnSegment(b, c, d))
            || (abs(d3) <= 1e-12 && pointOnSegment(c, a, b))
            || (abs(d4) <= 1e-12 && pointOnSegment(d, a, b))
    }

    /// area 環清理/退化隔離：非有限座標、去重後 <3 點、
    /// 零面積（共線）、proper 自交（bowtie）回 []，呼叫
    /// 端只跳過該 way——不計 nearest/onRoad，不讓退化段
    /// 進顯示段殺掉整層，其他 way 照常評估。自交檢查
    /// 全範圍做（舊法 n>160 跳過，161–256 點 bowtie 可
    /// 偽造 nearest）：空間分格找候選邊對（長邊另列逐一
    /// 比對），候選掃描量扣工作量預算，超支 fail-closed
    /// 隔離該 ring，不跳過檢查放行。自觸（重複頂點/
    /// 頂點落在非相鄰邊）雙葉瓣拆葉逐葉驗證：壞葉
    /// （自交/退化）只隔離壞葉，好葉照常計 nearest，
    /// 不整 way 陪葬。回折尖刺只移除尖點（零面積刺
    /// 不得偽造最近邊），其餘環保留。
    static func cleanAreaPolygon(_ poly: [Pt]) -> [Pt] {
        cleanAreaPolygons(poly).first ?? []
    }

    static func cleanAreaPolygons(_ poly: [Pt]) -> [[Pt]] {
        var budget = Parameters.areaCleanWorkBudget
        return cleanAreaPolygons(poly, budget: &budget)
    }

    static func cleanAreaPolygons(_ poly: [Pt],
                                  budget: inout Int) -> [[Pt]] {
        // 直接呼叫端防禦上限：parse 已封頂 256 點/way，
        // 超量或座標量級離譜（非本地幾何）整環隔離。
        guard poly.count <= 1024 else { return [] }
        var out: [Pt] = []
        for p in poly {
            guard p.lat.isFinite, p.fwd.isFinite,
                  abs(p.lat) <= 1e7, abs(p.fwd) <= 1e7
            else { return [] }
            if let last = out.last,
               hypot(p.lat - last.lat, p.fwd - last.fwd) <= 1e-6 {
                continue
            }
            out.append(p)
        }
        while out.count > 1, let first = out.first,
              let last = out.last,
              hypot(first.lat - last.lat,
                    first.fwd - last.fwd) <= 1e-6 {
            out.removeLast()
        }
        guard out.count >= 3 else { return [] }
        return cleanLobes(out, depth: 0, budget: &budget)
    }

    /// 空間分格：邊依包圍盒放入格子，跨 >32 格的長邊
    /// 另列（與所有邊比對，量由預算封頂）。格數約 √n，
    /// 一般環候選邊對近 O(n)，不再 n>160 跳過檢查。
    private struct EdgeGrid {
        var cells: [Int: [Int]] = [:]
        var longEdges: [Int] = []
        var longSet: Set<Int> = []
        var minLat = 0.0, minFwd = 0.0
        var cellSize = 1.0, perAxis = 1
        func axisIndex(_ v: Double, _ origin: Double) -> Int {
            min(max(Int(((v - origin) / cellSize)
                        .rounded(.down)), 0), perAxis - 1)
        }
        func key(lat: Double, fwd: Double) -> Int {
            axisIndex(lat, minLat) * perAxis
                + axisIndex(fwd, minFwd)
        }
        func keys(latLo: Double, latHi: Double,
                  fwdLo: Double, fwdHi: Double) -> [Int] {
            var out: [Int] = []
            for x in axisIndex(latLo, minLat)...axisIndex(latHi, minLat) {
                for y in axisIndex(fwdLo, minFwd)...axisIndex(fwdHi, minFwd) {
                    out.append(x * perAxis + y)
                }
            }
            return out
        }
    }

    private static func edgeGrid(_ pts: [Pt]) -> EdgeGrid {
        var grid = EdgeGrid()
        let lats = pts.map(\.lat), fwds = pts.map(\.fwd)
        grid.minLat = lats.min() ?? 0
        grid.minFwd = fwds.min() ?? 0
        let span = max((lats.max() ?? 0) - grid.minLat,
                       (fwds.max() ?? 0) - grid.minFwd)
        grid.perAxis = max(
            1, Int(ceil(sqrt(Double(pts.count)))))
        grid.cellSize = span > 0
            ? span / Double(grid.perAxis) : 1
        for i in pts.indices {
            let a = pts[i], b = pts[(i + 1) % pts.count]
            let ks = grid.keys(
                latLo: min(a.lat, b.lat),
                latHi: max(a.lat, b.lat),
                fwdLo: min(a.fwd, b.fwd),
                fwdHi: max(a.fwd, b.fwd))
            if ks.count > 32 {
                grid.longEdges.append(i)
                grid.longSet.insert(i)
            } else {
                for k in ks { grid.cells[k, default: []].append(i) }
            }
        }
        return grid
    }

    private static func cleanLobes(_ ring: [Pt], depth: Int,
                                   budget: inout Int) -> [[Pt]] {
        // 分格建置成本先扣預算：拆葉遞迴總量有界，
        // 超支只隔離本葉，不無界放大 MainActor 工作。
        budget -= ring.count * 4
        guard ring.count >= 3, depth <= 8, budget >= 0
        else { return [] }
        var pts: [Pt] = []
        for pt in ring {
            if let last = pts.last,
               hypot(pt.lat - last.lat,
                     pt.fwd - last.fwd) <= 1e-6 { continue }
            pts.append(pt)
        }
        while pts.count > 3, let first = pts.first,
              let last = pts.last,
              hypot(first.lat - last.lat,
                    first.fwd - last.fwd) <= 1e-6 {
            pts.removeLast()
        }
        // 回折尖刺：只移除尖點 b（a-b-c 共線折返），
        // 弦 a-c 與原路徑同線，形狀不變、尖刺不偽造
        // 最近邊；整環不陪葬。
        var removedSpike = true
        while removedSpike, pts.count > 3 {
            removedSpike = false
            budget -= pts.count
            if budget < 0 { return [] }
            for i in pts.indices {
                let a = pts[(i + pts.count - 1) % pts.count]
                let b = pts[i]
                let c = pts[(i + 1) % pts.count]
                let v1 = Pt(lat: a.lat - b.lat, fwd: a.fwd - b.fwd)
                let v2 = Pt(lat: c.lat - b.lat, fwd: c.fwd - b.fwd)
                if abs(v1.lat * v2.fwd - v1.fwd * v2.lat) <= 1e-12,
                   v1.lat * v2.lat + v1.fwd * v2.fwd > 0 {
                    pts.remove(at: i)
                    // a==c 時移除尖點留下連續重複點，去重
                    // 否則零長邊觸發自交誤殺整環。
                    var deduped: [Pt] = []
                    for pt in pts {
                        if let last = deduped.last,
                           hypot(pt.lat - last.lat,
                                 pt.fwd - last.fwd) <= 1e-6 {
                            continue
                        }
                        deduped.append(pt)
                    }
                    pts = deduped
                    removedSpike = true
                    break
                }
            }
        }
        guard pts.count >= 3 else { return [] }
        let n = pts.count
        // 自觸重複頂點拆葉：量化雜湊查 3×3 鄰格找
        // 非相鄰同點（OSM 共用節點），兩葉逐葉驗證。
        struct Cell: Hashable { var x: Int64; var y: Int64 }
        var seen: [Cell: [Int]] = [:]
        for j in pts.indices {
            let cx = Int64((pts[j].lat / 1e-6).rounded(.down))
            let cy = Int64((pts[j].fwd / 1e-6).rounded(.down))
            for dx in Int64(-1)...Int64(1) {
                for dy in Int64(-1)...Int64(1) {
                    for i in seen[Cell(x: cx + dx, y: cy + dy)]
                        ?? [] where j - i > 1 {
                        if hypot(pts[j].lat - pts[i].lat,
                                 pts[j].fwd - pts[i].fwd) <= 1e-6 {
                            let lobe1 = Array(pts[i..<j])
                            let lobe2 = Array(pts[j...])
                                + Array(pts[..<i])
                            return Array((
                                cleanLobes(lobe1, depth: depth + 1,
                                           budget: &budget)
                                + cleanLobes(lobe2, depth: depth + 1,
                                             budget: &budget))
                                .prefix(16))
                        }
                    }
                }
            }
            seen[Cell(x: cx, y: cy), default: []].append(j)
        }
        let grid = edgeGrid(pts)
        // 頂點落在非相鄰邊上（自觸 T 點）拆葉：分格
        // 只查同格邊＋長邊，掃描量扣預算。面積檢查前
        // 先拆，兩葉反向面積抵銷不誤殺。
        for k in pts.indices {
            var cand: Set<Int> = []
            let inCell = grid.cells[
                grid.key(lat: pts[k].lat, fwd: pts[k].fwd)] ?? []
            budget -= inCell.count + grid.longEdges.count
            if budget < 0 { return [] }
            cand.formUnion(inCell)
            cand.formUnion(grid.longEdges)
            for i in cand.sorted() {
                if i == k || i == (k + n - 1) % n { continue }
                let a = pts[i], b = pts[(i + 1) % n]
                if hypot(pts[k].lat - a.lat,
                         pts[k].fwd - a.fwd) <= 1e-6
                    || hypot(pts[k].lat - b.lat,
                             pts[k].fwd - b.fwd) <= 1e-6 {
                    continue
                }
                if pointOnSegment(pts[k], a, b) {
                    func chain(from: Int, to: Int) -> [Pt] {
                        var out: [Pt] = []
                        var idx = from
                        while idx != to {
                            out.append(pts[idx])
                            idx = (idx + 1) % n
                        }
                        return out
                    }
                    let lobeA = [pts[k]]
                        + chain(from: (i + 1) % n, to: k)
                    let lobeB = [pts[k]]
                        + chain(from: (k + 1) % n, to: (i + 1) % n)
                    return Array((
                        cleanLobes(lobeA, depth: depth + 1,
                                   budget: &budget)
                        + cleanLobes(lobeB, depth: depth + 1,
                                     budget: &budget))
                        .prefix(16))
                }
            }
        }
        guard abs(signedArea2(pts)) > 2e-6 else { return [] }
        // proper 自交全範圍檢查：分格候選邊對＋長邊，
        // 包圍盒不交跳過；候選掃描超預算 fail-closed。
        for i in 0..<n {
            let a = pts[i], b = pts[(i + 1) % n]
            var cand: Set<Int> = []
            if grid.longSet.contains(i) {
                budget -= n
                cand.formUnion((i + 1)..<n)
            } else {
                for key in grid.keys(
                    latLo: min(a.lat, b.lat),
                    latHi: max(a.lat, b.lat),
                    fwdLo: min(a.fwd, b.fwd),
                    fwdHi: max(a.fwd, b.fwd)) {
                    let inCell = grid.cells[key] ?? []
                    budget -= inCell.count
                    cand.formUnion(inCell.filter { $0 > i })
                }
                budget -= grid.longEdges.count
                cand.formUnion(grid.longEdges.filter { $0 > i })
            }
            if budget < 0 { return [] }
            for j in cand.sorted() {
                if j == i + 1 || (i == 0 && j == n - 1) {
                    continue
                }
                let d = pts[j], e = pts[(j + 1) % n]
                if max(min(a.lat, b.lat), min(d.lat, e.lat))
                    > min(max(a.lat, b.lat),
                          max(d.lat, e.lat)) + 1e-12 { continue }
                if max(min(a.fwd, b.fwd), min(d.fwd, e.fwd))
                    > min(max(a.fwd, b.fwd),
                          max(d.fwd, e.fwd)) + 1e-12 { continue }
                if segmentsIntersect(a, b, d, e) { return [] }
            }
        }
        return [pts]
    }

    /// area 平行/斜交過濾：以面積二階矩主軸判路面走向。
    /// 平行側路/身後路面已由中心線交集（嚴格跨 lat=0、
    /// 區間伸到前方）擋下；淺角（<35°）細長路面放行是
    /// 第7項定案（前方同向車道/Y 型匯入/淺角穿越），不
    /// 一律抑制。斜交（35–55°）細長路面套中心線同一
    /// 入廊門檻：與走廊重疊 ≥0.9m 才提示，只擦邊不報。
    /// 非細長（路口/方形路面）主軸不可信，放行靠交集判定。
    /// 已在路面內（inside）永遠放行（onRoad 對照）。
    /// area 主軸（面積二階矩）：回傳與前向夾角（度，
    /// 0=平行、90=橫切）與長寬比；退化回 nil。非細長
    /// （aspect<1.8）主軸不可信，呼叫端自行降級處理。
    static func areaPrincipal(_ poly: [Pt])
        -> (angleDeg: Double, aspect: Double, axis: Pt)? {
        let area = signedArea2(poly) / 2
        guard abs(area) > 1e-12 else { return nil }
        var cx = 0.0, cy = 0.0
        var cxx = 0.0, cyy = 0.0, cxy = 0.0
        for i in poly.indices {
            let p = poly[i], q = poly[(i + 1) % poly.count]
            let cr = p.lat * q.fwd - q.lat * p.fwd
            cx += (p.lat + q.lat) * cr
            cy += (p.fwd + q.fwd) * cr
            cxx += cr * (p.lat * p.lat + p.lat * q.lat
                         + q.lat * q.lat)
            cyy += cr * (p.fwd * p.fwd + p.fwd * q.fwd
                         + q.fwd * q.fwd)
            cxy += cr * (2 * p.lat * p.fwd + p.lat * q.fwd
                         + q.lat * p.fwd + 2 * q.lat * q.fwd)
        }
        cx /= 6 * area; cy /= 6 * area
        cxx = cxx / (12 * area) - cx * cx
        cyy = cyy / (12 * area) - cy * cy
        cxy = cxy / (24 * area) - cx * cy
        let disc = sqrt(max(0, (cxx - cyy) * (cxx - cyy) / 4
                            + cxy * cxy))
        let lambdaMax = (cxx + cyy) / 2 + disc
        let lambdaMin = max(0, (cxx + cyy) / 2 - disc)
        guard lambdaMax > 1e-12 else { return nil }
        let aspect = lambdaMin <= 1e-12
            ? Double.infinity : sqrt(lambdaMax / lambdaMin)
        let v1 = Pt(lat: lambdaMax - cyy, fwd: cxy)
        let v2 = Pt(lat: cxy, fwd: lambdaMax - cxx)
        var axis = (v1.lat * v1.lat + v1.fwd * v1.fwd
                    >= v2.lat * v2.lat + v2.fwd * v2.fwd) ? v1 : v2
        if axis.lat == 0, axis.fwd == 0 {
            axis = cxx >= cyy ? Pt(lat: 1, fwd: 0)
                              : Pt(lat: 0, fwd: 1)
        }
        let angle = atan2(abs(axis.lat), abs(axis.fwd)) * 180 / .pi
        return (angleDeg: angle, aspect: aspect, axis: axis)
    }

    static func areaAngleAllows(_ poly: [Pt],
                                inside: Bool) -> Bool {
        if inside { return true }
        guard let principal = areaPrincipal(poly)
        else { return false }
        if principal.aspect < 1.8 { return true }
        let angle = principal.angleDeg
        if angle < Parameters.shallowMaxDeg
            || angle >= Parameters.crossEnterDeg { return true }
        let lats = poly.map(\.lat)
        guard let latLo = lats.min(), let latHi = lats.max()
        else { return false }
        let overlap = min(latHi, Parameters.corridorHalfM)
            - max(latLo, -Parameters.corridorHalfM)
        return overlap >= Parameters.diagonalEnterOverlapM - 1e-9
    }

    /// 點在多邊形內（含邊界）：同路關聯判定用，邊界
    /// 上算在路面內（中心線沿 area 邊走仍是同路）。
    /// 與 containsOrigin 區別：後者邊界不算 onRoad。
    static func pointInPolygon(_ point: Pt,
                               _ poly: [Pt]) -> Bool {
        guard poly.count >= 3 else { return false }
        var inside = false
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            if pointOnSegment(point, a, b) { return true }
            if (a.fwd > point.fwd) != (b.fwd > point.fwd) {
                let latAt = (b.lat - a.lat)
                    * (point.fwd - a.fwd) / (b.fwd - a.fwd)
                    + a.lat
                if point.lat < latAt { inside.toggle() }
            }
        }
        return inside
    }

    /// 中心線段 a→b 落在 area 多邊形內的長度比例
    /// （0–1）：收集段與各邊交點參數 t、逐子區間取
    /// 中點判內外。共線重疊邊取其端點投影 t。
    static func segmentInsideFraction(a: Pt, b: Pt,
                                      poly: [Pt]) -> Double {
        let dx = b.lat - a.lat, dy = b.fwd - a.fwd
        let len2 = dx * dx + dy * dy
        guard len2 > 0, poly.count >= 3 else {
            return pointInPolygon(a, poly) ? 1 : 0
        }
        var ts: [Double] = [0, 1]
        for i in poly.indices {
            let c = poly[i], d = poly[(i + 1) % poly.count]
            let ex = d.lat - c.lat, ey = d.fwd - c.fwd
            let denom = dx * ey - dy * ex
            if abs(denom) <= 1e-12 {
                // 平行：共線時邊端點投影即進出點
                if abs((c.lat - a.lat) * dy
                       - (c.fwd - a.fwd) * dx) <= 1e-9 {
                    for q in [c, d] {
                        let t = ((q.lat - a.lat) * dx
                                 + (q.fwd - a.fwd) * dy) / len2
                        if t > 0, t < 1 { ts.append(t) }
                    }
                }
                continue
            }
            let t = ((c.lat - a.lat) * ey
                     - (c.fwd - a.fwd) * ex) / denom
            let u = ((c.lat - a.lat) * dy
                     - (c.fwd - a.fwd) * dx) / denom
            if t > 0, t < 1, u >= -1e-9, u <= 1 + 1e-9 {
                ts.append(t)
            }
        }
        ts.sort()
        var insideLen = 0.0
        for j in 0..<(ts.count - 1) {
            let lo = ts[j], hi = ts[j + 1]
            guard hi - lo > 1e-12 else { continue }
            let mid = (lo + hi) / 2
            if pointInPolygon(
                Pt(lat: a.lat + mid * dx,
                   fwd: a.fwd + mid * dy), poly) {
                insideLen += hi - lo
            }
        }
        return min(max(insideLen, 0), 1)
    }

    /// area 路面（同路關聯用）：清理後多邊形＋等級＋
    /// 主軸/長寬比＋包圍盒（段關聯先以 bbox 預濾，
    /// 不逐段掃全部 area 邊）。
    struct AreaSurface {
        var poly: [Pt]
        var holes: [[Pt]] = []
        var highway: String
        var axis: Pt?
        var aspect: Double
        var minLat: Double; var maxLat: Double
        var minFwd: Double; var maxFwd: Double
        init(poly: [Pt], highway: String,
             holes: [[Pt]] = []) {
            self.poly = poly
            self.holes = holes
            self.highway = highway
            let principal = RoadAhead.areaPrincipal(poly)
            axis = principal?.axis
            aspect = principal?.aspect ?? 0
            minLat = poly.map(\.lat).min() ?? 0
            maxLat = poly.map(\.lat).max() ?? 0
            minFwd = poly.map(\.fwd).min() ?? 0
            maxFwd = poly.map(\.fwd).max() ?? 0
        }
    }

    /// 中心線段是否為某 area 路面的同路雙表示：
    /// 段落入 area 比例 ≥areaCoverInsideFraction 只
    /// 採 area；比例 ≥areaCoverAlignedFraction 且同
    /// highway 等級、段方向與 area 主軸夾角 ≤35°
    /// （shallowMaxDeg；非細長 area 主軸不可信不擋）
    /// 亦同路。回傳 true 者中心線段不貢獻 nearest/
    /// onRoad/顯示段——推估寬四邊形不得壓過真實
    /// area（假近邊/假 onRoad/擠段額度/錯標來源）。
    /// area 本身不須合格觸發：平行側路 area 未跨
    /// 中心線、推估段卻跨入走廊時一樣要抑制。
    static func centerlineCoveredByArea(
        a: Pt, b: Pt, highway: String,
        surfaces: [AreaSurface]) -> Bool {
        for surface in surfaces {
            // bbox 預濾：段包圍盒與 area 不交不可能落入
            if max(a.lat, b.lat) < surface.minLat
                || min(a.lat, b.lat) > surface.maxLat
                || max(a.fwd, b.fwd) < surface.minFwd
                || min(a.fwd, b.fwd) > surface.maxFwd {
                continue
            }
            // 落入比例扣洞：段穿交通島（inner 洞）那截
            // 不是路面覆蓋，不算同路雙表示重疊。
            let fraction = segmentInsideFraction(
                a: a, b: b, poly: surface.poly)
                - surface.holes.reduce(0) {
                    $0 + segmentInsideFraction(
                        a: a, b: b, poly: $1)
                }
            if fraction
                >= Parameters.areaCoverInsideFraction - 1e-9 {
                return true
            }
            guard fraction
                    >= Parameters.areaCoverLocalFraction - 1e-9,
                  !highway.isEmpty,
                  highway.lowercased()
                      == surface.highway.lowercased()
            else { continue }
            let dx = b.lat - a.lat, dy = b.fwd - a.fwd
            let aligned: Bool
            if surface.aspect < 1.8 {
                aligned = true
            } else if let axis = surface.axis {
                let cross = axis.lat * dy - axis.fwd * dx
                let dot = axis.lat * dx + axis.fwd * dy
                aligned = atan2(abs(cross), abs(dot))
                    * 180 / .pi
                    <= Parameters.shallowMaxDeg + 1e-9
            } else {
                aligned = false
            }
            guard aligned else { continue }
            if fraction
                >= Parameters.areaCoverAlignedFraction - 1e-9 {
                return true
            }
            // 本地覆蓋：段上離原點最近點在 area 內，
            // area 覆蓋的正是決定 nearest/onRoad 的
            // 那截；最近點在 area 外（area 在遠處
            // 另一截）不抑制近處中心線。
            let len2 = dx * dx + dy * dy
            let t = len2 > 0
                ? min(max(-(a.lat * dx + a.fwd * dy) / len2,
                          0), 1) : 0
            let closest = Pt(lat: a.lat + t * dx,
                             fwd: a.fwd + t * dy)
            if Self.pointInPolygon(closest, surface.poly),
               !surface.holes.contains(where: {
                   Self.pointInPolygon(closest, $0)
               }) {
                return true
            }
        }
        return false
    }

    /// area 顯示抽稀（≤8 點 JS 契約）保最近邊：先保護
    /// 入路邊（中心線交集入點所在邊）兩端點——均勻 stride
    /// 會把凸出的最近邊整段切掉、顯示近緣比 nearest 遠；
    /// 已在路面內保護離原點最近兩點且抽稀不得把原點切
    /// 出多邊形。再以 Visvalingam 最小耳面積逐點移除，
    /// 弦不得與非相鄰邊相交（不造自交環）、移除後中心線
    /// 入點不得漂移 >0.01m。弦偏差上限：弦與被取代的
    /// 原折線鏈最大偏差 >simplifyMaxDeviationM(0.3m) 的
    /// 移除不准，凹口不得被弦填成假覆蓋（累計偏差以
    /// 原始索引鏈計，連續移除不繞過上限）。工作量預算：
    /// 排序/候選試探/偏差鏈全扣預算（evaluate 共享總量
    /// ＋單段子上限），超支回 [] 只不畫該段——nearest
    /// 已計、其他段不受影響，MainActor 成本有界。
    /// 減不到 8 點或結果退化同樣回 []。
    static func simplifyAreaDisplay(_ ring: [Pt], near: Double,
                                    inside: Bool) -> [Pt] {
        var budget = Parameters.areaSimplifyWorkBudget
        return simplifyAreaDisplay(ring, near: near,
                                   inside: inside,
                                   budget: &budget)
    }

    static func simplifyAreaDisplay(_ ring: [Pt], near: Double,
                                    inside: Bool,
                                    budget: inout Int) -> [Pt] {
        guard ring.count >= 3, ring.count <= 1024 else { return [] }
        var spent = 0
        var exhausted = false
        func spend(_ n: Int) -> Bool {
            budget -= n
            spent += n
            if budget < 0
                || spent > Parameters.areaSimplifyWorkPerSegment {
                exhausted = true
                return false
            }
            return true
        }
        let orig = ring
        var pts = ring
        var origIdx = Array(ring.indices)
        var protected = [Bool](repeating: false, count: pts.count)
        if inside {
            let order = pts.indices.sorted {
                hypot(pts[$0].lat, pts[$0].fwd)
                    < hypot(pts[$1].lat, pts[$1].fwd)
            }
            for i in order.prefix(2) { protected[i] = true }
        } else if Parameters.displayRoadM >= near {
            for i in pts.indices {
                let a = pts[i], b = pts[(i + 1) % pts.count]
                if (a.lat < 0) != (b.lat < 0) {
                    let t = (0 - a.lat) / (b.lat - a.lat)
                    let f = a.fwd + t * (b.fwd - a.fwd)
                    if abs(f - near) <= 1e-6 {
                        protected[i] = true
                        protected[(i + 1) % pts.count] = true
                        break
                    }
                } else if a.lat == 0, abs(a.fwd - near) <= 1e-6 {
                    protected[(i + pts.count - 1) % pts.count] = true
                    protected[i] = true
                    protected[(i + 1) % pts.count] = true
                    break
                }
            }
        }
        // 共線中間點先單趟移除（密集描邊不佔 8 點
        // 額度；逐點重掃是 O(n²) 預算殺手）：以原始
        // 鄰點判共線，整鏈共線點一趟全去，形狀不變。
        if pts.count > 3 {
            if !spend(pts.count) { return [] }
            var keptPts: [Pt] = []
            var keptProtected: [Bool] = []
            var keptIdx: [Int] = []
            for i in pts.indices {
                if !protected[i], pointOnSegment(
                    pts[i], pts[(i + pts.count - 1) % pts.count],
                    pts[(i + 1) % pts.count]) {
                    continue
                }
                keptPts.append(pts[i])
                keptProtected.append(protected[i])
                keptIdx.append(origIdx[i])
            }
            if keptPts.count >= 3 {
                pts = keptPts
                protected = keptProtected
                origIdx = keptIdx
            }
        }
        func entryOK(_ trial: [Pt]) -> Bool {
            if inside { return containsOrigin(trial) }
            if near > Parameters.displayRoadM { return true }
            return centerlineIntervals(trial).contains {
                abs($0.lo - near) <= 0.01 && $0.hi > $0.lo
            }
        }
        // 弦 a-b 與原折線鏈（origIdx 兩端之間）最大偏差
        // 是否在上限內；鏈長扣預算。
        func deviationOK(prev: Int, next: Int) -> Bool {
            let a = pts[prev], b = pts[next]
            let dx = b.lat - a.lat, dy = b.fwd - a.fwd
            let len2 = dx * dx + dy * dy
            var k = (origIdx[prev] + 1) % orig.count
            var steps = 0
            while k != origIdx[next] {
                steps += 1
                if steps > orig.count { return false }
                let p = orig[k]
                let dist: Double
                if len2 > 0 {
                    let t = min(max(((p.lat - a.lat) * dx
                                     + (p.fwd - a.fwd) * dy)
                                    / len2, 0), 1)
                    dist = hypot(p.lat - (a.lat + t * dx),
                                 p.fwd - (a.fwd + t * dy))
                } else {
                    dist = hypot(p.lat - a.lat, p.fwd - a.fwd)
                }
                if dist > Parameters.simplifyMaxDeviationM + 1e-9 {
                    _ = spend(steps)
                    return false
                }
                k = (k + 1) % orig.count
            }
            return spend(steps)
        }
        while pts.count > 8 {
            if !spend(pts.count * 4) { return [] }
            // 耳面積預算一次，排序比較不重算 cross
            let ears = pts.indices.map {
                abs(cross(pts[($0 + pts.count - 1) % pts.count],
                          pts[$0],
                          pts[($0 + 1) % pts.count]))
            }
            let candidates = pts.indices.sorted {
                ears[$0] < ears[$1]
            }
            var removed = false
            for i in candidates where !protected[i] {
                if exhausted { return [] }
                let n = pts.count
                let prev = (i + n - 1) % n, next = (i + 1) % n
                if !deviationOK(prev: prev, next: next) {
                    if exhausted { return [] }
                    continue
                }
                if !spend(n * 2) { return [] }
                let a = pts[prev], b = pts[next]
                var bad = false
                for j in 0..<n {
                    // 跳過與弦共端點的相鄰邊與被取代的兩邊
                    if j == i || j == prev
                        || j == next
                        || j == (i + n - 2) % n { continue }
                    if segmentsIntersect(a, b, pts[j],
                                         pts[(j + 1) % n]) {
                        bad = true
                        break
                    }
                }
                if bad { continue }
                var trial = pts
                trial.remove(at: i)
                if !entryOK(trial) { continue }
                pts = trial
                protected.remove(at: i)
                origIdx.remove(at: i)
                removed = true
                break
            }
            if !removed { break }
        }
        guard pts.count >= 3, pts.count <= 8,
              abs(signedArea2(pts)) > 2e-9,
              pts.allSatisfy({
                  $0.lat.isFinite && $0.fwd.isFinite
                      && abs($0.lat) <= Parameters.displayLatM + 1e-9
                      && $0.fwd >= Parameters.displayFwdMinM - 1e-9
                      && $0.fwd <= Parameters.displayRoadM + 1e-9
              }) else { return [] }
        return pts
    }

    /// 入路邊夾角（度）：中心線入路點所在邊與前向的
    /// 夾角，0=平行、90=橫切。斜交穿越時入路邊是與
    /// 中心線平行的側邊（夾角=路段夾角，橫向誤差以
    /// 1/sinθ 放大入路距離）；同向車道在前方起點入路
    /// 時入路邊是端蓋（夾角≈90−路段夾角，不誤放大）。
    /// 找不到交點邊回 fallback。
    static func entryAngleDeg(poly: [Pt], entryFwd: Double,
                              fallback: Double = 90) -> Double {
        var best: (diff: Double, angle: Double)? = nil
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            let f: Double
            if (a.lat < 0) != (b.lat < 0) {
                let t = (0 - a.lat) / (b.lat - a.lat)
                f = a.fwd + t * (b.fwd - a.fwd)
            } else if a.lat == 0 {
                f = a.fwd
            } else { continue }
            let angle = atan2(abs(b.lat - a.lat),
                              abs(b.fwd - a.fwd)) * 180 / .pi
            let diff = abs(f - entryFwd)
            if best == nil || diff < best!.diff {
                best = (diff, angle)
            }
        }
        return best?.angle ?? fallback
    }

    /// 已在路面內（無入路邊）時以離原點最近邊夾角
    /// 代表路角，供不確定度放大；無邊回 90。
    static func nearestEdgeAngleDeg(poly: [Pt]) -> Double {
        var best: (dist: Double, angle: Double)? = nil
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            let dx = b.lat - a.lat, dy = b.fwd - a.fwd
            let len2 = dx * dx + dy * dy
            let t = len2 > 0
                ? min(max(-(a.lat * dx + a.fwd * dy) / len2, 0), 1)
                : 0
            let dist = hypot(a.lat + t * dx, a.fwd + t * dy)
            if best == nil || dist < best!.dist {
                best = (dist, atan2(abs(dx), abs(dy)) * 180 / .pi)
            }
        }
        return best?.angle ?? 90
    }

    /// 依朝向即時重算：轉身只重投影快取幾何，不重查網路。
    /// nearest/segments 不在顯示上限 displayRoadM(10m) 截斷，
    /// 回報到遲滯退出門檻 roadExitM(10.5m)，否則 10–10.5m
    /// 遲滯帶永遠看不到、邊界一跨 10m 就縮放閃爍；多邊形
    /// fwd 仍裁剪到 10m（雷達範圍與 JS 契約上限），那只是
    /// 顯示裁剪，不影響 nearest 真值。
    /// triggerState 跨輪保留幾何觸發遲滯（角度模式/中心線
    /// 交集進0.5退0.25/側邊提示進9.5退10.5/onRoad 深入
    /// >0.3進出邊緣外退；呼叫端持有、stop 時清），每輪
    /// 修剪本輪未見路段，狀態量≤路段數。
    /// 中心線交集全域合併（跨 way/area）：相鄰 way 各自
    /// 交集短、合併達門檻也觸發，不因 OSM 切段漏報。
    /// 路只到側邊（中心線未合格但路緣進走廊前方）回
    /// sideHint 弱提示，不進 nearest、不假報距離。
    /// nearestInfo 與 nearest 同源：入路邊夾角＋路寬
    /// 來源/寬度/wayId 供距離不確定度與文案歸屬
    /// （1/sinθ 放大＋路寬推估誤差），不靠顯示段
    /// 反推。onRoadInfo 為所在路面來源 way，與
    /// nearest 貢獻者分離；同距 area 真幾何優先。
    /// 同路 area＋中心線雙表示先關聯去重
    /// （centerlineCoveredByArea），只採 area。
    static func evaluateDetailed(
        ways: [Way], userE: Double, userN: Double,
        headingDeg: Double,
        triggerState: inout TriggerState) -> Evaluation {
        struct Record {
            var poly: [Pt]
            var holes: [[Pt]]
            var key: SegmentKey
            var widthSource: WidthSource
            var widthM: Double?
            var angleDeg: Double
            var isArea: Bool
            var frontEligible: Bool
            var inside: Bool
            var wayId: Int64
            var holeInDisplay: Bool = false
        }
        var records: [Record] = []
        // 同路關聯用 area 路面清單（清理後、合格與否
        // 都收：平行側路 area 未觸發也要抑制推估段）。
        var areaSurfaces: [AreaSurface] = []
        var seenKeys: Set<SegmentKey> = []
        var seenCenterlineKeys: Set<SegmentKey> = []
        // 防禦上限（第18項）：parse 已封頂，這裡再擋
        // 直接呼叫端傳入無界 ways/點數——MainActor 上
        // 每 heading 回呼都跑 evaluate，掃描量必須有界。
        // 候選段收集途中定期只留最近 maxSegments 段
        // （被丟者已有 24 段不比它遠，不影響最終最近段），
        // 候選陣列/排序不隨路段數無界成長。
        let boundedWays = Array(
            ways.prefix(Parameters.maxWays))
        var edgeBudget = Parameters.maxTotalPoints
        // area:highway 路面多邊形（真寬度，含洞扣除）與
        // 中心線都收成 Record 後全域判定；area 命中不得
        // 全域抑制中心線：遠處 area 會藏掉近處巷道。
        // clean/simplify 工作量預算全輪共享（MainActor
        // 有界）：clean 超支該 ring fail-closed 隔離，
        // simplify 超支只不畫段。ways 依 parse 近→遠序，
        // 預算先花在最近幾何。
        var cleanBudget = Parameters.areaCleanWorkBudget
        var simplifyBudget = Parameters.areaSimplifyWorkBudget
        for way in boundedWays where way.isArea {
            guard edgeBudget > 0, let first = way.enu.first
            else { break }
            // inner 洞超限整 way 隔離：丟洞會把交通島
            // 誤判 onRoad/nearest=0，fail-closed 不丟洞。
            guard way.holes.count <= Parameters.maxHolesPerWay,
                  way.holes.reduce(0, { $0 + $1.count })
                      <= Parameters.maxHolePointsPerWay
            else { continue }
            edgeBudget -= min(way.enu.count,
                              Parameters.maxPointsPerWay)
                + way.holes.reduce(0, { $0 + $1.count })
            let rawPoly = way.enu
                .prefix(Parameters.maxPointsPerWay).map {
                toUser(e: $0.e - userE, n: $0.n - userN,
                       headingDeg: headingDeg)
            }
            // 退化隔離（第20項）：proper 自交/共線/NaN 環
            // 只跳過該 way；自觸雙葉瓣拆葉逐葉評估，壞葉
            // 隔離、好葉照常。自交檢查全範圍（分格＋預算）。
            let lobes = Self.cleanAreaPolygons(
                rawPoly, budget: &cleanBudget)
            guard !lobes.isEmpty else { continue }
            // inner 洞逐環清理（自觸洞拆成多洞）；有面積
            // 的洞清理失敗整 way 隔離，不丟洞把島當路面。
            var holes: [[Pt]] = []
            var holeInvalid = false
            for rawHoleEnu in way.holes {
                let rawHole = rawHoleEnu.map {
                    toUser(e: $0.e - userE, n: $0.n - userN,
                           headingDeg: headingDeg)
                }
                let cleaned = Self.cleanAreaPolygons(
                    rawHole, budget: &cleanBudget)
                if cleaned.isEmpty,
                   Self.ringHasArea(rawHole) {
                    holeInvalid = true
                    break
                }
                holes += cleaned
            }
            if holeInvalid { continue }
            // 洞落在顯示範圍內時不畫該段：JS 契約單環
            // 無法扣洞，畫 outer 會把交通島塗成路面
            // （假覆蓋）；nearest/onRoad/膠囊照常。
            let holeInDisplay = holes.contains {
                let clippedHole = Self.clipDisplay($0)
                return clippedHole.count >= 3
                    && abs(signedArea2(clippedHole)) > 2e-9
            }
            for (lobeIdx, poly) in lobes.enumerated() {
                areaSurfaces.append(AreaSurface(
                    poly: poly, highway: way.highway,
                    holes: holes))
                let inside = Self.containsOrigin(
                    poly, holes: holes)
                // 側邊淺角判定用主軸角；非細長主軸不可信，
                // 以 90°（非淺角）計，不降級文案。
                let principal = Self.areaPrincipal(poly)
                let angle = (principal?.aspect ?? 0) >= 1.8
                    ? (principal?.angleDeg ?? 90) : 90
                let key = SegmentKey(
                    id: way.id, index: -(lobeIdx + 1),
                    ax: Int((first.e * 10).rounded()),
                    ay: Int((first.n * 10).rounded()),
                    bx: Int((way.enu.last!.e * 10).rounded()),
                    by: Int((way.enu.last!.n * 10).rounded()))
                seenKeys.insert(key)
                records.append(Record(
                    poly: poly, holes: holes, key: key,
                    widthSource: .area, widthM: nil,
                    angleDeg: angle, isArea: true,
                    // 斜交細長套主軸入廊過濾（前方資格）；
                    // 未合格仍可側邊弱提示/深度判定。
                    frontEligible: Self.areaAngleAllows(
                        poly, inside: inside)
                        && !Self.shallowSideOnly(
                            poly: poly, angleDeg: angle,
                            inside: inside),
                    inside: inside, wayId: way.id,
                    holeInDisplay: holeInDisplay))
            }
        }
        for way in boundedWays where !way.isArea {
            guard edgeBudget > 0 else { break }
            let pointCount = min(way.enu.count,
                                 Parameters.maxPointsPerWay)
            guard pointCount >= 2 else { continue }
            let edgeCount = min(pointCount - 1, edgeBudget)
            edgeBudget -= edgeCount
            for i in 0..<edgeCount {
                let a = toUser(e: way.enu[i].e - userE,
                               n: way.enu[i].n - userN,
                               headingDeg: headingDeg)
                let b = toUser(e: way.enu[i + 1].e - userE,
                               n: way.enu[i + 1].n - userN,
                               headingDeg: headingDeg)
                let dx = b.lat - a.lat, dy = b.fwd - a.fwd
                let len = hypot(dx, dy)
                guard len > 0.01 else { continue }
                // 夾角：切線 vs 前向，0=平行、90=橫切
                let angle = atan2(abs(dx), abs(dy)) * 180 / .pi
                let half = way.widthM / 2
                let nx = -dy / len * half, ny = dx / len * half
                let poly = [Pt(lat: a.lat + nx, fwd: a.fwd + ny),
                            Pt(lat: b.lat + nx, fwd: b.fwd + ny),
                            Pt(lat: b.lat - nx, fwd: b.fwd - ny),
                            Pt(lat: a.lat - nx, fwd: a.fwd - ny)]
                // 平行/淺角（<35°）不再一律抑制：已在車道、
                // 前方同向車道、Y 型匯入、淺角穿越都靠走廊
                // 重疊判定；35–55° 斜交重疊≥0.9m 入廊，
                // 只擦邊不進前方判定（但路緣進走廊前方仍
                // 可側邊弱提示）。35°/55° 邊界帶遲滯
                // （nextAngleMode），朝向抖動不閃爍。
                // 已在車道判定獨立於角度/走廊過濾。
                let inside = Self.containsOrigin(poly)
                let lats = poly.map(\.lat)
                guard let latLo = lats.min(), let latHi = lats.max()
                else { continue }
                let overlap = min(latHi, Parameters.corridorHalfM)
                    - max(latLo, -Parameters.corridorHalfM)
                let key = SegmentKey(
                    id: way.id, index: i,
                    ax: Int((way.enu[i].e * 10).rounded()),
                    ay: Int((way.enu[i].n * 10).rounded()),
                    bx: Int((way.enu[i + 1].e * 10).rounded()),
                    by: Int((way.enu[i + 1].n * 10).rounded()))
                seenKeys.insert(key)
                seenCenterlineKeys.insert(key)
                let mode = Self.nextAngleMode(
                    prev: triggerState.angleModes[key],
                    angleDeg: angle, overlapM: overlap)
                triggerState.angleModes[key] = mode
                // 同路雙表示去重：段落入 area 路面者只
                // 採 area，本段不貢獻 nearest/onRoad/
                // 側邊/顯示段（推估寬不得壓真實 area）。
                if (mode != nil || inside || overlap > 0)
                    && Self.centerlineCoveredByArea(
                        a: a, b: b, highway: way.highway,
                        surfaces: areaSurfaces) {
                    continue
                }
                records.append(Record(
                    poly: poly, holes: [], key: key,
                    widthSource: way.widthSource,
                    widthM: way.widthM, angleDeg: angle,
                    isArea: false,
                    frontEligible: mode != nil
                        && !Self.shallowSideOnly(
                            poly: poly, angleDeg: angle,
                            inside: inside),
                    inside: inside, wayId: way.id))
            }
        }
        // onRoad 遲滯：signed depth 最大者決定（任一路面
        // 深入 >0.3 進、全部出邊緣外退）。
        let depth = records.map {
            Self.signedDepthOrigin($0.poly, holes: $0.holes)
        }.max() ?? -2
        triggerState.onRoadLatched = Self.updateOnRoadLatch(
            previous: triggerState.onRoadLatched, depthM: depth)
        let onRoad = triggerState.onRoadLatched
        let rawInside = records.contains { $0.inside }

        var out: [Segment] = []
        func appendCandidate(_ seg: Segment) {
            out.append(seg)
            if out.count >= Parameters.maxCandidateSegments {
                out = nearestSegments(out)
            }
        }
        var nearest: Double? = nil
        var nearestInfo: NearestInfo? = nil
        func consider(_ info: NearestInfo) {
            guard let current = nearestInfo else {
                nearestInfo = info
                return
            }
            if info.distanceM < current.distanceM - 1e-9
                || (abs(info.distanceM - current.distanceM)
                        <= 1e-9
                    && info.widthSource == .area
                    && current.widthSource != .area) {
                nearestInfo = info
            }
        }
        var onRoadInfo: NearestInfo? = nil
        func noteOnRoad(_ info: NearestInfo) {
            if onRoadInfo == nil
                || (info.widthSource == .area
                    && onRoadInfo!.widthSource != .area) {
                onRoadInfo = info
            }
        }
        for record in records where record.inside {
            let info = NearestInfo(
                distanceM: 0,
                angleDeg: record.isArea
                    ? Self.nearestEdgeAngleDeg(poly: record.poly)
                    : record.angleDeg,
                widthM: record.widthM,
                widthSource: record.widthSource,
                wayId: record.wayId, isArea: record.isArea)
            consider(info)
            noteOnRoad(info)
        }
        // 前方入路：全域中心線交集合併（跨 way/area），
        // 前方交集長進0.5/退0.25 綁路段遲滯、hi>1e-9。
        let frontIdx = records.indices.filter {
            records[$0].frontEligible
        }
        let quals = Self.centerlineQualifying(
            polys: frontIdx.map { records[$0].poly },
            maxM: Parameters.roadExitM,
            keys: frontIdx.map { records[$0].key },
            latched: triggerState.centerlineLatched,
            holesList: frontIdx.map { records[$0].holes })
        triggerState.centerlineLatched = Set(
            quals.flatMap { q in
                q.polyIdx.map { records[frontIdx[$0]].key }
            })
        var displayed: Set<Int> = []
        for q in quals {
            nearest = min(nearest ?? .infinity, q.near)
            // 入路邊夾角取貢獻交集且交點最貼近 q.lo 者；
            // 寬度來源/係數與 nearest 同源。
            func entryDiff(_ fi: Int) -> Double {
                let record = records[frontIdx[fi]]
                return Self.centerlineIntervals(
                    record.poly, holes: record.holes)
                    .map { abs($0.lo - q.lo) }.min() ?? .infinity
            }
            if let entryFi = q.polyIdx.min(by: {
                entryDiff($0) < entryDiff($1)
            }) {
                let record = records[frontIdx[entryFi]]
                consider(NearestInfo(
                    distanceM: q.near,
                    angleDeg: Self.entryAngleDeg(
                        poly: record.poly, entryFwd: q.lo,
                        fallback: record.angleDeg),
                    widthM: record.widthM,
                    widthSource: record.widthSource,
                    wayId: record.wayId,
                    isArea: record.isArea))
            }
            for fi in q.polyIdx {
                let ri = frontIdx[fi]
                guard !displayed.contains(ri) else { continue }
                displayed.insert(ri)
                let record = records[ri]
                let entryAngle = Self.entryAngleDeg(
                    poly: record.poly, entryFwd: q.lo,
                    fallback: record.angleDeg)
                if record.isArea {
                    // 抽稀保護本 area 自己的入點（合併區間
                    // lo 可能來自相鄰 way），段 nearest 用
                    // 合併入路距離。
                    let ownNear = Self.centerlineIntervals(
                        record.poly, holes: record.holes)
                        .filter { $0.hi > 1e-9 }
                        .map { max(0, $0.lo) }.min() ?? q.near
                    let sampled = record.holeInDisplay ? []
                        : Self.simplifyAreaDisplay(
                            Self.clipDisplay(record.poly),
                            near: ownNear, inside: record.inside,
                            budget: &simplifyBudget)
                    if sampled.count >= 3 {
                        appendCandidate(Segment(
                            polygon: sampled, nearestM: q.near,
                            widthSource: .area,
                            angleDeg: entryAngle,
                            widthErrorCoeff: 0))
                    }
                } else {
                    let clipped = Self.clipDisplay(record.poly)
                    if clipped.count >= 3 {
                        appendCandidate(Segment(
                            polygon: clipped, nearestM: q.near,
                            widthSource: record.widthSource,
                            widthM: record.widthM,
                            angleDeg: entryAngle,
                            widthErrorCoeff: record.widthSource
                                .widthErrorCoeff))
                    }
                }
            }
        }
        // 已在路面內但交集未達門檻（擦角入路/淺入）：仍
        // 畫該段 nearest=0，不讓路面無圖對照；onRoad
        // 文案由深度遲滯決定，淺入不宣稱在車道。
        for ri in records.indices
        where records[ri].inside && !displayed.contains(ri) {
            let record = records[ri]
            if record.isArea {
                let sampled = record.holeInDisplay ? []
                    : Self.simplifyAreaDisplay(
                        Self.clipDisplay(record.poly), near: 0,
                        inside: true, budget: &simplifyBudget)
                if sampled.count >= 3 {
                    appendCandidate(Segment(
                        polygon: sampled, nearestM: 0,
                        widthSource: .area,
                        angleDeg: Self.nearestEdgeAngleDeg(
                            poly: record.poly),
                        widthErrorCoeff: 0))
                }
            } else {
                let clipped = Self.clipDisplay(record.poly)
                if clipped.count >= 3 {
                    appendCandidate(Segment(
                        polygon: clipped, nearestM: 0,
                        widthSource: record.widthSource,
                        widthM: record.widthM,
                        angleDeg: record.angleDeg,
                        widthErrorCoeff: record.widthSource
                            .widthErrorCoeff))
                }
            }
        }
        // 側邊弱提示：中心線未合格、路緣進走廊前方者。
        // 已前方合格/已在路面內的同一條 way 不重複提示
        // （同路其他段是同一條路）；onRoad 時不提示側邊。
        var sideHint: SideHint? = nil
        if onRoad || rawInside {
            triggerState.sideLatched = []
        } else {
            let qualifiedWayIds = Set(
                triggerState.centerlineLatched.map(\.id))
            var candidates: [(key: SegmentKey, hint: SideHint)] = []
            for record in records
            where !record.inside
                && !qualifiedWayIds.contains(record.key.id) {
                if let hint = Self.sideHintCandidate(
                    poly: record.poly, angleDeg: record.angleDeg,
                    wasLatched: triggerState.sideLatched
                        .contains(record.key),
                    holes: record.holes) {
                    candidates.append((record.key, hint))
                }
            }
            triggerState.sideLatched = Set(candidates.map(\.key))
            // 非淺角（T字出口/斜交迫近）優先於淺角平行路，
            // 其次最近 fwd、路緣最靠中心線者。
            sideHint = candidates.map(\.hint).min(by: {
                if $0.shallow != $1.shallow { return !$0.shallow }
                if abs($0.frontFwdM - $1.frontFwdM) > 1e-9 {
                    return $0.frontFwdM < $1.frontFwdM
                }
                return abs($0.edgeLatM) < abs($1.edgeLatM)
            })
        }
        // 修剪本輪未見路段的遲滯狀態（重查換幾何/路段
        // 消失不留舊狀態，狀態量≤本輪路段數）。
        triggerState.angleModes = triggerState.angleModes
            .filter { seenCenterlineKeys.contains($0.key) }
        triggerState.centerlineLatched.formIntersection(seenKeys)
        triggerState.sideLatched.formIntersection(seenKeys)
        // onRoad/淺入路面時 nearest 恆 0，靠 onRoad 欄與
        // 路緣貼腳（同樣 nearest=0）區分；nearestInfo
        // 距離同步歸零，夾角/寬度來源保留所在路面者。
        if onRoad || rawInside {
            nearest = 0
            // onRoadInfo 歸屬所在路面（淺入未進閂時亦
            // 回傳供文案來源；onRoad 時 nearestInfo 同步
            // 採之，不拿另一條路路緣來源冒充）。
            if onRoadInfo == nil,
               let record = records.max(by: {
                   Self.signedDepthOrigin($0.poly,
                                          holes: $0.holes)
                       < Self.signedDepthOrigin(
                           $1.poly, holes: $1.holes)
               }) {
                onRoadInfo = NearestInfo(
                    distanceM: 0, angleDeg: record.angleDeg,
                    widthM: record.widthM,
                    widthSource: record.widthSource,
                    wayId: record.wayId)
            }
            if onRoad, let info = onRoadInfo {
                nearestInfo = info
            } else if var info = nearestInfo {
                info.distanceM = 0
                nearestInfo = info
            } else {
                nearestInfo = onRoadInfo
            }
        }
        return Evaluation(
            segments: nearestSegments(out), nearest: nearest,
            nearestInfo: nearestInfo, onRoadInfo: onRoadInfo,
            onRoad: onRoad, onRoadDepthM: depth,
            sideHint: sideHint)
    }

    /// 舊介面相容：只保留角度遲滯跨輪，其餘觸發閂每輪
    /// 全新（進門檻判定）。服務端用 evaluateDetailed
    /// 持有完整 TriggerState。
    static func evaluate(ways: [Way], userE: Double, userN: Double,
                         headingDeg: Double,
                         angleState: inout [SegmentKey: AngleMode])
        -> (segments: [Segment], nearest: Double?,
            onRoad: Bool, nearestInfo: NearestInfo?,
            onRoadInfo: NearestInfo?) {
        var triggerState = TriggerState()
        triggerState.angleModes = angleState
        let result = evaluateDetailed(
            ways: ways, userE: userE, userN: userN,
            headingDeg: headingDeg, triggerState: &triggerState)
        angleState = triggerState.angleModes
        return (result.segments, result.nearest, result.onRoad,
                result.nearestInfo, result.onRoadInfo)
    }

    /// 精度遲滯：未精確時須同時達到進入門檻才轉精確；
    /// 已精確時誤差漲過退出門檻才降級。朝向誤差未知
    /// 一律不精確（fail-closed）。
    static func updatePreciseLatch(previous: Bool,
                                   accuracyM: Double,
                                   headingAccuracyDeg: Double?)
        -> Bool {
        guard let headingAccuracyDeg else { return false }
        if previous {
            return accuracyM <= Parameters.gpsExitAccuracyM
                && headingAccuracyDeg
                    <= Parameters.headingExitAccuracyDeg
        }
        return accuracyM <= Parameters.gpsExtendMaxAccuracyM
            && headingAccuracyDeg
                <= Parameters.headingExtendMaxAccuracyDeg
    }

    /// 車路遲滯：最近邊 ≤9.5m 進入提示，已進入時
    /// >10.5m 或消失才退出，避免 10m 邊界抖動時提示與
    /// 雷達縮放閃爍（evaluate 回報至 10.5m 不截斷）。
    static func updateRoadLatch(previous: Bool,
                                nearestM: Double?) -> Bool {
        guard let nearestM, nearestM.isFinite else { return false }
        return nearestM <= (previous ? Parameters.roadExitM
                                     : Parameters.roadEnterM)
    }

    /// 顯示延伸狀態：hasRoad 為提示遲滯閂，extendedSince
    /// 非 nil 表示雷達已延伸到 10m，absentSince 為車路
    /// 消失後 hold 起點（hold 期間只維持縮放，不宣稱有路），
    /// roadID 為閂所綁路段（消失 hold 期間保留，同路段
    /// 回來才可借 hold 恢復；換路段即重置，見下）。
    /// extendedSince/absentSince 一律錨點基準（輸入時刻），
    /// 與 State.updatedUptime 新鮮度錨點同一基準。
    struct RoadDisplayState: Equatable {
        var hasRoad = false
        var extendedSince: TimeInterval? = nil
        var absentSince: TimeInterval? = nil
        var roadID: RoadIdentity? = nil
        var extended: Bool { extendedSince != nil }
    }

    /// 顯示遲滯一步：進入 9.5m、退出 10.5m（updateRoadLatch），
    /// 精確且有路才延伸；車路消失（>10.5m/nil）後 hold
    /// roadHoldS 秒才縮回 6m，hold 內同路段回到 ≤10.5m
    /// 直接恢復、不必重進 9.5m；hold 到期後回來須重進
    /// 9.5m。精度喪失立即縮回不 hold（多邊形已不可信）。
    /// 閂綁路段：最近路段換成另一條（roadID 不同且在場）
    /// 時舊閂/hold 不轉移，新路段須重進 9.5m，不得借舊
    /// 路段的退出帶（10.5m）或 hold 直接延伸；消失
    /// （roadID nil）不重置，hold 身分保留待同路段回來。
    /// anchor 為新鮮度錨點（最舊輸入時刻）：hold 計時與
    /// 下游 freshnessWindowS 同基準。舊法以 recompute
    /// 牆鐘計 hold、錨點卻是較舊輸入時刻，下游會先在
    /// 錨點+6s 縮回、下一筆輸入又借未到期 hold 延伸，
    /// 先縮後伸閃爍且 hold 被輸入年齡拉長；錨點基準下
    /// hold 在錨點+3s 先到期判定，不越過新鮮度窗。
    static func roadDisplayStep(previous: RoadDisplayState,
                                nearestM: Double?,
                                precise: Bool,
                                anchor: TimeInterval,
                                roadID: RoadIdentity? = nil)
        -> RoadDisplayState {
        var s = previous
        if let roadID, let prevID = s.roadID, roadID != prevID {
            s.hasRoad = false
            s.extendedSince = nil; s.absentSince = nil
            s.roadID = nil
        }
        if let absent = s.absentSince,
           anchor - absent >= Parameters.roadHoldS {
            s.hasRoad = false
            s.extendedSince = nil; s.absentSince = nil
            s.roadID = nil
        }
        s.hasRoad = updateRoadLatch(
            previous: s.hasRoad || s.absentSince != nil,
            nearestM: nearestM)
        if s.hasRoad && precise {
            if s.extendedSince == nil {
                s.extendedSince = anchor
            }
            s.absentSince = nil
            if let roadID { s.roadID = roadID }
        } else if s.extendedSince != nil && precise && !s.hasRoad {
            if s.absentSince == nil { s.absentSince = anchor }
            if anchor - (s.absentSince ?? anchor)
                >= Parameters.roadHoldS {
                s.extendedSince = nil; s.absentSince = nil
                s.roadID = nil
            }
        } else {
            s.extendedSince = nil; s.absentSince = nil
            if s.hasRoad {
                // 不精確膠囊閂維持，身分一併保留，
                // 精度恢復時同路段才可借退出帶延伸。
                if let roadID { s.roadID = roadID }
            } else {
                s.roadID = nil
            }
        }
        return s
    }

    /// poorGPS/降級原因分流（膠囊前置標籤，截斷先砍
    /// 尾端也不丟）：以進入門檻（GPS 5m/朝向15°）判
    /// 哪一項超標；磁北未校正（headingAccuracy 已灌
    /// 入磁偏不確定度）與一般朝向誤差分開，讓使用者
    /// 知道是等定位、轉向校準還是磁偏問題。兩項皆
    /// 未超標時回「誤差大」（不確定度來自距離/路角
    /// 放大/路寬推估，見 distanceUncertaintyM）。
    static func degradedReasonLabel(
        accuracyM: Double, headingAccuracyDeg: Double?,
        headingMagnetic: Bool = false) -> String {
        guard let headingAccuracyDeg else {
            return "朝向誤差未知"
        }
        var parts: [String] = []
        if accuracyM > Parameters.gpsExtendMaxAccuracyM {
            parts.append("定位誤差大")
        }
        if headingAccuracyDeg
            > Parameters.headingExtendMaxAccuracyDeg {
            parts.append(headingMagnetic
                ? "磁北未校正" : "朝向誤差大")
        }
        return parts.isEmpty ? "誤差大"
            : parts.joined(separator: "＋")
    }

    /// 朝向來源：course=GPS 移動方向、compassTrue=羅盤
    /// 真北、compassMagnetic=僅磁北（未校磁偏）。文案
    /// 與 log 分流，磁北降級不得誤標定位差。
    enum HeadingSource: String, Equatable, Sendable {
        case course
        case compassTrue = "true"
        case compassMagnetic = "magnetic"
    }

    /// course↔羅盤遲滯狀態（courseStep）。lastSampleAt
    /// 為已評估 fix 錨點：同一筆 fix 被計時器/羅盤重算
    /// 多次只算一筆（持續/退出容忍以不同 fix 計）。
    struct CourseState: Equatable {
        var useCourse = false
        var candidateSince: TimeInterval? = nil
        var exitStreak = 0
        var exitBadSince: TimeInterval? = nil
        var lastSampleAt: TimeInterval? = nil
    }
    struct CourseSample: Equatable {
        var sampleAt: TimeInterval  // fix 錨點（uptime）
        var speed: Double
        var speedAccuracy: Double
        var course: Double
        var courseAccuracy: Double
        /// 新鮮羅盤有效誤差（磁北含磁偏不確定度）；
        /// 羅盤缺失/過期為 nil，不參與優劣比較。
        var compassAccuracyDeg: Double? = nil
    }
    /// course 值本身可用（方向/誤差在硬上限內）：退出
    /// 容忍期間速度異常但 course 值可用時續用方向；
    /// course 值無效當筆即退羅盤顯示（狀態容忍不變）。
    static func courseValueValid(course: Double,
                                 courseAccuracy: Double)
        -> Bool {
        course.isFinite && course >= 0 && course < 360
            && courseAccuracy.isFinite
            && courseAccuracy >= 0
            && courseAccuracy
                <= Parameters.courseMaxAccuracyDeg
    }
    /// course 遲滯一步（純函式，門檻見 Parameters）：
    /// 進須速度下界≥1.0 持續1s 且 courseAccuracy
    /// ≤25° 或優於羅盤（羅盤缺失只認 ≤25°）；退在
    /// 速度上界<0.8/無效/劣於羅盤且>25° 時容忍連續
    /// 2筆或異常持續2s（≤25° 已進者不因羅盤略精確
    /// 就退，進退同門檻會振盪）。同一筆 fix 重算只
    /// 檢查異常持續時間、不重複計筆；fix 間隔超過
    /// 定位過期窗視為新串流，舊 course 不復活。
    static func courseStep(previous: CourseState,
                           sample: CourseSample,
                           now: TimeInterval) -> CourseState {
        var s = previous
        if let last = s.lastSampleAt,
           sample.sampleAt < last
            || sample.sampleAt - last
                > Parameters.locExpiryS {
            s = CourseState()
        }
        if s.lastSampleAt == sample.sampleAt {
            if s.useCourse, let bad = s.exitBadSince,
               now - bad
                   >= Parameters.courseExitToleranceS {
                s.useCourse = false
                s.exitStreak = 0; s.exitBadSince = nil
            }
            return s
        }
        s.lastSampleAt = sample.sampleAt
        let p = Parameters.self
        let speedValid = sample.speed.isFinite
            && sample.speed >= 0
            && sample.speedAccuracy.isFinite
            && sample.speedAccuracy >= 0
            && sample.speedAccuracy
                <= p.courseMaxSpeedAccuracyMps
        let courseValid = courseValueValid(
            course: sample.course,
            courseAccuracy: sample.courseAccuracy)
        let compass = sample.compassAccuracyDeg.flatMap {
            $0.isFinite && $0 >= 0 ? $0 : nil
        }
        if s.useCourse {
            s.candidateSince = nil
            let exitBad = !speedValid || !courseValid
                || sample.speed + sample.speedAccuracy
                    < p.courseExitSpeedMps
                || (compass != nil
                    && sample.courseAccuracy > compass!
                    && sample.courseAccuracy
                        > p.courseEnterMaxAccuracyDeg)
            guard exitBad else {
                s.exitStreak = 0; s.exitBadSince = nil
                return s
            }
            s.exitStreak += 1
            if s.exitBadSince == nil {
                s.exitBadSince = sample.sampleAt
            }
            if s.exitStreak
                    >= p.courseExitToleranceSamples
                || sample.sampleAt
                    - (s.exitBadSince ?? sample.sampleAt)
                    >= p.courseExitToleranceS {
                s.useCourse = false
                s.exitStreak = 0; s.exitBadSince = nil
            }
            return s
        }
        s.exitStreak = 0; s.exitBadSince = nil
        let qualityOK = sample.courseAccuracy
                <= p.courseEnterMaxAccuracyDeg
            || (compass != nil
                && sample.courseAccuracy < compass!)
        guard speedValid, courseValid, qualityOK,
              sample.speed - sample.speedAccuracy
                  >= p.courseEnterSpeedMps else {
            s.candidateSince = nil
            return s
        }
        if s.candidateSince == nil {
            s.candidateSince = sample.sampleAt
        } else if sample.sampleAt
            - (s.candidateSince ?? sample.sampleAt)
            >= p.courseEnterSustainS {
            s.useCourse = true; s.candidateSince = nil
        }
        return s
    }

    /// 亂序水位：已處理樣本最新 timestamp＋比較精度＋
    /// 設定時刻（uptime）。無效樣本清值但留水位，更舊
    /// 的有效樣本不得在無效後復活；水位老化（設定後
    /// 超過過期窗＋未來容忍）即失效，時鐘回跳後新
    /// 時鐘樣本不被舊水位永久擋下。stop 不清水位。
    struct SampleWatermark: Equatable {
        var timestamp: TimeInterval  // epoch 秒
        var accuracy: Double  // 越小越好；無效樣本=inf
        var setUptime: TimeInterval
    }
    enum WatermarkDecision: Equatable {
        case process       // 處理（有效存值/無效清值）
        case ignoreStale   // 亂序舊樣本/等值較差，不動舊值
        case ignoreFuture  // 未來時間戳，不進水位不清值
    }
    /// 水位一步（純函式）：未來樣本（timestamp 超過
    /// 回呼牆鐘＋容忍）忽略且不推水位，下一筆正常
    /// 樣本立即自癒；等值 timestamp 比精度、較精確
    /// 者勝（有效可取代同刻無效、無效不清同刻有效）；
    /// 水位老化後一律處理並重設（時鐘回跳自癒，保護
    /// 窗只須蓋住未過期的亂序樣本）。被忽略的樣本不
    /// 刷新水位設定時刻，老化不被亂序串流續命。
    static func watermarkStep(
        previous: SampleWatermark?,
        sampleTimestamp: TimeInterval,
        sampleAccuracy: Double,
        callbackUptime: TimeInterval,
        callbackWall: TimeInterval,
        expiryS: Double)
        -> (decision: WatermarkDecision,
            watermark: SampleWatermark?) {
        if sampleTimestamp
            > callbackWall + Parameters.sampleFutureSkewS {
            return (.ignoreFuture, previous)
        }
        let acc = sampleAccuracy.isFinite
            && sampleAccuracy >= 0
            ? sampleAccuracy : Double.infinity
        if let wm = previous,
           callbackUptime - wm.setUptime
               <= expiryS + Parameters.sampleFutureSkewS {
            if sampleTimestamp < wm.timestamp
                || (sampleTimestamp == wm.timestamp
                    && acc >= wm.accuracy) {
                return (.ignoreStale, previous)
            }
        }
        return (.process, SampleWatermark(
            timestamp: sampleTimestamp, accuracy: acc,
            setUptime: callbackUptime))
    }

    /// 回呼合併種類與排空順序（純函式）：同類只留最新
    /// 一筆，跨類依到達序號排，失敗/授權不被合併後的
    /// 定位/羅盤插隊（見 RoadAheadCallbackMailbox）。
    enum CallbackKind: String, Equatable {
        case location, heading, failure, authorization
    }
    static func callbackDrainOrder(
        _ seqs: [(kind: CallbackKind, seq: Int)])
        -> [CallbackKind] {
        seqs.sorted { $0.seq < $1.seq }.map { $0.kind }
    }

    /// 距離不確定度（公尺）：hypot(GPS誤差,
    /// 距離×sin(朝向誤差), 路寬×來源係數/2) 再除
    /// sin(入路邊夾角)。橫向誤差 δ 使中心線入路點
    /// 沿前向移 δ/sinθ，斜交/淺角路角放大不可漏；
    /// 路寬推估誤差同理移近緣 (Δ寬/2)/sinθ。夾角
    /// 下限10°封頂放大倍率，避免近平行除以近零。
    static func distanceUncertaintyM(
        nearestM: Double, accuracyM: Double,
        headingAccuracyDeg: Double, angleDeg: Double = 90,
        widthM: Double? = nil,
        widthErrorCoeff: Double = 0) -> Double {
        let lateral = max(nearestM, 0)
            * sin(min(max(headingAccuracyDeg, 0), 90)
                  * .pi / 180)
        let widthTerm = (widthM?.isFinite == true
            ? max(widthM!, 0) : 0)
            * max(widthErrorCoeff, 0) / 2
        let base = hypot(hypot(accuracyM, lateral), widthTerm)
        let angle = min(max(angleDeg.isFinite ? angleDeg : 90,
                            Parameters.distanceMinAngleDeg), 90)
        return base / sin(angle * .pi / 180)
    }

    /// 距離文案依不確定度分級，禁止假精確 0.1m：
    /// 精確且不確定度 ≤1.5m 才報整數公尺；其餘報
    /// 區間（hi 夾退出門檻10.5m、lo=0 明示可能在
    /// 腳邊）；不確定度 >6m 或朝向誤差未知只說無法
    /// 定距。降級標籤（原因分流）一律放文案最前，
    /// 膠囊截斷先砍尾端也不丟；precise 但在精度
    /// 遲滯帶內（誤差已超進入門檻、未超退出門檻）
    /// 或不確定度 >1.5m 時同樣標籤，膠囊以標籤判
    /// 降級色，不再白底假裝精確。文案區分
    /// nearest=0 混同狀態：onRoad/路緣貼腳/接近中。
    static func distanceText(nearestM: Double,
                             accuracyM: Double,
                             headingAccuracyDeg: Double?,
                             precise: Bool,
                             onRoad: Bool = false,
                             angleDeg: Double = 90,
                             widthM: Double? = nil,
                             widthErrorCoeff: Double = 0,
                             headingMagnetic: Bool = false)
        -> String {
        let nearest = max(nearestM, 0)
        let tag = degradedReasonLabel(
            accuracyM: accuracyM,
            headingAccuracyDeg: headingAccuracyDeg,
            headingMagnetic: headingMagnetic) + "·"
        guard let headingAccuracyDeg else {
            return onRoad
                ? tag + "可能已在車道上，僅供參考"
                : tag + "附近可能有車路，無法定距"
        }
        let uncertainty = distanceUncertaintyM(
            nearestM: nearest, accuracyM: accuracyM,
            headingAccuracyDeg: headingAccuracyDeg,
            angleDeg: angleDeg, widthM: widthM,
            widthErrorCoeff: widthErrorCoeff)
        // 遲滯帶內：precise 閂未退，但當下誤差已超
        // 進入門檻，降級必須可見（標籤＋膠囊降級色）。
        let inHysteresisBand = precise
            && (accuracyM > Parameters.gpsExtendMaxAccuracyM
                || headingAccuracyDeg
                    > Parameters.headingExtendMaxAccuracyDeg)
        let showTag = !precise || inHysteresisBand
            || uncertainty
                > Parameters.distanceIntegerMaxUncertaintyM
        let prefix = showTag ? tag : ""
        if onRoad {
            // 文案依 acc 分級：定位誤差 >3m 時即使 precise
            // 閂未退也明示誤差量級、只供參考，不假裝確定
            // 在車道（深入邊距遲滯只擋邊緣抖動，擋不了
            // GPS 系統性偏移）。
            if accuracyM.isFinite, accuracyM > 3 {
                return "可能已在車道上（定位誤差約"
                    + "\(Int(accuracyM.rounded(.up)))"
                    + "公尺，僅供參考）"
            }
            if precise, uncertainty.isFinite,
               uncertainty <= Parameters.distanceMaxUncertaintyM {
                return prefix + "可能已在車道上（地圖估計）"
            }
            return tag + "可能已在車道上，僅供參考"
        }
        guard uncertainty.isFinite,
              uncertainty <= Parameters.distanceMaxUncertaintyM
        else {
            return tag + "附近可能有車路，無法定距"
        }
        if precise,
           uncertainty
               <= Parameters.distanceIntegerMaxUncertaintyM {
            if nearest < 1 {
                // nearest≈0 但原點不在路面內：路緣貼腳/
                // 身旁或斜交走廊重疊，不可說已在車道上。
                return prefix
                    + "車路邊已在腳邊或身旁（未判定在車道上）"
            }
            // nearest 是中心線入路距離、不是最近路緣：
            // 文案說「前方入路」，不說「最近邊」誤導。
            return prefix
                + "前方入路約 \(Int(nearest.rounded())) 公尺，請留意"
        }
        let lo = max(0, Int((nearest - uncertainty)
            .rounded(.down)))
        // hi 夾退出門檻10.5m：超過提示範圍的區間上界
        // 無意義（舊法可報到18m）；10.5 本身是已知
        // 門檻值，照實顯示不假裝整數。
        var hi = min((nearest + uncertainty).rounded(.up),
                     Parameters.roadExitM)
        hi = max(hi, lo == 0 ? 1 : Double(lo))
        let hiText = hi == Parameters.roadExitM
            ? "10.5" : "\(Int(hi))"
        if lo == 0 {
            return prefix
                + "前方入路可能在腳邊至 \(hiText) 公尺"
        }
        return precise
            ? prefix + "前方入路約 \(lo)–\(hiText) 公尺"
            : prefix + "附近可能有車路，前方入路約"
                + " \(lo)–\(hiText) 公尺"
    }

    /// 側邊弱提示文案：只說方向/側邊，不報距離（路緣
    /// 進走廊不代表前方入路距離，報數是假精確）。
    /// 淺角（接近平行，人行道偏航9–10°平行路）降級
    /// 「可能…僅供參考」；不精確/誤差大同樣降級並帶
    /// 原因標籤。appendix=true 為前方提示後的附加句
    /// （側緣迫近），短句不重複完整警示。
    static func sideRoadText(_ hint: SideHint,
                             accuracyM: Double,
                             headingAccuracyDeg: Double?,
                             precise: Bool,
                             headingMagnetic: Bool = false,
                             appendix: Bool = false) -> String {
        let side = hint.direction == "right" ? "右側"
            : hint.direction == "left" ? "左側" : "側方"
        let sideFront = hint.direction == "center"
            ? "側前方" : "\(side)前方"
        if appendix {
            return hint.shallow
                ? "；\(side)可能有車路邊緣（接近平行）"
                : "；\(sideFront)車路邊緣接近"
        }
        if hint.shallow {
            return "\(side)可能有車路邊緣"
                + "（與行進方向接近平行，僅供參考）"
        }
        if precise, headingAccuracyDeg != nil,
           accuracyM <= Parameters.gpsExtendMaxAccuracyM {
            return "\(sideFront)有車路邊緣，請留意"
        }
        let tag = degradedReasonLabel(
            accuracyM: accuracyM,
            headingAccuracyDeg: headingAccuracyDeg,
            headingMagnetic: headingMagnetic) + "·"
        return tag + "\(sideFront)可能有車路邊緣，僅供參考"
    }
}

/// 定位/羅盤/失敗/授權回呼合併信箱：回呼（可能不在
/// MainActor）只把同類最新一筆 payload 放進信箱，已
/// 排程 drain 時不重複 spawn Task（羅盤無 filter 高頻
/// 回呼不再堆 Task）；跨類以到達序號排空，失敗/授權
/// 不被合併後的定位/羅盤插隊。payload 的錨點
/// （callbackUptime/age）都在回呼當下擷取，drain 排隊
/// 延遲不得用執行時刻替樣本續命。
private final class RoadAheadCallbackMailbox:
    @unchecked Sendable {
    struct LocationPayload {
        var loc: CLLocation
        var age: TimeInterval
        var valid: Bool
        var callbackUptime: TimeInterval
        var callbackCont: TimeInterval
        var callbackWall: TimeInterval
    }
    struct HeadingPayload {
        var deg: Double
        var accuracy: Double  // 有效誤差（磁北含磁偏）
        var source: RoadAhead.HeadingSource
        var valid: Bool
        var stamp: TimeInterval  // epoch 秒
        var age: TimeInterval
        var callbackUptime: TimeInterval
        var callbackCont: TimeInterval
        var callbackWall: TimeInterval
    }
    struct FailurePayload {
        var callbackUptime: TimeInterval
    }
    struct AuthorizationPayload {
        var status: CLAuthorizationStatus
        var callbackUptime: TimeInterval
    }
    enum Action {
        case location(LocationPayload)
        case heading(HeadingPayload)
        case failure(FailurePayload)
        case authorization(AuthorizationPayload)
    }
    private let lock = NSLock()
    private var seq = 0
    private var scheduled = false
    private var location: (Int, LocationPayload)?
    private var heading: (Int, HeadingPayload)?
    private var failure: (Int, FailurePayload)?
    private var authorization: (Int, AuthorizationPayload)?

    /// 回 true 表示呼叫端須排程 drain（原本未排程）。
    /// 呼叫端持鎖中呼叫，seq 與 payload 一併更新。
    private func offer() -> Bool {
        seq += 1
        if scheduled { return false }
        scheduled = true
        return true
    }
    func offerLocation(_ p: LocationPayload) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let schedule = offer(); location = (seq, p)
        return schedule
    }
    func offerHeading(_ p: HeadingPayload) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let schedule = offer(); heading = (seq, p)
        return schedule
    }
    func offerFailure(_ p: FailurePayload) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let schedule = offer(); failure = (seq, p)
        return schedule
    }
    func offerAuthorization(
        _ p: AuthorizationPayload) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let schedule = offer(); authorization = (seq, p)
        return schedule
    }
    /// stop/start 清未排空 payload（舊世代回呼不進新
    /// 世代）；已排程 drain 之後 take 到空集合直接回。
    func clear() {
        lock.lock(); defer { lock.unlock() }
        location = nil; heading = nil
        failure = nil; authorization = nil
        scheduled = false
    }
    func take() -> [Action] {
        lock.lock(); defer { lock.unlock() }
        scheduled = false
        var seqs: [(kind: RoadAhead.CallbackKind, seq: Int)] = []
        if let location {
            seqs.append((.location, location.0))
        }
        if let heading { seqs.append((.heading, heading.0)) }
        if let failure { seqs.append((.failure, failure.0)) }
        if let authorization {
            seqs.append((.authorization, authorization.0))
        }
        var actions: [Action] = []
        for kind in RoadAhead.callbackDrainOrder(seqs) {
            switch kind {
            case .location:
                if let location {
                    actions.append(.location(location.1))
                }
            case .heading:
                if let heading {
                    actions.append(.heading(heading.1))
                }
            case .failure:
                if let failure {
                    actions.append(.failure(failure.1))
                }
            case .authorization:
                if let authorization {
                    actions.append(
                        .authorization(authorization.1))
                }
            }
        }
        location = nil; heading = nil
        failure = nil; authorization = nil
        return actions
    }
}

/// Overpass 傳輸結果：code=HTTP 狀態（0=傳輸錯誤），
/// retryAfterS 已解析（per-endpoint 原值），
/// urlErrorCode 供離線分類，data 只在 200 且未超
/// 上限時給，note 標 deadline/oversize/busy 等。
struct OverpassResult: Sendable {
    var code: Int
    var retryAfterS: Double?
    var urlErrorCode: Int?
    var data: Data?
    var note: String?
}

/// Overpass 專用傳輸：自建 ephemeral session＋
/// delegate，不用 URLSession.shared（其 cookie/
/// 快取/重導向/期限皆不受控，座標 body 可能被
/// 重導向帶去第三方）。把關：
/// - 無 cookie（storage nil＋不送不收）、無快取；
/// - 總期限 totalDeadlineS（config resource 期限
///   ＋delegate timer 硬取消，含 DNS/連線/串流）；
/// - 串流上限 maxResponseBytes：Content-Length
///   先驗、逐 chunk 累計，超限立即 abort 不續收；
/// - 重導向只准同 host https 307/308（body 不變）
///   至多 maxRedirects 次，其餘拒絕（3xx 當失敗
///   回報輪替），座標不離開原 host；
/// - 非 200 只取狀態/Retry-After 即取消，不串流
///   錯誤 body。
/// 單一在途請求（service 以 task==nil 把關，busy
/// 防禦回報）；狀態以 lock 保護、completion 只
/// 呼叫一次、過期 task 回呼一律忽略。
final class OverpassTransport: NSObject, URLSessionDataDelegate {
    private let lock = NSLock()
    private var session: URLSession?
    private var currentTaskID: Int?
    private var currentTask: URLSessionDataTask?
    private var buffer = Data()
    private var statusCode = 0
    private var retryAfterS: Double?
    private var redirectCount = 0
    private var allowedHost: String?
    private var completion: (@Sendable (OverpassResult) -> Void)?
    private var deadlineTimer: DispatchWorkItem?

    /// 啟動請求，回傳 task 供 service 標記在途；
    /// completion 在 delegate 背景佇列呼叫一次。
    func start(request: URLRequest,
               completion: @escaping @Sendable
                   (OverpassResult) -> Void)
        -> URLSessionDataTask? {
        lock.lock()
        guard currentTaskID == nil else {
            lock.unlock()
            DispatchQueue.global(qos: .utility).async {
                completion(OverpassResult(
                    code: 0, retryAfterS: nil,
                    urlErrorCode: nil, data: nil,
                    note: "busy"))
            }
            return nil
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest =
            RoadAhead.Parameters.requestTimeoutS
        config.timeoutIntervalForResource =
            RoadAhead.Parameters.totalDeadlineS
        config.waitsForConnectivity = false
        config.requestCachePolicy =
            .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = 1
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        let session = URLSession(configuration: config,
                                 delegate: self,
                                 delegateQueue: nil)
        self.session = session
        buffer = Data()
        statusCode = 0
        retryAfterS = nil
        redirectCount = 0
        allowedHost = request.url?.host?.lowercased(
            with: Locale(identifier: "en_US_POSIX"))
        self.completion = completion
        let task = session.dataTask(with: request)
        currentTaskID = task.taskIdentifier
        currentTask = task
        let taskID = task.taskIdentifier
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let current = self.currentTaskID == taskID
                ? self.currentTask : nil
            let status = self.statusCode
            let retry = self.retryAfterS
            self.lock.unlock()
            guard current != nil else { return }
            current?.cancel()
            self.finish(taskID: taskID, result: OverpassResult(
                code: status, retryAfterS: retry,
                urlErrorCode: NSURLErrorTimedOut,
                data: nil, note: "deadline"))
        }
        deadlineTimer = timer
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now()
                + RoadAhead.Parameters.totalDeadlineS,
            execute: timer)
        task.resume()
        return task
    }

    /// 取消在途請求（stop 用）；completion 仍呼叫
    /// 一次（cancelled），service 以 generation 忽略。
    func cancel() {
        lock.lock()
        let task = currentTask
        let taskID = currentTaskID
        lock.unlock()
        task?.cancel()
        if let taskID {
            finish(taskID: taskID, result: OverpassResult(
                code: 0, retryAfterS: nil,
                urlErrorCode: NSURLErrorCancelled,
                data: nil, note: "cancelled"))
        }
    }

    private func finish(taskID: Int, result: OverpassResult) {
        lock.lock()
        guard currentTaskID == taskID,
              let completion else {
            lock.unlock()
            return
        }
        currentTaskID = nil
        currentTask = nil
        self.completion = nil
        buffer = Data()
        deadlineTimer?.cancel()
        deadlineTimer = nil
        let session = self.session
        self.session = nil
        lock.unlock()
        session?.invalidateAndCancel()
        completion(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable
                        (URLRequest?) -> Void) {
        lock.lock()
        let isCurrent = currentTaskID == task.taskIdentifier
        let host = allowedHost
        let count = redirectCount
        if isCurrent { redirectCount += 1 }
        lock.unlock()
        let newHost = request.url?.host?.lowercased(
            with: Locale(identifier: "en_US_POSIX"))
        // 只准同 host https 307/308（方法/body 不變）；
        // 301/302/303 會把 POST 變 GET、跨 host 會把
        // 座標 body 帶去第三方，一律拒絕。
        let ok = isCurrent
            && (response.statusCode == 307
                || response.statusCode == 308)
            && count < RoadAhead.Parameters.maxRedirects
            && request.url?.scheme == "https"
            && newHost != nil && newHost == host
            && (request.url?.port == nil
                || request.url?.port == 443)
            && request.url?.user == nil
        guard ok else {
            completionHandler(nil)
            return
        }
        var req = request
        req.httpShouldHandleCookies = false
        req.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(req)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable
                        (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        let isCurrent = currentTaskID == dataTask.taskIdentifier
        let host = allowedHost
        lock.unlock()
        guard isCurrent else {
            completionHandler(.cancel)
            return
        }
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        let retry = RoadAhead.parseRetryAfterS(
            http?.value(forHTTPHeaderField: "Retry-After"))
        lock.lock()
        if currentTaskID == dataTask.taskIdentifier {
            statusCode = code
            retryAfterS = retry
        }
        lock.unlock()
        let respHost = response.url?.host?.lowercased(
            with: Locale(identifier: "en_US_POSIX"))
        let hostOK = response.url?.scheme == "https"
            && respHost != nil && respHost == host
            && (response.url?.port == nil
                || response.url?.port == 443)
            && response.url?.user == nil
        // 非 200／host 不符／宣告長度超上限：只取
        // 狀態與 Retry-After，取消串流不收 body。
        if !hostOK || code != 200
            || response.expectedContentLength
                > Int64(RoadAhead.Parameters.maxResponseBytes) {
            completionHandler(.cancel)
            finish(taskID: dataTask.taskIdentifier,
                   result: OverpassResult(
                    code: code, retryAfterS: retry,
                    urlErrorCode: nil, data: nil,
                    note: !hostOK ? "badHost"
                        : code == 200 ? "oversize" : nil))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        lock.lock()
        guard currentTaskID == dataTask.taskIdentifier else {
            lock.unlock()
            return
        }
        // 超上限的 chunk 不入 buffer 即 abort：
        // 記憶體恆 ≤2MiB，不先收完才驗。
        if buffer.count + data.count
            > RoadAhead.Parameters.maxResponseBytes {
            let retry = retryAfterS
            lock.unlock()
            dataTask.cancel()
            finish(taskID: dataTask.taskIdentifier,
                   result: OverpassResult(
                    code: 200, retryAfterS: retry,
                    urlErrorCode: nil, data: nil,
                    note: "oversize"))
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        guard currentTaskID == task.taskIdentifier else {
            lock.unlock()
            return
        }
        let code = statusCode
        let retry = retryAfterS
        let data = buffer
        lock.unlock()
        if let error {
            let nsError = error as NSError
            finish(taskID: task.taskIdentifier,
                   result: OverpassResult(
                    code: code, retryAfterS: retry,
                    urlErrorCode: nsError.code,
                    data: nil, note: nil))
        } else {
            finish(taskID: task.taskIdentifier,
                   result: OverpassResult(
                    code: code, retryAfterS: retry,
                    urlErrorCode: nil, data: data,
                    note: nil))
        }
    }
}

@MainActor
final class RoadAheadService: NSObject, CLLocationManagerDelegate {
    var onState: ((RoadAhead.State) -> Void)?
    private(set) var state = RoadAhead.State.off
    private var manager: CLLocationManager?
    private var running = false
    private var generation = 0
    private var ways: [RoadAhead.Way] = []
    private var queryCenter: CLLocationCoordinate2D?
    // 快取幾何是否不完整（parse 截斷）：與 ways/
    // queryCenter 同步寫入，查無路降 waiting。
    private var cacheIncomplete = false
    // way-only 降級冷卻到期（連續時鐘）：完整查詢
    // 被父 relation 膨脹打死後，冷卻內直接查
    // way-only；stop 不清（同退避，開關來回切不
    // 得繞過冷卻重打完整查詢撐爆）。
    private var wayOnlyUntil: TimeInterval = 0
    // 目前快取中心相對查詢當下位置的 prefetch 前移量
    // （排程封頂公式用）；查詢成功才更新，失敗保留舊值。
    private var queryCenterShiftM = 0.0
    // 空間有效遲滯閂（updateSpatialLatch）：20m邊界
    // 抖動不閃爍 waiting/幾何。
    private var spatialValidLatched = false
    // 移動跳點確認：首次達觸發的 fix 時刻與座標，須
    // 後續新 fix 持續3s 且位置未再跳開才確認查詢。
    private var moveCandidateFirstFixAt: TimeInterval?
    private var moveCandidateCoord: CLLocationCoordinate2D?
    // lastAttemptAt 只做最小查詢間隔節流，不是快取寫入；
    // 快取（ways/queryCenter/lastSuccessAt）只在查詢成功時寫，
    // 失敗不寫，免得失敗把重試擋在快取期限外。
    // 以下網路時刻全為連續時鐘（netNow，含睡眠）：
    // systemUptime 睡眠停走，醒來舊退避/舊快取不得
    // 冒充未過期、舊 streak 不得跨夜懲罰（衰減見
    // applyPenaltyDecay）。endpointBlockedUntil 是
    // per-endpoint Retry-After deadline（原值不夾
    // 300s），nextPrimaryProbeAt 是回主站探測時刻。
    private var lastAttemptAt: TimeInterval = -1e9
    private var lastSuccessAt: TimeInterval = -1e9
    private var backoffUntil: TimeInterval = 0
    private var endpointBlockedUntil: [TimeInterval] =
        Array(repeating: 0, count: RoadAhead.endpoints.count)
    private var nextPrimaryProbeAt: TimeInterval = 0
    private var failStreak = 0
    private var endpointIndex = 0
    private var lastFailureWasOffline = false
    private var task: URLSessionDataTask?
    private let transport = OverpassTransport()
    private var pathMonitor: NWPathMonitor?
    private var lastLoc: CLLocation?
    private var lastLocAt: TimeInterval = -1e9
    // 定位/朝向的連續時鐘時刻（與 lastLocAt/headingAt
    // 的 uptime 時刻成對）：年齡取兩鐘較大者，睡眠
    // 後舊輸入立即過期、不被 uptime 停走續命。
    private var lastLocContAt: TimeInterval = -1e9
    private var headingDeg: Double?
    private var headingAccuracyDeg: Double?
    // 目前羅盤朝向是否只有磁北（未校磁偏）：poorGPS
    // 文案依原因分流用，與 headingDeg 同步清除。
    private var headingMagnetic = false
    private var headingAt: TimeInterval = -1e9
    private var headingContAt: TimeInterval = -1e9
    // 亂序水位（watermarkStep）：清值不清位、老化自癒，
    // stop/start 亦不清（保護窗內舊樣本不復活）。
    private var locWatermark: RoadAhead.SampleWatermark?
    private var headingWatermark: RoadAhead.SampleWatermark?
    private var courseState = RoadAhead.CourseState()
    nonisolated private let callbackMailbox =
        RoadAheadCallbackMailbox()
    private var expiryTimer: Timer?
    private var pendingState: RoadAhead.State?
    // 定位失敗/未授權閂：失敗後計時器 recompute 不得拿
    // 失敗前的定位/朝向把道路層復活；失敗後的新定位
    // （lastLocAt > failureAt）才解閂，重新授權本身不解。
    private var failureAt: TimeInterval?
    private var failureStatus = "poorGPS"
    private var failureText = ""
    private var queryStatus = "idle"
    private var extendedSince: TimeInterval?
    private var absentSince: TimeInterval?
    // 精度/車路遲滯閂（updatePreciseLatch/updateRoadLatch）
    private var isPreciseLatched = false
    private var hasRoadLatched = false
    // 幾何觸發遲滯狀態（角度/中心線交集/側邊/onRoad
    // 閂），stop 時全清、輸入失效時清觸發閂留角度模式
    private var triggerState = RoadAhead.TriggerState()
    // 顯示遲滯閂所綁路段（roadDisplayStep roadID）；
    // displayAnchorFloor 為 hold 錨點基準的單調下限：
    // course→羅盤切換時錨點可短暫倒退（羅盤較舊），
    // hold 計時不得因此被拉長，基準只進不退。
    private var latchedRoadID: RoadAhead.RoadIdentity?
    private var displayAnchorFloor: TimeInterval = -1e9
    private var lastEmitAt: TimeInterval = 0
    // 熱/低電量降載（第18項）：appliedLoad 為已套用到
    // manager 的參數；計時器每秒與每次 recompute/maybeQuery
    // 前刷新比對，變化才重設 GPS/停更/恢復。recompute
    // 節流：lastRecomputeAt＋尾隨補跑，heading 高頻回呼
    // 不再每筆都全掃 evaluate（發布節流擋不住計算）。
    private var appliedLoad: RoadAhead.LoadParams?
    private var lastRecomputeAt: TimeInterval = -1e9
    private var trailingRecompute: Task<Void, Never>?
    private var now: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
    /// 連續時鐘（含睡眠）：網路懲罰/快取/年齡判定用。
    private var netNow: TimeInterval {
        RoadAhead.continuousNow()
    }

    /// 懲罰衰減：距上次嘗試>1h 重置 streak、回主站
    /// 偏好、清全域退避（其上限300s 早已到期）；
    /// per-endpoint Retry-After deadline 不清（伺服器
    /// 承諾可能>1h）。start 與每次 maybeQuery 前呼叫，
    /// 快速開關切換不觸發（防繞退避），隔夜重開不
    /// 背舊懲罰。
    private func applyPenaltyDecay() {
        let t = netNow
        guard RoadAhead.shouldDecayPenalty(
            lastAttemptAt: lastAttemptAt, now: t) else { return }
        failStreak = 0
        endpointIndex = 0
        nextPrimaryProbeAt = 0
        backoffUntil = min(backoffUntil, t)
        lastFailureWasOffline = false
    }

    /// 路徑恢復探測：離線失敗後網路一回來就清離線
    /// 退避並立即試查（最小查詢間隔仍把關，路徑
    /// 抖動不狂查）。只在 running 期間監聽，stop
    /// 即取消，不留背景監聽。
    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self, self.running,
                      self.lastFailureWasOffline else { return }
                self.lastFailureWasOffline = false
                self.backoffUntil = min(self.backoffUntil,
                                         self.netNow)
                if let loc = self.lastLoc {
                    self.maybeQuery(
                        loc, locAgeS: self.now - self.lastLocAt)
                }
            }
        }
        monitor.start(queue: DispatchQueue(
            label: "pedestrian.roadahead.path"))
        pathMonitor = monitor
    }

    func requestAuthorizationIfNeeded() {
        let m = ensureManager()
        if m.authorizationStatus == .notDetermined {
            m.requestWhenInUseAuthorization()
        }
    }
    private func ensureManager() -> CLLocationManager {
        if let manager { return manager }
        let m = CLLocationManager()
        m.delegate = self
        // GPS 耗電分級（第18項）：desiredAccuracy 依
        // 熱/低電量降載表（下限 NearestTenMeters）；
        // pausesAutomatically 降載表一律 false，靜止
        // 自動暫停會停更回呼、投影被 locExpiry 誤殺。
        // distanceFilter 維持 None：抑制回呼會讓靜止
        // 使用者假定位過期；省電靠精度分級與
        // critical 停更。
        let load = currentLoadParams()
        appliedLoad = load
        m.desiredAccuracy = load.desiredAccuracyM
        m.distanceFilter = kCLDistanceFilterNone
        // 不設 headingFilter：靜止/緩轉時 3° filter 不回呼，
        // headingAt 會假過期誤判朝向不明；無 filter 持續
        // 回呼，過期才真代表羅盤停更。羅盤本身便宜，
        // CPU 由 recompute 節流把關（第18項）。
        m.headingFilter = kCLHeadingFilterNone
        m.pausesLocationUpdatesAutomatically =
            load.pausesAutomatically
        m.allowsBackgroundLocationUpdates = false
        manager = m
        return m
    }

    private func currentLoadParams() -> RoadAhead.LoadParams {
        RoadAhead.loadParams(
            thermal: ProcessInfo.processInfo.thermalState,
            lowPower: ProcessInfo.processInfo
                .isLowPowerModeEnabled)
    }

    /// 熱/低電量變化時套用降載（第18項）。計時器每秒
    /// 輪詢（critical 停定位後無回呼，靠計時器偵測
    /// 恢復）；參數未變即 no-op，不重設 manager。
    /// critical：停定位/羅盤、縮回 6m 明示（查詢由
    /// maybeQuery 的 suspended 閘門擋下，在途查詢
    /// 背景 parse 有界、不取消）；恢復：重啟定位，
    /// 等新 fix 進來才 recompute，不拿停更前舊值復活。
    private func refreshLoadParams() {
        let load = currentLoadParams()
        guard load != appliedLoad else { return }
        let wasSuspended = appliedLoad?.suspended ?? false
        appliedLoad = load
        guard let manager else { return }
        manager.desiredAccuracy = load.desiredAccuracyM
        manager.pausesLocationUpdatesAutomatically =
            load.pausesAutomatically
        guard running else { return }
        if load.suspended {
            manager.stopUpdatingLocation()
            manager.stopUpdatingHeading()
            resetHysteresisState()
            emit(status: "waiting",
                 text: "前方車路：裝置過熱，道路層已暫停並縮回 6 公尺",
                 waitingReason: .loadShed)
        } else if wasSuspended {
            // 停更期間的定位/朝向已過期，清掉等新回呼，
            // 不讓恢復瞬間拿舊投影冒充即時；遲滯閂一併
            // 重置，恢復後新輸入須重進進入門檻。
            resetHysteresisState()
            lastLoc = nil; lastLocAt = -1e9; lastLocContAt = -1e9
            headingDeg = nil; headingAccuracyDeg = nil
            headingMagnetic = false
            headingAt = -1e9; headingContAt = -1e9
            courseState = RoadAhead.CourseState()
            if manager.authorizationStatus == .authorizedWhenInUse
                || manager.authorizationStatus
                    == .authorizedAlways {
                manager.startUpdatingLocation()
                if CLLocationManager.headingAvailable() {
                    manager.startUpdatingHeading()
                }
            }
            emit(status: "waiting",
                 text: "前方車路：溫度恢復，定位中…",
                 waitingReason: .locating)
        }
    }
    func start() {
        guard !running else { return }
        running = true; generation += 1
        failureAt = nil; pendingState = nil
        callbackMailbox.clear()
        resetHysteresisState()
        // 隔>1h 重開不背舊 streak/備援偏好（連續時鐘
        // 計，睡眠也算）；快速開關切換不衰減。
        applyPenaltyDecay()
        startPathMonitor()
        let m = ensureManager()
        refreshLoadParams()
        // critical 降載中不啟動定位（第18項），計時器
        // 偵測溫度恢復後由 refreshLoadParams 重啟。
        if appliedLoad?.suspended != true,
           m.authorizationStatus == .authorizedWhenInUse
            || m.authorizationStatus == .authorizedAlways {
            m.startUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                m.startUpdatingHeading()
            }
        }
        emit(status: "waiting",
             text: appliedLoad?.suspended == true
                ? "前方車路：裝置過熱，道路層已暫停並縮回 6 公尺"
                : "前方車路：定位中…",
             waitingReason: appliedLoad?.suspended == true
                ? .loadShed : .locating)
        // 過期計時器：靜止/GPS斷訊/羅盤停更/背景PiP時
        // 道路層過期縮回6m，不凍結冒充即時。
        expiryTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.running else { return }
                // 熱/低電量輪詢（第18項）：critical 停
                // 定位後無回呼，靠此偵測恢復並重啟。
                self.refreshLoadParams()
                self.flushPending()
                // 到期主動重試：快取 TTL 到期或失敗退避結束時，
                // 即使靜止沒有新定位回呼也由計時器發起重查，
                // 不等下一次定位更新。定位年齡>15s 不拿舊座標
                // 查（queryLocMaxAgeS，吃最小間隔預算擋新定位）；
                // 查回的幾何仍受定位新鮮度與空間有效半徑把關，
                // 不會拿舊位置的結果冒充即時。
                if let loc = self.lastLoc {
                    self.maybeQuery(
                        loc, locAgeS: self.now - self.lastLocAt)
                }
                self.recompute()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        expiryTimer = t
    }
    func stop() {
        guard running else {
            state = .off; onState?(state); return
        }
        running = false; generation += 1
        expiryTimer?.invalidate(); expiryTimer = nil
        trailingRecompute?.cancel(); trailingRecompute = nil
        lastRecomputeAt = -1e9
        pendingState = nil; failureAt = nil
        transport.cancel(); task = nil
        pathMonitor?.cancel(); pathMonitor = nil
        lastSuccessAt = -1e9
        // 退避/熔斷/最小間隔/當前站不因關閉而重置：
        // 開關來回切不得繞過 429 退避或熔斷冷卻。
        // 但懲罰有時間衰減：距上次嘗試>1h（連續時鐘，
        // 睡眠也計）下次 start/maybeQuery 重置 streak
        // 並回主站，不跨 session 無限懲罰；per-endpoint
        // Retry-After deadline 不衰減。這裡只保留時間
        // 與計數，不留座標/快取（下方清）。
        queryStatus = netNow < backoffUntil
            ? "circuitOpen retryIn=\(Int((backoffUntil - netNow).rounded(.up)))s"
            : "idle"
        manager?.stopUpdatingLocation()
        manager?.stopUpdatingHeading()
        ways = []; queryCenter = nil; lastLoc = nil
        cacheIncomplete = false
        queryCenterShiftM = 0; spatialValidLatched = false
        moveCandidateFirstFixAt = nil; moveCandidateCoord = nil
        lastLocAt = -1e9; lastLocContAt = -1e9
        headingDeg = nil
        headingAccuracyDeg = nil; headingAt = -1e9
        headingContAt = -1e9
        headingMagnetic = false
        callbackMailbox.clear()
        resetHysteresisState()
        state = .off; onState?(state)
    }

    nonisolated func locationManager(
        _ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let loc = locs.last else { return }
        // 回呼當下擷取牆鐘/uptime/連續時鐘錨點：age 與
        // 錨點都以回呼時刻為準，drain 排隊延遲不替
        // fix 續命；快取舊 fix 剛送達也不冒充即時。
        let callbackWall = Date()
        let callbackUptime =
            ProcessInfo.processInfo.systemUptime
        let callbackCont = RoadAhead.continuousNow()
        let age = callbackWall.timeIntervalSince(loc.timestamp)
        let valid = loc.horizontalAccuracy.isFinite
            && loc.horizontalAccuracy >= 0
            && CLLocationCoordinate2DIsValid(loc.coordinate)
            && age >= -RoadAhead.Parameters.sampleFutureSkewS
            && age <= RoadAhead.Parameters.locExpiryS
        let payload = RoadAheadCallbackMailbox
            .LocationPayload(
                loc: loc, age: age, valid: valid,
                callbackUptime: callbackUptime,
                callbackCont: callbackCont,
                callbackWall:
                    callbackWall.timeIntervalSince1970)
        if callbackMailbox.offerLocation(payload) {
            scheduleCallbackDrain()
        }
    }
    nonisolated func locationManager(
        _ m: CLLocationManager, didUpdateHeading h: CLHeading) {
        // 真北優先；只有磁北時未校磁偏，灌入不確定度
        // （見 magneticDeclinationUncertaintyDeg），不得
        // 當真北進精確門檻，文案依來源分流磁北。
        let isTrue = h.trueHeading >= 0
        let deg = isTrue ? h.trueHeading : h.magneticHeading
        let acc = h.headingAccuracy
            + (isTrue ? 0
               : RoadAhead.Parameters
                   .magneticDeclinationUncertaintyDeg)
        let callbackWall = Date()
        let callbackUptime =
            ProcessInfo.processInfo.systemUptime
        let callbackCont = RoadAhead.continuousNow()
        let age = callbackWall.timeIntervalSince(h.timestamp)
        let valid = deg.isFinite && deg >= 0 && deg < 360
            && h.headingAccuracy.isFinite
            && h.headingAccuracy >= 0
            && age >= -RoadAhead.Parameters.sampleFutureSkewS
            && age <= RoadAhead.Parameters.headingExpiryS
        let payload = RoadAheadCallbackMailbox
            .HeadingPayload(
                deg: deg, accuracy: acc,
                source: isTrue ? .compassTrue
                               : .compassMagnetic,
                valid: valid,
                stamp: h.timestamp.timeIntervalSince1970,
                age: age, callbackUptime: callbackUptime,
                callbackCont: callbackCont,
                callbackWall:
                    callbackWall.timeIntervalSince1970)
        if callbackMailbox.offerHeading(payload) {
            scheduleCallbackDrain()
        }
    }
    nonisolated func locationManager(
        _ m: CLLocationManager, didFailWithError error: Error) {
        let payload = RoadAheadCallbackMailbox.FailurePayload(
            callbackUptime:
                ProcessInfo.processInfo.systemUptime)
        if callbackMailbox.offerFailure(payload) {
            scheduleCallbackDrain()
        }
    }
    nonisolated func locationManagerDidChangeAuthorization(
        _ m: CLLocationManager) {
        let payload = RoadAheadCallbackMailbox
            .AuthorizationPayload(
                status: m.authorizationStatus,
                callbackUptime:
                    ProcessInfo.processInfo.systemUptime)
        if callbackMailbox.offerAuthorization(payload) {
            scheduleCallbackDrain()
        }
    }
    /// 合併排程：信箱已有未排空 payload 時回呼只換
    /// 最新一筆、不再 spawn Task；drain 依到達序號
    /// 跨類排空，整批只 recompute 一次。
    nonisolated private func scheduleCallbackDrain() {
        Task { @MainActor [weak self] in
            self?.drainCallbacks()
        }
    }
    private func drainCallbacks() {
        let actions = callbackMailbox.take()
        guard running else { return }
        var needsRecompute = false
        // 無效輸入/失敗的降級不得被 recompute 節流延遲：
        // 舊延伸投影不可多活一個節流間隔，整批 force。
        var needsForce = false
        for action in actions {
            switch action {
            case .location(let payload):
                let processed = applyLocation(payload)
                needsRecompute = processed || needsRecompute
                if processed && !payload.valid {
                    needsForce = true
                }
            case .heading(let payload):
                let processed = applyHeading(payload)
                needsRecompute = processed || needsRecompute
                if processed && !payload.valid {
                    needsForce = true
                }
            case .failure(let payload):
                applyFailure(payload)
                needsRecompute = true
                needsForce = true
            case .authorization(let payload):
                applyAuthorization(payload)
            }
        }
        if needsRecompute { recompute(force: needsForce) }
    }
    /// 回 true 表示須 recompute；亂序/未來樣本被水位
    /// 忽略時不動舊值、不重算。
    private func applyLocation(
        _ payload: RoadAheadCallbackMailbox
            .LocationPayload) -> Bool {
        let step = RoadAhead.watermarkStep(
            previous: locWatermark,
            sampleTimestamp:
                payload.loc.timestamp.timeIntervalSince1970,
            sampleAccuracy: payload.valid
                ? payload.loc.horizontalAccuracy : .infinity,
            callbackUptime: payload.callbackUptime,
            callbackWall: payload.callbackWall,
            expiryS: RoadAhead.Parameters.locExpiryS)
        locWatermark = step.watermark
        guard step.decision == .process else { return false }
        guard payload.valid else {
            // 無效/過期 fix：清舊值不沿用，水位已留，
            // 更舊的有效 fix 不得復活；遲滯閂一致重置
            // （含 courseState），下一筆有效輸入須重進
            // 進入門檻，不得借退出帶復活。drain 端對
            // 無效輸入 force recompute 即時降級。
            lastLoc = nil; lastLocAt = -1e9
            lastLocContAt = -1e9
            resetHysteresisState()
            return true
        }
        lastLoc = payload.loc
        // 錨點=回呼時刻−age（fix 時刻），不用 drain
        // 執行時刻；uptime/連續時鐘成對，睡眠後年齡
        // 不被 uptime 停走低估，排隊延遲也不續命。
        lastLocAt = payload.callbackUptime
            - max(payload.age, 0)
        lastLocContAt = payload.callbackCont
            - max(payload.age, 0)
        maybeQuery(payload.loc,
                   locAgeS: max(now - lastLocAt,
                                netNow - lastLocContAt))
        return true
    }
    private func applyHeading(
        _ payload: RoadAheadCallbackMailbox
            .HeadingPayload) -> Bool {
        let step = RoadAhead.watermarkStep(
            previous: headingWatermark,
            sampleTimestamp: payload.stamp,
            sampleAccuracy: payload.valid
                ? payload.accuracy : .infinity,
            callbackUptime: payload.callbackUptime,
            callbackWall: payload.callbackWall,
            expiryS: RoadAhead.Parameters.headingExpiryS)
        headingWatermark = step.watermark
        guard step.decision == .process else { return false }
        guard payload.valid else {
            // 無效/過期羅盤：清舊朝向不沿用，水位已留，
            // 更舊的有效羅盤不得復活。
            headingDeg = nil; headingAccuracyDeg = nil
            headingMagnetic = false
            headingAt = -1e9; headingContAt = -1e9
            return true
        }
        // 羅盤精度與來源一併記錄（磁北文案分流）；
        // 轉身即時重投影不重查。錨點=回呼時刻−age，
        // 不用 drain 執行時刻續命。
        headingDeg = payload.deg
        headingAccuracyDeg = payload.accuracy
        headingMagnetic = payload.source == .compassMagnetic
        headingAt = payload.callbackUptime
            - max(payload.age, 0)
        headingContAt = payload.callbackCont
            - max(payload.age, 0)
        return true
    }
    private func applyFailure(
        _ payload: RoadAheadCallbackMailbox.FailurePayload) {
        // 定位/羅盤失敗：清舊值（水位保留），過期計時器
        // 不得把失敗前的定位/朝向復活成道路層。
        lastLoc = nil; lastLocAt = -1e9
        lastLocContAt = -1e9
        headingDeg = nil; headingAccuracyDeg = nil
        headingMagnetic = false
        headingAt = -1e9; headingContAt = -1e9
        queryStatus = "locationError"
        latchFailure(
            status: "poorGPS",
            text: "前方車路：定位失敗，道路層已縮回 6 公尺",
            at: payload.callbackUptime)
    }
    private func applyAuthorization(
        _ payload: RoadAheadCallbackMailbox
            .AuthorizationPayload) {
        let s = payload.status
        if s == .authorizedWhenInUse || s == .authorizedAlways {
            // 重新授權不直接解閂：等授權後的新定位
            // （lastLocAt > failureAt）才解，舊輸入不復活。
            // critical 降載中不啟動（第18項），恢復時
            // refreshLoadParams 會重啟。
            refreshLoadParams()
            guard appliedLoad?.suspended != true else { return }
            manager?.startUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                manager?.startUpdatingHeading()
            }
        } else if s == .denied || s == .restricted {
            latchFailure(status: "error",
                         text: "前方車路：定位未授權",
                         at: payload.callbackUptime)
        }
    }

    private func maybeQuery(_ loc: CLLocation,
                            locAgeS: TimeInterval = 0) {
        // 失敗閂未解（無失敗後的新定位）不查：計時器拿
        // 失敗前座標重查等於把失敗狀態復活。
        if let failureAt, lastLocAt <= failureAt { return }
        // 懲罰衰減（>1h 未嘗試重置 streak/回主站）：
        // 執行中長時間無定位後恢復也不背舊懲罰。
        applyPenaltyDecay()
        // 熱/低電量降載（第18項）：critical 不查詢
        // （網路＋parse 熱成本），其餘依降載表拉長
        // 最小查詢間隔；快取沿用至 TTL 到期縮回 6m。
        let wasSuspended = appliedLoad?.suspended ?? false
        refreshLoadParams()
        let load = appliedLoad ?? currentLoadParams()
        // 剛從 critical 恢復：手上 loc 是停更前座標，
        // 不拿它查詢，等新 fix 進來。
        guard !load.suspended, !wasSuspended else { return }
        let acc = loc.horizontalAccuracy
        // 退避/最小間隔/定位年齡全以連續時鐘計：睡眠
        // 後 uptime 年齡停走，舊座標不得拿來查詢。
        let t = netNow
        // 查詢排程（queryScheduleDecision）：精度門檻隨
        // 降載放寬、定位年齡≤15s、退避/在途閘門、移動
        // 觸發/預測空間失效到期、間隔依速度封頂＋空間
        // 失效繞過至下限、靜止跳點確認＋冷卻。快取未逾
        // 統一 TTL 且未達觸發才不查，TTL 到期（靜止也
        // 一樣）即重查，顯示與重查同期限無死區。
        let movedM: Double? = queryCenter.map { center in
            loc.distance(from: CLLocation(
                latitude: center.latitude,
                longitude: center.longitude))
        }
        // 徑向速度：移動方向與「中心→使用者」方向的
        // 夾角餘弦×速度；朝中心走（prefetch 前段）為負，
        // 預測觸發不誤早查。方向未知以速度全額保守計。
        let courseValid = loc.course.isFinite
            && loc.course >= 0 && loc.course < 360
            && loc.courseAccuracy.isFinite
            && loc.courseAccuracy >= 0
            && loc.courseAccuracy
                <= RoadAhead.Parameters.courseMaxAccuracyDeg
        let headingFresh = now - headingAt
                <= RoadAhead.Parameters.headingExpiryS
            && t - headingContAt
                <= RoadAhead.Parameters.headingExpiryS
        let directionDeg: Double? = courseValid ? loc.course
            : (headingFresh ? headingDeg : nil)
        var radialSpeedMps: Double? = nil
        if let center = queryCenter, let movedM, movedM > 0.01,
           let directionDeg,
           let speed = RoadAhead.trustedSpeedMps(
               speedMps: loc.speed,
               speedAccuracyMps: loc.speedAccuracy) {
            let e = (loc.coordinate.longitude - center.longitude)
                * 111320 * cos(center.latitude * .pi / 180)
            let n = (loc.coordinate.latitude - center.latitude)
                * 110540
            let bearingDeg = atan2(e, n) * 180 / .pi
            radialSpeedMps = speed
                * cos((directionDeg - bearingDeg) * .pi / 180)
        }
        // 跳點確認追蹤：達觸發但未確認移動者記首次 fix，
        // 後續新 fix 持續3s 才確認；位置再跳開（離候選
        // 座標>max(10,誤差)）重置，計時器同 fix 不確認。
        let stationary = RoadAhead.isStationary(
            speedMps: loc.speed,
            speedAccuracyMps: loc.speedAccuracy)
        let moving = RoadAhead.isMovingConfirmed(
            speedMps: loc.speed,
            speedAccuracyMps: loc.speedAccuracy)
        let trigger = RoadAhead.effectiveMoveTriggerM(
            accuracyM: acc, stationary: stationary)
        let cacheFresh = movedM != nil
            && t - lastSuccessAt
                <= RoadAhead.Parameters.cacheTTLS
        if cacheFresh, let movedM, movedM >= trigger, !moving {
            let jumpedAway = moveCandidateCoord.map {
                loc.distance(from: CLLocation(
                    latitude: $0.latitude,
                    longitude: $0.longitude))
                    > max(10, acc)
            } ?? true
            if moveCandidateFirstFixAt == nil || jumpedAway {
                moveCandidateFirstFixAt = lastLocContAt
                moveCandidateCoord = loc.coordinate
            }
        } else {
            moveCandidateFirstFixAt = nil
            moveCandidateCoord = nil
        }
        let candidateAgeS = moveCandidateFirstFixAt
            .map { lastLocContAt - $0 } ?? 0
        let schedule = RoadAhead.queryScheduleDecision(
            now: t, lastAttemptAt: lastAttemptAt,
            lastSuccessAt: lastSuccessAt, movedM: movedM,
            accuracyM: acc,
            queryMaxAccuracyM: load.queryMaxAccuracyM,
            locAgeS: max(locAgeS, t - lastLocContAt),
            backoffUntil: backoffUntil,
            taskRunning: task != nil,
            suspended: load.suspended,
            loadIntervalS: load.queryMinIntervalS,
            loadFloorS: load.queryIntervalFloorS,
            speedMps: loc.speed,
            speedAccuracyMps: loc.speedAccuracy,
            radialSpeedMps: radialSpeedMps,
            centerShiftM: queryCenterShiftM,
            moveCandidateAgeS: candidateAgeS,
            moveCandidateNewFix: candidateAgeS > 0)
        guard schedule.shouldQuery else { return }
        // prefetch：移動中查詢中心沿方向前移（course
        // 優先，羅盤次之且誤差≤30°），覆蓋提前佈到
        // 前方；靜止/慢行/方向不明不移。
        let shiftDirectionDeg: Double? = courseValid
            ? loc.course
            : (headingFresh
               && (headingAccuracyDeg ?? .infinity) <= 30
               ? headingDeg : nil)
        let shiftM = shiftDirectionDeg == nil ? 0
            : RoadAhead.prefetchShiftM(
                speedMps: loc.speed,
                speedAccuracyMps: loc.speedAccuracy)
        // 選站：偏好站被 per-endpoint Retry-After
        // deadline 封住就用另一站；在備援站且探測
        // 到期回主站；全封等待到期，不打回被封的站。
        guard let usedIndex = RoadAhead.chooseEndpoint(
            preferred: endpointIndex,
            blockedUntil: endpointBlockedUntil, now: t,
            nextPrimaryProbeAt: nextPrimaryProbeAt)
        else {
            queryStatus = "endpointBlocked"
            return
        }
        // 只記 attempt 時間節流；不預寫快取錨點/時間，
        // 失敗時快取維持上次成功狀態（或無快取）。
        lastAttemptAt = t
        if usedIndex == 0 {
            nextPrimaryProbeAt = t
                + RoadAhead.Parameters.primaryProbeIntervalS
        }
        let endpoint = RoadAhead.endpoints[usedIndex]
        let host = URL(string: endpoint)?.host ?? endpoint
        queryStatus = "querying \(host) shift=\(Int(shiftM.rounded()))m"
        let shiftLat = shiftDirectionDeg.map {
            shiftM * cos($0 * .pi / 180) / 110540
        } ?? 0
        let shiftLon = shiftDirectionDeg.map {
            shiftM * sin($0 * .pi / 180)
                / (111320 * cos(loc.coordinate.latitude
                                * .pi / 180))
        } ?? 0
        let lat = ((loc.coordinate.latitude + shiftLat)
            * 1e5).rounded() / 1e5
        let lon = ((loc.coordinate.longitude + shiftLon)
            * 1e5).rounded() / 1e5
        startQuery(lat: lat, lon: lon,
                   userLat: loc.coordinate.latitude,
                   userLon: loc.coordinate.longitude,
                   shiftM: shiftM,
                   endpoint: endpoint,
                   usedIndex: usedIndex, host: host,
                   gen: generation,
                   wayOnly: t < wayOnlyUntil)
    }

    /// 發起一次查詢（完整或 way-only 降級）：
    /// maybeQuery 過閘後呼叫；完整查詢被父
    /// relation 膨脹打死時，失敗分支同週期改呼叫
    /// 本函式 wayOnly 版（見 shouldDegradeToWayOnly）。
    private func startQuery(
        lat: Double, lon: Double, userLat: Double,
        userLon: Double, shiftM: Double,
        endpoint: String,
        usedIndex: Int, host: String, gen: Int,
        wayOnly: Bool) {
        // 第19項＋台灣組：relation 路面（multipolygon）
        // 一併查；帶限制標籤的父 relation 以 out body 附
        // 成員清單，parse 把限制併入成員 way。regex 不分
        // 大小寫、容忍多 token（;分隔任一 token 命中即
        // 查，accept 再把關全 token）與連字號/空白變體
        // （trunk-link、living street、area-highway key），
        // 正規化在 parse/accept 再把關。條件型 highway
        // （cycleway/path 機慢車道、track/pedestrian）以
        // 機車證據標籤過濾查詢，避免人行道灌爆回應上限。
        let roadRe = "(^|;) *(trunk[ _-]+link|trunk|"
            + "primary[ _-]+link|primary|secondary[ _-]+link|"
            + "secondary|tertiary[ _-]+link|tertiary|"
            + "unclassified|residential|living[ _-]+street|"
            + "service|road) *(;|$)"
        let slowRe = "(^|;) *(cycleway|path) *(;|$)"
        let trackPedRe = "(^|;) *(track|pedestrian) *(;|$)"
        let designatedRe = "(^|;) *designated *(;|$)"
        let yesRe = "(^|;) *yes *(;|$)"
        let highwayKeyRe = "^(highway|area[:_-]highway)$"
        // QL 收緊（parse/relation 組）：父 relation 只查
        // type=multipolygon 且帶過濾標籤者（route/bridge
        // 等不繼承限制，見 relationInheritsRestrictions，
        // 不再把長路線 relation 的全成員清單 out body
        // 撐爆 maxsize 打死整層）；multipolygon 成員 way
        // 另以 way(r.roads)(around) 輸出帶 tags+geom，
        // 補 out geom 成員無 tags 的死碼（成員自身橋面/
        // 分類標籤逐段判定才有效；巢狀 subrelation 的
        // 成員 way 不在此輸出，其 tags 仍缺席——該段只
        // 以 relation 標籤判定，限制明示於此）。
        // wayOnly 降級：只查 way 路面，不查任何 relation。
        let q = wayOnly ? """
        [out:json][timeout:5][maxsize:2097152];\
        (way(around:30,\(lat),\(lon))[~"\(highwayKeyRe)"~"\(roadRe)",i];\
        way(around:30,\(lat),\(lon))[~"\(highwayKeyRe)"~"\(slowRe)",i][~"^motor[-_ ]?cycle(:forward|:backward)?$"~"\(designatedRe)",i];\
        way(around:30,\(lat),\(lon))[~"\(highwayKeyRe)"~"\(trackPedRe)",i][~"^motor[ _-]vehicle(:forward|:backward)?$"~"\(yesRe)",i];) out geom qt;
        """ : """
        [out:json][timeout:5][maxsize:2097152];\
        (way(around:30,\(lat),\(lon))[~"\(highwayKeyRe)"~"\(roadRe)",i];\
        rel(around:30,\(lat),\(lon))[~"\(highwayKeyRe)"~"\(roadRe)",i];\
        way(around:30,\(lat),\(lon))[~"\(highwayKeyRe)"~"\(slowRe)",i][~"^motor[-_ ]?cycle(:forward|:backward)?$"~"\(designatedRe)",i];\
        rel(around:30,\(lat),\(lon))[~"\(highwayKeyRe)"~"\(slowRe)",i][~"^motor[-_ ]?cycle(:forward|:backward)?$"~"\(designatedRe)",i];\
        way(around:30,\(lat),\(lon))[~"\(highwayKeyRe)"~"\(trackPedRe)",i][~"^motor[ _-]vehicle(:forward|:backward)?$"~"\(yesRe)",i];\
        rel(around:30,\(lat),\(lon))[~"\(highwayKeyRe)"~"\(trackPedRe)",i][~"^motor[ _-]vehicle(:forward|:backward)?$"~"\(yesRe)",i];)->.roads;\
        rel(bw.roads)["type"~"^ *multipolygon *$",i][~"^(access|vehicle|motor[ _-]vehicle|motor[-_ ]?cycle|bridge|tunnel|covered|indoor|location|layer|level|motorroad|expressway|service|amenity|man_made|disused|abandoned|razed|demolished|destroyed|removed)(:.*)?$"~".",i] out body qt;\
        .roads out geom qt;\
        way(r.roads)(around:30,\(lat),\(lon)) out geom qt;
        """
        var req = URLRequest(
            url: URL(string: endpoint)!,
            cachePolicy:
                .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval:
                RoadAhead.Parameters.requestTimeoutS)
        req.httpMethod = "POST"
        req.httpShouldHandleCookies = false
        req.setValue("application/x-www-form-urlencoded",
                     forHTTPHeaderField: "Content-Type")
        req.setValue("application/json",
                     forHTTPHeaderField: "Accept")
        // UA 版號隨殼版（CFBundleShortVersionString），
        // 不手寫過期版號。
        req.setValue(RoadAhead.userAgent(
            bundleVersion: Bundle.main.object(
                forInfoDictionaryKey:
                    "CFBundleShortVersionString") as? String),
                     forHTTPHeaderField: "User-Agent")
        req.httpBody = ("data=" + (q.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? ""))
            .data(using: .utf8)
        let center = CLLocationCoordinate2D(latitude: lat,
                                            longitude: lon)
        // 使用者相對查詢中心 ENU：parse 截斷排序依
        // 使用者距離，不依查詢中心（快取期間使用者
        // 可離中心 20m，近使用者幾何不得被截掉）。
        let userENU = RoadAhead.ENU(
            e: (userLon - lon) * 111320
                * cos(lat * .pi / 180),
            n: (userLat - lat) * 110540)
        // 自建 session＋delegate（OverpassTransport）：
        // 總期限、串流2MiB 上限、同 host 重導向、無
        // cookie/快取，皆在 transport 把關；completion
        // 在 delegate 背景佇列呼叫，parse 在該佇列做
        // （第18項），只把封頂後 ParsedResponse
        // （Sendable）帶回主執行緒套用。
        task = transport.start(request: req) { [weak self] result in
            let parsed: RoadAhead.ParsedResponse? =
                result.code == 200
                ? result.data.flatMap {
                    Self.parse($0, center: center, user: userENU)
                }
                : nil
            Task { @MainActor [weak self] in
                guard let self, self.running,
                      self.generation == gen else { return }
                self.task = nil
                guard result.code == 200, let parsed
                else {
                    // 父 relation 膨脹打死完整查詢：同站
                    // 立即改查 way-only 降級（不經退避，
                    // 是同一查詢週期的縮小重試；429/離線
                    // 不降級，見 shouldDegradeToWayOnly），
                    // 並上冷卻，後續週期直接 way-only，
                    // 到期才探測完整查詢。降級再失敗才走
                    // 原失敗處理（streak 只計一次）。
                    if RoadAhead.shouldDegradeToWayOnly(
                        code: result.code,
                        parseFailed: result.code == 200,
                        alreadyWayOnly: wayOnly,
                        urlErrorCode: result.urlErrorCode),
                       self.appliedLoad?.suspended != true {
                        self.wayOnlyUntil = self.netNow
                            + RoadAhead.Parameters
                                .degradedWayOnlyCooldownS
                        self.lastAttemptAt = self.netNow
                        self.queryStatus =
                            "degraded wayOnly retry \(host)"
                        self.startQuery(
                            lat: lat, lon: lon,
                            userLat: userLat,
                            userLon: userLon,
                            shiftM: shiftM,
                            endpoint: endpoint,
                            usedIndex: usedIndex, host: host,
                            gen: gen, wayOnly: true)
                        return
                    }
                    self.handleQueryFailure(
                        code: result.code,
                        retryAfterS: result.retryAfterS,
                        urlErrorCode: result.urlErrorCode,
                        usedIndex: usedIndex, host: host,
                        note: result.note)
                    return
                }
                // 資料新鮮度：osm3s 時間戳過舊視該站
                // 複寫落後，整筆視失敗（輪替＋退避，
                // 不寫快取、不黏住）；未知可用但不黏
                // 備援站，盡快回主站探測。
                let freshness = RoadAhead.dataFreshness(
                    osmBase: parsed.osmBaseTimestamp,
                    now: Date())
                if freshness == .stale {
                    self.handleQueryFailure(
                        code: 200, retryAfterS: nil,
                        urlErrorCode: nil,
                        usedIndex: usedIndex, host: host,
                        note: "staleData")
                    return
                }
                self.failStreak = 0
                self.lastFailureWasOffline = false
                self.endpointIndex = usedIndex
                if freshness == .unknown, usedIndex != 0 {
                    self.nextPrimaryProbeAt = min(
                        self.nextPrimaryProbeAt,
                        self.netNow
                            + RoadAhead.Parameters.cacheTTLS)
                }
                self.queryStatus =
                    "ok ways=\(parsed.ways.count) \(host) widthSrc="
                    + RoadAhead.widthSourceSummary(
                        ways: parsed.ways)
                    + (wayOnly ? " degraded=wayOnly" : "")
                    + (parsed.incomplete
                       ? " incomplete=1" : "")
                    + (freshness == .unknown
                       ? " dataAge=unknown" : "")
                // 換幾何重置路段遲滯：查詢中心或幾何集合
                // 改變時，舊幾何的車路閂/hold/角度狀態不
                // 得帶進新幾何（新幾何最近邊在退出帶內也
                // 須重進 9.5m）；同中心同幾何重查不重置，
                // 靜止邊界不因 TTL 重查閃爍。精度/course
                // 為輸入側遲滯，與幾何無關，不在此清。
                let geometryChanged =
                    self.queryCenter == nil
                    || center.latitude
                        != self.queryCenter!.latitude
                    || center.longitude
                        != self.queryCenter!.longitude
                    || Set(parsed.ways) != Set(self.ways)
                self.lastSuccessAt = self.netNow
                self.ways = parsed.ways
                self.cacheIncomplete = parsed.incomplete
                self.queryCenter = center
                self.queryCenterShiftM = shiftM
                if geometryChanged {
                    self.resetRoadLatch(clearAngleModes: true)
                }
                self.moveCandidateFirstFixAt = nil
                self.moveCandidateCoord = nil
                // 新中心直接入空間閂（距離≤20m 有效），
                // 不受失效後18m恢復門檻拖累新資料。
                self.spatialValidLatched = self.lastLoc.map {
                    $0.distance(from: CLLocation(
                        latitude: center.latitude,
                        longitude: center.longitude))
                        <= RoadAhead.Parameters.cacheValidRadiusM
                } ?? false
                self.recompute(force: true)
            }
        }
    }

    /// 查詢失敗統一處理：離線不輪替、不累積熔斷，
    /// 短退避＋路徑恢復探測；其餘（4xx/5xx/3xx/
    /// 200內容不可用/非離線傳輸）輪替＋streak＋
    /// 全域退避，Retry-After 另封該站 per-endpoint
    /// deadline（原值不夾300s）。失敗不寫快取：
    /// 舊成功資料沿用至 TTL/空間半徑到期，逾限
    /// recompute 縮回6m 判 waiting（不假裝 noRoad）。
    private func handleQueryFailure(
        code: Int, retryAfterS: Double?,
        urlErrorCode: Int?, usedIndex: Int,
        host: String, note: String?) {
        let kind = RoadAhead.failureKind(
            code: code, urlErrorCode: urlErrorCode)
        let t = netNow
        if kind == .offline {
            lastFailureWasOffline = true
            backoffUntil = t
                + RoadAhead.Parameters.offlineRetryS
            queryStatus = "offline retryIn=\(Int(RoadAhead.Parameters.offlineRetryS))s \(host)"
            recompute(force: true)
            return
        }
        lastFailureWasOffline = false
        if RoadAhead.countsTowardCircuit(kind: kind) {
            failStreak += 1
        }
        let wait = RoadAhead.failureWaitS(
            code: code, retryAfterS: retryAfterS,
            streak: failStreak,
            jitter01: Double.random(in: 0...1))
        // per-endpoint deadline：Retry-After 原值封
        // 該站（429 沒給也至少封60s），全域退避
        // 結束後選站仍跳過被封站，不打回原站。
        if let retryAfterS {
            endpointBlockedUntil[usedIndex] = max(
                endpointBlockedUntil[usedIndex],
                t + retryAfterS)
        } else if code == 429 {
            endpointBlockedUntil[usedIndex] = max(
                endpointBlockedUntil[usedIndex], t + 60)
        }
        if RoadAhead.shouldRotateEndpoint(kind: kind) {
            endpointIndex = (usedIndex + 1)
                % RoadAhead.endpoints.count
        }
        let nextHost = URL(string: RoadAhead.endpoints[
            endpointIndex])?.host ?? ""
        let label = note.map { "error\(code):\($0)" }
            ?? "error\(code)"
        queryStatus = failStreak
            >= RoadAhead.Parameters.circuitOpenStreak
            ? "circuitOpen \(label) retryIn=\(Int(wait.rounded(.up)))s next=\(nextHost)"
            : "\(label) retryIn=\(Int(wait.rounded(.up)))s next=\(nextHost)"
        backoffUntil = t + wait
        recompute(force: true)
    }

    /// 背景 parse（第18項）：nonisolated，只在 URLSession
    /// completion 佇列呼叫，不佔 MainActor。輸入全有界：
    /// 回應位元組/elements/ways/每way點數/總點數封頂
    /// （Parameters），長 way 只留 keepRadiusM 內幾何
    /// 加進出邊界鄰點，進出半徑切子路徑不拼接（假段
    /// 不穿使用者；跨越段兩端都在半徑外時自成子路徑），
    /// 超每way上限均勻抽稀；截斷前依離使用者（user，
    /// 相對查詢中心 ENU）最近距離排序，近的大 way
    /// 截窗保留、不跳過改留遠的小 way。封頂前放大
    /// 迴圈另有界：members 總掃描量/單 way 原始點/
    /// 全程幾何點預算，父 relation 只併本地 way 交集，
    /// tags 正規化走本函式內快取、同一 tags 只算一次。
    nonisolated private static func parse(
        _ data: Data, center: CLLocationCoordinate2D,
        user: RoadAhead.ENU)
        -> RoadAhead.ParsedResponse? {
        let p = RoadAhead.Parameters.self
        guard data.count <= p.maxResponseBytes,
              let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              obj["remark"] == nil,
              let elements = obj["elements"] as? [[String: Any]]
        else { return nil }
        // 資料庫時間戳（新鮮度判定在 service）：缺失/
        // 不可解析回 nil，判 unknown 不判失敗。
        let osmBaseTimestamp = RoadAhead.parseOSMBaseTimestamp(
            (obj["osm3s"] as? [String: Any])?[
                "timestamp_osm_base"] as? String)
        let cosLat = cos(center.latitude * .pi / 180)
        // 幾何點預算：單 way 原始點先 stride 抽到
        // maxRawPointsPerWay，全程再受 maxGeometryPoints
        // 總量把關，2MiB 內的海量點列不在封頂前放大。
        var geometryBudget = p.maxGeometryPoints
        // 截斷/預算超支丟掉可用幾何或限制即標不完整：
        // 查無路降 waiting，不拿截斷結果假判 noRoad。
        var incomplete = false
        func enuOf(_ geom: [[String: Any]]) -> [RoadAhead.ENU] {
            guard geometryBudget > 0, !geom.isEmpty else {
                if !geom.isEmpty { incomplete = true }
                return []
            }
            let cap = min(p.maxRawPointsPerWay, geometryBudget)
            if cap < min(geom.count, p.maxRawPointsPerWay) {
                incomplete = true
            }
            let sampled: [[String: Any]]
            if geom.count > cap {
                let step = Double(geom.count - 1)
                    / Double(max(cap - 1, 1))
                sampled = (0..<cap).map {
                    geom[Int((Double($0) * step).rounded())]
                }
            } else {
                sampled = geom
            }
            geometryBudget -= sampled.count
            return sampled.compactMap {
                guard let la = $0["lat"] as? Double,
                      let lo = $0["lon"] as? Double,
                      la.isFinite, lo.isFinite,
                      abs(la) <= 90, abs(lo) <= 180
                else { return nil }
                return RoadAhead.ENU(
                    e: (lo - center.longitude) * 111320 * cosLat,
                    n: (la - center.latitude) * 110540)
            }
        }
        // 正規化快取（本 parse 內）：relation tags 被逐
        // member merge/accept/width 重用，只正規化一次。
        var normCache: [[String: String]: [String: String]] = [:]
        func cachedNormalized(
            _ tags: [String: String]) -> [String: String] {
            if let hit = normCache[tags] { return hit }
            let out = RoadAhead.normalizedTags(tags)
            if normCache.count < 1_024 { normCache[tags] = out }
            return out
        }
        func tagsOf(_ el: [String: Any]) -> [String: String] {
            el["tags"] as? [String: String] ?? [:]
        }
        func idOf(_ el: [String: Any]) -> Int64 {
            (el["id"] as? NSNumber)?.int64Value ?? 0
        }
        // 同一元素可能被多段輸出重複（multipolygon 路面
        // relation 又是父 relation：out body 版成員無
        // 幾何、out geom 版成員有幾何無 tags；成員 way
        // 又被 way(r.roads) 重複輸出）：以 type+id 去重
        // 合併，優先保留幾何版，tags/members 取聯集
        // （衝突以 ";" 合併限制優先），不再先到先得把
        // 無幾何版留下、路面環永遠拼不出來。
        func memberKey(_ m: [String: Any]) -> String {
            (m["type"] as? String ?? "") + ":"
                + String((m["ref"] as? NSNumber)?.int64Value ?? 0)
                + ":" + (m["role"] as? String ?? "")
        }
        func geometryScore(_ el: [String: Any]) -> Int {
            if el["geometry"] != nil { return 2 }
            if let members = el["members"]
                as? [[String: Any]] {
                return members.contains {
                    $0["geometry"] != nil
                } ? 2 : 1
            }
            return 0
        }
        func mergedElement(_ a: [String: Any],
                           _ b: [String: Any])
            -> [String: Any] {
            let bWins = geometryScore(b) > geometryScore(a)
            var out = bWins ? b : a
            let other = bWins ? a : b
            var tags = tagsOf(out)
            for (k, v) in tagsOf(other) {
                if let old = tags[k], old != v {
                    tags[k] = old + ";" + v
                } else if tags[k] == nil {
                    tags[k] = v
                }
            }
            if !tags.isEmpty { out["tags"] = tags }
            if out["geometry"] == nil,
               let geom = other["geometry"] {
                out["geometry"] = geom
            }
            if let otherMembers = other["members"]
                as? [[String: Any]] {
                var members = out["members"]
                    as? [[String: Any]] ?? []
                var indexByKey: [String: Int] = [:]
                for (idx, m) in members.enumerated() {
                    indexByKey[memberKey(m)] = idx
                }
                var scanned = 0
                for m in otherMembers {
                    scanned += 1
                    if scanned > p.maxRelationMembers {
                        incomplete = true
                        break
                    }
                    let key = memberKey(m)
                    if let idx = indexByKey[key] {
                        if members[idx]["geometry"] == nil,
                           m["geometry"] != nil {
                            var merged = m
                            if merged["tags"] == nil,
                               let t = members[idx]["tags"] {
                                merged["tags"] = t
                            }
                            members[idx] = merged
                        } else if members[idx]["tags"] == nil,
                                  let t = m["tags"] {
                            members[idx]["tags"] = t
                        }
                    } else {
                        indexByKey[key] = members.count
                        members.append(m)
                    }
                }
                out["members"] = members
            }
            return out
        }
        // 元素到使用者最近距離平方（截斷排序用，掃原始
        // 幾何點不耗 geometryBudget；總點數受 2MiB
        // 回應上限約束，背景佇列掃描有界）。
        func geometryMinDistSq(_ geom: [[String: Any]])
            -> Double {
            var best = Double.infinity
            var prev: RoadAhead.ENU?
            for pt in geom {
                guard let la = pt["lat"] as? Double,
                      let lo = pt["lon"] as? Double,
                      la.isFinite, lo.isFinite,
                      abs(la) <= 90, abs(lo) <= 180
                else { continue }
                let cur = RoadAhead.ENU(
                    e: (lo - center.longitude) * 111320 * cosLat,
                    n: (la - center.latitude) * 110540)
                if let prev {
                    let dx = cur.e - prev.e
                    let dy = cur.n - prev.n
                    let lenSq = dx * dx + dy * dy
                    let t = lenSq > 0
                        ? min(max(((user.e - prev.e) * dx
                                       + (user.n - prev.n) * dy)
                                      / lenSq, 0), 1) : 0
                    let cx = prev.e + t * dx - user.e
                    let cy = prev.n + t * dy - user.n
                    best = min(best, cx * cx + cy * cy)
                } else {
                    let dx = cur.e - user.e
                    let dy = cur.n - user.n
                    best = min(best, dx * dx + dy * dy)
                }
                prev = cur
            }
            return best
        }
        func elementMinDistSq(_ el: [String: Any]) -> Double {
            if let geom = el["geometry"]
                as? [[String: Any]] {
                return geometryMinDistSq(geom)
            }
            guard let members = el["members"]
                as? [[String: Any]] else { return .infinity }
            var best = Double.infinity
            for m in members {
                if let geom = m["geometry"]
                    as? [[String: Any]] {
                    best = min(best, geometryMinDistSq(geom))
                }
            }
            return best
        }
        var deduped: [String: [String: Any]] = [:]
        var dedupOrder: [String] = []
        for el in elements {
            guard let type = el["type"] as? String,
                  type == "way" || type == "relation"
            else { continue }
            let key = type + ":" + String(idOf(el))
            if let existing = deduped[key] {
                deduped[key] = mergedElement(existing, el)
            } else {
                deduped[key] = el
                dedupOrder.append(key)
            }
        }
        // way/relation 分開額度、先依距離排序再截斷：
        // relation 不吃 way 的 maxElements 額度，截斷
        // 丟掉的只可能是較遠幾何；真丟到可用幾何即標
        // incomplete（查無路降 waiting）。刻意忽略的
        // relation（非 multipolygon：不當路面、不繼承
        // 限制）丟棄不算不完整。成員 way tags 查表在
        // 截斷前建好，multipolygon 成員判定不因 way
        // 元素被截而失去 tags。
        var wayTagsById: [Int64: [String: String]] = [:]
        var wayScored: [(el: [String: Any],
                         distSq: Double)] = []
        var relationScored: [(el: [String: Any],
                              distSq: Double,
                              usable: Bool)] = []
        for key in dedupOrder {
            guard let el = deduped[key] else { continue }
            if key.hasPrefix("way:") {
                wayTagsById[idOf(el)] = tagsOf(el)
                wayScored.append((el, elementMinDistSq(el)))
            } else {
                let ntags = cachedNormalized(tagsOf(el))
                let usable = RoadAhead
                    .relationIsRoadNormalized(ntags)
                    || RoadAhead.enumTokens(ntags["type"])
                        == ["multipolygon"]
                relationScored.append(
                    (el, elementMinDistSq(el), usable))
            }
        }
        wayScored.sort { $0.distSq < $1.distSq }
        if wayScored.count > p.maxElements {
            if wayScored[p.maxElements...].contains(
                where: { $0.el["geometry"] != nil }) {
                incomplete = true
            }
            wayScored = Array(wayScored.prefix(p.maxElements))
        }
        let wayEls = wayScored.map { $0.el }
        relationScored.sort {
            ($0.usable ? 0 : 1, $0.distSq)
                < ($1.usable ? 0 : 1, $1.distSq)
        }
        if relationScored.count > p.maxRelationElements {
            if relationScored[p.maxRelationElements...]
                .contains(where: { $0.usable }) {
                incomplete = true
            }
            relationScored = Array(
                relationScored.prefix(p.maxRelationElements))
        }
        let relations = relationScored.map { $0.el }
        // 父 relation 限制標籤併入成員 way：只認
        // multipolygon 的 outer/空 role 成員
        // （relationInheritsRestrictions；route/bridge/
        // restriction 等不繼承，成員以自身標籤判定）。
        // multipolygon 路面 relation 若被拒，成員 way
        // 仍帶其限制判定，不得繞過。先交集本地 way：
        // members 可達數萬（2MiB 內），只對本地 wayEls
        // 內的 ref 做 merge；members 總掃描預算超支
        // 標 incomplete，不靜默漏限制。
        let localWayIds = Set(wayEls.map { idOf($0) })
        var memberBudget = p.maxRelationMembers
        var parentTags: [Int64: [String: String]] = [:]
        for rel in relations {
            let rtagsN = cachedNormalized(tagsOf(rel))
            guard RoadAhead.enumTokens(rtagsN["type"])
                    == ["multipolygon"],
                  let members = rel["members"]
                    as? [[String: Any]]
            else { continue }
            let extraFilter = rtagsN.filter {
                RoadAhead.isFilterOrAccessKey($0.key)
            }
            if extraFilter.isEmpty { continue }
            if members.count > memberBudget {
                incomplete = true
            }
            for m in members.prefix(memberBudget)
            where m["type"] as? String == "way" {
                guard RoadAhead
                    .relationInheritsRestrictions(
                        normalizedTags: rtagsN,
                        role: m["role"] as? String ?? "")
                else { continue }
                let mid = (m["ref"] as? NSNumber)?.int64Value ?? 0
                guard mid != 0, localWayIds.contains(mid)
                else { continue }
                parentTags[mid] = RoadAhead
                    .mergeNormalizedFilterTags(
                        base: parentTags[mid] ?? [:],
                        extra: extraFilter)
            }
            memberBudget -= min(members.count, memberBudget)
        }
        var candidates: [(way: RoadAhead.Way, minDistSq: Double)] = []
        // 段到點距離平方（排序/跨越判定共用）。
        func segDistSq(_ a: RoadAhead.ENU, _ b: RoadAhead.ENU,
                       to u: RoadAhead.ENU) -> Double {
            let dx = b.e - a.e, dy = b.n - a.n
            let lenSq = dx * dx + dy * dy
            let t = lenSq > 0
                ? min(max(((u.e - a.e) * dx + (u.n - a.n) * dy)
                              / lenSq, 0), 1) : 0
            let cx = a.e + t * dx - u.e
            let cy = a.n + t * dy - u.n
            return cx * cx + cy * cy
        }
        func strideSample(_ pts: [RoadAhead.ENU],
                          cap: Int) -> [RoadAhead.ENU] {
            guard pts.count > cap, cap >= 2 else { return pts }
            let step = Double(pts.count - 1) / Double(cap - 1)
            return (0..<cap).map {
                pts[Int((Double($0) * step).rounded())]
            }
        }
        // tags 須已正規化（呼叫端走 cachedNormalized）。
        func addCandidate(id: Int64, tags: [String: String],
                          raw: [RoadAhead.ENU], isArea: Bool,
                          holes: [[RoadAhead.ENU]] = []) {
            guard raw.count >= 2 else { return }
            // inner 洞超限整 candidate 隔離，不丟洞把
            // 交通島當路面（evaluate 同上限再擋一次）。
            guard holes.count <= p.maxHolesPerWay,
                  holes.reduce(0, { $0 + $1.count })
                      <= p.maxHolePointsPerWay
            else { return }
            let keepSq = p.keepRadiusM * p.keepRadiusM
            let origin = RoadAhead.ENU(e: 0, n: 0)
            var runs: [[RoadAhead.ENU]] = []
            if isArea {
                // area 環裁到 keepRadius 圓盤（24 邊凸近似
                // Sutherland–Hodgman）：不拼接進出鄰點，
                // 邊界沿圓盤走，假弦不穿使用者/不造假面積。
                var poly = raw
                for k in 0..<24 {
                    let ang = Double(k) * .pi / 12
                    let ux = cos(ang), uy = sin(ang)
                    var clipped: [RoadAhead.ENU] = []
                    for i in poly.indices {
                        let cur = poly[i]
                        let prev = poly[(i + poly.count - 1)
                                            % poly.count]
                        let curD = cur.e * ux + cur.n * uy
                        let prevD = prev.e * ux + prev.n * uy
                        let curIn = curD <= p.keepRadiusM
                        let prevIn = prevD <= p.keepRadiusM
                        if curIn != prevIn {
                            let t = (p.keepRadiusM - prevD)
                                / (curD - prevD)
                            clipped.append(RoadAhead.ENU(
                                e: prev.e + t * (cur.e - prev.e),
                                n: prev.n + t * (cur.n - prev.n)))
                        }
                        if curIn { clipped.append(cur) }
                    }
                    poly = clipped
                    if poly.isEmpty { break }
                }
                if poly.count >= 3 { runs = [poly] }
            } else {
                // 進出 keepRadius 切子路徑、不拼接：出口
                // 鄰點與再入鄰點直連的假段可能穿過使用者
                // （誤判 onRoad/最近邊 0），每段連續保留
                // 區間自成一條 candidate（同 id）。兩端皆
                // 在半徑外但段跨越圓盤者自成 2 點子路徑。
                var current: [RoadAhead.ENU] = []
                var pendingOutside: RoadAhead.ENU?
                for i in raw.indices {
                    let pt = raw[i]
                    let inside = pt.e * pt.e + pt.n * pt.n
                        <= keepSq
                    if inside {
                        if current.isEmpty,
                           let pending = pendingOutside {
                            current.append(pending)
                        }
                        current.append(pt)
                        pendingOutside = nil
                    } else if !current.isEmpty {
                        current.append(pt)  // 出口邊界鄰點
                        runs.append(current)
                        current = []
                        pendingOutside = pt
                    } else {
                        if i > 0, let prev = pendingOutside,
                           segDistSq(prev, pt, to: origin)
                               <= keepSq {
                            runs.append([prev, pt])
                        }
                        pendingOutside = pt
                    }
                }
                if !current.isEmpty { runs.append(current) }
            }
            let estimate = RoadAhead
                .widthEstimateWithSourceNormalized(tags)
            let highway = RoadAhead.enumTokens(
                tags["highway"]).first
                ?? RoadAhead.enumTokens(
                    tags["area:highway"]).first ?? ""
            for run in runs where run.count >= (isArea ? 3 : 2) {
                let kept = strideSample(
                    run, cap: p.maxPointsPerWay)
                // 排序依使用者距離（段到 user），不依
                // 查詢中心：快取期間使用者離中心可達
                // 20m，近使用者幾何優先保留。
                var minDistSq = Double.infinity
                for i in 1..<kept.count {
                    minDistSq = min(minDistSq, segDistSq(
                        kept[i - 1], kept[i], to: user))
                }
                candidates.append((way: .init(
                    id: id, highway: highway,
                    widthM: estimate.widthM, enu: kept,
                    isArea: isArea,
                    widthSource: isArea ? .area
                                        : estimate.source,
                    holes: isArea ? holes : []),
                    minDistSq: minDistSq))
            }
            // 子路徑可放大候選數（進出多次）：定期只留
            // 離使用者最近 maxWays*2 條，排序成本有界，
            // 被丟者已有更近候選、不影響最近幾何。
            if candidates.count > p.maxWays * 4 {
                candidates.sort { $0.minDistSq < $1.minDistSq }
                candidates = Array(
                    candidates.prefix(p.maxWays * 2))
                incomplete = true
            }
        }
        // multipolygon 路面：outer 成員拼接成環（空 role 視
        // 為 outer），inner 環保留為洞（交通島）歸屬到
        // 包含它的 outer，evaluate 扣洞判定；成員自身
        // 過濾標籤併入逐段判定，成員分類非車路不得借
        // relation 通過。inner 本就是非路面，不套車路
        // 分類判定（島上 landuse 等標籤不擋洞保留）。
        // 通過的成員 way（outer+inner）不再以中心線
        // 重複輸出。
        var consumed: Set<Int64> = []
        // collect 共用 members 預算（與父 relation 掃描
        // 同一上限量級）：海量 members 不在封頂前放大
        // merge/accept/enuOf，segments 另封頂使端點
        // 拼接 O(n²) 有界。
        var collectBudget = p.maxRelationMembers
        for rel in relations {
            let rtagsN = cachedNormalized(tagsOf(rel))
            guard RoadAhead.relationIsRoadNormalized(rtagsN),
                  RoadAhead.acceptNormalized(rtagsN),
                  let members = rel["members"] as? [[String: Any]]
            else { continue }
            var segments: [[RoadAhead.ENU]] = []
            var innerSegments: [[RoadAhead.ENU]] = []
            var segmentIds: [Int64] = []
            func collect(_ members: [[String: Any]], depth: Int,
                         forceInner: Bool = false) {
                for m in members {
                    guard collectBudget > 0,
                          segments.count + innerSegments.count
                              < p.maxWays else {
                        incomplete = true
                        return
                    }
                    collectBudget -= 1
                    let role = (m["role"] as? String) ?? ""
                    let isInner = forceInner
                        || role.trimmingCharacters(
                            in: .whitespaces)
                            .lowercased() == "inner"
                    if m["type"] as? String == "relation",
                       depth < 2,
                       let sub = m["members"] as? [[String: Any]] {
                        collect(sub, depth: depth + 1,
                                forceInner: isInner)
                        continue
                    }
                    guard m["type"] as? String == "way",
                          let geom = m["geometry"]
                            as? [[String: Any]] else { continue }
                    let enu = enuOf(geom)
                    guard enu.count >= 2 else { continue }
                    if isInner {
                        innerSegments.append(enu)
                        segmentIds.append(
                            (m["ref"] as? NSNumber)?.int64Value ?? 0)
                        continue
                    }
                    // out geom 成員無 tags：以 QL 另輸出
                    // 的成員 way 元素 tags 查表補上，成員
                    // 自身橋面/分類判定不再是死碼。
                    let memberTags = tagsOf(m).isEmpty
                        ? (wayTagsById[(m["ref"] as? NSNumber)?
                            .int64Value ?? 0] ?? [:])
                        : tagsOf(m)
                    let nmt = cachedNormalized(memberTags)
                    let mergedMember =
                        RoadAhead.mergeNormalizedFilterTags(
                            base: rtagsN, extra: nmt)
                    var memberOk = RoadAhead.acceptNormalized(
                        mergedMember)
                    // 成員自身 highway 非車路不得借 relation
                    // 通過；條件型 token 的機車證據可來自
                    // relation 併入的 access 標籤。
                    for key in ["highway", "area:highway"] {
                        if RoadAhead.enumTokens(nmt[key]).contains(
                            where: {
                                !RoadAhead.highwayTokenAcceptable(
                                    $0, tags: mergedMember)
                            }) { memberOk = false }
                    }
                    guard memberOk else { continue }
                    segments.append(enu)
                    segmentIds.append(
                        (m["ref"] as? NSNumber)?.int64Value ?? 0)
                }
            }
            collect(members, depth: 0)
            // 端點拼接：OSM 共用節點座標相同，逐段接龍
            // （含反向）；接不成的段自成一環近似路面。
            // outer/inner 同法拼接。
            func stitch(_ segs0: [[RoadAhead.ENU]])
                -> [[RoadAhead.ENU]] {
                var segs = segs0
                var rings: [[RoadAhead.ENU]] = []
                while !segs.isEmpty {
                    var ring = segs.removeFirst()
                    var changed = true
                    while changed,
                          ring.first?.e != ring.last?.e
                            || ring.first?.n != ring.last?.n {
                        changed = false
                        for i in segs.indices {
                            let seg = segs[i]
                            if seg.first?.e == ring.last?.e,
                               seg.first?.n == ring.last?.n {
                                ring += seg.dropFirst()
                            } else if seg.last?.e == ring.last?.e,
                                      seg.last?.n == ring.last?.n {
                                ring += seg.reversed().dropFirst()
                            } else if seg.last?.e == ring.first?.e,
                                      seg.last?.n == ring.first?.n {
                                ring = Array(seg.dropLast()) + ring
                            } else if seg.first?.e == ring.first?.e,
                                      seg.first?.n == ring.first?.n {
                                ring = Array(
                                    seg.reversed().dropLast()) + ring
                            } else { continue }
                            segs.remove(at: i)
                            changed = true
                            break
                        }
                    }
                    if ring.count >= 3 { rings.append(ring) }
                }
                return rings
            }
            let rings = stitch(segments)
            let innerRings = stitch(innerSegments)
            if !rings.isEmpty {
                consumed.formUnion(segmentIds)
                // 洞歸屬：含洞首點的 outer 中面積最小者
                // （巢狀 outer/島中島不串洞）；無 outer
                // 包含的洞不歸屬、不扣任何路面（錯誤
                // 幾何不拿來扣別處交集）。
                func ringArea2(_ ring: [RoadAhead.ENU]) -> Double {
                    var sum = 0.0
                    for i in ring.indices {
                        let a = ring[i]
                        let b = ring[(i + 1) % ring.count]
                        sum += a.e * b.n - b.e * a.n
                    }
                    return sum
                }
                var holesByRing: [[[RoadAhead.ENU]]] =
                    Array(repeating: [], count: rings.count)
                for hole in innerRings {
                    guard let first = hole.first else { continue }
                    var best: Int? = nil
                    var bestArea = Double.infinity
                    for (idx, ring) in rings.enumerated() {
                        let outer = ring.map {
                            RoadAhead.Pt(lat: $0.e, fwd: $0.n)
                        }
                        if RoadAhead.pointInPolygon(
                            RoadAhead.Pt(lat: first.e,
                                         fwd: first.n),
                            outer, inclusive: true) {
                            let area = abs(ringArea2(ring))
                            if area < bestArea {
                                bestArea = area
                                best = idx
                            }
                        }
                    }
                    if let best { holesByRing[best].append(hole) }
                }
                for (idx, ring) in rings.enumerated() {
                    addCandidate(id: idOf(rel), tags: rtagsN,
                                 raw: ring, isArea: true,
                                 holes: holesByRing[idx])
                }
            }
        }
        for el in wayEls {
            let id = idOf(el)
            guard !consumed.contains(id),
                  let geom = el["geometry"] as? [[String: Any]]
            else { continue }
            var ntags = cachedNormalized(tagsOf(el))
            if let parent = parentTags[id] {
                ntags = RoadAhead.mergeNormalizedFilterTags(
                    base: ntags, extra: parent)
            }
            guard RoadAhead.acceptNormalized(ntags)
            else { continue }
            let isArea = ntags["area:highway"] != nil
                || RoadAhead.enumTokens(ntags["area"]).contains(
                    where: { $0 == "yes" || $0 == "true" })
            addCandidate(id: id, tags: ntags, raw: enuOf(geom),
                         isArea: isArea)
        }
        // 總點封頂依使用者距離（minDistSq 已是段到
        // user）：近的大 way 放不下時截窗保留（中心線
        // 取離使用者最近點周圍連續子路徑、area 均勻
        // 抽稀保環），不再 continue 跳過它、改留遠的
        // 小 way——遠幾何不得擠掉近幾何。
        candidates.sort { $0.minDistSq < $1.minDistSq }
        var out: [RoadAhead.Way] = []
        var totalPoints = 0
        for candidate in candidates {
            if out.count >= p.maxWays { break }
            let remaining = p.maxTotalPoints - totalPoints
            var way = candidate.way
            let holePts = way.holes.reduce(0, { $0 + $1.count })
            if way.enu.count + holePts > remaining {
                let minPts = way.isArea ? 3 : 2
                guard remaining >= minPts else { break }
                if way.isArea {
                    // 洞點先佔預算：截 outer 不丟洞，
                    // 洞本身放不下整段不留（fail-closed）。
                    guard remaining - holePts >= minPts
                    else { break }
                    way.enu = strideSample(
                        way.enu, cap: remaining - holePts)
                } else {
                    var nearestIdx = 0
                    var bestSq = Double.infinity
                    for (i, pt) in way.enu.enumerated() {
                        let dSq = (pt.e - user.e) * (pt.e - user.e)
                            + (pt.n - user.n) * (pt.n - user.n)
                        if dSq < bestSq {
                            bestSq = dSq; nearestIdx = i
                        }
                    }
                    let start = min(
                        max(nearestIdx - remaining / 2, 0),
                        way.enu.count - remaining)
                    way.enu = Array(
                        way.enu[start..<(start + remaining)])
                }
                totalPoints += way.enu.count + holePts
                out.append(way)
                break  // 預算已滿，遠者一律不留
            }
            totalPoints += way.enu.count + holePts
            out.append(way)
        }
        if candidates.count > out.count {
            incomplete = true
        }
        return RoadAhead.ParsedResponse(
            ways: out, osmBaseTimestamp: osmBaseTimestamp,
            incomplete: incomplete)
    }

    /// recompute 節流（第18項）：heading 無 filter 高頻
    /// 回呼＋定位回呼＋計時器原本每筆都全掃 evaluate，
    /// 發布節流擋不住計算。依降載表最小間隔
    /// （nominal 0.2s…serious 1s）合併，尾隨補跑保證
    /// 最後一筆朝向/定位不被吞；查詢完成等低頻事件
    /// 用 force 即時（頻率已被查詢間隔封頂）。
    /// critical 降載中不投影，明示暫停縮回 6m。
    private func recompute(force: Bool = false) {
        guard running else { return }
        refreshLoadParams()
        let load = appliedLoad ?? currentLoadParams()
        if load.suspended {
            trailingRecompute?.cancel()
            trailingRecompute = nil
            resetHysteresisState()
            // 明示但不逐秒重發同一狀態洗新鮮度錨點：
            // 同文案且錨點未近過期就跳過。
            let text = "前方車路：裝置過熱，道路層已暫停並縮回 6 公尺"
            // publish 會在文案後加降載 note，以前綴比對，
            // 不逐秒重發洗新鮮度錨點。
            if !state.statusText.hasPrefix(text)
                || now - state.updatedUptime
                    >= RoadAhead.Parameters.freshnessWindowS / 2 {
                emit(status: "waiting", text: text,
                     waitingReason: .loadShed)
            }
            return
        }
        let elapsed = now - lastRecomputeAt
        if !force, elapsed < load.recomputeIntervalS {
            if trailingRecompute == nil {
                let delay = load.recomputeIntervalS - elapsed
                trailingRecompute = Task { @MainActor [weak self] in
                    try? await Task.sleep(
                        nanoseconds: UInt64(delay * 1e9))
                    guard !Task.isCancelled, let self,
                          self.running else { return }
                    self.trailingRecompute = nil
                    self.recompute()
                }
            }
            return
        }
        trailingRecompute?.cancel()
        trailingRecompute = nil
        lastRecomputeAt = now
        recomputeNow()
    }

    private func recomputeNow() {
        guard running else { return }
        // 失敗不復活：無失敗後的新定位時，計時器/羅盤
        // recompute 一律維持失敗狀態，不拿失敗前輸入重算
        // 道路層。新定位（fix 時刻 > 失敗時刻）才解閂。
        if let failureAt {
            if lastLocAt > failureAt {
                self.failureAt = nil
            } else {
                resetHysteresisState()
                emit(status: failureStatus, text: failureText,
                     anchor: failureAt)
                return
            }
        }
        guard let loc = lastLoc else {
            resetHysteresisState()
            emit(status: "waiting", text: "前方車路：定位中…",
                 waitingReason: .locating)
            return
        }
        let acc = loc.horizontalAccuracy
        // 年齡取 uptime/連續兩鐘較大者：睡眠期間
        // uptime 停走，醒來舊定位/朝向/快取立即
        // 過期，不冒充即時。
        let contNow = netNow
        let upNow = now
        func effAnchor(_ up: TimeInterval,
                       _ cont: TimeInterval) -> TimeInterval {
            upNow - max(upNow - up, contNow - cont)
        }
        // 過期：定位回呼停更>5s（靜止/GPS斷/背景/睡眠）縮回6m
        guard acc >= 0,
              now - lastLocAt <= RoadAhead.Parameters.locExpiryS,
              contNow - lastLocContAt
                <= RoadAhead.Parameters.locExpiryS
        else {
            resetHysteresisState()
            emit(status: "poorGPS",
                 text: "前方車路：定位過期，道路層已縮回 6 公尺",
                 accuracy: acc >= 0 ? acc : nil,
                 anchor: max(lastLocAt, 0))
            return
        }
        // 朝向：courseStep 純函式遲滯（進速度下界
        // ≥1.0 且 courseAcc≤25°或優於羅盤、退上界
        // <0.8/無效/劣於羅盤且>25°、退出容忍2筆/2s）。
        // 羅盤精度取新鮮值（磁北含磁偏不確定度、年齡
        // uptime/連續時鐘取大者），過期羅盤不參與
        // 優劣比較、不用舊值。
        let p = RoadAhead.Parameters.self
        let compassFresh = now - headingAt <= p.headingExpiryS
            && netNow - headingContAt <= p.headingExpiryS
        courseState = RoadAhead.courseStep(
            previous: courseState,
            sample: .init(
                sampleAt: lastLocAt, speed: loc.speed,
                speedAccuracy: loc.speedAccuracy,
                course: loc.course,
                courseAccuracy: loc.courseAccuracy,
                compassAccuracyDeg: compassFresh
                    ? headingAccuracyDeg : nil),
            now: now)
        // 退出容忍期間 course 值仍可用就續用方向；
        // course 值無效當筆退羅盤（狀態容忍不變）。
        let useCourse = courseState.useCourse
            && RoadAhead.courseValueValid(
                course: loc.course,
                courseAccuracy: loc.courseAccuracy)
        var heading: Double? = nil
        var headingAcc: Double? = nil
        var headingMagneticUsed = false
        if useCourse {
            heading = loc.course; headingAcc = loc.courseAccuracy
        } else if compassFresh {
            heading = headingDeg; headingAcc = headingAccuracyDeg
            headingMagneticUsed = headingMagnetic
        }
        // 本次投影的新鮮度錨點：定位與所用朝向來源取舊者
        // （course 來自同一筆 fix，錨點即定位錨點）。
        // 錨點以 uptime 基準回推連續年齡（effAnchor），
        // 下游以 systemUptime 比對時睡眠時間不被吞掉。
        let anchor = min(
            effAnchor(lastLocAt, lastLocContAt),
            useCourse
                ? effAnchor(lastLocAt, lastLocContAt)
                : effAnchor(headingAt, headingContAt))
        guard let heading else {
            resetHysteresisState()
            emit(status: "headingUnknown",
                 text: "前方車路：朝向不明或過期，不畫道路",
                 accuracy: acc, anchor: max(anchor, 0))
            return
        }
        guard let center = queryCenter,
              contNow - lastSuccessAt
                <= RoadAhead.Parameters.cacheTTLS
        else {
            // waiting 不清 precise 閂：精度遲滯是 GPS/朝向
            // 誤差狀態，資料回來時以退出門檻續判，不必
            // 重進嚴格進入門檻；車路/延伸仍清（無幾何）。
            resetRoadLatch()
            let info = waitingInfo(accuracyM: acc, loc: loc)
            emit(status: "waiting",
                 text: RoadAhead.waitingText(
                     base: "前方車路：地圖資料過期",
                     reason: info.reason,
                     retryInS: info.retryInS, accuracyM: acc),
                 accuracy: acc, heading: heading,
                 headingAcc: headingAcc, anchor: anchor,
                 waitingReason: info.reason,
                 retryInS: info.retryInS)
            return
        }
        // 空間過期（帶遲滯）：已離開查詢覆蓋範圍（前方
        // 10m超出查詢半徑），舊幾何查不到路不代表沒路，
        // 判 waiting 等重查，不輸出假 noRoad、不畫舊
        // 幾何；失效後回≤18m 才恢復，邊界抖動不閃爍。
        // waiting 同樣不清 precise 閂（理由同上）。
        let distFromCenter = loc.distance(from: CLLocation(
            latitude: center.latitude, longitude: center.longitude))
        spatialValidLatched = RoadAhead.updateSpatialLatch(
            previous: spatialValidLatched,
            distFromCenterM: distFromCenter)
        guard spatialValidLatched
        else {
            resetRoadLatch()
            let info = waitingInfo(accuracyM: acc, loc: loc)
            emit(status: "waiting",
                 text: RoadAhead.waitingText(
                     base: "前方車路：已離開查詢範圍",
                     reason: info.reason,
                     retryInS: info.retryInS, accuracyM: acc),
                 accuracy: acc, heading: heading,
                 headingAcc: headingAcc, anchor: anchor,
                 waitingReason: info.reason,
                 retryInS: info.retryInS)
            return
        }
        let cosLat = cos(center.latitude * .pi / 180)
        let userE = (loc.coordinate.longitude - center.longitude)
            * 111320 * cosLat
        let userN = (loc.coordinate.latitude - center.latitude) * 110540
        let evaluation = RoadAhead.evaluateDetailed(
            ways: ways, userE: userE, userN: userN,
            headingDeg: heading, triggerState: &triggerState)
        let segs = evaluation.segments
        let nearest = evaluation.nearest
        let onRoad = evaluation.onRoad
        let nearestInfo = evaluation.nearestInfo
        let onRoadInfo = evaluation.onRoadInfo
        let sideHint = evaluation.sideHint
        // 顯示條件帶遲滯：最近邊 ≤9.5m 進入、>10.5m 退出
        // 並 hold 3s 才縮回（roadDisplayStep）；精度進入
        // GPS≤5m/朝向≤15°、退出 6.5m/20°，門檻邊抖動
        // 不閃爍。精確才畫多邊形，不精確仍給區間距離與
        // 可見狀態（主畫面膠囊）。
        isPreciseLatched = RoadAhead.updatePreciseLatch(
            previous: isPreciseLatched, accuracyM: acc,
            headingAccuracyDeg: headingAcc)
        let precise = isPreciseLatched
        // hold 計時與新鮮度錨點同基準（anchor），不用
        // recompute 牆鐘 now：避免下游先因錨點過期縮回、
        // 下一筆又借未到期 hold 延伸（先縮後伸）。
        // displayAnchorFloor 擋 course→羅盤切換的錨點
        // 短暫倒退拉長 hold。閂綁最近路段身分（onRoad
        // 時 nearestInfo 已採所在路面歸屬）。
        let displayAnchor = max(anchor, displayAnchorFloor)
        displayAnchorFloor = displayAnchor
        let display = RoadAhead.roadDisplayStep(
            previous: .init(hasRoad: hasRoadLatched,
                            extendedSince: extendedSince,
                            absentSince: absentSince,
                            roadID: latchedRoadID),
            nearestM: nearest, precise: precise,
            anchor: displayAnchor,
            roadID: nearestInfo.flatMap {
                $0.wayId != 0
                    ? RoadAhead.RoadIdentity(
                        id: $0.wayId, isArea: $0.isArea)
                    : nil
            })
        hasRoadLatched = display.hasRoad
        extendedSince = display.extendedSince
        absentSince = display.absentSince
        latchedRoadID = display.roadID
        let hasRoad = display.hasRoad
        // hold 期間 extended 為真只維持 10m 縮放；多邊形
        // 與最近邊仍須當下有路才給，不拿舊路冒充即時。
        let extended = display.extended
        var s = RoadAhead.State()
        // 不精確一律 poorGPS（含沒查到路）：主畫面靠此
        // 狀態顯示降級膠囊，不可被 noRoad 吞掉假裝正常。
        // onRoad 已含深入/退出遲滯，不再被 hasRoad 閂
        // 二次把關造成閃爍（nearest 恆0 時 hasRoad 必真）。
        s.onRoad = onRoad
        s.sideRoad = sideHint != nil && !s.onRoad
        // 截斷不完整且無正證據（前方/在路/側邊皆無）：
        // 查無路可能是被截掉的路，降 waiting 縮回
        // 6m，不假判 noRoad。有正證據照顯示。
        let incompleteNoRoad = cacheIncomplete
            && !hasRoad && !s.onRoad && !s.sideRoad
        s.status = precise
            ? (s.onRoad ? "onRoad" : hasRoad ? "ok"
               : s.sideRoad ? "sideRoad"
               : incompleteNoRoad ? "waiting" : "noRoad")
            : "poorGPS"
        s.displayRangeM = extended && !incompleteNoRoad
            ? RoadAhead.Parameters.displayRoadM
            : RoadAhead.Parameters.visionRangeM
        s.segments = extended && hasRoad && precise ? segs : []
        s.nearestRoadM = precise && hasRoad ? nearest : nil
        s.accuracyM = acc
        s.headingDeg = heading
        s.headingAccuracyDeg = headingAcc
        s.queryStatus = queryStatus
        s.updatedUptime = anchor
        // 降級原因分流標籤：不精確（poorGPS）依定位/
        // 朝向/磁北分流；precise 但在遲滯帶內（誤差
        // 超進入門檻）同樣前置標籤，降級不可見修復。
        let reasonTag = RoadAhead.degradedReasonLabel(
            accuracyM: acc, headingAccuracyDeg: headingAcc,
            headingMagnetic: headingMagneticUsed) + "·"
        let inHysteresisBand = precise
            && (acc > p.gpsExtendMaxAccuracyM
                || (headingAcc ?? .infinity)
                    > p.headingExtendMaxAccuracyDeg)
        if hasRoad {
            s.statusText = RoadAhead.distanceText(
                nearestM: nearest ?? 0, accuracyM: acc,
                headingAccuracyDeg: headingAcc, precise: precise,
                onRoad: s.onRoad,
                angleDeg: nearestInfo?.angleDeg ?? 90,
                widthM: nearestInfo?.widthM,
                widthErrorCoeff:
                    nearestInfo?.widthErrorCoeff ?? 0,
                headingMagnetic: headingMagneticUsed)
            // 前方入路距離之外，側緣迫近另行附加（不報
            // 距離）；路緣已在腳邊（nearest<1）不重複。
            if let sideHint, !s.onRoad,
               (nearest ?? 0) >= 1 {
                s.statusText += RoadAhead.sideRoadText(
                    sideHint, accuracyM: acc,
                    headingAccuracyDeg: headingAcc,
                    precise: precise,
                    headingMagnetic: headingMagneticUsed,
                    appendix: true)
            }
        } else if let sideHint {
            // 路只到側邊：弱提示文案區分側邊/前方，
            // 不進 nearest、不延伸雷達、不假報距離。
            s.statusText = RoadAhead.sideRoadText(
                sideHint, accuracyM: acc,
                headingAccuracyDeg: headingAcc,
                precise: precise,
                headingMagnetic: headingMagneticUsed)
        } else {
            s.statusText = incompleteNoRoad
                ? ((precise && !inHysteresisBand)
                    ? "前方車路：地圖資料不完整，未提示不代表無路口"
                    : reasonTag
                        + "前方車路：地圖資料不完整，未提示不代表無路口")
                : ((precise && !inHysteresisBand)
                    ? "前方車路：未提示不代表無路口"
                    : reasonTag + "前方車路：未提示不代表無路口")
        }
        // 路寬來源欄位＋文案：evaluate 回傳的貢獻者
        // 歸屬（onRoad 採所在路面 onRoadInfo，否則
        // nearest 貢獻者 nearestInfo）誠實標示，推估
        // 不冒充實測。不以顯示段 segs.min 反推——
        // 貢獻段可能被裁剪/封頂/去重未顯示，或同距
        // 另一段排在前面，來源會標錯；歸屬缺失寧可
        // 不標，也不拿次近段來源冒充。
        if hasRoad,
           let attribution = (s.onRoad
               ? (onRoadInfo ?? nearestInfo)
               : (nearestInfo ?? onRoadInfo)) {
            s.widthSource = attribution.widthSource.rawValue
            s.nearestWidthM = attribution.widthM
            s.statusText += attribution.widthSource.note
        }
        publish(s)
    }

    /// waiting 原因分類（文案/DTO 同源）：以目前排程
    /// 有效間隔算下次可查時間，區分查詢中/退避中
    /// retryIn/定位精度不足/降載間隔。
    private func waitingInfo(
        accuracyM: Double, loc: CLLocation)
        -> (reason: RoadAhead.WaitingReason, retryInS: Int?) {
        let load = appliedLoad ?? currentLoadParams()
        let movedM: Double? = queryCenter.map { center in
            loc.distance(from: CLLocation(
                latitude: center.latitude,
                longitude: center.longitude))
        }
        let schedule = RoadAhead.queryScheduleDecision(
            now: netNow, lastAttemptAt: lastAttemptAt,
            lastSuccessAt: lastSuccessAt, movedM: movedM,
            accuracyM: accuracyM,
            queryMaxAccuracyM: load.queryMaxAccuracyM,
            locAgeS: 0, backoffUntil: backoffUntil,
            taskRunning: task != nil,
            suspended: load.suspended,
            loadIntervalS: load.queryMinIntervalS,
            loadFloorS: load.queryIntervalFloorS,
            speedMps: loc.speed,
            speedAccuracyMps: loc.speedAccuracy,
            radialSpeedMps: nil,
            centerShiftM: queryCenterShiftM,
            moveCandidateAgeS: 0, moveCandidateNewFix: false)
        let nextQueryInS = lastAttemptAt
            + schedule.effectiveIntervalS - netNow
        // 全站被 per-endpoint deadline 封住時，退避
        // retryIn 以最早解封時刻計，不低報等待。
        let effectiveBackoffUntil = max(
            backoffUntil, endpointBlockedUntil.min() ?? 0)
        let loadShedBlocked = load.label != "nominal"
            && nextQueryInS > 0
            && (schedule.effectiveIntervalS
                    >= load.queryMinIntervalS
                || load.queryIntervalFloorS
                    > RoadAhead.Parameters
                        .queryMinIntervalFloorS)
        return RoadAhead.waitingClassification(
            taskRunning: task != nil,
            backoffInS: effectiveBackoffUntil - netNow,
            accuracyM: accuracyM,
            queryMaxAccuracyM: load.queryMaxAccuracyM,
            suspended: load.suspended,
            loadShedBlocked: loadShedBlocked,
            nextQueryInS: nextQueryInS)
    }

    /// anchor 缺省為事件時刻（等待/失敗等純事件狀態，
    /// 無道路投影）；recompute 傳入最舊輸入錨點。
    private func emit(status: String, text: String,
                      accuracy: Double? = nil,
                      heading: Double? = nil,
                      headingAcc: Double? = nil,
                      anchor: TimeInterval? = nil,
                      waitingReason: RoadAhead.WaitingReason? = nil,
                      retryInS: Int? = nil) {
        var s = RoadAhead.State()
        s.status = status; s.statusText = text
        s.accuracyM = accuracy
        s.headingDeg = heading
        s.headingAccuracyDeg = headingAcc
        s.queryStatus = queryStatus
        s.waitingReason = waitingReason?.rawValue
        s.retryInS = retryInS
        s.updatedUptime = anchor ?? now
        publish(s, force: true)
    }
    /// 上失敗閂並立即縮回 6m；解閂條件見 recompute。
    /// 路段側遲滯重置：車路閂/hold/綁定路段/角度狀態/
    /// hold 錨點下限全清。換幾何時用（精度/course 為
    /// 輸入側，不在此清）。
    private func resetRoadLatch(
        clearAngleModes: Bool = false) {
        hasRoadLatched = false
        extendedSince = nil; absentSince = nil
        latchedRoadID = nil
        triggerState.resetTriggerLatches()
        if clearAngleModes { triggerState.angleModes = [:] }
        displayAnchorFloor = -1e9
    }
    /// 一致重置全部遲滯狀態：所有降級路徑（無效定位、
    /// thermal critical 暫停/恢復、授權/定位失敗、定位/
    /// 朝向過期與其他縮回 6m 早退、start/stop）一律呼叫
    /// 本函式，不得只清其中幾項——殘留任一閂都會讓下一
    /// 筆有效輸入借退出帶（車路 10.5m/精度 6.5m·20°/
    /// 角度退出帶/course 免持續）直接復活，繞過進入門檻。
    /// courseState 整體重置即清 useCourse/candidateSince
    /// 與退出容忍計數。
    private func resetHysteresisState() {
        resetRoadLatch(clearAngleModes: true)
        isPreciseLatched = false
        courseState = RoadAhead.CourseState()
    }
    private func latchFailure(status: String, text: String,
                              at: TimeInterval? = nil) {
        // 失敗錨點用回呼時刻（at），drain 延遲不把
        // 失敗前定位誤判成失敗後新定位解閂。
        failureAt = at ?? now
        failureStatus = status; failureText = text
        resetHysteresisState()
        emit(status: status, text: text, anchor: failureAt)
    }
    private func flushPending() {
        guard let pendingState else { return }
        self.pendingState = nil
        // 補送保留原錨點不蓋新章：pending 的新鮮度自
        // 原輸入起算。已逾統一窗的 pending 直接丟棄，
        // 緊接的 recompute 會發正確的降級狀態，不把
        // 過期道路投影補送出去冒充即時。
        guard pendingState != state,
              now - pendingState.updatedUptime
                  <= RoadAhead.Parameters.freshnessWindowS
        else { return }
        lastEmitAt = now
        state = pendingState; onState?(pendingState)
    }
    private func publish(_ s0: RoadAhead.State, force: Bool = false) {
        // 降載 label 進文案與 log：砍 GPS 精度/降頻後
        // 精確門檻過不了時，看得出是降載所致，不默默
        // 關閉道路層。note 空（nominal）不加文案，
        // queryStatus 一律帶 load= 供 log 對照。
        var s = s0
        let load = appliedLoad ?? currentLoadParams()
        if !load.note.isEmpty,
           !s.statusText.hasSuffix(load.note) {
            s.statusText += load.note
        }
        if !s.queryStatus.contains("load=") {
            s.queryStatus += " load=\(load.label)"
        }
        // 同錨點同內容重算（計時器拿舊輸入 recompute）
        // 不重發、不續命；pending 中間態已被本筆取代。
        if s == state { pendingState = nil; return }
        // 節流發布（朝向更新頻繁），狀態變化即時
        if !force, now - lastEmitAt < 0.2,
           s.displayRangeM == state.displayRangeM,
           s.status == state.status {
            // 節流不吞最後一筆：存 pending（含原錨點），
            // 計時器補送時保留原時間戳。
            pendingState = s; return
        }
        pendingState = nil
        lastEmitAt = now
        // 不重蓋章：updatedUptime 是輸入錨點，發布時刻
        // 只記 lastEmitAt 做節流，不進新鮮度計算。
        state = s
        onState?(s)
    }
}
