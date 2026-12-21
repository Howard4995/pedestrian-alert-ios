import Foundation
import CoreLocation
import Darwin
import Network

/// Overpass 前方車行路面（階段0：只查、只畫、視覺提醒膠囊）。
/// 安全紅線：本層 display-only，永不影響警告等級/方向/綠燈，
/// 永不壓制視覺警告；6–10m 為未偵測區，空白≠安全。
/// 開關預設關；開啟且偵測中才定位與連網，座標四捨五入
/// 小數5位（約1.1m）送 Overpass 主站 overpass-api.de 或
/// 備援站 z/lz4.overpass-api.de、
/// overpass.private.coffee、ovp.dresel.systems
/// （亞洲區，座標與 IP 可能保留 14 天）；移動中查詢中心可沿移動方向前移最多10m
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
        // 中心線段接頭 miter 長度上限（×半寬）：轉角
        // 愈銳 miter 尖角愈長，無上限會在髮夾彎伸出
        // 數倍路寬的假路面；封頂後相鄰段仍共用同一
        // 接頭邊（無缺口），只是外角切平近似圓接。
        static let miterLimitRatio = 2.5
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
        // 相對品質 qualityOK=courseAccuracy ≤25° 且
        // （羅盤缺失或 courseAccuracy ≤羅盤+5°）——
        // 絕對門檻不降低（30° 即使優於磁北羅盤也不
        // 進），羅盤明顯較精確時不拿粗 course 拖垮
        // （磁北羅盤誤差含 +25°，course 24° 仍可
        // 進）；退=速度上界 <0.8、速度/course 無效，
        // 或羅盤改善（courseAccuracy >羅盤+10° 且
        // >15°），容忍連續2筆/2s 才退（單筆異常不
        // 瞬退）。speedAccuracy>0.8 視為速度不可信；
        // 45° 為 course 值硬上限（容忍期顯示用）。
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
        static let cacheTTLS = 300.0
        // 空間有效半徑 = 查詢半徑30 - 顯示範圍10
        // （hot 衍生同式）；判定時再扣保守項：決策區
        // 遠角超出顯示的 hypot(max(10,roadExit),
        // 走廊半寬)−10（預設≈0.54m）＋GPS 誤差項
        // （封頂精確進入門檻 5m），見 spatialGPSTermM，
        // 有效判定半徑預設≈19.46m。離中心超過判定
        // 半徑舊幾何判 noRoad 是假的（沒查過那裡），
        // 須判過期等待重查。
        static let cacheValidRadiusM = 20.0
        // 空間遲滯：離中心>有效半徑判失效（fail-
        // closed），失效後須回到 ≤有效−2m 才恢復，
        // 邊界抖動不閃爍 waiting/幾何；失效持續 3s
        // 可覆寫靜止觸發恢復查詢（遲滯帶同理），
        // 新查詢成功以新中心距離入閂。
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
        // 進 MainActor。maxsize 已限 16MiB，本地再驗一次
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
        // clean 單 way 子上限：單一巨環/多洞不得吃光
        // 全輪預算餓死後續近路；超支該 way 隔離並
        // 以 bbox 判 incomplete 相關性（見 evaluate）。
        static let areaCleanWorkPerWay = 100_000
        static let areaSimplifyWorkBudget = 180_000
        static let areaSimplifyWorkPerSegment = 60_000
        // 同路 covered 邊測試工作預算（每輪 evaluate）：
        // 超支 fail-open 不抑制中心線（寧重複顯示、
        // 不漏路）並標 incompleteRelevant，不靜默
        // 截斷改變抑制語意。結果另以 SegmentKey 快取。
        static let coveredWorkBudget = 400_000
        // 背景 evaluate 派工退避（start-to-start）：
        // 間隔至少 max(load 間隔, min(2s, 1.5×上次
        // 耗時))，duty ≤66%，慢評估不吃滿一核；不以
        // completion+耗時把投影拖到必過期。recompute
        // 節流只用 load 間隔保 pending 新鮮，duty
        // 只在 dispatch 閘門把關。失效同輸入同退避。
        static let evaluateDispatchMaxIntervalS = 2.0
        // 舊投影分級發布：錨點年齡 ≤2s 正常發布；
        // 2–5s 只降級發布（無 polygon/無整數距離、
        // waiting 降級文案、錨點不洗新鮮度）；>5s
        // 不發布（skipStale 仍推進遲滯鏈，無 pending
        // 時主動 waiting＋recompute 取新輸入）。
        static let staleProjectionAnchorAgeS = 2.0
        static let degradedProjectionMaxAnchorAgeS = 5.0
        // 空間失效持續覆寫靜止觸發的秒數（候選確認
        // 3s＋冷卻 30s 保留，不降低靜止觸發本身）。
        static let spatialInvalidOverrideS = 3.0
        // 抽稀弦偏差上限：弦與原折線鏈最大偏差 >0.3m 的
        // 移除不准（凹口弦填假覆蓋封頂 0.3m 深）；減不到
        // 8 點就整段不畫，不拿假覆蓋換顯示。
        static let simplifyMaxDeviationM = 0.3
        // multipolygon inner 洞上限：超限整 way 隔離
        // （fail-closed），不丟洞把交通島誤判成路面。
        static let maxHolesPerWay = 8
        static let maxHolePointsPerWay = 256
        // parse 全域工作預算（兩階段）：先廉價排名
        // （tags 接受/bbox 抽樣距離），再做 merge/完整
        // 幾何/stitch/clip；所有迴圈先扣 work token，
        // 超支一律 incomplete（近路保留標降級、查無路
        // 只能 waiting），不靠調高 cap 掩蓋放大。
        // area relation 另有子預算（工作/幾何各 1/4），
        // 父 relation members 另有 maxRelationMembers，
        // 三者不互相吃光一般 way 的近處額度。
        static let parseWorkBudget = 1_200_000
        static let parseAreaWorkBudget = 300_000
        static let parseRankSampleBudget = 262_144
        static let parseRankSamplesPerElement = 16
        static let maxTagEntriesPerElement = 64
        static let maxTagCharsPerElement = 4_096
        static let maxMergedTagValueChars = 512
    }

    /// 熱更新可調的 road 關鍵參數（第30項後半）：預設
    /// 全取 Parameters 集中常數，熱更新包以
    /// roadQueryRadiusM/roadEnterM/roadExitM/roadHoldS/
    /// roadQueryMinIntervalS 五鍵有界覆寫（bounds 與
    /// exit-enter≥0.5 跨參數規則見 HotUpdate.swift
    /// parameterBounds/minimumRoadExitEnterGapM，簽發端
    /// hotupdate.py 同步）。其餘 road 參數（走廊/精度/
    /// 退避/資源上限等）仍集中 Parameters、不可熱更新，
    /// 改之須升殼。衍生量一律由 queryRadiusM 推導，
    /// 不再各寫一份：空間有效半徑=半徑-顯示10m（預設
    /// 20；判定時另扣 roadExit/display corner＋GPS
    /// 保守項，見 spatialGPSTermM）、恢復半徑=有效-2
    /// （18）、移動觸發=min(15,有效-5)、觸發上限=
    /// 有效-2（18）、靜止觸發=有效+5（25）、幾何
    /// 保留=2×半徑（60）。
    struct HotParameters: Equatable, Sendable {
        var queryRadiusM: Double = Parameters.queryRadiusM
        var roadEnterM: Double = Parameters.roadEnterM
        var roadExitM: Double = Parameters.roadExitM
        var roadHoldS: Double = Parameters.roadHoldS
        var queryMinIntervalS: Double =
            Parameters.queryMinIntervalS
        static let defaults = HotParameters()
        var cacheValidRadiusM: Double {
            queryRadiusM - Parameters.displayRoadM
        }
        var cacheValidEnterRadiusM: Double {
            cacheValidRadiusM - 2
        }
        var queryMoveTriggerM: Double {
            min(Parameters.queryMoveTriggerM,
                cacheValidRadiusM - 5)
        }
        var queryMoveTriggerMaxM: Double {
            cacheValidRadiusM - 2
        }
        var stationaryMoveTriggerM: Double {
            cacheValidRadiusM + 5
        }
        var keepRadiusM: Double { queryRadiusM * 2 }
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
    /// loadLabel log 欄，降載狀態文案/log 都看得到。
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
        lowPower: Bool,
        hot: HotParameters = .defaults) -> LoadParams {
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
                queryMaxAccuracyM: hot.queryRadiusM,
                note: "（降載 thermal-critical）")
        case .serious:
            let label = lowPower
                ? "thermal-serious+lowpower"
                : "thermal-serious"
            return LoadParams(
                recomputeIntervalS: 1.0,
                queryMinIntervalS: max(
                    hot.queryMinIntervalS
                        * (lowPower ? 4 : 3),
                    lowPower ? 45 : 30),
                queryIntervalFloorS: 12.0,
                desiredAccuracyM:
                    kCLLocationAccuracyNearestTenMeters,
                pausesAutomatically: false,
                suspended: false, label: label,
                queryMaxAccuracyM: hot.queryRadiusM,
                note: "（降載 \(label)：定位精度降低，"
                    + "精確投影需誤差≤5公尺）")
        case .fair where !lowPower:
            // fair 常態出現（相機＋推論）：GPS 精度不砍
            // （精確門檻5m），只降 recompute/查詢頻率。
            return LoadParams(
                recomputeIntervalS: 0.35,
                queryMinIntervalS:
                    hot.queryMinIntervalS * 1.5,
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
                        hot.queryMinIntervalS * 2, 20),
                    desiredAccuracyM:
                        kCLLocationAccuracyNearestTenMeters,
                    pausesAutomatically: false,
                    suspended: false, label: "lowpower",
                    queryMaxAccuracyM: hot.queryRadiusM,
                    note: "（降載 lowpower：定位精度降低，"
                        + "精確投影需誤差≤5公尺）")
            }
            return LoadParams(
                recomputeIntervalS: 0.2,
                queryMinIntervalS: hot.queryMinIntervalS,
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
        "https://z.overpass-api.de/api/interpreter",
        "https://lz4.overpass-api.de/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
        "https://ovp.dresel.systems/api-as/interpreter",
    ]

    /// GPS 抖動門檻：位移須超過定位誤差半徑才算真的
    /// 移動（誤差20m時原12m門檻靜止抖動就狂查）。
    /// 上限=有效半徑−2m，保證在快取空間失效前就
    /// 觸發重查。靜止（Doppler 上界<0.5）放大到
    /// 有效+5m：跳點快取仍空間有效時不查；真偏移
    /// 再靠持續確認＋30s冷卻把關，空間失效持續3s
    /// 另可覆寫觸發（見 queryScheduleDecision）。
    static func effectiveMoveTriggerM(
        accuracyM: Double, stationary: Bool = false,
        hot: HotParameters = .defaults) -> Double {
        let base: Double
        if accuracyM.isFinite, accuracyM >= 0 {
            base = min(max(hot.queryMoveTriggerM,
                           accuracyM),
                       hot.queryMoveTriggerMaxM)
        } else {
            base = hot.queryMoveTriggerM
        }
        return stationary
            ? max(base, hot.stationaryMoveTriggerM)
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

    /// 空間判定保守項：GPS 誤差（量測距離真值可再
    /// 遠 acc，封頂精確進入門檻 5m，誤差更大時精確
    /// 閂本已降級、空間只剩 waiting 分類，不讓半徑
    /// 塌陷；未知以封頂保守計）＋決策區遠角超出
    /// 顯示範圍的 corner excess（hypot(max(顯示,
    /// roadExit),走廊半寬)−顯示，預設≈0.54m，
    /// roadExit 熱調大時同步收緊）。判定半徑=
    /// cacheValidRadiusM−本項，預設≈19.46m。
    static func spatialGPSTermM(
        accuracyM: Double,
        hot: HotParameters = .defaults) -> Double {
        let gps = accuracyM.isFinite && accuracyM >= 0
            ? min(accuracyM,
                  Parameters.gpsExtendMaxAccuracyM)
            : Parameters.gpsExtendMaxAccuracyM
        let cornerExcess = max(
            hypot(max(Parameters.displayRoadM, hot.roadExitM),
                  Parameters.corridorHalfM)
                - Parameters.displayRoadM, 0)
        return gps + cornerExcess
    }

    /// maybeQuery 方向（prefetch/徑向速度）可用
    /// course：定位新鮮（≤locExpiry，過期 course
    /// 不前移中心）且對齊品質 courseAcc≤25° 或
    /// 已入 course 閂（容忍期）；原 ≤45° 硬上限
    /// 直接用是繞過，粗 course 前移中心會把覆蓋
    /// 佈到錯誤方向。
    static func courseUsableForQuery(
        courseAccuracyDeg: Double, latched: Bool,
        locAgeS: Double) -> Bool {
        locAgeS.isFinite
            && locAgeS <= Parameters.locExpiryS
            && courseAccuracyDeg.isFinite
            && courseAccuracyDeg >= 0
            && (courseAccuracyDeg
                    <= Parameters.courseEnterMaxAccuracyDeg
                || (latched
                    && courseAccuracyDeg
                        <= Parameters.courseMaxAccuracyDeg))
    }

    /// 依速度封頂最小間隔：移動中（≥1m/s）間隔不得
    /// 超過「走到空間失效的預估時間－延遲預算」，
    /// (shift+有效半徑−GPS項)/速度－3s；fair 18s/
    /// 低電量24s/serious 36s 都被封到覆蓋安全值，
    /// 下限 loadFloor 防429。慢行/靜止/速度不可信
    /// 不以速度封頂（速度不可信的盲區由排程
    /// dueByMove 改 interval floor 補，見下）。
    static func effectiveQueryIntervalS(
        loadIntervalS: Double, loadFloorS: Double,
        speedMps: Double?, speedAccuracyMps: Double?,
        centerShiftM: Double, accuracyM: Double = 0,
        hot: HotParameters = .defaults) -> Double {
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
            + hot.cacheValidRadiusM
            - spatialGPSTermM(accuracyM: accuracyM, hot: hot)) / speed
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
    /// 無快取/TTL到期、移動達觸發、預測延遲預算內
    /// 跨空間半徑、或空間失效（含遲滯帶）持續≥3s
    /// 覆寫靜止觸發；閘門=精度、定位年齡≤15s、退避、
    /// 在途、降載停查、有效間隔（速度封頂＋達觸發/
    /// 空間失效繞過至 interval floor，靜止查詢冷卻
    /// 30s 保留）。速度不可信時不做位移推導速度，
    /// 改以達觸發即 floor 使查詢在空間失效前發出
    /// （不做 prefetch shift/靜止判定）。未確認移動
    /// 者須後續新 fix 持續3s（跳點確認，計時器拿
    /// 同一 fix 重算不算確認）。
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
        moveCandidateNewFix: Bool,
        spatialValid: Bool = true,
        spatialInvalidAgeS: Double = 0,
        hot: HotParameters = .defaults) -> QuerySchedule {
        let stationary = isStationary(
            speedMps: speedMps,
            speedAccuracyMps: speedAccuracyMps)
        let moving = isMovingConfirmed(
            speedMps: speedMps,
            speedAccuracyMps: speedAccuracyMps)
        let trigger = effectiveMoveTriggerM(
            accuracyM: accuracyM, stationary: stationary,
            hot: hot)
        let fresh = movedM != nil
            && now - lastSuccessAt <= Parameters.cacheTTLS
        let moved = movedM ?? .infinity
        let dueByMove = fresh && moved >= trigger
        let radial = radialSpeedMps
            ?? trustedSpeedMps(speedMps: speedMps,
                               speedAccuracyMps:
                                   speedAccuracyMps) ?? 0
        let spatialRadiusM = hot.cacheValidRadiusM
            - spatialGPSTermM(accuracyM: accuracyM, hot: hot)
        let dueByPrediction = fresh && moving && radial > 0.5
            && moved + radial * Parameters.queryLatencyBudgetS
                >= spatialRadiusM
        // 空間失效持續≥3s 覆寫靜止觸發（遲滯帶
        // 18–20m 同理）：靜止死區不再等 TTL；候選
        // 確認 3s＋冷卻 30s 下方保留，觸發本身不降。
        let dueBySpatial = fresh && !spatialValid
            && spatialInvalidAgeS.isFinite
            && spatialInvalidAgeS
                >= Parameters.spatialInvalidOverrideS
        let due = !fresh || dueByMove || dueByPrediction
            || dueBySpatial
        var interval = effectiveQueryIntervalS(
            loadIntervalS: loadIntervalS, loadFloorS: loadFloorS,
            speedMps: speedMps,
            speedAccuracyMps: speedAccuracyMps,
            centerShiftM: centerShiftM, accuracyM: accuracyM,
            hot: hot)
        // 達移動觸發或已空間失效：間隔封頂 interval
        // floor，查詢在空間失效前發出（速度不可信
        // 盲區同此，不推導速度）；靜止跳點除外，
        // 靜止走確認＋冷卻，不拿跳點繞降載。
        if fresh, !stationary,
           dueByMove || moved > spatialRadiusM {
            interval = min(interval, loadFloorS)
        }
        if stationary, dueByMove || dueBySpatial {
            interval = max(
                interval,
                Parameters.stationaryQueryMinIntervalS)
        }
        let needsConfirm = dueByMove
            || (stationary && dueBySpatial)
        let confirmed = moving || !needsConfirm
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

    /// 空間有效遲滯閂：有效時 >有效半徑−GPS項才
    /// 失效，失效後 ≤恢復半徑−GPS項才恢復（見
    /// cacheValidEnterRadiusM/spatialGPSTermM）。
    static func updateSpatialLatch(
        previous: Bool, distFromCenterM: Double,
        accuracyM: Double = 0,
        hot: HotParameters = .defaults) -> Bool {
        guard distFromCenterM.isFinite else { return false }
        let gpsTerm = spatialGPSTermM(accuracyM: accuracyM, hot: hot)
        return previous
            ? distFromCenterM <= hot.cacheValidRadiusM - gpsTerm
            : distFromCenterM <= hot.cacheValidEnterRadiusM
                - gpsTerm
    }

    /// waiting 原因（DTO waitingReason rawValue）：
    /// 查詢中/退避中/定位精度不足/降載/定位中分流，
    /// 文案與 DTO 同源，不再一律「過期或查詢中」。
    enum WaitingReason: String, Equatable, Sendable {
        case locating, querying, backoff, poorAccuracy, loadShed
    }

    /// 授權問題（第21項前半，DTO/State
    /// authorizationIssue rawValue）：拒絕/受限/精確
    /// 定位關閉/尚未決定分流，不得一律「定位中」
    /// 永遠等不到、也不得精確關閉靜默死亡只剩
    /// 「精度不足」。denied/restricted/reducedAccuracy
    /// 須引導至系統設定（ContentView 按鈕）；
    /// notDetermined 等系統授權框，不引導設定。
    enum AuthorizationIssue: String, Equatable, Sendable {
        case denied, restricted, reducedAccuracy, notDetermined
    }

    /// 授權判定（純函式）：未授權先於精確度；
    /// 已授權但 reducedAccuracy（精確位置關閉）同樣
    /// 不可用——粗略座標查 30m 車路無意義且不得
    /// 送出查詢。authorized+fullAccuracy 才 nil。
    static func authorizationIssue(
        status: CLAuthorizationStatus,
        accuracy: CLAccuracyAuthorization)
        -> AuthorizationIssue? {
        switch status {
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        case .authorizedWhenInUse, .authorizedAlways:
            return accuracy == .reducedAccuracy
                ? .reducedAccuracy : nil
        @unknown default: return .restricted
        }
    }

    /// 授權文案（與 DTO authorizationIssue 同源）：
    /// 明示縮回 6 公尺與下一步，不假裝定位中。
    static func authorizationText(
        _ issue: AuthorizationIssue,
        deferred: Bool = false) -> String {
        switch issue {
        case .denied:
            return "前方車路：定位未授權，道路層已縮回 "
                + "6 公尺，請至系統設定開啟定位授權"
        case .restricted:
            return "前方車路：定位受系統限制，道路層已"
                + "縮回 6 公尺，請至系統設定檢查定位限制"
        case .reducedAccuracy:
            return "前方車路：精確定位已關閉，道路層已"
                + "縮回 6 公尺，請至系統設定開啟精確位置"
        case .notDetermined:
            // 第28項：偵測中開啟只登記待請求，系統授權
            // 框延至停止且回前景才跳，不暫停偵測；文案
            // 明示時機，不假裝授權框已在等待使用者。
            return deferred
                ? "前方車路：定位授權待停止偵測後請求，"
                    + "道路層維持 6 公尺"
                : "前方車路：等待定位授權，道路層維持 "
                    + "6 公尺"
        }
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

    /// 完整查詢（含父 relation out body）失敗是否可
    /// 立即改查 way-only 降級：200 但內容不可用
    /// （remark/maxsize 撐爆/串流超量/解析失敗）、
    /// 400（站別查詢限制）、408/504（查詢逾時）多半
    /// 是 relation 成員清單膨脹，拿掉 relation 的小
    /// 查詢可能成功，整層不被父 relation 打死。
    /// Retry-After>0 絕不立即降級重打（同站換站都
    /// 不行，伺服器承諾優先）：呼叫端走
    /// handleQueryFailure 記 endpoint block 原值＋
    /// global wait 夾 300s，並設退避後 way-only
    /// 意圖，退避後首查 way-only（重查另受 interval
    /// floor 把關）。429/離線/傳輸/其餘 5xx 走原
    /// 退避/輪替。已是 way-only 不再降級（防迴圈）。
    /// 降級成功只代表 way 路面可用，multipolygon
    /// 路面與父 relation 限制缺席，queryDetail 明示
    /// degraded=wayOnly。
    static func shouldDegradeToWayOnly(
        code: Int, parseFailed: Bool,
        alreadyWayOnly: Bool,
        urlErrorCode: Int? = nil,
        retryAfterS: Double? = nil) -> Bool {
        if let retryAfterS, retryAfterS.isFinite,
           retryAfterS > 0 { return false }
        if alreadyWayOnly { return false }
        if code == 200 { return parseFailed }
        // transport 總期限逾時（-1001）同 408/504：
        // 可能是成員清單膨脹拖爆，小查詢可能成功。
        if urlErrorCode == NSURLErrorTimedOut { return true }
        return code == 400 || code == 408 || code == 504
    }

    /// 本地取消（busy 槽位占用/cancelled 主動取消）：
    /// 不是伺服器/網路失敗，不計 streak、不輪替、
    /// 不 backoff、不觸發 way-only 降級、不吃節流。
    static func isLocalCancel(note: String?,
                              urlErrorCode: Int?) -> Bool {
        note == "busy" || note == "cancelled"
            || urlErrorCode == NSURLErrorCancelled
    }

    /// 429/Retry-After 持久化紀錄（per-host）：只存
    /// endpoint 識別與時間，不存座標/查詢內容。重啟
    /// 後 remaining=clamp(deadline-now,0,durationS)
    /// 轉連續時鐘：往後調鐘 remaining 夾 durationS
    /// 不延長；往前調鐘可縮短/繞過（牆鐘持久化固有
    /// 殘留，執行中改鐘用連續時鐘不受影響）。
    struct EndpointBlockRecord: Equatable, Sendable {
        var host: String
        var issuedAtEpoch: Double
        var durationS: Double
        var deadlineEpoch: Double
    }
    static func makeBlockRecord(
        host: String, issuedAtEpoch: Double,
        durationS: Double) -> EndpointBlockRecord? {
        guard !host.isEmpty, issuedAtEpoch.isFinite,
              issuedAtEpoch > 0, durationS.isFinite,
              durationS > 0 else { return nil }
        let d = min(durationS,
                    Parameters.retryAfterEndpointMaxS)
        return EndpointBlockRecord(
            host: host, issuedAtEpoch: issuedAtEpoch,
            durationS: d,
            deadlineEpoch: issuedAtEpoch + d)
    }
    /// 載入驗證：損壞（非有限/負 duration/deadline
    /// 不晚於 issued）回 nil 丟棄；deadline 超過
    /// issued+duration 夾限到 issued+duration；
    /// 過期回 nil。回傳 remaining 秒（>0）。
    static func blockRemainingS(
        _ r: EndpointBlockRecord,
        nowEpoch: Double) -> Double? {
        guard !r.host.isEmpty,
              r.issuedAtEpoch.isFinite,
              r.issuedAtEpoch > 0,
              r.durationS.isFinite, r.durationS > 0,
              r.deadlineEpoch.isFinite,
              r.deadlineEpoch > r.issuedAtEpoch,
              nowEpoch.isFinite else { return nil }
        let duration = min(
            r.durationS, Parameters.retryAfterEndpointMaxS)
        let deadline = min(r.deadlineEpoch,
                           r.issuedAtEpoch + duration)
        let remaining = min(max(deadline - nowEpoch, 0),
                            duration)
        return remaining > 0 ? remaining : nil
    }
    /// 全域 backoff 持久化同法，duration 夾 300s。
    static func globalBackoffRemainingS(
        issuedAtEpoch: Double, durationS: Double,
        deadlineEpoch: Double,
        nowEpoch: Double) -> Double? {
        guard let r = makeBlockRecord(
            host: "-", issuedAtEpoch: issuedAtEpoch,
            durationS: min(durationS,
                           Parameters.backoffMaxS)),
            deadlineEpoch.isFinite,
            deadlineEpoch > issuedAtEpoch else { return nil }
        let clamped = EndpointBlockRecord(
            host: "-", issuedAtEpoch: r.issuedAtEpoch,
            durationS: r.durationS,
            deadlineEpoch: min(deadlineEpoch,
                               r.deadlineEpoch))
        return blockRemainingS(clamped, nowEpoch: nowEpoch)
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

    /// 懲罰衰減動作（純函式）：衰減只重置 streak/
    /// endpoint 偏好；未到期 global backoff
    /// （remaining>0）不得清 backoff 與持久化
    /// record——重啟後 lastAttemptAt 未持久化恆為
    /// 遠古，衰減若清 global 即繞過 Retry-After
    /// 全域等待。per-endpoint deadline 永不衰減。
    static func penaltyDecayAction(
        lastAttemptAt: TimeInterval, now: TimeInterval,
        globalBackoffRemainingS: Double)
        -> (resetStreak: Bool, clearGlobalBackoff: Bool) {
        guard shouldDecayPenalty(
            lastAttemptAt: lastAttemptAt, now: now)
        else { return (false, false) }
        let remaining = globalBackoffRemainingS.isFinite
            ? globalBackoffRemainingS : 0
        return (true, remaining <= 0)
    }

    /// waiting 下次可查秒數（純函式）：排程間隔、
    /// way-only 意圖 notBefore、跳點候選確認剩餘、
    /// 全站 endpoint 解封、全域退避取最大，不低報
    /// 等待（waitingInfo 與鏡像共用同一公式）。
    static func waitingNextQueryInS(
        intervalInS: Double, wayOnlyInS: Double,
        candidateConfirmInS: Double,
        endpointBlockedInS: Double,
        backoffInS: Double) -> Double {
        [intervalInS, wayOnlyInS, candidateConfirmInS,
         endpointBlockedInS, backoffInS]
            .map { $0.isFinite ? $0 : 0 }
            .max() ?? 0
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
        return "PedestrianAlert/\(clean.isEmpty ? "0.1.4" : clean)"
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
    /// 多邊形包圍盒（record 建構算一次共用）：depth/
    /// sideHint/qualifying/covered/空間 cull 全以此
    /// 預濾，不再逐次 map lat/fwd 重掃。預濾皆語意
    /// 等價：bbox 不交相關盒者不可能貢獻該判定。
    struct PolyBBox: Equatable, Sendable {
        var minLat: Double; var maxLat: Double
        var minFwd: Double; var maxFwd: Double
        init(minLat: Double, maxLat: Double,
             minFwd: Double, maxFwd: Double) {
            self.minLat = minLat; self.maxLat = maxLat
            self.minFwd = minFwd; self.maxFwd = maxFwd
        }
        init(_ poly: [Pt]) {
            var loLat = Double.infinity, hiLat = -Double.infinity
            var loFwd = Double.infinity, hiFwd = -Double.infinity
            for p in poly {
                loLat = min(loLat, p.lat); hiLat = max(hiLat, p.lat)
                loFwd = min(loFwd, p.fwd); hiFwd = max(hiFwd, p.fwd)
            }
            self.init(minLat: loLat, maxLat: hiLat,
                      minFwd: loFwd, maxFwd: hiFwd)
        }
        func intersects(latLo: Double, latHi: Double,
                        fwdLo: Double, fwdHi: Double) -> Bool {
            maxLat >= latLo && minLat <= latHi
                && maxFwd >= fwdLo && minFwd <= fwdHi
        }
        var containsOrigin: Bool {
            minLat <= 0 && maxLat >= 0
                && minFwd <= 0 && maxFwd >= 0
        }
        /// bbox 到原點距離（原點在盒內為 0）。
        var originDistanceM: Double {
            hypot(max(minLat, -maxLat, 0),
                  max(minFwd, -maxFwd, 0))
        }
        /// 相關盒（display lat/fwd ∪ 走廊 ∪ 原點）：
        /// 不交且不含原點者不進 depth/side/qualifying/
        /// display（seenKeys 照插保遲滯鏈）。
        func intersectsRelevantBox(
            hot: HotParameters = .defaults) -> Bool {
            containsOrigin || intersects(
                latLo: -Parameters.displayLatM,
                latHi: Parameters.displayLatM,
                fwdLo: Parameters.displayFwdMinM,
                fwdHi: max(Parameters.displayRoadM,
                           hot.roadExitM))
        }
        /// bbox 等距擴張（中心線丟棄下界：原始點
        /// bbox 擴半寬×miter 上限才是路面可能範圍）。
        func expanded(by m: Double) -> PolyBBox {
            let d = m.isFinite ? max(m, 0) : 0
            return PolyBBox(minLat: minLat - d,
                            maxLat: maxLat + d,
                            minFwd: minFwd - d,
                            maxFwd: maxFwd + d)
        }
        /// 決策區相關性（incomplete 兩級）：走廊矩形
        /// lat±0.9、fwd[0, exit] 以朝向誤差 θ 旋轉後
        /// 的包圍盒（lat 半寬 0.9·cosθ+exit·sinθ、
        /// fwd [−0.9·sinθ, exit·cosθ+0.9·sinθ]）再以
        /// GPS acc 擴張；或原點 acc 圓。headingAcc
        /// 未知/非有限保守用半徑 exit+acc 的圓盤
        /// （真朝向任意時決策區必在盤內），不假 Far。
        /// 丟棄幾何 bbox 交此區才 Relevant。
        func intersectsDecisionZone(
            accuracyM: Double,
            headingAccuracyDeg: Double? = nil,
            hot: HotParameters = .defaults) -> Bool {
            let acc = accuracyM.isFinite
                ? max(accuracyM, 0) : 0
            guard let headingAccuracyDeg,
                  headingAccuracyDeg.isFinite else {
                return originDistanceM
                    <= hot.roadExitM + acc
            }
            let theta = min(max(headingAccuracyDeg, 0), 90)
                * Double.pi / 180
            if theta >= Double.pi / 2 - 1e-12 {
                return originDistanceM
                    <= hot.roadExitM + acc
            }
            let c = cos(theta), sn = sin(theta)
            let half = Parameters.corridorHalfM * c
                + hot.roadExitM * sn + acc
            return intersects(
                latLo: -half, latHi: half,
                fwdLo: -Parameters.corridorHalfM * sn - acc,
                fwdHi: hot.roadExitM * c
                    + Parameters.corridorHalfM * sn + acc)
                || originDistanceM <= acc
        }
    }
    /// 決策區離原點最遠距離（走廊遠角）：parse
    /// 丟棄距離三角不等式判 Far 的門檻半徑。
    static func decisionZoneRadiusM(
        accuracyM: Double,
        hot: HotParameters = .defaults) -> Double {
        let acc = accuracyM.isFinite ? max(accuracyM, 0) : 0
        return hypot(hot.roadExitM + acc,
                     Parameters.corridorHalfM + acc)
    }
    /// 兩級 incomplete 分類（parse 側丟棄）：回傳
    /// (far, relevant)。relevanceUnknown 或距離
    /// 未知保守 Relevant；距離已知時以三角不等式
    /// 下界（丟棄距中心 − 使用者距中心）> 決策區
    /// 半徑才確定 Far。stride 偏差 ≤0.3 只 Far，
    /// >0.3 以其位置距離同法判、未知保守 Relevant。
    static func classifyIncomplete(
        incomplete: Bool,
        droppedNearestDistFromCenterM: Double?,
        relevanceUnknown: Bool,
        strideMaxDeviationM: Double?,
        strideDeviationDistFromCenterM: Double?,
        userDistFromCenterM: Double,
        accuracyM: Double,
        hot: HotParameters = .defaults)
        -> (far: Bool, relevant: Bool) {
        var far = false, relevant = false
        let radius = decisionZoneRadiusM(
            accuracyM: accuracyM, hot: hot)
        func definitelyFar(_ distFromCenter: Double?) -> Bool {
            guard let d = distFromCenter, d.isFinite,
                  userDistFromCenterM.isFinite else {
                return false
            }
            return d - userDistFromCenterM > radius
        }
        if incomplete {
            if relevanceUnknown
                || !definitelyFar(
                    droppedNearestDistFromCenterM) {
                relevant = true
            } else {
                far = true
            }
        }
        // stride 偏差未知以 .infinity 編碼（parse 算
        // 不出時填入，見 parse noteStrideUnknown）：
        // 非有限/負值一律 Relevant，不被遠處丟棄洗掉。
        if let dev = strideMaxDeviationM {
            if !dev.isFinite || dev < 0 {
                relevant = true
            } else if dev > 0,
                      dev <= Parameters.simplifyMaxDeviationM {
                far = true
            } else if dev > 0, definitelyFar(
                strideDeviationDistFromCenterM) {
                far = true
            } else if dev > 0 {
                relevant = true
            }
        }
        return (far, relevant)
    }
    /// 背景 evaluate 派工最小間隔（start-to-start）：
    /// max(load 間隔, min(2s, 1.5×上次耗時))，
    /// duty≤66%。耗時未知/非有限以 load 間隔為準，
    /// 不臆測退避。recompute 節流不用本公式（只
    /// load 間隔保 pending 新鮮），duty 只在此把關。
    static func evaluateDispatchIntervalS(
        loadIntervalS: Double,
        lastDurationS: Double) -> Double {
        let load = loadIntervalS.isFinite
            ? max(loadIntervalS, 0) : 0
        guard lastDurationS.isFinite, lastDurationS > 0
        else { return load }
        return max(load, min(
            Parameters.evaluateDispatchMaxIntervalS,
            1.5 * lastDurationS))
    }
    /// 背景 evaluate 完成決策（純函式）：publish
    /// （degraded=錨點 2–5s 只降級發布）/skipStale
    /// （錨點 >5s 不發布）/invalid(reason)。只有
    /// publish 與 skipStale 推進遲滯鏈並注入
    /// pending；invalid 一律不注入任何閂（pending
    /// 保留自己快照）。invalid 分 globalGate（全域
    /// 閘門：停用/世代/epoch/降載停查/授權/失敗/
    /// 快取 TTL/目前空間失效——pending 同受影響，
    /// 丟 pending＋force 降級 recompute、不派）與
    /// localStale（本筆快照與目前 center/ways 不
    /// 一致——pending 可能已是新快照，派 pending）。
    enum EvaluationInvalidReason: Equatable, Sendable {
        case globalGate, localStale
    }
    enum EvaluationCompletionDecision: Equatable, Sendable {
        case publish(degraded: Bool)
        case skipStale
        case invalid(EvaluationInvalidReason)
        /// 是否推進遲滯鏈（publish/skipStale 才推進）。
        var advancesLatches: Bool {
            switch self {
            case .publish, .skipStale: return true
            case .invalid: return false
            }
        }
    }
    static func evaluationCompletionDecision(
        globalGate: Bool, localStale: Bool,
        anchorAgeS: Double)
        -> EvaluationCompletionDecision {
        if globalGate { return .invalid(.globalGate) }
        if localStale { return .invalid(.localStale) }
        if anchorAgeS
            > Parameters.degradedProjectionMaxAnchorAgeS {
            return .skipStale
        }
        return .publish(
            degraded: anchorAgeS
                > Parameters.staleProjectionAnchorAgeS)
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
    struct Segment: Equatable, Sendable {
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
    struct NearestInfo: Equatable, Sendable {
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
        /// onRoad/nearest 分離，不報距離、不擴大雷達顯示；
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
        // --- 結構化顯示語意（PiP/DTO 單一判定）---
        // nearestRoadM 保留 raw（未平滑、precise 把關）
        // 語意不污染；顯示數字另欄：displayNearestM
        // 為平滑值量化 0.1m，uncertaintyM 為不確定度
        // 向上捨入 0.1m（不低報誤差）。distanceKind
        // 由原生 distanceDisplay 單一判定：
        // integer（precise 且 uncertainty≤1.5 才可印
        // 單點整數）/interval（區間 lo/hi）/unknown
        // （無法定距）/onRoad/footEdge（路緣貼腳）/
        // sideOnly（只有側邊、不報距離）/none（無
        // 距離宣稱）。intervalLoM/HiM 只供原生 PiP
        // 組短句，不進 DTO（Web 用 statusText 區間）。
        // sideDirection=left/right/center 與
        // sideShallow 為側邊結構化方向，消費端不得
        // 再從 statusText 猜左右；無側邊為 nil/false。
        var displayNearestM: Double? = nil
        var uncertaintyM: Double? = nil
        var distanceKind: String = "none"
        var intervalLoM: Double? = nil
        var intervalHiM: Double? = nil
        var sideDirection: String? = nil
        var sideShallow: Bool = false
        var headingDeg: Double? = nil
        var headingAccuracyDeg: Double? = nil
        // --- 第29項結構化診斷欄位（不進 DTO/JS 契約，
        // 只供 map log 與 export 摘要；值一律無空白
        // token，固定格式見 mapLogLine）---
        /// evaluate 原始 nearest（精確/車路閂把關前）：
        /// 不精確時 nearestRoadM 被吞為 nil，靠本欄
        /// 才看得出「有路但不精確」與「真的沒路」。
        var rawNearestRoadM: Double? = nil
        /// 精度遲滯閂當下值（poorGPS 原因判讀）。
        var precise: Bool = false
        /// nearest/段未顯示的抑制原因 token：none/
        /// imprecise/roadLatch/holdAbsent/sideOnly/
        /// incomplete/cacheExpired/spatialExpired/
        /// headingUnknown/locExpired/noLocation/
        /// failure/loadShed/waiting/off。
        var suppressionReason: String = "off"
        /// 快取年齡整秒（連續時鐘，含睡眠）；無成功
        /// 快取為 nil。整秒使靜止時 State 每秒一變、
        /// export 摘要年齡不凍結（log 閘門以 10s 桶）。
        var cacheAgeS: Int? = nil
        var cacheWays: Int = 0
        var cacheIncomplete: Bool = false
        /// 兩級 incomplete（diag/DTO）：Far=丟棄幾何
        /// 確定不交決策區，只診斷不影響 status；
        /// Relevant=可能交決策區，擋 noRoad（無正
        /// 證據降 waiting、有正證據文案加後綴）。
        /// cacheIncomplete 為任一級（相容舊欄）。
        var incompleteFar: Bool = false
        var incompleteRelevant: Bool = false
        /// 朝向來源 token：course/true/magnetic/none
        /// （HeadingSource rawValue 或 none）。
        var headingSource: String = "none"
        /// 查詢狀態拆欄（舊 queryStatus 混雜 phase/
        /// host/detail/load 一串）：phase 固定集合
        /// idle/querying/ok/offline/error/circuitOpen/
        /// endpointBlocked/locationError/degradedWayOnly；
        /// detail 為無空白 k=v 以逗號串接，load 另欄。
        var queryPhase: String = "idle"
        var queryHost: String = "-"
        var queryDetail: String = "-"
        var loadLabel: String = "nominal"
        /// evaluate 觸發診斷固定序 k:v 逗號串（ways/
        /// rec/front/qual/side/inside 與 miss* 計數，
        /// 見 evaluateDetailed）；未評估為 "-"。
        var triggerDiag: String = "-"
        /// waiting 原因分流（WaitingReason rawValue）與
        /// 退避/間隔等待的約略重試秒數；非 waiting 為 nil。
        /// DTO 同名欄位帶出，JS 驗證後顯示/降級。
        var waitingReason: String? = nil
        var retryInS: Int? = nil
        /// 授權問題（AuthorizationIssue rawValue）：
        /// ContentView 據此顯示系統設定引導按鈕，
        /// DTO 同名欄位帶出供 JS 合成文案；無問題
        /// 或關閉為 nil。
        var authorizationIssue: String? = nil
        // 新鮮度錨點：算出本狀態的最舊輸入時刻（定位/朝向
        // 取小者；純事件狀態如失敗/等待為事件時刻）。
        // 發布、節流補送都不得重蓋章，否則舊投影被洗成新鮮。
        var updatedUptime: TimeInterval = 0
        var statusText: String = "前方車路：關閉"
        static let off = State()

        /// VoiceOver 車路文案（第23項）：原生備援/狀態條/
        /// PiP 雷達圖 accessibilityLabel 共用，與 WebUI
        /// 膠囊同一可見謂詞（bridge.js roadStatusVisible）：
        /// off/未偵測/精確 noRoad 回 nil 不噪音；錨點逾
        /// freshnessWindowS 不沿用舊 statusText 冒充即時，
        /// 改過期降級文案（同 WebBridge DTO 全閘）。顯示
        /// 擴大到 10m 時明示僅地圖道路層、障礙偵測上限
        /// 仍 6m，不讓顯示擴大暗示 6–10m 已偵測。
        func accessibilityText(isRunning: Bool,
                               nowUptime: TimeInterval)
            -> String? {
            guard isRunning, status != "off" else { return nil }
            guard nowUptime - updatedUptime
                    <= Parameters.freshnessWindowS else {
                return "前方車路：資料過期，雷達顯示維持 "
                    + "6 公尺，未提示不代表無路口"
            }
            let degradedTag = statusText.contains("誤差")
                || statusText.contains("磁北")
                || statusText.contains("無法定距")
            let visible = displayRangeM > 6 || onRoad
                || sideRoad
                || ["poorGPS", "onRoad", "sideRoad",
                    "headingUnknown", "waiting", "error"]
                    .contains(status)
                || (status == "noRoad" && degradedTag)
            guard visible, !statusText.isEmpty else { return nil }
            var text = statusText
            if displayRangeM > 6,
               !text.contains("未偵測"),
               !text.contains("偵測上限") {
                text += "。雷達顯示擴大至 10 公尺僅為地圖"
                    + "道路層，障礙偵測上限仍為 6 公尺，"
                    + "6 到 10 公尺未偵測，不代表安全"
            }
            return text
        }
    }

    /// map 診斷 log 固定格式（第29項）：欄位順序與
    /// 精度固定、nil 一律 "-"、值無空白（token 欄
    /// 寫入端保證，formatter 再把空白壓成 "_" 防
    /// 偽造欄位）。v=1 為格式版號，改欄位須升版。
    /// rawNearestM 與 nearestM 並列：不精確被吞的
    /// 原始距離看得見；suppress 說明吞的原因。
    static func mapLogLine(_ s: State) -> String {
        func tok(_ v: String?) -> String {
            guard let v, !v.isEmpty else { return "-" }
            return v.replacingOccurrences(of: " ", with: "_")
        }
        func f1(_ v: Double?) -> String {
            v.flatMap { $0.isFinite
                ? String(format: "%.1f", $0) : nil } ?? "-"
        }
        func f0(_ v: Double?) -> String {
            v.flatMap { $0.isFinite
                ? String(format: "%.0f", $0) : nil } ?? "-"
        }
        func b(_ v: Bool) -> String { v ? "1" : "0" }
        return "map v=1 status=\(tok(s.status))"
            + " onRoad=\(b(s.onRoad))"
            + " sideRoad=\(b(s.sideRoad))"
            + " precise=\(b(s.precise))"
            + " suppress=\(tok(s.suppressionReason))"
            + " nearestM=\(f1(s.nearestRoadM))"
            + " rawNearestM=\(f1(s.rawNearestRoadM))"
            + " accM=\(f0(s.accuracyM))"
            + " headingDeg=\(f0(s.headingDeg))"
            + " headingAccDeg=\(f0(s.headingAccuracyDeg))"
            + " headingSrc=\(tok(s.headingSource))"
            + " widthSrc=\(tok(s.widthSource))"
            + " widthM=\(f1(s.nearestWidthM))"
            + " cacheAgeS=\(s.cacheAgeS.map(String.init) ?? "-")"
            + " cacheWays=\(s.cacheWays)"
            + " cacheIncomplete=\(b(s.cacheIncomplete))"
            + " queryPhase=\(tok(s.queryPhase))"
            + " queryHost=\(tok(s.queryHost))"
            + " queryDetail=\(tok(s.queryDetail))"
            + " load=\(tok(s.loadLabel))"
            + " wait=\(tok(s.waitingReason))"
            + " retryIn=\(s.retryInS.map(String.init) ?? "-")"
            + " rangeM=\(f0(s.displayRangeM))"
            + " segs=\(s.segments.count)"
            + " trig=\(tok(s.triggerDiag))"
    }

    /// map log 閘門鍵（第29項）：變化才記、不刷屏。
    /// 距離以 1m 桶、cacheAge 以 10s 桶、queryDetail
    /// 去掉 retryIn=Ns 倒數（退避中不逐秒記），其餘
    /// 診斷欄（suppress/headingSrc/precise/query 拆欄/
    /// cacheIncomplete）任一變化都記——舊閘門只看
    /// status/nearest 桶/queryStatus 整串，不精確
    /// rawNearest 與抑制原因變化被吞。
    static func mapLogGateKey(_ s: State) -> String {
        func bucket(_ v: Double?) -> Int {
            v.flatMap { $0.isFinite ? Int($0) : nil } ?? -1
        }
        let detail = s.queryDetail
            .split(separator: ",")
            .filter { !$0.hasPrefix("retryIn=") }
            .joined(separator: ",")
        return [s.status, String(s.onRoad),
                String(s.sideRoad), String(s.precise),
                s.suppressionReason,
                String(bucket(s.nearestRoadM)),
                String(bucket(s.rawNearestRoadM)),
                s.widthSource ?? "-",
                s.headingSource, s.queryPhase,
                s.queryHost, detail, s.loadLabel,
                s.waitingReason ?? "-",
                String((s.cacheAgeS ?? -1) / 10),
                String(s.cacheIncomplete),
                String(Int(s.displayRangeM)),
                String(s.segments.count)]
            .joined(separator: "|")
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
        /// 有路時照顯示（正證據），queryDetail 標示。
        var incomplete: Bool = false
        /// 被截斷/預算丟掉的可用幾何中，離查詢中心
        /// 最近的距離（公尺，抽樣段距離近似）。供
        /// 兩級 incomplete 判相關性：incomplete 且本值
        /// 為 nil＝丟棄距離未知（預算在排名前耗盡/
        /// way-only 缺 relation），必須視為相關；
        /// 有值時由消費端以覆蓋半徑判是否相關。
        var droppedNearestDistFromCenterM: Double? = nil
        /// 無法判定相關性的丟棄（geometryBudget 原始
        /// 序截斷、relation 預算、洞超限整 way 隔離、
        /// way-only 缺 relation 等）：保守 Relevant，
        /// 不得以 droppedNearest 距離降為 Far。
        /// parse 未填時預設 false；但 incomplete 且
        /// droppedNearest 為 nil 仍視為 Relevant，
        /// way-only 只標 incomplete 亦等同 Relevant。
        var incompleteRelevanceUnknown: Bool = false
        /// stride 抽稀弦偏差最大值（公尺）與該偏差
        /// 位置離查詢中心距離：偏差 ≤0.3 只 diag
        /// （Far），>0.3 且可能交決策區才 Relevant。
        /// parse 背景檢查未填時 nil，不臆測。
        var strideMaxDeviationM: Double? = nil
        var strideDeviationDistFromCenterM: Double? = nil
    }

    /// 角度遲滯狀態：每中心線路段一筆。鍵含 OSM id、段序與
    /// 端點指紋（相對查詢中心，量化0.1m）：使用者移動/轉向
    /// 不變鍵；重查換中心或幾何改變即新鍵、重新以進門檻判定。
    struct SegmentKey: Hashable, Sendable {
        var id: Int64
        var index: Int
        var ax: Int; var ay: Int; var bx: Int; var by: Int
    }
    enum AngleMode: Sendable { case shallow, diagonal, cross }

    /// 側邊弱提示：路緣進走廊 ±0.9m 且在前方、但中心線
    /// 交集未合格（平行側路 lat0.2、T字出口止於側邊）。
    /// direction=left/right/center（走廊內重心側）；
    /// shallow=與前向夾角 <15°（平行路/人行道偏航），
    /// 文案降級；edgeLatM 為走廊內最靠中心線的路緣 lat
    /// （帶號），frontFwdM 為走廊內最近 fwd——兩者只供
    /// 排序/除錯，文案不報距離（不假報）。
    struct SideHint: Equatable, Sendable {
        var direction: String
        var shallow: Bool
        var edgeLatM: Double
        var frontFwdM: Double
    }

    /// 幾何觸發遲滯狀態（呼叫端跨輪持有、stop 時清）：
    /// 角度模式、中心線交集已觸發路段（進0.5/退0.25）、
    /// 側邊提示已觸發路段（進9.5/退10.5）、onRoad 閂
    /// （深入>0.3進、出邊緣外退）。每輪修剪未見路段。
    struct TriggerState: Sendable {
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
    struct Evaluation: Sendable {
        var segments: [Segment]
        var nearest: Double?
        var nearestInfo: NearestInfo?
        var onRoadInfo: NearestInfo?
        var onRoad: Bool
        var onRoadDepthM: Double
        var sideHint: SideHint?
        /// 觸發診斷（第29項）：固定序 k:v 逗號串，
        /// 含 trigger miss 計數（missAngle/missShallow/
        /// missCovered/missArea/missCenter），供
        /// State.triggerDiag 與 map log。
        var triggerDiag: String = "-"
        /// 兩級 incomplete 本輪判定（parse 丟棄＋
        /// evaluate 隔離/預算合併，見 State 同名字段）。
        var incompleteFar: Bool = false
        var incompleteRelevant: Bool = false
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
    /// 生命週期（第32項後半核對補齊）：standalone key
    /// 非 no 值＝該路尚未通車（construction/proposed/
    /// planned）或已不存在（disused…erased），accept
    /// 一律拒。日期 key 不進 enumKeys（normEnum 會把
    /// 2027-01-01 的連字號併成底線），只進 filterKeys
    /// 供 relation 繼承、值原樣保留供日期判定。
    static let lifecycleKeys: Set<String> = [
        "disused", "abandoned", "razed", "demolished",
        "destroyed", "removed", "nonexistent", "ruined",
        "erased", "construction", "proposed", "planned"]
    /// 前綴形 X:highway 與現行 highway 並存時只拒
    /// 「已不存在」組：proposed:/construction:/was:/
    /// former:/historic:highway 是既有路的未來/過去
    /// 分類，路本身還在，拒了會漏真路。
    private static let lifecycleGonePrefixes: Set<String> = [
        "disused", "abandoned", "razed", "demolished",
        "destroyed", "removed", "nonexistent", "ruined",
        "erased"]
    private static let enumKeys: Set<String> = Set([
        "highway", "area:highway", "service", "amenity", "bridge",
        "tunnel", "covered", "indoor", "location", "motorroad",
        "expressway", "type", "route", "man_made", "area",
    ]).union(lifecycleKeys)
    private static let filterKeys: Set<String> = Set([
        "bridge", "tunnel", "covered", "indoor", "location",
        "layer", "level", "motorroad", "expressway", "service",
        "amenity", "man_made", "opening_date", "start_date",
        "end_date",
    ]).union(lifecycleKeys)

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
        if filterKeys.contains(k) || isAccessKey(k) {
            return true
        }
        // 前綴形生命週期（disused:highway 等）同屬過濾
        // 範圍：relation 帶前綴形時成員 way 不得繞過
        // （舊法 exact key 比對，前綴形不繼承）。
        guard let colon = k.firstIndex(of: ":") else {
            return false
        }
        let head = String(k[..<colon])
        let rest = String(k[k.index(after: colon)...])
        return lifecycleKeys.contains(head)
            && (rest == "highway" || rest == "area:highway")
    }
    /// 已正規化版（parse 快取路徑）：base/extra 皆已
    /// normalizedTags，迴圈內不重跑正規化；extra 可先
    /// 過濾成 filter/access 子集再逐 member 重用。
    static func mergeNormalizedFilterTags(
        base: [String: String],
        extra: [String: String]) -> [String: String] {
        var out = base
        for (k, v) in extra where isFilterOrAccessKey(k) {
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

    /// OSM 日期標籤解析：YYYY / YYYY-MM / YYYY-MM-DD
    /// （可帶時間尾巴，取日期段），回該期起點（本機
    /// 時區午夜）。格式不合/月日越界回 nil（呼叫端
    /// 降級不殺）。多值 ";" 合併取最早一個可解析者
    /// 多值 ";"（正規化合併衝突）依限制優先取：
    /// opening/start 取最晚（最晚通車）、end 取最早
    /// （最早結束），latest 參數分流，不假裝已通車/
    /// 尚未結束。
    static func lifecycleDate(_ raw: String?,
                              latest: Bool) -> Date? {
        guard let raw else { return nil }
        var best: Date? = nil
        for part in raw.split(separator: ";") {
            let s = part.trimmingCharacters(in: .whitespaces)
            let datePart = s.split(separator: "T").first
                .map(String.init) ?? s
            let fields = datePart.split(
                separator: "-", omittingEmptySubsequences: false)
            guard fields.count >= 1, fields.count <= 3,
                  fields[0].count == 4,
                  let year = Int(fields[0]),
                  (1900...2200).contains(year)
            else { continue }
            var month = 1, day = 1
            if fields.count >= 2 {
                guard fields[1].count == 2,
                      let m = Int(fields[1]),
                      (1...12).contains(m) else { continue }
                month = m
            }
            if fields.count == 3 {
                guard fields[2].count == 2,
                      let d = Int(fields[2]),
                      (1...31).contains(d) else { continue }
                day = d
            }
            var comp = DateComponents()
            comp.year = year; comp.month = month; comp.day = day
            guard let date = Calendar.current.date(
                from: comp) else { continue }
            // Calendar 會把 2/31 進位成 3/3：回讀比對
            // 不符即爛日期，丟棄不誤判。
            let back = Calendar.current.dateComponents(
                [.year, .month, .day], from: date)
            guard back.year == year, back.month == month,
                  back.day == day else { continue }
            if best == nil || (latest ? date > best! : date < best!) {
                best = date
            }
        }
        return best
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
        // 生命週期（第32項後半）：standalone 非 no 值
        // 一律拒——尚未通車（construction/proposed/
        // planned，如 highway=residential+construction=
        // yes 施工中未開放）與已不存在（disused…
        // erased）都不畫成可走車路。highway 本身=
        // construction/proposed/planned 已由車路 token
        // 把關拒（不在 carHighways），此處補雙標籤形。
        for key in lifecycleKeys {
            if enumTokens(tags[key]).contains(
                where: { !groundNo.contains($0) }) { return false }
        }
        // 前綴形只拒已不存在組（理由見
        // lifecycleGonePrefixes）；值不論（disused:
        // highway=residential 即該路已停用）。
        for k in tags.keys where k.contains(":") {
            let head = k.split(separator: ":").first.map(String.init) ?? ""
            let rest = String(k.dropFirst(head.count + 1))
            if lifecycleGonePrefixes.contains(head),
               rest == "highway" || rest == "area:highway" {
                return false
            }
        }
        // 日期形生命週期：opening_date/start_date 在
        // 未來＝尚未通車不顯示；end_date 已過＝已結束
        // 不顯示。日期不精確（只到年/月）以該期起點
        // 判（opening_date=2027 今年內可能已開，不
        // 誤殺整年）；無法解析不殺（降級照舊顯示，
        // 不拿爛標籤刪真路）。
        for key in ["opening_date", "start_date"] {
            if let d = lifecycleDate(tags[key], latest: true),
               d > now {
                return false
            }
        }
        if let d = lifecycleDate(tags["end_date"], latest: false),
           d < now {
            return false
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

    /// 去重正規化點列（第32項後半去重強化）：量化
    /// 0.1m 後去連續重複（含首尾）與共線中間點——
    /// 舊鍵逐點原樣入鍵，同形段只要多一個 clip 交點/
    /// 共線節點、或兩頂點量化後撞在一起，鍵就不同、
    /// 去重失敗，雙表示殘留疊畫又擠封頂額度。
    private static func segmentNormalizedPts(
        _ poly: [Pt]) -> [[Int]] {
        var pts: [[Int]] = []
        for pt in poly {
            let q = [Int((pt.lat * 10).rounded()),
                     Int((pt.fwd * 10).rounded())]
            if pts.last != q { pts.append(q) }
        }
        if pts.count > 1, pts.first == pts.last {
            pts.removeLast()
        }
        // 共線中間點逐輪移除（量化整數叉積=0 且落在
        // 鄰點之間）；剩 <3 點不動（退化段鍵照舊）。
        var changed = true
        while changed, pts.count > 3 {
            changed = false
            for i in pts.indices {
                let prev = pts[(i + pts.count - 1) % pts.count]
                let cur = pts[i]
                let next = pts[(i + 1) % pts.count]
                let cross = (cur[0] - prev[0])
                    * (next[1] - prev[1])
                    - (cur[1] - prev[1])
                    * (next[0] - prev[0])
                let between = (cur[0] - prev[0])
                    * (cur[0] - next[0])
                    + (cur[1] - prev[1])
                    * (cur[1] - next[1]) <= 0
                if cross == 0, between {
                    pts.remove(at: i)
                    changed = true
                    break
                }
            }
        }
        return pts
    }

    /// 重複段鍵：正規化點列取旋轉/反向不變的字典序
    /// 最小序列。同形段（雙表示殘留、重複 way、
    /// relation/way 重出）只留一段，不擠
    /// maxSegments 封頂額度。
    private static func segmentPolygonKey(_ poly: [Pt]) -> [Int] {
        let pts = segmentNormalizedPts(poly)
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

    /// 近似重複段（鍵不同但實為同段）：雙表示寬度
    /// 微差/頂點抖動跨量化界（1.04 vs 1.06）、多一
    /// 個近共線頂點時鍵仍不同。判準：質心距 ≤0.25m、
    /// 面積差 ≤max(0.5, 15%)、且兩段每頂點到對方
    /// 邊界距離 ≤0.2m（雙向）——視覺上同一塊路面
    /// 才合併；相鄰車道/平行巷道質心差遠大於此，
    /// 不誤併。只供顯示段去重，不影響 nearest/
    /// onRoad 判定（那在 records 層已定）。
    /// 質心/面積預算（nearestSegments decorate 用）：
    /// 每段算一次，近重複比對與 bucket 分格共用，
    /// 不在 O(候選²) 比對中逐次 map 重算。
    private static func segmentCentroidArea(
        _ poly: [Pt]) -> (centroid: Pt, area: Double) {
        var sumLat = 0.0, sumFwd = 0.0, sumArea = 0.0
        for i in poly.indices {
            let cur = poly[i]
            let next = poly[(i + 1) % poly.count]
            sumLat += cur.lat; sumFwd += cur.fwd
            sumArea += cur.lat * next.fwd
                - next.lat * cur.fwd
        }
        let n = Double(max(poly.count, 1))
        return (Pt(lat: sumLat / n, fwd: sumFwd / n),
                abs(sumArea) / 2)
    }
    private static func segmentsNearDuplicate(
        _ a: [Pt], _ b: [Pt],
        statsA: (centroid: Pt, area: Double)? = nil,
        statsB: (centroid: Pt, area: Double)? = nil) -> Bool {
        guard a.count >= 3, b.count >= 3 else { return false }
        let sa = statsA ?? segmentCentroidArea(a)
        let sb = statsB ?? segmentCentroidArea(b)
        let ca = sa.centroid, cb = sb.centroid
        guard hypot(ca.lat - cb.lat, ca.fwd - cb.fwd) <= 0.25
        else { return false }
        let areaA = sa.area, areaB = sb.area
        guard abs(areaA - areaB)
            <= max(0.5, 0.15 * max(areaA, areaB))
        else { return false }
        func vertexToBoundary(_ pt: Pt, _ poly: [Pt]) -> Double {
            var best = Double.infinity
            for i in poly.indices {
                let p0 = poly[i]
                let p1 = poly[(i + 1) % poly.count]
                let dx = p1.lat - p0.lat
                let dy = p1.fwd - p0.fwd
                let len2 = dx * dx + dy * dy
                let t = len2 > 0
                    ? min(max(((pt.lat - p0.lat) * dx
                        + (pt.fwd - p0.fwd) * dy) / len2,
                        0), 1) : 0
                best = min(best, hypot(
                    pt.lat - (p0.lat + t * dx),
                    pt.fwd - (p0.fwd + t * dy)))
            }
            return best
        }
        guard a.allSatisfy({
            vertexToBoundary($0, b) <= 0.2
        }), b.allSatisfy({
            vertexToBoundary($0, a) <= 0.2
        }) else { return false }
        // 對稱差面積比：偏移 0.1m 的對稱差比≈0.2/路寬，
        // 只在路寬 ≲1.67m 時 >12% 不誤併（窄段相鄰
        // 排隊保留）；路寬 2m 時重疊 95%、對稱差比
        // 10% ≤12%，視為近似重複併掉屬預期去重
        // （聯集仍連續、nearest 不受影響，P-B 明文
        // 規格見 ci 回歸測試）。雙表示微偏移的對稱差
        // ≤12%。b 凸時以 Sutherland–Hodgman 裁 a 求
        // 交集面積；b 非凸退回更嚴頂點門檻。
        func cross(_ o: Pt, _ p: Pt, _ q: Pt) -> Double {
            (p.lat - o.lat) * (q.fwd - o.fwd)
                - (p.fwd - o.fwd) * (q.lat - o.lat)
        }
        var sign = 0.0
        var convex = true
        for i in b.indices {
            let c = cross(b[i], b[(i + 1) % b.count],
                          b[(i + 2) % b.count])
            if abs(c) > 1e-12 {
                if sign == 0 { sign = c }
                else if (c < 0) != (sign < 0) {
                    convex = false
                }
            }
        }
        guard convex, sign != 0 else {
            return a.allSatisfy {
                vertexToBoundary($0, b) <= 0.1
            } && b.allSatisfy {
                vertexToBoundary($0, a) <= 0.1
            }
        }
        var clipped = a
        for i in b.indices {
            let e0 = b[i], e1 = b[(i + 1) % b.count]
            func inside(_ pt: Pt) -> Bool {
                cross(e0, e1, pt) * sign >= -1e-12
            }
            var out: [Pt] = []
            for j in clipped.indices {
                let cur = clipped[j]
                let prev = clipped[
                    (j + clipped.count - 1) % clipped.count]
                if inside(cur) != inside(prev) {
                    let dPrev = cross(e0, e1, prev)
                    let dCur = cross(e0, e1, cur)
                    let t = dPrev / (dPrev - dCur)
                    out.append(Pt(
                        lat: prev.lat
                            + t * (cur.lat - prev.lat),
                        fwd: prev.fwd
                            + t * (cur.fwd - prev.fwd)))
                }
                if inside(cur) { out.append(cur) }
            }
            clipped = out
            if clipped.isEmpty { break }
        }
        let inter = clipped.count >= 3
            ? segmentCentroidArea(clipped).area : 0
        let symDiff = areaA + areaB - 2 * inter
        return symDiff <= 0.12 * max(areaA, areaB)
    }

    /// 顯示段封頂：先全掃收集全部候選、重複段去重
    /// （同形/近似同形只留 nearestM 最小者，同距
    /// area 真幾何優先於中心線推估），再依最近邊
    /// 距離排序取最近 maxSegments 段。不可掃描途中
    /// 按 Overpass 順序先到先截，否則最近的路面
    /// 可能被擠掉不畫。次鍵＝段自身到原點距離、
    /// 再 min fwd：同一 way 多段共享同一 nearestM
    /// （合格區間近端）或多路同距時，離使用者最近
    /// 的段先入選，不被同距遠段（掃描序在前）擠出
    /// 封頂；全同才保持掃描序（sorted 穩定排序）。
    /// 近似比對只比同 centroid bucket（格寬 0.25m
    /// ＋3×3 鄰格，質心距 ≤0.25 者必在鄰格內），
    /// 質心/面積/sortKey 每段 decorate 算一次，
    /// 不在比對/排序比較中重算；候選已封頂
    /// maxCandidateSegments。語意與逐段全比相同。
    static func nearestSegments(_ segs: [Segment]) -> [Segment] {
        var deduped: [Segment] = []
        var stats: [(centroid: Pt, area: Double)] = []
        var indexByKey: [[Int]: Int] = [:]
        struct Cell: Hashable { var x: Int; var y: Int }
        var buckets: [Cell: [Int]] = [:]
        func cell(of centroid: Pt) -> Cell {
            Cell(x: Int((centroid.lat / 0.25).rounded(.down)),
                 y: Int((centroid.fwd / 0.25).rounded(.down)))
        }
        func preferred(_ seg: Segment,
                       over kept: Segment) -> Bool {
            seg.nearestM < kept.nearestM - 1e-9
                || (abs(seg.nearestM - kept.nearestM) <= 1e-9
                    && seg.widthSource == .area
                    && kept.widthSource != .area)
        }
        for seg in segs {
            let key = segmentPolygonKey(seg.polygon)
            let segStats = segmentCentroidArea(seg.polygon)
            var idx = indexByKey[key]
            if idx == nil {
                // 鍵不同仍可能是近似同段（量化界抖動/
                // 多頂點）：只比 centroid 鄰格已留段，
                // 依原掃描序取第一個命中（同全比語意）。
                let c = cell(of: segStats.centroid)
                var candidates: [Int] = []
                for dx in -1...1 {
                    for dy in -1...1 {
                        candidates += buckets[Cell(
                            x: c.x + dx, y: c.y + dy)] ?? []
                    }
                }
                idx = candidates.sorted().first {
                    segmentsNearDuplicate(
                        deduped[$0].polygon, seg.polygon,
                        statsA: stats[$0], statsB: segStats)
                }
            }
            if let idx {
                if preferred(seg, over: deduped[idx]) {
                    let oldCell = cell(of: stats[idx].centroid)
                    buckets[oldCell]?.removeAll { $0 == idx }
                    deduped[idx] = seg
                    stats[idx] = segStats
                    buckets[cell(of: segStats.centroid),
                            default: []].append(idx)
                }
                indexByKey[key] = idx
            } else {
                indexByKey[key] = deduped.count
                buckets[cell(of: segStats.centroid),
                        default: []].append(deduped.count)
                deduped.append(seg)
                stats.append(segStats)
            }
        }
        // decorate-sort：sortKey 每段算一次（原點距離
        // 含 containsOrigin 逐邊掃，排序比較不重算）。
        let decorated = deduped.map { seg in
            (seg: seg, nearestM: seg.nearestM,
             originDist: segmentOriginDistanceM(seg.polygon),
             minFwd: PolyBBox(seg.polygon).minFwd)
        }
        return Array(decorated.sorted {
            if $0.nearestM != $1.nearestM {
                return $0.nearestM < $1.nearestM
            }
            if $0.originDist != $1.originDist {
                return $0.originDist < $1.originDist
            }
            return $0.minFwd < $1.minFwd
        }.prefix(Parameters.maxSegments).map(\.seg))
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
    /// 身後 clamp 0）、貢獻者索引（真交集：latch/
    /// qualifiedWayIds/displayWayNear/歸屬只認它）與
    /// 顯示索引（貢獻者＋touches 併入者，只供畫段）。
    /// 嚴格跨兩側證據限合併區間 fwd slab 內裁剪後
    /// lat 範圍，slab 外延伸不得冒充；節點恰在中心
    /// 線時 touches 段 slab 內另一側延伸是真證據
    /// （latch/displayWayNear 仍只認 contributor）。
    static func centerlineQualifying(
        polys: [[Pt]], maxM: Double,
        keys: [SegmentKey]? = nil,
        latched: Set<SegmentKey> = [],
        holesList: [[[Pt]]]? = nil,
        bboxes: [PolyBBox]? = nil)
        -> [(near: Double, lo: Double, hi: Double,
             contributorIdx: [Int], displayIdx: [Int])] {
        // per-poly lat/fwd 範圍預算共用：hits/touches/
        // lat 跨度全以 bbox 預篩，不逐次掃頂點。
        let boxes = bboxes.flatMap {
            $0.count == polys.count ? $0 : nil
        } ?? polys.map { PolyBBox($0) }
        struct Hit { var lo: Double; var hi: Double; var idx: Int }
        var hits: [Hit] = []
        for (idx, poly) in polys.enumerated() {
            // 中心線交集須有 lat<0 與 lat≥0 頂點且
            // 區間近端可能 ≤maxM；bbox 不符者跳過。
            // 身後區間仍保留（可與前方區間合併鏈接，
            // 貢獻者顯示/latch 語意不變）。
            let box = boxes[idx]
            guard box.minLat < 0, box.maxLat >= 0,
                  box.minFwd <= maxM
            else { continue }
            let holes = holesList.flatMap {
                idx < $0.count ? $0[idx] : nil
            } ?? []
            for iv in centerlineIntervals(poly, holes: holes) {
                hits.append(Hit(lo: iv.lo, hi: iv.hi, idx: idx))
            }
        }
        hits.sort { $0.lo < $1.lo }
        var merged: [(lo: Double, hi: Double,
                      idx: [Int], idxSet: Set<Int>)] = []
        for hit in hits {
            if var last = merged.last,
               hit.lo <= last.hi + 1e-9 {
                last.hi = max(last.hi, hit.hi)
                if !last.idxSet.contains(hit.idx) {
                    last.idxSet.insert(hit.idx)
                    last.idx.append(hit.idx)
                }
                merged[merged.count - 1] = last
            } else {
                merged.append((hit.lo, hit.hi,
                               [hit.idx], [hit.idx]))
            }
        }
        var out: [(near: Double, lo: Double, hi: Double,
                   contributorIdx: [Int],
                   displayIdx: [Int])] = []
        for m in merged {
            guard m.hi > 1e-9, m.lo <= maxM else { continue }
            // 節點恰在中心線時相鄰段邊壓中心線、本身無
            // 交集，但它是同一路面跨到另一側的證據，也
            // 要畫：邊在區間 fwd 範圍內觸及 lat=0 者併入。
            // touches 併入只供顯示/lat 跨度，不繼承
            // latch：本身無交集者不得以舊閂降退門檻。
            var idx = m.idx
            var idxSet = m.idxSet
            for (i, poly) in polys.enumerated()
            where !idxSet.contains(i) {
                let box = boxes[i]
                guard box.minLat <= 0, box.maxLat >= 0,
                      box.minFwd <= m.hi + 1e-9,
                      box.maxFwd >= m.lo - 1e-9
                else { continue }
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
                if touches {
                    idx.append(i); idxSet.insert(i)
                }
            }
            // 跨側證據：貢獻者＋touches 多邊形裁剪到
            // 合併區間 fwd slab [lo, hi] 後的 lat 範圍；
            // slab 外延伸不算（節點在中心線的另一側
            // 段在 slab 內延伸是真跨側證據）。
            var latLo = Double.infinity
            var latHi = -Double.infinity
            for i in idx {
                var slab = clipAxis(
                    polys[i], fwdAxis: true,
                    keepLE: false, bound: m.lo)
                slab = clipAxis(
                    slab, fwdAxis: true,
                    keepLE: true, bound: m.hi)
                for pt in slab {
                    latLo = min(latLo, pt.lat)
                    latHi = max(latHi, pt.lat)
                }
            }
            guard latLo < 0, latHi > 0 else { continue }
            // 前方交集長只計 fwd≥0；任一交集貢獻路段
            // 已觸發用退門檻，否則進門檻（遲滯綁路段；
            // touches 併入者不算貢獻、不繼承 latch）。
            let forwardOverlap = m.hi - max(m.lo, 0)
            let wasLatched = keys.map { ks in
                m.idx.contains {
                    $0 < ks.count && latched.contains(ks[$0])
                }
            } ?? false
            guard forwardOverlap >= (wasLatched
                ? Parameters.centerlineExitOverlapM
                : Parameters.centerlineMinOverlapM) - 1e-9
            else { continue }
            out.append((near: max(0, m.lo), lo: m.lo,
                        hi: m.hi, contributorIdx: m.idx,
                        displayIdx: idx))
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
        let box = PolyBBox(poly)
        guard (box.maxLat - box.minLat)
                * (box.maxFwd - box.minFwd) > 1e-6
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
                                  holes: [[Pt]] = [],
                                  bbox: PolyBBox? = nil) -> Double {
        guard poly.count >= 3 else { return -2 }
        // record bbox 共用：盒離原點 >2m 直接封頂，
        // 不逐邊掃（語意同下方盒檢查）。
        if let bbox, bbox.originDistanceM > 2 { return -2 }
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
        // 包圍盒離原點 >2m：必在路面外且 depth 封頂，
        // 不逐邊掃（長 way/大 area 每輪重算成本有界）。
        if (bbox ?? PolyBBox(poly)).originDistanceM > 2 {
            return -2
        }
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
                                  holes: [[Pt]] = [],
                                  hot: HotParameters = .defaults,
                                  bbox: PolyBBox? = nil)
        -> SideHint? {
        // bbox 與走廊矩形不交：裁剪交集必空/零面積，
        // 不逐邊裁剪（record bbox 共用）。
        if let bbox, !bbox.intersects(
            latLo: -Parameters.corridorHalfM,
            latHi: Parameters.corridorHalfM,
            fwdLo: 0, fwdHi: hot.roadExitM) {
            return nil
        }
        func corridorClip(_ ring: [Pt]) -> [Pt] {
            var clipped = clipLat(
                ring, lo: -Parameters.corridorHalfM,
                hi: Parameters.corridorHalfM)
            clipped = clipAxis(clipped, fwdAxis: true,
                               keepLE: false, bound: 0)
            return clipAxis(clipped, fwdAxis: true,
                            keepLE: true,
                            bound: hot.roadExitM)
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
        let clippedBox = PolyBBox(clipped)
        let latLo = clippedBox.minLat
        let latHi = clippedBox.maxLat
        let fwdLo = clippedBox.minFwd
        // 最靠中心線的路緣 lat（帶號）：交集跨中心線時 0。
        let edgeLat = latLo <= 0 && latHi >= 0 ? 0
            : (abs(latLo) < abs(latHi) ? latLo : latHi)
        let penetration = Parameters.corridorHalfM - abs(edgeLat)
        guard penetration
                >= Parameters.sideHintMinPenetrationM - 1e-9
        else { return nil }
        guard fwdLo <= (wasLatched ? hot.roadExitM
                                   : hot.roadEnterM)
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
        cleanAreaPolygonsDetailed(poly, budget: &budget).lobes
    }

    /// clean 結果＋隔離證據：discarded=true 表示輸入
    /// 有面積證據而產出減少（整環隔離/壞 lobe/lobe
    /// 數截斷/預算超支/非有限/超量），呼叫端須以
    /// 全環 bbox noteIncomplete 判級，不得沉默把
    /// 隔離當沒路。零面積退化（共線）discarded=false，
    /// 呼叫端僅在 bbox 交決策區時才標。
    struct CleanAreaResult {
        var lobes: [[Pt]]
        var discarded: Bool
    }

    static func cleanAreaPolygonsDetailed(
        _ poly: [Pt], budget: inout Int) -> CleanAreaResult {
        // 直接呼叫端防禦上限：parse 已封頂 256 點/way，
        // 超量或座標量級離譜（非本地幾何）整環隔離。
        guard poly.count <= 1024 else {
            return CleanAreaResult(lobes: [], discarded: true)
        }
        var out: [Pt] = []
        for p in poly {
            guard p.lat.isFinite, p.fwd.isFinite,
                  abs(p.lat) <= 1e7, abs(p.fwd) <= 1e7
            else {
                return CleanAreaResult(
                    lobes: [], discarded: true)
            }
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
        guard out.count >= 3 else {
            return CleanAreaResult(lobes: [], discarded: false)
        }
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

    private static func cleanLobes(
        _ ring: [Pt], depth: Int,
        budget: inout Int) -> CleanAreaResult {
        func isolated(_ pts: [Pt]) -> CleanAreaResult {
            CleanAreaResult(
                lobes: [], discarded: ringHasArea(pts))
        }
        // 分格建置成本先扣預算：拆葉遞迴總量有界，
        // 超支只隔離本葉，不無界放大 MainActor 工作。
        budget -= ring.count * 4
        guard ring.count >= 3, depth <= 8, budget >= 0
        else { return isolated(ring) }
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
            if budget < 0 { return isolated(pts) }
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
        guard pts.count >= 3 else { return isolated(pts) }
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
                            let left = cleanLobes(
                                lobe1, depth: depth + 1,
                                budget: &budget)
                            let right = cleanLobes(
                                lobe2, depth: depth + 1,
                                budget: &budget)
                            let all = left.lobes + right.lobes
                            return CleanAreaResult(
                                lobes: Array(all.prefix(16)),
                                discarded: left.discarded
                                    || right.discarded
                                    || all.count > 16)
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
            if budget < 0 { return isolated(pts) }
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
                    let left = cleanLobes(
                        lobeA, depth: depth + 1,
                        budget: &budget)
                    let right = cleanLobes(
                        lobeB, depth: depth + 1,
                        budget: &budget)
                    let all = left.lobes + right.lobes
                    return CleanAreaResult(
                        lobes: Array(all.prefix(16)),
                        discarded: left.discarded
                            || right.discarded
                            || all.count > 16)
                }
            }
        }
        // signed area≈0：共線零面積 discarded=false；
        // 對稱 bowtie 兩葉抵銷但 ringHasArea=true，
        // 隔離須標 discarded（不假 noRoad）。
        guard abs(signedArea2(pts)) > 2e-6
        else { return isolated(pts) }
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
            if budget < 0 { return isolated(pts) }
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
                if segmentsIntersect(a, b, d, e) {
                    return isolated(pts)
                }
            }
        }
        return CleanAreaResult(lobes: [pts],
                               discarded: false)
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
        areaAngleAllows(poly, inside: inside,
                        principal: areaPrincipal(poly),
                        bbox: PolyBBox(poly))
    }
    /// principal/bbox 已預算版（AreaSurface/record
    /// 共用，不重算主軸與 lat 範圍）。
    static func areaAngleAllows(
        _ poly: [Pt], inside: Bool,
        principal: (angleDeg: Double, aspect: Double,
                    axis: Pt)?,
        bbox: PolyBBox) -> Bool {
        if inside { return true }
        guard let principal else { return false }
        if principal.aspect < 1.8 { return true }
        let angle = principal.angleDeg
        if angle < Parameters.shallowMaxDeg
            || angle >= Parameters.crossEnterDeg { return true }
        let overlap = min(bbox.maxLat, Parameters.corridorHalfM)
            - max(bbox.minLat, -Parameters.corridorHalfM)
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
        var budget = Int.max
        return segmentInsideFraction(
            a: a, b: b, poly: poly, workBudget: &budget) ?? 0
    }
    /// 邊測試工作預算版：逐邊掃描與逐子區間中點
    /// pointInPolygon 各扣 poly.count；超支回 nil，
    /// 呼叫端 fail-open 不抑制（寧重複不漏路）。
    static func segmentInsideFraction(
        a: Pt, b: Pt, poly: [Pt],
        workBudget: inout Int) -> Double? {
        let dx = b.lat - a.lat, dy = b.fwd - a.fwd
        let len2 = dx * dx + dy * dy
        workBudget -= poly.count
        guard workBudget >= 0 else { return nil }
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
            workBudget -= poly.count
            guard workBudget >= 0 else { return nil }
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
        /// 主軸角與 bbox 建構算一次，record/angle/
        /// covered 共用不重算 areaPrincipal。
        var principalAngleDeg: Double?
        var bbox: PolyBBox
        /// covered 抑制資格：area 須給同級證據
        /// （frontEligible 或 inside；淺角側路
        /// areaAngleOK 亦給側邊證據）才可抑制中心線。
        /// 不合格斜交 area（35–55°重疊不足）不抑制，
        /// 中心線照常評估，不雙否決。直接呼叫端
        /// 預設 true（舊語意）。
        var coverEligible: Bool = true
        var minLat: Double { bbox.minLat }
        var maxLat: Double { bbox.maxLat }
        var minFwd: Double { bbox.minFwd }
        var maxFwd: Double { bbox.maxFwd }
        init(poly: [Pt], highway: String,
             holes: [[Pt]] = [],
             coverEligible: Bool = true) {
            self.poly = poly
            self.holes = holes
            self.highway = highway
            let principal = RoadAhead.areaPrincipal(poly)
            axis = principal?.axis
            aspect = principal?.aspect ?? 0
            principalAngleDeg = principal?.angleDeg
            bbox = PolyBBox(poly)
            self.coverEligible = coverEligible
        }
    }

    /// 中心線段是否為某 area 路面的同路雙表示：
    /// 比例以決策子段計（段與決策盒 lat±(0.9+半寬
    /// ×miter)、fwd[−半寬×miter, exit+半寬×miter]
    /// 交集的那截），整段比例不再吞前方段——長段
    /// 80% 身後在 area 內、前方跨走廊者，決策子段
    /// 落入比例低，不整段抑制。決策子段落入比例
    /// ≥areaCoverInsideFraction 且（同 highway 等級
    /// 或與 area 主軸對齊 ≤35°）只採 area；比例
    /// ≥areaCoverAlignedFraction 且同等級＋對齊亦
    /// 同路；長段決策比例 ≥areaCoverLocalFraction
    /// 且同等級/對齊/決策子段最近原點落在 area 內
    /// （本地覆蓋）亦只採 area。非細長 area 主軸
    /// 不可信時對齊視為成立（不擋）。
    /// 抑制只在 area 給同級證據時（coverEligible：
    /// frontEligible/inside/淺角側邊證據）；不合格
    /// 斜交 area 不抑制，中心線照常評估，不雙否決。
    /// 回傳 true 者中心線段不貢獻 nearest/onRoad/
    /// 顯示段——推估寬四邊形不得壓過真實 area。
    static func centerlineCoveredByArea(
        a: Pt, b: Pt, highway: String,
        surfaces: [AreaSurface],
        halfWidthM: Double = 0,
        roadExitM: Double = Parameters.roadExitM) -> Bool {
        var budget = Parameters.coveredWorkBudget
        var exhausted = false
        return centerlineCoveredByArea(
            a: a, b: b, highway: highway, surfaces: surfaces,
            workBudget: &budget, exhausted: &exhausted,
            halfWidthM: halfWidthM, roadExitM: roadExitM)
    }
    /// 邊測試預算版：超支 fail-open 回 false 不抑制
    /// 中心線並標 exhausted（呼叫端標
    /// incompleteRelevant，且該段 onRoad fail-closed，
    /// 見 evaluateDetailed），寧重複顯示不漏路；
    /// 已證明 covered 者在超支前先回 true。
    static func centerlineCoveredByArea(
        a: Pt, b: Pt, highway: String,
        surfaces: [AreaSurface],
        workBudget: inout Int,
        exhausted: inout Bool,
        halfWidthM: Double = 0,
        roadExitM: Double = Parameters.roadExitM) -> Bool {
        // 決策子段：段參數 t 與決策盒交集
        // （Liang–Barsky）。無交集＝段與決策無關，
        // 不需抑制（也不得抑制）。
        let expand = (halfWidthM.isFinite
            ? max(halfWidthM, 0) : 0)
            * Parameters.miterLimitRatio
        let latHalf = Parameters.corridorHalfM + expand
        let fwdLo = -expand
        let fwdHi = roadExitM + expand
        let dx0 = b.lat - a.lat, dy0 = b.fwd - a.fwd
        var tLo = 0.0, tHi = 1.0
        func clipT(_ p: Double, _ q: Double) -> Bool {
            // p*t <= q
            if abs(p) <= 1e-12 { return q >= 0 }
            let r = q / p
            if p < 0 { tLo = max(tLo, r) }
            else { tHi = min(tHi, r) }
            return tLo <= tHi
        }
        guard clipT(-dx0, a.lat + latHalf),
              clipT(dx0, latHalf - a.lat),
              clipT(-dy0, a.fwd - fwdLo),
              clipT(dy0, fwdHi - a.fwd),
              tHi >= tLo else { return false }
        let da = Pt(lat: a.lat + tLo * dx0,
                    fwd: a.fwd + tLo * dy0)
        let db = Pt(lat: a.lat + tHi * dx0,
                    fwd: a.fwd + tHi * dy0)
        let highwayLower = highway.lowercased()
        for surface in surfaces {
            guard surface.coverEligible else { continue }
            // bbox 預濾：決策子段包圍盒與 area 不交
            // 不可能落入。
            if max(da.lat, db.lat) < surface.minLat
                || min(da.lat, db.lat) > surface.maxLat
                || max(da.fwd, db.fwd) < surface.minFwd
                || min(da.fwd, db.fwd) > surface.maxFwd {
                continue
            }
            // 落入比例扣洞：段穿交通島（inner 洞）那截
            // 不是路面覆蓋，不算同路雙表示重疊。
            guard var fraction = segmentInsideFraction(
                a: da, b: db, poly: surface.poly,
                workBudget: &workBudget) else {
                exhausted = true
                return false
            }
            for hole in surface.holes {
                guard let holeFraction =
                    segmentInsideFraction(
                        a: da, b: db, poly: hole,
                        workBudget: &workBudget) else {
                    exhausted = true
                    return false
                }
                fraction -= holeFraction
            }
            guard fraction
                    >= Parameters.areaCoverLocalFraction - 1e-9
            else { continue }
            let dx = db.lat - da.lat, dy = db.fwd - da.fwd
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
            let sameHighway = !highway.isEmpty
                && highwayLower == surface.highway.lowercased()
            if fraction
                >= Parameters.areaCoverInsideFraction - 1e-9,
               sameHighway || aligned {
                return true
            }
            guard sameHighway, aligned else { continue }
            if fraction
                >= Parameters.areaCoverAlignedFraction - 1e-9 {
                return true
            }
            // 本地覆蓋：決策子段上離原點最近點在
            // area 內，area 覆蓋的正是決定
            // nearest/onRoad 的那截；最近點在 area
            // 外（area 在遠處另一截）不抑制近處中心線。
            let len2 = dx * dx + dy * dy
            let t = len2 > 0
                ? min(max(-(da.lat * dx + da.fwd * dy) / len2,
                          0), 1) : 0
            let closest = Pt(lat: da.lat + t * dx,
                             fwd: da.fwd + t * dy)
            workBudget -= surface.poly.count
                + surface.holes.reduce(0) { $0 + $1.count }
            guard workBudget >= 0 else {
                exhausted = true
                return false
            }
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

    /// 中心線折線逐段路面多邊形（第32項前半）：舊法
    /// 每段獨立 butt-cap 矩形，彎道外側兩矩形間留
    /// 楔形缺口（雷達缺塊、站在缺口不算 onRoad）。
    /// 改 miter 接頭：每頂點算共用偏移點（相鄰段
    /// 法線角平分線方向、長 half/cos(半轉角)，
    /// 封頂 miterLimitRatio×half），相鄰段共用
    /// 接頭邊、聯集即折線描邊路面，無缺口無重疊；
    /// way 兩端維持 butt（節點外不延伸假路面），
    /// 閉合環（圓環）首尾頂點亦接頭。退化段
    /// （長 ≤0.01m）回 nil；短段夾在兩彎之間
    /// miter 四邊形自交/翻面時該段退回 butt 矩形
    /// （語意安全優先，缺口只剩該病態段）。
    static func centerlinePolygons(points: [Pt],
                                   halfWidth: Double)
        -> [[Pt]?] {
        guard points.count >= 2 else { return [] }
        let edgeCount = points.count - 1
        var dirs: [Pt?] = []
        for i in 0..<edgeCount {
            let dx = points[i + 1].lat - points[i].lat
            let dy = points[i + 1].fwd - points[i].fwd
            let len = hypot(dx, dy)
            dirs.append(len > 0.01
                ? Pt(lat: dx / len, fwd: dy / len) : nil)
        }
        func butt(_ i: Int) -> [Pt]? {
            guard let d = dirs[i] else { return nil }
            let nx = -d.fwd * halfWidth
            let ny = d.lat * halfWidth
            let a = points[i], b = points[i + 1]
            return [Pt(lat: a.lat + nx, fwd: a.fwd + ny),
                    Pt(lat: b.lat + nx, fwd: b.fwd + ny),
                    Pt(lat: b.lat - nx, fwd: b.fwd - ny),
                    Pt(lat: a.lat - nx, fwd: a.fwd - ny)]
        }
        guard halfWidth.isFinite, halfWidth > 0 else {
            return (0..<edgeCount).map { butt($0) }
        }
        let closed = points.count >= 4
            && hypot(points[0].lat - points[edgeCount].lat,
                     points[0].fwd - points[edgeCount].fwd)
                <= 1e-9
        // 每頂點左側偏移向量（右側取負）：相鄰段共用
        // 同一偏移點，接頭邊完全重合。
        var offsets: [Pt] = []
        for v in 0...edgeCount {
            let prev = v > 0 ? dirs[v - 1]
                : (closed ? dirs[edgeCount - 1] : nil)
            let next = v < edgeCount ? dirs[v]
                : (closed ? dirs[0] : nil)
            func normal(_ d: Pt) -> Pt {
                Pt(lat: -d.fwd, fwd: d.lat)
            }
            switch (prev, next) {
            case let (.some(p), .some(n)):
                let n1 = normal(p), n2 = normal(n)
                let sx = n1.lat + n2.lat
                let sy = n1.fwd + n2.fwd
                let sumLen = hypot(sx, sy)
                if sumLen <= 1e-9 {
                    // 180° 回折：miter 方向未定，取
                    // 後段法線（共用邊仍重合無缺口）。
                    offsets.append(Pt(
                        lat: n2.lat * halfWidth,
                        fwd: n2.fwd * halfWidth))
                } else {
                    let mx = sx / sumLen, my = sy / sumLen
                    let cosHalf = mx * n1.lat + my * n1.fwd
                    let scale = halfWidth / max(
                        cosHalf,
                        1 / Parameters.miterLimitRatio)
                    offsets.append(Pt(lat: mx * scale,
                                      fwd: my * scale))
                }
            case let (.some(p), .none):
                let n = normal(p)
                offsets.append(Pt(lat: n.lat * halfWidth,
                                  fwd: n.fwd * halfWidth))
            case let (.none, .some(n)):
                let nn = normal(n)
                offsets.append(Pt(lat: nn.lat * halfWidth,
                                  fwd: nn.fwd * halfWidth))
            case (.none, .none):
                offsets.append(Pt(lat: 0, fwd: 0))
            }
        }
        return (0..<edgeCount).map { i in
            guard dirs[i] != nil, let fallback = butt(i)
            else { return nil }
            let a = points[i], b = points[i + 1]
            let oa = offsets[i], ob = offsets[i + 1]
            let quad = [
                Pt(lat: a.lat + oa.lat, fwd: a.fwd + oa.fwd),
                Pt(lat: b.lat + ob.lat, fwd: b.fwd + ob.fwd),
                Pt(lat: b.lat - ob.lat, fwd: b.fwd - ob.fwd),
                Pt(lat: a.lat - oa.lat, fwd: a.fwd - oa.fwd)]
            let area2 = signedArea2(quad)
            let buttArea2 = signedArea2(fallback)
            if abs(area2) <= 1e-9
                || (area2 < 0) != (buttArea2 < 0)
                || segmentsIntersect(quad[0], quad[1],
                                     quad[2], quad[3])
                || segmentsIntersect(quad[1], quad[2],
                                     quad[3], quad[0]) {
                return fallback
            }
            return quad
        }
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
    /// 顯示段補齊鄰段（第32項前半）：合格/已在路面
    /// 的中心線 way，其餘段只要落在顯示裁剪範圍內
    /// 一併畫（同 nearestM、封頂排序以段到原點距離
    /// 次序），不再只有跨走廊中心線那一截路面、
    /// 兩側缺塊；被 area 覆蓋的鄰段仍抑制（不以
    /// 推估寬壓真 area），側邊弱提示的 way 不擴展
    /// （弱提示不畫多邊形語意不變）。
    static func evaluateDetailed(
        ways: [Way], userE: Double, userN: Double,
        headingDeg: Double,
        triggerState: inout TriggerState,
        hot: HotParameters = .defaults,
        accuracyM: Double = 0,
        cacheIncomplete: Bool = false,
        droppedNearestDistFromCenterM: Double? = nil,
        incompleteRelevanceUnknown: Bool = false,
        strideMaxDeviationM: Double? = nil,
        strideDeviationDistFromCenterM: Double? = nil,
        headingAccuracyDeg: Double? = nil)
        -> Evaluation {
        struct Record {
            var poly: [Pt]
            var holes: [[Pt]]
            /// 建構算一次共用：depth/side/qualifying/
            /// display 預濾不逐次 map lat/fwd。
            var bbox: PolyBBox
            var key: SegmentKey
            var widthSource: WidthSource
            var widthM: Double?
            var angleDeg: Double
            var isArea: Bool
            var frontEligible: Bool
            var inside: Bool
            var wayId: Int64
            var holeInDisplay: Bool = false
            // 中心線段端點＋等級：顯示鄰段擴展時查
            // area 覆蓋抑制用（area 段為 nil）。
            var centerA: Pt? = nil
            var centerB: Pt? = nil
            var highway: String = ""
            // covered 預算耗盡未判定（fail-open 顯示/
            // 警告、onRoad fail-closed）：本段不進
            // onRoad 閂、不宣稱 nearest=0 定性，
            // nearest/顯示/Relevant 標記保留。
            var coveredUnknown: Bool = false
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
        // evaluate 依 bbox 原點距離排序（近→遠）：
        // 預算先花在近幾何，不被遠幾何先吃。bbox
        // 以前綴點近似（排序只影響優先序，不判級；
        // 判級一律全點串流 bbox，見 fullBBox）。
        func approxOriginDist(_ way: Way) -> Double {
            var loE = Double.infinity
            var hiE = -Double.infinity
            var loN = Double.infinity
            var hiN = -Double.infinity
            for pt in way.enu.prefix(
                Parameters.maxPointsPerWay) {
                loE = min(loE, pt.e); hiE = max(hiE, pt.e)
                loN = min(loN, pt.n); hiN = max(hiN, pt.n)
            }
            guard loE.isFinite else { return .infinity }
            return hypot(
                max(loE - userE, userE - hiE, 0),
                max(loN - userN, userN - hiN, 0))
        }
        let sortedWays = boundedWays
            .map { (way: $0, dist: approxOriginDist($0)) }
            .sorted { $0.dist < $1.dist }
            .map(\.way)
        // 預算分級保留：area 與 centerline 各保留
        // 一半 edge 預算（只有一類時可用全額），
        // area 不餓死 centerline、反之亦然。
        let hasCenterlineWays = sortedWays.contains {
            !$0.isArea
        }
        var edgeBudget = Parameters.maxTotalPoints
        var areaEdgeBudget = hasCenterlineWays
            ? Parameters.maxTotalPoints / 2
            : Parameters.maxTotalPoints
        var areaEdgeUsed = 0
        // ways 超上限被截：相關性未知，保守 Relevant
        // （下方 parseIncomplete 分類後併入，見
        // noteIncomplete 定義處的旗標）。
        let waysTruncated = ways.count > Parameters.maxWays
        // area:highway 路面多邊形（真寬度，含洞扣除）與
        // 中心線都收成 Record 後全域判定；area 命中不得
        // 全域抑制中心線：遠處 area 會藏掉近處巷道。
        // clean/simplify 工作量預算全輪共享（MainActor
        // 有界）：clean 超支該 ring fail-closed 隔離，
        // simplify 超支只不畫段。ways 依 bbox 原點
        // 距離近→遠序，預算先花在最近幾何。
        var cleanBudget = Parameters.areaCleanWorkBudget
        var simplifyBudget = Parameters.areaSimplifyWorkBudget
        var coveredBudget = Parameters.coveredWorkBudget
        var coveredExhausted = false
        // covered 結果以 SegmentKey 本輪快取：鄰段
        // 擴展重查同段不重掃 area 邊。
        var coveredCache: [SegmentKey: Bool] = [:]
        // 兩級 incomplete：parse 丟棄先分類（三角
        // 不等式/未知保守 Relevant），evaluate 側
        // 隔離/預算再以 bbox 交決策區併入。
        let parseIncomplete = Self.classifyIncomplete(
            incomplete: cacheIncomplete,
            droppedNearestDistFromCenterM:
                droppedNearestDistFromCenterM,
            relevanceUnknown: incompleteRelevanceUnknown,
            strideMaxDeviationM: strideMaxDeviationM,
            strideDeviationDistFromCenterM:
                strideDeviationDistFromCenterM,
            userDistFromCenterM: hypot(userE, userN),
            accuracyM: accuracyM, hot: hot)
        var incompleteFar = parseIncomplete.far
        var incompleteRelevant = parseIncomplete.relevant
        var culledCount = 0
        var cleanExhaustedCount = 0
        var simplifyMissCount = 0
        func noteIncomplete(bbox: PolyBBox?) {
            // bbox 交決策區（含朝向誤差楔形）才
            // Relevant，否則 Far；bbox 未知（nil）
            // 保守 Relevant（不假 noRoad），且不得
            // 被遠處丟棄洗掉（sticky 旗標只增不減）。
            if let bbox, !bbox.intersectsDecisionZone(
                accuracyM: accuracyM,
                headingAccuracyDeg: headingAccuracyDeg,
                hot: hot) {
                incompleteFar = true
            } else {
                incompleteRelevant = true
            }
        }
        // 全 way.enu＋全部 holes 串流 bbox（截斷判級
        // 用，不用 prefix bbox——prefix 遠、尾段近
        // 不得判 Far）。掃描上限 8192 點，超限或
        // 非有限座標回 nil＝未知保守 Relevant。
        func fullBBox(_ way: Way) -> PolyBBox? {
            var count = 0
            var loLat = Double.infinity
            var hiLat = -Double.infinity
            var loFwd = Double.infinity
            var hiFwd = -Double.infinity
            func scan(_ pts: [ENU]) -> Bool {
                for pt in pts {
                    count += 1
                    if count > 8192 { return false }
                    guard pt.e.isFinite, pt.n.isFinite
                    else { return false }
                    let u = toUser(
                        e: pt.e - userE, n: pt.n - userN,
                        headingDeg: headingDeg)
                    loLat = min(loLat, u.lat)
                    hiLat = max(hiLat, u.lat)
                    loFwd = min(loFwd, u.fwd)
                    hiFwd = max(hiFwd, u.fwd)
                }
                return true
            }
            guard scan(way.enu) else { return nil }
            for hole in way.holes {
                guard scan(hole) else { return nil }
            }
            guard loLat.isFinite else { return nil }
            return PolyBBox(minLat: loLat, maxLat: hiLat,
                            minFwd: loFwd, maxFwd: hiFwd)
        }
        // 回傳 (covered, unknown)：unknown=預算耗盡
        // 未判定，fail-open 不抑制＋Relevant，
        // 呼叫端 onRoad fail-closed。
        func coveredByArea(key: SegmentKey, a: Pt, b: Pt,
                           highway: String,
                           halfWidthM: Double)
            -> (covered: Bool, unknown: Bool) {
            if let cached = coveredCache[key] {
                return (cached, false)
            }
            let result = Self.centerlineCoveredByArea(
                a: a, b: b, highway: highway,
                surfaces: areaSurfaces,
                workBudget: &coveredBudget,
                exhausted: &coveredExhausted,
                halfWidthM: halfWidthM,
                roadExitM: hot.roadExitM)
            if coveredExhausted {
                // fail-open 不抑制＋Relevant；不快取
                // 超支結果（預算已盡，後續同樣 fail-open）。
                noteIncomplete(bbox: nil)
                return (result, true)
            }
            coveredCache[key] = result
            return (result, false)
        }
        if waysTruncated { noteIncomplete(bbox: nil) }
        // 觸發診斷計數（第29項）：只計數不改判定。
        // missAngle=角度/入廊未合格、missShallow=淺角
        // 側邊專屬抑制、missCovered=同路 area 去重、
        // missArea=area 退化/洞無效隔離；missCenter
        // 於回傳前算（有前方候選卻無中心線合格）。
        var missAngle = 0, missShallow = 0
        var missCovered = 0, missArea = 0
        for way in sortedWays where way.isArea {
            // 空 area 只跳過本 way（舊 break 擋掉整輪
            // 後續 area），並標 incomplete：空幾何
            // 可能原是近路，相關性未知保守 Relevant。
            guard let first = way.enu.first else {
                missArea += 1
                noteIncomplete(bbox: nil)
                continue
            }
            // inner 洞超限整 way 隔離：丟洞會把交通島
            // 誤判 onRoad/nearest=0，fail-closed 不丟洞；
            // 隔離須標 incomplete。判級 bbox 用全
            // way.enu＋全部 holes 串流 bbox（不用
            // prefix bbox：prefix 遠尾段近不得判 Far），
            // 掃描超限回 nil 保守 Relevant。
            let rawPolyAll = way.enu
                .prefix(Parameters.maxPointsPerWay).map {
                toUser(e: $0.e - userE, n: $0.n - userN,
                       headingDeg: headingDeg)
            }
            let rawBBox = fullBBox(way)
            // 決策區＋邊距外不做 clean：全環 bbox 不交
            // 相關盒且不交決策區（含朝向楔形）者，
            // 對決策/顯示/onRoad/covered 決策子段皆
            // 無貢獻，跳過不標 incomplete（已證明
            // 無關，非丟棄）。bbox 未知不得跳過。
            if let rawBBox,
               !rawBBox.intersectsRelevantBox(hot: hot),
               !rawBBox.intersectsDecisionZone(
                   accuracyM: accuracyM,
                   headingAccuracyDeg: headingAccuracyDeg,
                   hot: hot) {
                culledCount += 1
                continue
            }
            // area edge 預算保留額耗盡：本 way 隔離
            // 以全環 bbox 判級，繼續掃其餘（近→遠序，
            // 不 break 擋後續、centerline 保留額不受影響）。
            let wayEdgeCost = min(way.enu.count,
                                  Parameters.maxPointsPerWay)
                + way.holes.reduce(0, { $0 + $1.count })
            guard areaEdgeBudget > 0 else {
                missArea += 1
                noteIncomplete(bbox: rawBBox)
                continue
            }
            guard way.holes.count <= Parameters.maxHolesPerWay,
                  way.holes.reduce(0, { $0 + $1.count })
                      <= Parameters.maxHolePointsPerWay
            else {
                missArea += 1
                noteIncomplete(bbox: rawBBox)
                continue
            }
            if way.enu.count > Parameters.maxPointsPerWay {
                // 點數截斷丟尾段幾何：以全環 bbox 判級。
                noteIncomplete(bbox: rawBBox)
            }
            areaEdgeBudget -= wayEdgeCost
            areaEdgeUsed += wayEdgeCost
            edgeBudget -= wayEdgeCost
            let rawPoly = rawPolyAll
            // clean 單 way 子上限：本 way（含洞）最多花
            // areaCleanWorkPerWay，巨環不吃光全輪預算；
            // 實際花費回扣共享預算。超支隔離＋判級。
            var wayCleanBudget = min(
                cleanBudget, Parameters.areaCleanWorkPerWay)
            let wayCleanStart = wayCleanBudget
            func settleCleanBudget() {
                cleanBudget -= wayCleanStart - wayCleanBudget
            }
            // 退化隔離（第20項）：proper 自交/共線/NaN 環
            // 只跳過該 way；自觸雙葉瓣拆葉逐葉評估，壞葉
            // 隔離、好葉照常。自交檢查全範圍（分格＋預算）。
            let cleanResult = Self.cleanAreaPolygonsDetailed(
                rawPoly, budget: &wayCleanBudget)
            let lobes = cleanResult.lobes
            if wayCleanBudget < 0 {
                cleanExhaustedCount += 1
                noteIncomplete(bbox: rawBBox)
            } else if cleanResult.discarded {
                // 有面積證據而產出減少（整環隔離/壞
                // lobe/lobe 截斷）：以全環 bbox 判級，
                // bowtie 近處 Relevant 非 noRoad。
                noteIncomplete(bbox: rawBBox)
            }
            guard !lobes.isEmpty else {
                settleCleanBudget()
                missArea += 1
                // 零面積退化且 bbox 交決策區才標；
                // 遠處零面積沉默（discarded 已標者
                // 重複呼叫冪等）。
                if !cleanResult.discarded,
                   let rawBBox,
                   rawBBox.intersectsDecisionZone(
                       accuracyM: accuracyM,
                       headingAccuracyDeg: headingAccuracyDeg,
                       hot: hot) {
                    noteIncomplete(bbox: rawBBox)
                }
                continue
            }
            // inner 洞逐環清理（自觸洞拆成多洞）；有面積
            // 的洞清理失敗整 way 隔離，不丟洞把島當路面；
            // 隔離以 bbox 交決策區標 incomplete 判級。
            var holes: [[Pt]] = []
            var holeInvalid = false
            for rawHoleEnu in way.holes {
                let rawHole = rawHoleEnu.map {
                    toUser(e: $0.e - userE, n: $0.n - userN,
                           headingDeg: headingDeg)
                }
                let cleanedResult =
                    Self.cleanAreaPolygonsDetailed(
                        rawHole, budget: &wayCleanBudget)
                if wayCleanBudget < 0 {
                    cleanExhaustedCount += 1
                    noteIncomplete(bbox: rawBBox)
                }
                // 洞清理失敗/產出減少且有面積證據：
                // 整 way 隔離，不丟洞把島當路面。
                if Self.ringHasArea(rawHole),
                   cleanedResult.lobes.isEmpty
                       || cleanedResult.discarded {
                    holeInvalid = true
                    break
                }
                holes += cleanedResult.lobes
            }
            settleCleanBudget()
            if holeInvalid {
                missArea += 1
                noteIncomplete(bbox: rawBBox)
                continue
            }
            // 洞歸屬以幾何包含判（不只 centroid）：
            // centroid 在 lobe 內或洞頂點過半在 lobe
            // 內才歸屬。ownerless（所屬 lobe 已隔離）
            // /跨 lobe/部分在外＝歸屬不明：標
            // incomplete 判級，且洞套到所有 bbox 相交
            // 的 lobe 扣除（洞內交通島不是車道，
            // 該區不宣稱 onRoad/中心線交集扣洞），
            // 不得因歸屬不明就把島當路面。
            var holesByLobe: [[[Pt]]] = Array(
                repeating: [], count: lobes.count)
            for hole in holes {
                let stats = Self.segmentCentroidArea(hole)
                let holeBBox = PolyBBox(hole)
                var owners: [Int] = []
                var insideVertexCount = 0
                for (lobeIdx, lobe) in lobes.enumerated() {
                    let insideCount = hole.filter {
                        Self.pointInPolygon($0, lobe)
                    }.count
                    insideVertexCount += insideCount
                    if Self.pointInPolygon(
                           stats.centroid, lobe)
                        || insideCount * 2 >= hole.count {
                        owners.append(lobeIdx)
                    }
                }
                let uncertain = owners.isEmpty
                    || owners.count > 1
                    || insideVertexCount < hole.count
                if uncertain {
                    noteIncomplete(bbox: holeBBox)
                    for lobeIdx in lobes.indices
                    where PolyBBox(lobes[lobeIdx]).intersects(
                        latLo: holeBBox.minLat,
                        latHi: holeBBox.maxLat,
                        fwdLo: holeBBox.minFwd,
                        fwdHi: holeBBox.maxFwd) {
                        holesByLobe[lobeIdx].append(hole)
                    }
                } else {
                    for owner in owners {
                        holesByLobe[owner].append(hole)
                    }
                }
            }
            for (lobeIdx, poly) in lobes.enumerated() {
                let lobeHoles = holesByLobe[lobeIdx]
                // 先算 inside/角度資格再建 surface：
                // covered 抑制資格（coverEligible）須
                // area 給同級證據（frontEligible/inside，
                // 淺角側路 areaAngleOK 給側邊證據亦可
                // 抑制推估段假 onRoad）；不合格斜交
                // area 不抑制中心線，不雙否決。
                let lobeBBox = PolyBBox(poly)
                let lobeInside = lobeBBox.containsOrigin
                    && Self.containsOrigin(
                        poly, holes: lobeHoles)
                let principal = Self.areaPrincipal(poly)
                let lobeAngle = (principal?.aspect ?? 0) >= 1.8
                    ? (principal?.angleDeg ?? 90) : 90
                let lobeAngleOK = Self.areaAngleAllows(
                    poly, inside: lobeInside,
                    principal: principal, bbox: lobeBBox)
                let lobeShallow = Self.shallowSideOnly(
                    poly: poly, angleDeg: lobeAngle,
                    inside: lobeInside)
                let surface = AreaSurface(
                    poly: poly, highway: way.highway,
                    holes: lobeHoles,
                    coverEligible: lobeInside || lobeAngleOK)
                areaSurfaces.append(surface)
                let bbox = surface.bbox
                let key = SegmentKey(
                    id: way.id, index: -(lobeIdx + 1),
                    ax: Int((first.e * 10).rounded()),
                    ay: Int((first.n * 10).rounded()),
                    bx: Int((way.enu.last!.e * 10).rounded()),
                    by: Int((way.enu.last!.n * 10).rounded()))
                seenKeys.insert(key)
                // 空間 cull：bbox 不交相關盒且不含原點
                // 者不進 depth/side/qualifying/display
                // （surface 仍留供 covered 抑制判定，
                // seenKeys 照插保遲滯鏈）。
                guard bbox.intersectsRelevantBox(hot: hot)
                else {
                    culledCount += 1
                    continue
                }
                // inside/角度已於 surface 建構前算好共用。
                let inside = lobeInside
                let angle = lobeAngle
                let areaAngleOK = lobeAngleOK
                let areaShallow = lobeShallow
                if !inside {
                    if !areaAngleOK { missAngle += 1 }
                    else if areaShallow { missShallow += 1 }
                }
                // 洞落在顯示範圍內時不畫該段：JS 契約單環
                // 無法扣洞，畫 outer 會把交通島塗成路面
                // （假覆蓋）；nearest/onRoad/膠囊照常。
                // bbox 不交顯示盒的洞不逐邊裁剪。
                let holeInDisplay = lobeHoles.contains { hole in
                    guard PolyBBox(hole).intersects(
                        latLo: -Parameters.displayLatM,
                        latHi: Parameters.displayLatM,
                        fwdLo: Parameters.displayFwdMinM,
                        fwdHi: Parameters.displayRoadM)
                    else { return false }
                    let clippedHole = Self.clipDisplay(hole)
                    return clippedHole.count >= 3
                        && abs(signedArea2(clippedHole)) > 2e-9
                }
                records.append(Record(
                    poly: poly, holes: lobeHoles, bbox: bbox,
                    key: key,
                    widthSource: .area, widthM: nil,
                    angleDeg: angle, isArea: true,
                    frontEligible: areaAngleOK && !areaShallow,
                    inside: inside, wayId: way.id,
                    holeInDisplay: holeInDisplay))
            }
        }
        // centerline edge 預算：總額扣 area 實際用量
        // （area 保留額未用完者回流），至少保留一半。
        var centerlineEdgeBudget = edgeBudget
        _ = areaEdgeUsed
        for way in sortedWays where !way.isArea {
            let pointCount = min(way.enu.count,
                                 Parameters.maxPointsPerWay)
            guard pointCount >= 2 else { continue }
            // 截斷判級 bbox：全點串流 bbox 擴半寬
            // ×miter（路面可能範圍）；掃描超限 nil
            // 保守 Relevant。U 型 way 凸出段被截時
            // 全點 bbox 含凸出部，不得判 Far。
            let expandM = way.widthM / 2
                * Parameters.miterLimitRatio
            if way.enu.count > Parameters.maxPointsPerWay {
                noteIncomplete(
                    bbox: fullBBox(way)?.expanded(by: expandM))
            }
            guard centerlineEdgeBudget > 0 else {
                noteIncomplete(
                    bbox: fullBBox(way)?.expanded(by: expandM))
                continue
            }
            let edgeCount = min(pointCount - 1,
                                centerlineEdgeBudget)
            if edgeCount < pointCount - 1 {
                noteIncomplete(
                    bbox: fullBBox(way)?.expanded(by: expandM))
            }
            centerlineEdgeBudget -= edgeCount
            edgeBudget -= edgeCount
            // miter 接頭逐段多邊形（彎道外側無楔形
            // 缺口）；預算截斷處的末頂點視為端點 butt。
            let pts = (0...edgeCount).map {
                toUser(e: way.enu[$0].e - userE,
                       n: way.enu[$0].n - userN,
                       headingDeg: headingDeg)
            }
            let polys = Self.centerlinePolygons(
                points: pts, halfWidth: way.widthM / 2)
            for i in 0..<edgeCount {
                let a = pts[i], b = pts[i + 1]
                let dx = b.lat - a.lat, dy = b.fwd - a.fwd
                let len = hypot(dx, dy)
                guard len > 0.01, let poly = polys[i]
                else { continue }
                // 夾角：切線 vs 前向，0=平行、90=橫切
                let angle = atan2(abs(dx), abs(dy)) * 180 / .pi
                let bbox = PolyBBox(poly)
                let overlap = min(bbox.maxLat,
                                  Parameters.corridorHalfM)
                    - max(bbox.minLat, -Parameters.corridorHalfM)
                let key = SegmentKey(
                    id: way.id, index: i,
                    ax: Int((way.enu[i].e * 10).rounded()),
                    ay: Int((way.enu[i].n * 10).rounded()),
                    bx: Int((way.enu[i + 1].e * 10).rounded()),
                    by: Int((way.enu[i + 1].n * 10).rounded()))
                seenKeys.insert(key)
                seenCenterlineKeys.insert(key)
                // 角度遲滯照常更新（含 cull 段）：遲滯鏈
                // 不因空間預濾跳過，靠近時模式連續。
                let mode = Self.nextAngleMode(
                    prev: triggerState.angleModes[key],
                    angleDeg: angle, overlapM: overlap)
                triggerState.angleModes[key] = mode
                // 空間 cull：bbox 不交相關盒且不含原點
                // 者不進 depth/side/qualifying/display/
                // covered（seenKeys/angle 照插保鏈）。
                guard bbox.intersectsRelevantBox(hot: hot)
                else {
                    culledCount += 1
                    continue
                }
                // 平行/淺角（<35°）不再一律抑制：已在車道、
                // 前方同向車道、Y 型匯入、淺角穿越都靠走廊
                // 重疊判定；35–55° 斜交重疊≥0.9m 入廊，
                // 只擦邊不進前方判定（但路緣進走廊前方仍
                // 可側邊弱提示）。35°/55° 邊界帶遲滯
                // （nextAngleMode），朝向抖動不閃爍。
                // 已在車道判定獨立於角度/走廊過濾；
                // bbox 不含原點必不在內，不逐邊掃。
                let inside = bbox.containsOrigin
                    && Self.containsOrigin(poly)
                // 同路雙表示去重：決策子段落入合格
                // area 路面者只採 area，本段不貢獻
                // nearest/onRoad/側邊/顯示段（推估寬
                // 不得壓真實 area）。預算耗盡 unknown：
                // fail-open 保留段（警告/顯示/Relevant）
                // 但 onRoad fail-closed（coveredUnknown）。
                var coveredUnknown = false
                if mode != nil || inside || overlap > 0 {
                    let cov = coveredByArea(
                        key: key, a: a, b: b,
                        highway: way.highway,
                        halfWidthM: way.widthM / 2)
                    if cov.covered {
                        missCovered += 1
                        continue
                    }
                    coveredUnknown = cov.unknown
                }
                let shallowOnly = Self.shallowSideOnly(
                    poly: poly, angleDeg: angle,
                    inside: inside)
                if !inside {
                    if mode == nil { missAngle += 1 }
                    else if shallowOnly { missShallow += 1 }
                }
                records.append(Record(
                    poly: poly, holes: [], bbox: bbox, key: key,
                    widthSource: way.widthSource,
                    widthM: way.widthM, angleDeg: angle,
                    isArea: false,
                    frontEligible: mode != nil && !shallowOnly,
                    inside: inside, wayId: way.id,
                    centerA: a, centerB: b,
                    highway: way.highway,
                    coveredUnknown: coveredUnknown))
            }
        }
        // onRoad 遲滯：signed depth 最大者決定（任一路面
        // 深入 >0.3 進、全部出邊緣外退）。depth 逐
        // record 算一次存表（bbox 預濾），onRoadInfo
        // 歸屬重用不重算。
        // covered unknown 段 depth 不進 onRoad 閂
        // （fail-closed：未判定是否同路雙表示前，
        // 推估寬假 onRoad 不得宣稱）；其餘段照常。
        let depths = records.map {
            $0.coveredUnknown ? -2.0
                : Self.signedDepthOrigin(
                    $0.poly, holes: $0.holes, bbox: $0.bbox)
        }
        let depth = depths.max() ?? -2
        triggerState.onRoadLatched = Self.updateOnRoadLatch(
            previous: triggerState.onRoadLatched, depthM: depth)
        let onRoad = triggerState.onRoadLatched
        let rawInside = records.contains {
            $0.inside && !$0.coveredUnknown
        }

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
        for record in records
        where record.inside && !record.coveredUnknown {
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
            maxM: hot.roadExitM,
            keys: frontIdx.map { records[$0].key },
            latched: triggerState.centerlineLatched,
            holesList: frontIdx.map { records[$0].holes },
            bboxes: frontIdx.map { records[$0].bbox })
        // 中心線區間逐 record 快取：entryDiff/ownNear
        // 不重掃多邊形邊。
        var intervalsCache: [Int: [(lo: Double, hi: Double)]] = [:]
        func intervals(of ri: Int) -> [(lo: Double, hi: Double)] {
            if let cached = intervalsCache[ri] { return cached }
            let record = records[ri]
            let ivs = Self.centerlineIntervals(
                record.poly, holes: record.holes)
            intervalsCache[ri] = ivs
            return ivs
        }
        // latch 只認貢獻者，touches 只顯示不繼承。
        triggerState.centerlineLatched = Set(
            quals.flatMap { q in
                q.contributorIdx.map {
                    records[frontIdx[$0]].key
                }
            })
        var displayed: Set<Int> = []
        // 鄰段補齊對象：合格/已在路面的中心線 way
        // → 該路入路距離（鄰段共用，封頂排序再以
        // 段到原點距離分先後）。area 本身整塊畫，
        // 不以 wayId 擴展（relation/way 同號不混）。
        var displayWayNear: [Int64: Double] = [:]
        for q in quals {
            nearest = min(nearest ?? .infinity, q.near)
            // 入路邊夾角取貢獻交集且交點最貼近 q.lo 者；
            // 寬度來源/係數與 nearest 同源。
            func entryDiff(_ fi: Int) -> Double {
                intervals(of: frontIdx[fi])
                    .map { abs($0.lo - q.lo) }.min() ?? .infinity
            }
            if let entryFi = q.contributorIdx.min(by: {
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
            // displayIdx 含 touches（只畫段）；
            // displayWayNear 鄰段擴展只認貢獻者。
            for fi in q.displayIdx {
                let ri = frontIdx[fi]
                let record = records[ri]
                if !record.isArea,
                   q.contributorIdx.contains(fi) {
                    displayWayNear[record.wayId] = min(
                        displayWayNear[record.wayId]
                            ?? .infinity, q.near)
                }
                guard !displayed.contains(ri) else { continue }
                displayed.insert(ri)
                let entryAngle = Self.entryAngleDeg(
                    poly: record.poly, entryFwd: q.lo,
                    fallback: record.angleDeg)
                if record.isArea {
                    // 抽稀保護本 area 自己的入點（合併區間
                    // lo 可能來自相鄰 way），段 nearest 用
                    // 合併入路距離。
                    let ownNear = intervals(of: ri)
                        .filter { $0.hi > 1e-9 }
                        .map { max(0, $0.lo) }.min() ?? q.near
                    // simplify 預算耗盡只 diag 不標
                    // incomplete（display-only，nearest
                    // 已計）；bbox 不交顯示盒不裁剪。
                    let sampled = record.holeInDisplay
                        || !record.bbox.intersects(
                            latLo: -Parameters.displayLatM,
                            latHi: Parameters.displayLatM,
                            fwdLo: Parameters.displayFwdMinM,
                            fwdHi: Parameters.displayRoadM)
                        ? []
                        : Self.simplifyAreaDisplay(
                            Self.clipDisplay(record.poly),
                            near: ownNear, inside: record.inside,
                            budget: &simplifyBudget)
                    if sampled.count < 3, !record.holeInDisplay {
                        simplifyMissCount += 1
                    }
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
        // 所在 way 鄰段同以 nearest=0 補齊（已由合格
        // 區間畫出者亦然，不留 q.near 舊值）。
        for record in records
        where record.inside && !record.isArea
            && !record.coveredUnknown {
            displayWayNear[record.wayId] = 0
        }
        for ri in records.indices
        where records[ri].inside && !displayed.contains(ri) {
            let record = records[ri]
            displayed.insert(ri)
            if !record.isArea, !record.coveredUnknown {
                displayWayNear[record.wayId] = 0
            }
            if record.isArea {
                let sampled = record.holeInDisplay ? []
                    : Self.simplifyAreaDisplay(
                        Self.clipDisplay(record.poly), near: 0,
                        inside: true, budget: &simplifyBudget)
                if sampled.count < 3, !record.holeInDisplay {
                    simplifyMissCount += 1
                }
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
        // 鄰段補齊（第32項前半）：合格/所在 way 的
        // 其餘中心線段，只要與顯示裁剪範圍有面積
        // 交集就畫，不再只有跨中心線那截、走廊外
        // 路面缺塊。被 area 覆蓋者仍抑制（真 area
        // 優先）；未合格 way（側邊弱提示/平行側路）
        // 不在此擴展。封頂 24 由 nearestSegments
        // 以 (nearestM, 段到原點距離) 取最近者，
        // 鄰段不擠掉更近的另一條路合格段。
        for ri in records.indices
        where !displayed.contains(ri) && !records[ri].isArea {
            let record = records[ri]
            guard let near = displayWayNear[record.wayId]
            else { continue }
            // bbox 不交顯示盒者裁剪必空，先跳過
            // covered 邊測試與裁剪。
            guard record.bbox.intersects(
                latLo: -Parameters.displayLatM,
                latHi: Parameters.displayLatM,
                fwdLo: Parameters.displayFwdMinM,
                fwdHi: Parameters.displayRoadM)
            else { continue }
            if let a = record.centerA, let b = record.centerB,
               coveredByArea(
                   key: record.key, a: a, b: b,
                   highway: record.highway,
                   halfWidthM: (record.widthM ?? 0) / 2)
                   .covered {
                continue
            }
            let clipped = Self.clipDisplay(record.poly)
            guard clipped.count >= 3 else { continue }
            displayed.insert(ri)
            appendCandidate(Segment(
                polygon: clipped, nearestM: near,
                widthSource: record.widthSource,
                widthM: record.widthM,
                angleDeg: record.angleDeg,
                widthErrorCoeff: record.widthSource
                    .widthErrorCoeff))
        }
        // 側邊弱提示：中心線未合格、路緣進走廊前方者。
        // 已前方合格/已在路面內的同一條 way 不重複提示
        // （同路其他段是同一條路）；onRoad 時不提示側邊。
        var sideHint: SideHint? = nil
        var sideCandidateCount = 0
        if onRoad || rawInside {
            triggerState.sideLatched = []
        } else {
            let qualifiedWayIds = Set(
                triggerState.centerlineLatched.map(\.id))
            var candidates: [(key: SegmentKey, hint: SideHint)] = []
            for record in records
            where (!record.inside || record.coveredUnknown)
                && !qualifiedWayIds.contains(record.key.id) {
                if let hint = Self.sideHintCandidate(
                    poly: record.poly, angleDeg: record.angleDeg,
                    wasLatched: triggerState.sideLatched
                        .contains(record.key),
                    holes: record.holes, hot: hot,
                    bbox: record.bbox) {
                    candidates.append((record.key, hint))
                }
            }
            sideCandidateCount = candidates.count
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
               let ri = depths.indices
                   .filter({ depths[$0] > 0 })
                   .max(by: { depths[$0] < depths[$1] }) {
                let record = records[ri]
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
        // 觸發診斷固定序（第29項）：missCenter=有
        // 前方候選、未在路面、中心線交集全未合格
        // （觸發 miss 本體）；其餘 miss* 為候選在
        // 進中心線判定前被各閘門擋下的計數。
        let missCenter = (!frontIdx.isEmpty && quals.isEmpty
            && !rawInside) ? 1 : 0
        let triggerDiag =
            "ways:\(boundedWays.count),rec:\(records.count)"
            + ",front:\(frontIdx.count),qual:\(quals.count)"
            + ",side:\(sideCandidateCount)"
            + ",inside:\(records.filter { $0.inside }.count)"
            + ",missAngle:\(missAngle)"
            + ",missShallow:\(missShallow)"
            + ",missCovered:\(missCovered)"
            + ",missArea:\(missArea)"
            + ",missCenter:\(missCenter)"
            + ",culled:\(culledCount)"
            + ",incFar:\(incompleteFar ? 1 : 0)"
            + ",incRel:\(incompleteRelevant ? 1 : 0)"
            + ",cleanExh:\(cleanExhaustedCount)"
            + ",simpMiss:\(simplifyMissCount)"
            + ",covExh:\(coveredExhausted ? 1 : 0)"
        return Evaluation(
            segments: nearestSegments(out), nearest: nearest,
            nearestInfo: nearestInfo, onRoadInfo: onRoadInfo,
            onRoad: onRoad, onRoadDepthM: depth,
            sideHint: sideHint, triggerDiag: triggerDiag,
            incompleteFar: incompleteFar,
            incompleteRelevant: incompleteRelevant)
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
    static func updateRoadLatch(
        previous: Bool, nearestM: Double?,
        hot: HotParameters = .defaults) -> Bool {
        guard let nearestM, nearestM.isFinite else { return false }
        return nearestM <= (previous ? hot.roadExitM
                                     : hot.roadEnterM)
    }

    /// 顯示延伸狀態：hasRoad 為提示遲滯閂，extendedSince
    /// 非 nil 表示雷達顯示已擴大到 10m（僅地圖層），absentSince 為車路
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
                                roadID: RoadIdentity? = nil,
                                hot: HotParameters = .defaults)
        -> RoadDisplayState {
        var s = previous
        if let roadID, let prevID = s.roadID, roadID != prevID {
            s.hasRoad = false
            s.extendedSince = nil; s.absentSince = nil
            s.roadID = nil
        }
        if let absent = s.absentSince,
           anchor - absent >= hot.roadHoldS {
            s.hasRoad = false
            s.extendedSince = nil; s.absentSince = nil
            s.roadID = nil
        }
        s.hasRoad = updateRoadLatch(
            previous: s.hasRoad || s.absentSince != nil,
            nearestM: nearestM, hot: hot)
        if s.hasRoad && precise {
            if s.extendedSince == nil {
                s.extendedSince = anchor
            }
            s.absentSince = nil
            if let roadID { s.roadID = roadID }
        } else if s.extendedSince != nil && precise && !s.hasRoad {
            if s.absentSince == nil { s.absentSince = anchor }
            if anchor - (s.absentSince ?? anchor)
                >= hot.roadHoldS {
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

    /// 遲滯打包（單一值型別）：幾何觸發、精確、車路
    /// 顯示延伸/hold、綁定路段、hold 錨點下限、顯示
    /// 距離平滑三件組整包跨背景佇列與 pending 注入，
    /// 不再逐欄手抄（漏抄一欄即遲滯鏈斷裂/舊閂復活）。
    /// EvaluationContext 帶一份、advanceLatches 純
    /// 函式回一份、注入整包賦值；invalid 不注入。
    struct LatchState: Sendable {
        var triggerState = TriggerState()
        var precise = false
        var hasRoad = false
        var extendedSince: TimeInterval? = nil
        var absentSince: TimeInterval? = nil
        var latchedRoadID: RoadIdentity? = nil
        var displayAnchorFloor: TimeInterval = -1e9
        var displayNearestM: Double? = nil
        var displayNearestRoadID: RoadIdentity? = nil
        var displayNearestAnchor: TimeInterval = -1e9
        var extended: Bool { extendedSince != nil }
    }
    /// advanceLatches 產出：新遲滯包＋本輪派生值
    /// （finishEvaluation 組 State 用，不重算閂）。
    struct LatchAdvance: Sendable {
        var latch: LatchState
        var precise: Bool
        var hasRoad: Bool
        var extended: Bool
        var shownNearestM: Double?
        var displayAnchor: TimeInterval
    }
    /// hold 錨點基準：floor 擋 course→羅盤切換錨點
    /// 短暫倒退拉長 hold，但 floor 只在同路段身分
    /// 內有效（換路不繼承），且基準至多超前錨點
    /// roadHoldS——absent 起點＋hold 不越過錨點＋
    /// 新鮮度窗，floor 不延長 hold。
    static func displayAnchorBasis(
        anchor: TimeInterval, floor: TimeInterval,
        roadID: RoadIdentity?,
        previousRoadID: RoadIdentity?,
        hot: HotParameters = .defaults) -> TimeInterval {
        if let roadID, let previousRoadID,
           roadID != previousRoadID {
            return anchor
        }
        return max(anchor, min(floor, anchor + hot.roadHoldS))
    }
    /// 遲滯推進一步（純函式）：previous 為派工快照
    /// 閂、updatedTriggerState 為背景 evaluate 推進
    /// 後的幾何觸發閂；精確/車路/hold/平滑在此同源
    /// 推進。publish 與 skipStale 都呼叫本函式推進
    /// 並注入 pending（skip 不組 State 不 publish）；
    /// invalid 不呼叫、不注入。
    static func advanceLatches(
        previous: LatchState,
        updatedTriggerState: TriggerState,
        evaluation: Evaluation,
        accuracyM: Double, headingAccuracyDeg: Double?,
        anchor: TimeInterval,
        hot: HotParameters = .defaults) -> LatchAdvance {
        var latch = previous
        latch.triggerState = updatedTriggerState
        latch.precise = updatePreciseLatch(
            previous: previous.precise, accuracyM: accuracyM,
            headingAccuracyDeg: headingAccuracyDeg)
        let roadID = evaluation.nearestInfo.flatMap {
            $0.wayId != 0
                ? RoadIdentity(id: $0.wayId, isArea: $0.isArea)
                : nil
        }
        let displayAnchor = displayAnchorBasis(
            anchor: anchor, floor: previous.displayAnchorFloor,
            roadID: roadID,
            previousRoadID: previous.latchedRoadID, hot: hot)
        latch.displayAnchorFloor = displayAnchor
        let display = roadDisplayStep(
            previous: RoadDisplayState(
                hasRoad: previous.hasRoad,
                extendedSince: previous.extendedSince,
                absentSince: previous.absentSince,
                roadID: previous.latchedRoadID),
            nearestM: evaluation.nearest,
            precise: latch.precise, anchor: displayAnchor,
            roadID: roadID, hot: hot)
        latch.hasRoad = display.hasRoad
        latch.extendedSince = display.extendedSince
        latch.absentSince = display.absentSince
        latch.latchedRoadID = display.roadID
        // 顯示距離平滑（只影響文案數字）：同路段且
        // 錨點在新鮮度窗內才沿用前值；onRoad/無路/
        // 無 nearest 重置三件組，不繼承舊路平滑。
        var shown: Double? = nil
        if display.hasRoad, let nearest = evaluation.nearest,
           !evaluation.onRoad {
            let prior = (roadID != nil
                && roadID == previous.displayNearestRoadID
                && displayAnchor
                    - previous.displayNearestAnchor
                    <= Parameters.freshnessWindowS)
                ? previous.displayNearestM : nil
            shown = smoothedDisplayNearestM(
                previous: prior, rawM: nearest)
            latch.displayNearestM = shown
            latch.displayNearestRoadID = roadID
            latch.displayNearestAnchor = displayAnchor
        } else {
            latch.displayNearestM = nil
            latch.displayNearestRoadID = nil
            latch.displayNearestAnchor = displayAnchor
        }
        return LatchAdvance(
            latch: latch, precise: latch.precise,
            hasRoad: display.hasRoad,
            extended: display.extended,
            shownNearestM: shown,
            displayAnchor: displayAnchor)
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
    /// 進須速度下界≥1.0 持續1s 且相對品質
    /// qualityOK=courseAccuracy ≤25° 且（羅盤缺失
    /// 或 ≤羅盤+5°），絕對門檻不降低；退在速度上界
    /// <0.8/無效/羅盤改善（courseAccuracy >羅盤
    /// +10° 且 >15°）時容忍連續2筆或異常持續2s。
    /// 同一筆 fix 重算只檢查異常持續時間、不重複
    /// 計筆；fix 間隔超過定位過期窗視為新串流，
    /// 舊 course 不復活。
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
                    && sample.courseAccuracy > compass! + 10
                    && sample.courseAccuracy > 15)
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
            && (compass == nil
                || sample.courseAccuracy <= compass! + 5)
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
        case location, heading
        case locationFailure, headingFailure
        case authorization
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

    /// 顯示距離平滑（第32項後半）：GPS/朝向抖動使
    /// nearest 在整數界（x.5）兩側跳，數字 4↔5 閃爍
    /// 無平滑。非對稱死區：接近（raw 變小）死區
    /// 0.2m、跟上後顯示值至多比真值遠 0.2m，不延遲
    /// 「路在變近」語意；遠離死區 0.5m，顯示偏近
    /// （保守）不假裝路已退遠；跳變 ≥1.5m（換路/
    /// 快速接近）直接採真值不拖。只平滑文案數字：
    /// nearestRoadM 真值、hasRoad/onRoad/段顯示與
    /// 警告判定一律用未平滑值，不受影響。
    static func smoothedDisplayNearestM(
        previous: Double?, rawM: Double) -> Double {
        let raw = max(rawM, 0)
        guard raw.isFinite, let previous,
              previous.isFinite else { return raw }
        let diff = raw - previous
        if abs(diff) >= 1.5 { return raw }
        if diff < -0.2 { return raw + 0.2 }
        if diff > 0.5 { return raw - 0.5 }
        return previous
    }

    /// 結構化距離顯示（單一判定）：文案與 kind/
    /// 平滑顯示值/不確定度/區間同源算出，PiP/DTO/
    /// 膠囊只消費本結果，不各自從 statusText 或
    /// raw nearest 反推（反推會丟不確定度、把區間
    /// 印成單點假精確）。kind 集合見 State.distanceKind。
    struct DistanceDisplay: Equatable {
        var text: String
        var displayNearestM: Double? = nil
        var uncertaintyM: Double? = nil
        var kind: String = "none"
        var intervalLoM: Double? = nil
        var intervalHiM: Double? = nil
    }

    /// 距離文案依不確定度分級，禁止假精確 0.1m：
    /// 精確且不確定度 ≤1.5m 才報整數公尺
    /// （kind=integer）；其餘報區間（kind=interval，
    /// hi 夾退出門檻10.5m、lo=0 明示可能在腳邊）；
    /// 不確定度 >6m 或朝向誤差未知只說無法定距
    /// （kind=unknown）；onRoad/footEdge 分開標記
    /// 不混同 nearest=0。降級標籤（原因分流）一律
    /// 放文案最前，膠囊截斷先砍尾端也不丟；precise
    /// 但在精度遲滯帶內（誤差已超進入門檻、未超
    /// 退出門檻）或不確定度 >1.5m 時同樣標籤。
    /// displayNearestM 量化 0.1m、uncertaintyM
    /// 向上捨入 0.1m（不低報誤差）；kind 非
    /// integer 時消費端不得印單點距離。
    static func distanceDisplay(nearestM: Double,
                                accuracyM: Double,
                                headingAccuracyDeg: Double?,
                                precise: Bool,
                                onRoad: Bool = false,
                                angleDeg: Double = 90,
                                widthM: Double? = nil,
                                widthErrorCoeff: Double = 0,
                                headingMagnetic: Bool = false,
                                roadExitM: Double =
                                    Parameters.roadExitM,
                                displayNearestM: Double? = nil)
        -> DistanceDisplay {
        let nearest = max(nearestM, 0)
        // 文案數字用平滑顯示值（缺省=真值，見
        // smoothedDisplayNearestM）；腳邊判定
        // （nearest<1）與不確定度仍用真值，平滑不得
        // 把貼腳說成還有一段、或反之。
        let shown = displayNearestM.map { max($0, 0) }
            ?? nearest
        let shownQ = shown.isFinite
            ? (shown * 10).rounded() / 10 : nil
        let tag = degradedReasonLabel(
            accuracyM: accuracyM,
            headingAccuracyDeg: headingAccuracyDeg,
            headingMagnetic: headingMagnetic) + "·"
        guard let headingAccuracyDeg else {
            return DistanceDisplay(
                text: onRoad
                    ? tag + "可能已在車道上，僅供參考"
                    : tag + "附近可能有車路，無法定距",
                displayNearestM: onRoad ? nil : shownQ,
                uncertaintyM: nil,
                kind: onRoad ? "onRoad" : "unknown")
        }
        let uncertainty = distanceUncertaintyM(
            nearestM: nearest, accuracyM: accuracyM,
            headingAccuracyDeg: headingAccuracyDeg,
            angleDeg: angleDeg, widthM: widthM,
            widthErrorCoeff: widthErrorCoeff)
        let uncertaintyQ = uncertainty.isFinite
            ? (uncertainty * 10).rounded(.up) / 10 : nil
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
            let text: String
            if accuracyM.isFinite, accuracyM > 3 {
                text = "可能已在車道上（定位誤差約"
                    + "\(Int(accuracyM.rounded(.up)))"
                    + "公尺，僅供參考）"
            } else if precise, uncertainty.isFinite,
                      uncertainty
                          <= Parameters.distanceMaxUncertaintyM {
                text = prefix + "可能已在車道上（地圖估計）"
            } else {
                text = tag + "可能已在車道上，僅供參考"
            }
            return DistanceDisplay(
                text: text, displayNearestM: nil,
                uncertaintyM: uncertaintyQ, kind: "onRoad")
        }
        guard uncertainty.isFinite,
              uncertainty <= Parameters.distanceMaxUncertaintyM
        else {
            return DistanceDisplay(
                text: tag + "附近可能有車路，無法定距",
                displayNearestM: shownQ,
                uncertaintyM: uncertaintyQ, kind: "unknown")
        }
        if precise,
           uncertainty
               <= Parameters.distanceIntegerMaxUncertaintyM {
            if nearest < 1 {
                // nearest≈0 但原點不在路面內：路緣貼腳/
                // 身旁或斜交走廊重疊，不可說已在車道上。
                return DistanceDisplay(
                    text: prefix
                        + "車路邊已在腳邊或身旁（未判定在車道上）",
                    displayNearestM: shownQ,
                    uncertaintyM: uncertaintyQ,
                    kind: "footEdge")
            }
            // nearest 是中心線入路距離、不是最近路緣：
            // 文案說「前方入路」，不說「最近邊」誤導。
            return DistanceDisplay(
                text: prefix
                    + "前方入路約 \(Int(shown.rounded())) 公尺，請留意",
                displayNearestM: shownQ,
                uncertaintyM: uncertaintyQ, kind: "integer")
        }
        let lo = max(0, Int((shown - uncertainty)
            .rounded(.down)))
        // hi 夾退出門檻10.5m：超過提示範圍的區間上界
        // 無意義（舊法可報到18m）；10.5 本身是已知
        // 門檻值，照實顯示不假裝整數。
        var hi = min((shown + uncertainty).rounded(.up),
                     roadExitM)
        hi = max(hi, lo == 0 ? 1 : Double(lo))
        // hi 恰為退出門檻時照實顯示門檻值（預設10.5，
        // 熱更新可調，去除尾零不假裝整數）。
        let hiText = hi == roadExitM
            ? String(format: "%.4f", hi)
                .replacingOccurrences(
                    of: "0+$", with: "",
                    options: .regularExpression)
                .replacingOccurrences(
                    of: "\\.$", with: "",
                    options: .regularExpression)
            : "\(Int(hi))"
        let text: String
        if lo == 0 {
            text = prefix
                + "前方入路可能在腳邊至 \(hiText) 公尺"
        } else {
            text = precise
                ? prefix + "前方入路約 \(lo)–\(hiText) 公尺"
                : prefix + "附近可能有車路，前方入路約"
                    + " \(lo)–\(hiText) 公尺"
        }
        return DistanceDisplay(
            text: text, displayNearestM: shownQ,
            uncertaintyM: uncertaintyQ, kind: "interval",
            intervalLoM: Double(lo), intervalHiM: hi)
    }

    /// 相容包裝：文案與 distanceDisplay 同源，
    /// 新消費端應改用結構化結果，不再解析文案。
    static func distanceText(nearestM: Double,
                             accuracyM: Double,
                             headingAccuracyDeg: Double?,
                             precise: Bool,
                             onRoad: Bool = false,
                             angleDeg: Double = 90,
                             widthM: Double? = nil,
                             widthErrorCoeff: Double = 0,
                             headingMagnetic: Bool = false,
                             roadExitM: Double =
                                 Parameters.roadExitM,
                             displayNearestM: Double? = nil)
        -> String {
        distanceDisplay(
            nearestM: nearestM, accuracyM: accuracyM,
            headingAccuracyDeg: headingAccuracyDeg,
            precise: precise, onRoad: onRoad,
            angleDeg: angleDeg, widthM: widthM,
            widthErrorCoeff: widthErrorCoeff,
            headingMagnetic: headingMagnetic,
            roadExitM: roadExitM,
            displayNearestM: displayNearestM).text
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
/// 不被合併後的定位/羅盤插隊。heading failure 與
/// location failure 拆兩槽各自 seq：full failure 不被
/// headingOnly 覆蓋，兩者都到都套用。時間閘：failure
/// 前的 location/heading payload（callbackUptime ≤
/// 對應 failure）排空時丟棄計數、不得復活，failure
/// 後的新 payload 照常恢復。payload 的錨點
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
        // headingFailure 只清朝向（共用失敗分類，
        // 第21項後半），定位輸入與查詢不受影響。
        var headingOnly = false
    }
    struct AuthorizationPayload {
        var status: CLAuthorizationStatus
        // 精確定位開關（full/reduced）：只帶 status
        // 時關精確判不出來、靜默死亡（第21項）。
        var accuracy: CLAccuracyAuthorization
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
    private var locationFailure: (Int, FailurePayload)?
    private var headingFailure: (Int, FailurePayload)?
    private var authorization: (Int, AuthorizationPayload)?
    // 第29項 consumer drop 計數：同類 payload 未排空
    // 被新筆覆蓋（coalesced）與 clear 丟棄未排空
    // （cleared）不再沉默；drain/clear 時由 MainActor
    // 呼叫端取走記入 WebDiagnostics（本類 nonisolated，
    // 只計數不 log）。
    private var dropCounts: [String: Int] = [:]
    private func noteDropLocked(_ reason: String) {
        dropCounts[reason, default: 0] += 1
    }
    /// 取走並清零 drop 計數（drain 端呼叫）。
    func takeDropCounts() -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        let out = dropCounts; dropCounts = [:]
        return out
    }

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
        let schedule = offer()
        if location != nil {
            noteDropLocked("coalescedLocation")
        }
        location = (seq, p)
        return schedule
    }
    func offerHeading(_ p: HeadingPayload) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let schedule = offer()
        if heading != nil {
            noteDropLocked("coalescedHeading")
        }
        heading = (seq, p)
        return schedule
    }
    func offerFailure(_ p: FailurePayload) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let schedule = offer()
        // 兩槽分開：headingOnly 不覆蓋 full failure，
        // full 也不吞 heading failure，兩者都套用。
        if p.headingOnly {
            if headingFailure != nil {
                noteDropLocked("coalescedHeadingFailure")
            }
            headingFailure = (seq, p)
        } else {
            if locationFailure != nil {
                noteDropLocked("coalescedLocationFailure")
            }
            locationFailure = (seq, p)
        }
        return schedule
    }
    func offerAuthorization(
        _ p: AuthorizationPayload) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let schedule = offer()
        if authorization != nil {
            noteDropLocked("coalescedAuthorization")
        }
        authorization = (seq, p)
        return schedule
    }
    /// stop/start 清未排空 payload（舊世代回呼不進新
    /// 世代）；已排程 drain 之後 take 到空集合直接回。
    @discardableResult
    func clear() -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        for (kind, present) in [
            ("Location", location != nil),
            ("Heading", heading != nil),
            ("LocationFailure", locationFailure != nil),
            ("HeadingFailure", headingFailure != nil),
            ("Authorization", authorization != nil)]
        where present {
            noteDropLocked("cleared\(kind)")
        }
        location = nil; heading = nil
        locationFailure = nil; headingFailure = nil
        authorization = nil
        scheduled = false
        let out = dropCounts; dropCounts = [:]
        return out
    }
    func take() -> [Action] {
        lock.lock(); defer { lock.unlock() }
        scheduled = false
        // 時間閘：failure 前的 payload 不得復活。
        // location 受 locationFailure 把關；heading
        // 受兩種 failure 把關（full 亦清朝向）。
        // callbackUptime > failure 者是 failure 後
        // 新輸入，照常保留恢復。
        if let location, let locationFailure,
           location.1.callbackUptime
               <= locationFailure.1.callbackUptime {
            noteDropLocked("preFailureLocation")
            self.location = nil
        }
        if let heading {
            let gate = max(
                locationFailure?.1.callbackUptime ?? -1e9,
                headingFailure?.1.callbackUptime ?? -1e9)
            if heading.1.callbackUptime <= gate {
                noteDropLocked("preFailureHeading")
                self.heading = nil
            }
        }
        var seqs: [(kind: RoadAhead.CallbackKind, seq: Int)] = []
        if let location {
            seqs.append((.location, location.0))
        }
        if let heading { seqs.append((.heading, heading.0)) }
        if let locationFailure {
            seqs.append((.locationFailure, locationFailure.0))
        }
        if let headingFailure {
            seqs.append((.headingFailure, headingFailure.0))
        }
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
            case .locationFailure:
                if let locationFailure {
                    actions.append(.failure(locationFailure.1))
                }
            case .headingFailure:
                if let headingFailure {
                    actions.append(.failure(headingFailure.1))
                }
            case .authorization:
                if let authorization {
                    actions.append(
                        .authorization(authorization.1))
                }
            }
        }
        location = nil; heading = nil
        locationFailure = nil; headingFailure = nil
        authorization = nil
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
/// 單一在途請求（busy 防禦回報）；身分以單調
/// token＋session/task 物件身分驗證（不用
/// taskIdentifier），completion exactly-once、
/// 舊 session 遲到回呼一律 no-op。
final class OverpassTransport: NSObject, URLSessionDataDelegate {
    /// per-request context：身分是單調遞增 UInt64
    /// token（永不重用）＋session/task 物件身分，
    /// 不用 taskIdentifier（跨 session 可重複，舊
    /// session 遲到回呼會誤殺新查詢）。delegate/
    /// timer/finish/cancel 全驗 token 與物件身分，
    /// finish 在 lock 內先移除 current 再呼叫
    /// completion，exactly-once，舊回呼 no-op。
    private final class RequestContext {
        let token: UInt64
        var session: URLSession?
        var task: URLSessionDataTask?
        var buffer = Data()
        var statusCode = 0
        var retryAfterS: Double?
        var redirectCount = 0
        let allowedHost: String?
        let completion: @Sendable (OverpassResult) -> Void
        var timer: DispatchWorkItem?
        init(token: UInt64, allowedHost: String?,
             completion: @escaping @Sendable
                 (OverpassResult) -> Void) {
            self.token = token
            self.allowedHost = allowedHost
            self.completion = completion
        }
    }
    private let lock = NSLock()
    private var nextToken: UInt64 = 0
    private var current: RequestContext?

    /// 啟動請求，回傳 task 供 service 標記在途；
    /// busy（已有在途）回 nil 且 completion 以
    /// note=busy 非同步呼叫一次（本地取消語意）。
    func start(request: URLRequest,
               completion: @escaping @Sendable
                   (OverpassResult) -> Void)
        -> URLSessionDataTask? {
        lock.lock()
        guard current == nil else {
            lock.unlock()
            DispatchQueue.global(qos: .utility).async {
                completion(OverpassResult(
                    code: 0, retryAfterS: nil,
                    urlErrorCode: nil, data: nil,
                    note: "busy"))
            }
            return nil
        }
        nextToken &+= 1
        if nextToken == 0 { nextToken = 1 }
        let token = nextToken
        let ctx = RequestContext(
            token: token,
            allowedHost: request.url?.host?.lowercased(
                with: Locale(identifier: "en_US_POSIX")),
            completion: completion)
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
        ctx.session = session
        let task = session.dataTask(with: request)
        ctx.task = task
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard let cur = self.current,
                  cur.token == token else {
                self.lock.unlock(); return
            }
            let task = cur.task
            let status = cur.statusCode
            let retry = cur.retryAfterS
            self.lock.unlock()
            task?.cancel()
            self.finish(token: token, result: OverpassResult(
                code: status, retryAfterS: retry,
                urlErrorCode: NSURLErrorTimedOut,
                data: nil, note: "deadline"))
        }
        ctx.timer = timer
        current = ctx
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now()
                + RoadAhead.Parameters.totalDeadlineS,
            execute: timer)
        task.resume()
        return task
    }

    /// 取消在途請求並同步釋放槽位（stop/hot/授權
    /// 失效用）：finish 先移除 current，呼叫端可
    /// 立即 start 新查詢不吃 busy；completion 仍
    /// exactly-once（cancelled，本地取消語意）。
    func cancel() {
        lock.lock()
        let ctx = current
        lock.unlock()
        guard let ctx else { return }
        ctx.task?.cancel()
        finish(token: ctx.token, result: OverpassResult(
            code: 0, retryAfterS: nil,
            urlErrorCode: NSURLErrorCancelled,
            data: nil, note: "cancelled"))
    }

    private func finish(token: UInt64,
                        result: OverpassResult) {
        lock.lock()
        guard let ctx = current, ctx.token == token else {
            lock.unlock(); return
        }
        current = nil
        ctx.timer?.cancel(); ctx.timer = nil
        let session = ctx.session
        ctx.session = nil; ctx.task = nil
        ctx.buffer = Data()
        lock.unlock()
        session?.invalidateAndCancel()
        ctx.completion(result)
    }

    /// delegate 身分驗證：session 與 task 物件身分
    /// 皆須等於 current context（不看 taskIdentifier）。
    private func context(session: URLSession,
                         task: URLSessionTask)
        -> RequestContext? {
        lock.lock(); defer { lock.unlock() }
        guard let ctx = current,
              ctx.session === session,
              ctx.task === task else { return nil }
        return ctx
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable
                        (URLRequest?) -> Void) {
        lock.lock()
        let ctx = (current?.session === session
                   && current?.task === task) ? current : nil
        let host = ctx?.allowedHost
        let count = ctx?.redirectCount ?? 0
        if let ctx { ctx.redirectCount += 1 }
        lock.unlock()
        let newHost = request.url?.host?.lowercased(
            with: Locale(identifier: "en_US_POSIX"))
        // 只准同 host https 307/308（方法/body 不變）；
        // 301/302/303 會把 POST 變 GET、跨 host 會把
        // 座標 body 帶去第三方，一律拒絕。
        let ok = ctx != nil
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
        guard let ctx = context(session: session,
                                task: dataTask) else {
            completionHandler(.cancel)
            return
        }
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        // Retry-After delta-seconds 優先於 HTTP-date
        // （parseRetryAfterS 先試 delta），HTTP-date
        // 以牆鐘換算、容忍裝置牆鐘誤差（過去回 0）。
        let retry = RoadAhead.parseRetryAfterS(
            http?.value(forHTTPHeaderField: "Retry-After"))
        lock.lock()
        if current === ctx {
            ctx.statusCode = code
            ctx.retryAfterS = retry
        }
        lock.unlock()
        let respHost = response.url?.host?.lowercased(
            with: Locale(identifier: "en_US_POSIX"))
        let hostOK = response.url?.scheme == "https"
            && respHost != nil && respHost == ctx.allowedHost
            && (response.url?.port == nil
                || response.url?.port == 443)
            && response.url?.user == nil
        // 非 200／host 不符／宣告長度超上限：只取
        // 狀態與 Retry-After，取消串流不收 body。
        if !hostOK || code != 200
            || response.expectedContentLength
                > Int64(RoadAhead.Parameters.maxResponseBytes) {
            completionHandler(.cancel)
            finish(token: ctx.token,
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
        guard let ctx = current,
              ctx.session === session,
              ctx.task === dataTask else {
            lock.unlock(); return
        }
        // 超上限的 chunk 不入 buffer 即 abort：
        // 記憶體恆 ≤2MiB，不先收完才驗。
        if ctx.buffer.count + data.count
            > RoadAhead.Parameters.maxResponseBytes {
            let retry = ctx.retryAfterS
            let token = ctx.token
            lock.unlock()
            dataTask.cancel()
            finish(token: token,
                   result: OverpassResult(
                    code: 200, retryAfterS: retry,
                    urlErrorCode: nil, data: nil,
                    note: "oversize"))
            return
        }
        ctx.buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        guard let ctx = current,
              ctx.session === session,
              ctx.task === task else {
            lock.unlock(); return
        }
        let code = ctx.statusCode
        let retry = ctx.retryAfterS
        let data = ctx.buffer
        let token = ctx.token
        lock.unlock()
        if let error {
            let nsError = error as NSError
            finish(token: token,
                   result: OverpassResult(
                    code: code, retryAfterS: retry,
                    urlErrorCode: nsError.code,
                    data: nil, note: nil))
        } else {
            finish(token: token,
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
    /// 熱更新 road 參數（第30項後半）：WarningEngine
    /// 套用參數時轉交；預設全殼值。變更即清快取幾何
    /// 與遲滯、在途查詢作廢（generation+1），舊半徑
    /// 查回的幾何不得冒充新半徑覆蓋。
    private(set) var hotParameters =
        RoadAhead.HotParameters.defaults
    func applyHotParameters(
        _ hot: RoadAhead.HotParameters) {
        guard hot != hotParameters else { return }
        // pending query 快照須在 invalidate 清輸入前
        // 擷取：新鮮 fix 才准以新半徑立即重查，舊
        // 回應 generation 作廢不覆寫。transport.cancel
        // 同步釋放槽位，新查詢不吃 busy、不計失敗。
        let pendingLoc = (running
            && netNow - lastLocContAt
                <= RoadAhead.Parameters.queryLocMaxAgeS)
            ? lastLoc : nil
        let pendingLocContAt = lastLocContAt
        hotParameters = hot
        invalidateRoadData()
        appliedLoad = nil  // 降載表含查詢間隔/精度門檻
        guard running else { return }
        pendingHotRequery = true
        pendingHotLoc = pendingLoc
        pendingHotLocContAt = pendingLocContAt
        if let pendingLoc,
           dispatchPendingHotQuery(pendingLoc) {
            pendingHotRequery = false
            pendingHotLoc = nil
        }
        recompute(force: true)
    }
    /// 延後啟用旗標（v1.42）：init 不載 rate-limit、
    /// 不註冊共用廣播，首幀後 activateIfNeeded 或
    /// 首次 start/guidance 使用才做，冷啟動首幀前
    /// 主執行緒零重活。查詢路徑（start）必先啟用，
    /// Retry-After 承諾不因延後被繞過。
    private var activated = false

    override init() {
        super.init()
    }

    /// 首幀後/首次使用啟用（冪等）：載入持久化
    /// rate-limit 並註冊共用授權/降載廣播。
    func activateIfNeeded() {
        guard !activated else { return }
        activated = true
        // 429/全域 backoff 持久化載入：重啟不繞過
        // Retry-After 承諾（見 loadPersistedRateLimit）。
        loadPersistedRateLimit()
        // 共用授權/降載廣播（第21項後半）：授權變化
        // 單一路徑走中心廣播，不以 manager 是否建立
        // 雙重阻擋（舊 manager==nil 閘門使 manager
        // 已建立時停偵測後廣播被擋、引導消失）；自有
        // delegate 信箱同值由 applyAuthorization 以
        // (status, accuracy) 去重 no-op。
        // 降載廣播只觸發重算（hot 參數為本層專屬，
        // 不直接套中心以預設 hot 算的值）。
        SharedLocationAuthorization.shared
            .registerAuthorizationHandler { [weak self] state in
                guard let self,
                      self.wantsAuthorizationGuidance
                        || self.running
                else { return }
                self.applyAuthorization(
                    RoadAheadCallbackMailbox
                        .AuthorizationPayload(
                            status: state.status,
                            accuracy: state.accuracy,
                            callbackUptime: self.now))
            }
        SharedLocationAuthorization.shared
            .registerLoadHandler { [weak self] _ in
                self?.refreshLoadParams()
            }
    }
    private var manager: CLLocationManager?
    private var running = false
    private var generation = 0
    private var ways: [RoadAhead.Way] = []
    private var queryCenter: CLLocationCoordinate2D?
    // 快取幾何是否不完整（parse 截斷）：與 ways/
    // queryCenter 同步寫入，查無路降 waiting。
    private var cacheIncomplete = false
    // 被丟棄可用幾何離查詢中心最近距離（parse
    // droppedNearestDistFromCenterM 同步寫入）：
    // 兩級 incomplete 判相關性用；nil＋incomplete
    // ＝距離未知，視為相關（查無路只能 waiting）。
    private var cacheDroppedNearestDistFromCenterM: Double?
    private var cacheIncompleteRelevanceUnknown = false
    // stride 抽稀弦偏差（parse 同步寫入）：兩級
    // incomplete 判級用，≤0.3 只 diag。
    private var cacheStrideMaxDeviationM: Double?
    private var cacheStrideDeviationDistFromCenterM: Double?
    // hot 變更 pending 重查：新半徑查詢未發出前
    // 保留（backoff/授權/精度閘門仍把關，不繞
    // 429）；新 fix 到達或計時器到期再試。
    private var pendingHotRequery = false
    private var pendingHotLoc: CLLocation?
    private var pendingHotLocContAt: TimeInterval = -1e9
    // way-only 降級冷卻到期（連續時鐘）：完整查詢
    // 被父 relation 膨脹打死後，冷卻內直接查
    // way-only；stop 不清（同退避，開關來回切不
    // 得繞過冷卻重打完整查詢撐爆）。
    private var wayOnlyUntil: TimeInterval = 0
    // way-only 意圖（Retry-After 退避後/interval
    // floor 未滿時延後降級）：退避後首查 way-only，
    // 首查接受後消費意圖並上冷卻；notBefore 為
    // 退避到期或 lastAttempt+floor，意圖查詢不繞
    // 退避/floor/endpoint block（同一查詢預算）。
    private var pendingWayOnlyIntent = false
    private var wayOnlyNotBefore: TimeInterval = 0
    // 目前快取中心相對查詢當下位置的 prefetch 前移量
    // （排程封頂公式用）；查詢成功才更新，失敗保留舊值。
    private var queryCenterShiftM = 0.0
    // 空間有效遲滯閂（updateSpatialLatch）：邊界
    // 抖動不閃爍 waiting/幾何。spatialInvalidSince
    // 為失效（含遲滯帶）持續起點（連續時鐘，fix
    // 時刻基準）：持續≥3s 覆寫靜止觸發恢復查詢。
    private var spatialValidLatched = false
    private var spatialInvalidSince: TimeInterval?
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
    // 持久化紀錄（per-host issued/duration/deadline，
    // 不存座標）：與 endpointBlockedUntil/backoffUntil
    // 同步更新，單一 UserDefaults key 原子寫入。
    private var endpointBlockRecords:
        [RoadAhead.EndpointBlockRecord?] =
        Array(repeating: nil,
              count: RoadAhead.endpoints.count)
    private var globalBackoffRecord:
        RoadAhead.EndpointBlockRecord?
    // 持久化 global backoff consume-once marker：
    // 載入套用後標記並回寫，衰減/重啟不得清未
    // 到期 global backoff 繞過全域等待。
    private var persistedGlobalBackoffConsumed = false
    private var nextPrimaryProbeAt: TimeInterval = 0
    private var failStreak = 0
    private var endpointIndex = 0
    private var lastFailureWasOffline = false
    private var task: URLSessionDataTask?
    private let transport = OverpassTransport()
    private var pathMonitor: NWPathMonitor?
    private var lastLoc: CLLocation?
    /// GPS Kalman 平滑：只在 applyLocation（MainActor、
    /// watermark 後）餵入，狀態不跨執行緒；清定位
    /// 輸入時一併 reset。平滑座標配原始 accuracy
    /// 往下送，不造假精度（見 LocationKalmanFilter）。
    private let locationKalman = LocationKalmanFilter()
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
    // pendingState 所屬 generation：flush 前把關，
    // hot/授權/stop 世代切換後的舊 pending 不補送。
    private var pendingStateGeneration = -1
    // heading failure 時間閘：此時刻（含）前的
    // heading payload 不得復活朝向；anchor 不被
    // heading failure 往後推（保留原 headingAt）。
    private var headingFailureAt: TimeInterval?
    // 定位失敗/未授權閂：失敗後計時器 recompute 不得拿
    // 失敗前的定位/朝向把道路層復活；定位失敗等失敗後
    // 新定位（lastLocAt > failureAt）解閂，授權恢復
    // 則先清輸入再解授權閂（第21項），皆不復活舊投影。
    private var failureAt: TimeInterval?
    private var failureStatus = "poorGPS"
    private var failureText = ""
    // 目前授權問題（第21項前半）：publish 注入 State，
    // ContentView/DTO 據此引導設定；recompute 每秒
    // 以共用中心現值複核，撤銷/關精確不靠回呼
    // 有無才重繪。wantsAuthorizationGuidance：開關
    // 開啟但未偵測時仍發布引導狀態（設定列看得到
    // 按鈕），stop 清除不復活。
    private var authorizationIssue:
        RoadAhead.AuthorizationIssue?
    // 廣播/信箱雙路徑同 (status, accuracy) 去重：
    // 已套用同值不重複清輸入/重發。start 重置，
    // 關開關（clearAuthorizationGuidance）重置；
    // 停止偵測保留，idle 同值廣播 no-op 維持 off。
    private var lastAuthorizationState:
        SharedLocationAuthorizationState?
    private var wantsAuthorizationGuidance = false
    // 第28項：notDetermined 且偵測中開啟/啟動時只登記
    // deferred，不呼叫 requestWhenInUseAuthorization；
    // WarningEngine 在停止且前景時才正式請求。
    private var authorizationRequestDeferred = false
    // 查詢狀態拆欄（第29項，見 State.queryPhase）：
    // phase/host/detail 分開存，load 另由 publish 注入
    // loadLabel，不再混成一串 queryStatus。
    private var queryPhase = "idle"
    private var queryHost = "-"
    private var queryDetail = "-"
    private func setQuery(phase: String, host: String = "-",
                          detail: String = "-") {
        queryPhase = phase
        queryHost = host.isEmpty ? "-" : host
        queryDetail = detail.isEmpty ? "-" : detail
    }
    /// State 診斷欄共用填入（第29項）：快取年齡/ways/
    /// 不完整與查詢拆欄，emit/recompute/off 同源。
    private func fillDiag(_ s: inout RoadAhead.State) {
        s.cacheAgeS = queryCenter == nil ? nil
            : max(0, Int(netNow - lastSuccessAt))
        s.cacheWays = ways.count
        s.cacheIncomplete = cacheIncomplete
        // emit 路徑無 evaluate 分類：保守 Relevant
        // diag（不影響 emit status），finishEvaluation
        // 以本輪兩級判定覆寫。
        s.incompleteFar = false
        s.incompleteRelevant = cacheIncomplete
        s.queryPhase = queryPhase
        s.queryHost = queryHost
        s.queryDetail = queryDetail
    }
    /// off 狀態帶診斷（退避 circuitOpen 等查詢拆欄
    /// 不因關閉被吞，export 摘要看得到）。
    private func offState() -> RoadAhead.State {
        var s = RoadAhead.State.off
        s.suppressionReason = "off"
        s.loadLabel = (appliedLoad
            ?? currentLoadParams()).label
        fillDiag(&s)
        // 快取已清（stop）或未建：年齡/ways 不沿用舊值。
        if queryCenter == nil {
            s.cacheAgeS = nil; s.cacheWays = 0
            s.cacheIncomplete = false
            s.incompleteFar = false
            s.incompleteRelevant = false
        }
        return s
    }
    /// mailbox drop 計數記入診斷（第29項）。
    private func noteMailboxDrops(
        _ counts: [String: Int]) {
        for (reason, n) in counts.sorted(
            by: { $0.key < $1.key }) {
            WebDiagnostics.shared.noteMapDrop(
                consumer: "mailbox", reason: reason,
                count: n)
        }
    }
    // 遲滯打包（LatchState 單一值型別）：幾何觸發/
    // 精確/車路延伸 hold/綁定路段/hold 錨點下限/
    // 顯示平滑三件組整包快照與注入，不逐欄手抄。
    private var latch = RoadAhead.LatchState()
    private var lastEmitAt: TimeInterval = 0
    // 熱/低電量降載（第18項）：appliedLoad 為已套用到
    // manager 的參數；計時器每秒與每次 recompute/maybeQuery
    // 前刷新比對，變化才重設 GPS/停更/恢復。recompute
    // 節流：lastRecomputeAt＋尾隨補跑，heading 高頻回呼
    // 不再每筆都全掃 evaluate（發布節流擋不住計算）。
    private var appliedLoad: RoadAhead.LoadParams?
    private var lastRecomputeAt: TimeInterval = -1e9
    private var trailingRecompute: Task<Void, Never>?
    // 第28項 display-only 隔離：evaluateDetailed 是
    // road 層最重的幾何掃描（封頂 ways/點數/area
    // 預算下仍可達數十 ms），移至 utility serial
    // queue 背景執行，不佔 MainActor 延遲警告
    // publish 的聲音/震動派送。MainActor 只做輕量
    // 閘門快照與結果套用；同時只跑一筆、在途期間
    // 新輸入只保留最新 pending（合併計數不沉默），
    // 完成時以 generation/epoch/錨點年齡/快取 TTL/
    // 授權/降載複核，重置或降級後舊投影不復活。
    private let evaluationQueue = DispatchQueue(
        label: "pedestrian.roadahead.evaluate",
        qos: .utility)
    private var evaluationSeq = 0
    private var evaluationEpoch = 0
    private var evaluationInFlightSeq: Int?
    private var pendingEvaluation: EvaluationContext?
    // 派工退避：上次 evaluate 耗時與派工時刻決定
    // 下次派工最小間隔（evaluateDispatchIntervalS）；
    // 失效完成同輸入指紋退避至 invalidBackoffUntil，
    // 成功/換查詢/新輸入（指紋變）重置。退避只延
    // 派工，不洗 ctx 新鮮度錨點。
    private var lastEvaluateDurationS = 0.0
    private var lastEvaluationDispatchAt: TimeInterval = -1e9
    private var invalidEvaluationFingerprint: String?
    private var invalidEvaluationBackoffUntil: TimeInterval = 0
    private var evaluationWakeup: Task<Void, Never>?
    /// evaluate 快照（Sendable 值型別整包跨佇列）：
    /// 輸入、遲滯閂前值、診斷欄同源快照，完成套用
    /// 不讀已被新輸入改寫的 service 現值冒充本筆。
    private struct EvaluationContext: Sendable {
        var seq: Int
        var generation: Int
        var epoch: Int
        var ways: [RoadAhead.Way]
        var userE: Double
        var userN: Double
        var heading: Double
        var headingAcc: Double?
        var headingMagneticUsed: Bool
        var headingSource: String
        var acc: Double
        var anchor: TimeInterval
        var dispatchUpNow: TimeInterval
        var dispatchContNow: TimeInterval
        var cacheIncomplete: Bool
        var droppedNearestDistFromCenterM: Double?
        var incompleteRelevanceUnknown: Bool
        var strideMaxDeviationM: Double?
        var strideDeviationDistFromCenterM: Double?
        /// 輸入指紋（錨點/朝向/精度/位置/查詢成功
        /// 時刻）：失效退避同輸入判定，變即新輸入。
        var inputFingerprint: String
        var hot: RoadAhead.HotParameters
        /// 遲滯快照整包（advanceLatches 前值）。
        var latch: RoadAhead.LatchState
        /// 快照查詢中心/成功時刻：完成時與目前
        /// center/ways 一致性複核（local stale 判定）。
        var centerLat: Double
        var centerLon: Double
        var lastSuccessAt: TimeInterval
        var cacheAgeS: Int?
        var cacheWays: Int
        var queryPhase: String
        var queryHost: String
        var queryDetail: String
    }
    private var now: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
    /// 連續時鐘（含睡眠）：網路懲罰/快取/年齡判定用。
    private var netNow: TimeInterval {
        RoadAhead.continuousNow()
    }

    /// 懲罰衰減：距上次嘗試>1h 重置 streak、回主站
    /// 偏好；未到期 global backoff 不得清（重啟後
    /// lastAttemptAt 未持久化、衰減恆觸發，清之即
    /// 繞過全域等待，見 penaltyDecayAction），到期
    /// 才清。per-endpoint Retry-After deadline 不清
    /// （伺服器承諾可能>1h）。start 與每次
    /// maybeQuery 前呼叫，快速開關切換不觸發（防
    /// 繞退避），隔夜重開不背舊懲罰。
    private func applyPenaltyDecay() {
        let t = netNow
        let action = RoadAhead.penaltyDecayAction(
            lastAttemptAt: lastAttemptAt, now: t,
            globalBackoffRemainingS: backoffUntil - t)
        guard action.resetStreak else { return }
        failStreak = 0
        endpointIndex = 0
        nextPrimaryProbeAt = 0
        lastFailureWasOffline = false
        // 未到期 global backoff 不清（重啟衰減繞過
        // 防護）；到期才清 backoff 與持久化 record。
        guard action.clearGlobalBackoff else { return }
        backoffUntil = min(backoffUntil, t)
        clearGlobalBackoffRecord()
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
            Task(priority: .utility) { @MainActor [weak self] in
                guard let self, self.running,
                      self.lastFailureWasOffline else { return }
                self.lastFailureWasOffline = false
                // 只清離線短退避：長於離線重試的未到期
                // 全域退避（429/Retry-After）不繞過。
                if self.backoffUntil - self.netNow
                    <= RoadAhead.Parameters.offlineRetryS + 1 {
                    self.backoffUntil = min(
                        self.backoffUntil, self.netNow)
                    self.clearGlobalBackoffRecord()
                }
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

    /// 是否仍須跳系統授權框（只有 notDetermined 會跳；
    /// 已拒絕/受限/精確關閉走設定引導，不算待請求）。
    var needsAuthorizationRequest: Bool {
        // 讀共用中心現值，不為讀狀態建立 manager。
        SharedLocationAuthorization.shared.state.status
            == .notDetermined
    }

    /// 協調者登記延後授權（pending 含 location）：
    /// 不跳框、不啟動定位、不建 manager，只讓
    /// start/recompute 文案明示待停止後請求。請求權
    /// 集中 AuthorizationCoordinator，消費者不得
    /// 自行 request；正式請求發出後協調者經
    /// noteAuthorizationRequestIssued 清 deferred。
    func deferAuthorizationRequest() {
        activateIfNeeded()
        wantsAuthorizationGuidance = true
        let wasDeferred = authorizationRequestDeferred
        authorizationRequestDeferred = true
        authorizationIssue = currentAuthorizationIssue()
        if running, !wasDeferred,
           let authorizationIssue {
            latchFailure(
                status: "error",
                text: RoadAhead.authorizationText(
                    authorizationIssue, deferred: true))
        }
    }

    /// 協調者已發出定位請求（或 pending 已無
    /// location）：清 deferred。idle 狀態維持 off
    /// （segments 清、display 6m），guidance 由
    /// Engine 純推導，不保留舊 error snapshot；
    /// 偵測中才重發授權文案更新 deferred 變體。
    func noteAuthorizationRequestIssued() {
        activateIfNeeded()
        wantsAuthorizationGuidance = true
        let wasDeferred = authorizationRequestDeferred
        authorizationRequestDeferred = false
        authorizationIssue = currentAuthorizationIssue()
        if running, wasDeferred,
           let authorizationIssue {
            latchFailure(
                status: "error",
                text: RoadAhead.authorizationText(
                    authorizationIssue, deferred: false))
        }
    }

    /// 冷啟動只登記引導意圖、不跳授權框：guidance
    /// 由 Engine 推導，idle 狀態維持 off，不發
    /// error snapshot 冒充即時狀態。
    func refreshAuthorizationGuidance() {
        activateIfNeeded()
        wantsAuthorizationGuidance = true
        authorizationIssue = currentAuthorizationIssue()
        if !running, state.status != "off" {
            state = offState(); onState?(state)
        }
    }
    /// 共用中心現值授權判定（第21項後半）：回呼
    /// 遺漏/延遲時 recompute 與 maybeQuery 以現值
    /// 複核（撤銷重繪延遲的背靠，至多計時器 1 秒）；
    /// 自有 manager 未建立也準確，不假報可用。
    private func currentAuthorizationIssue()
        -> RoadAhead.AuthorizationIssue? {
        SharedLocationAuthorization.shared.state.issue
    }
    /// 授權失效/恢復時清定位與朝向輸入（水位保留）：
    /// 舊投影不殘留、舊輸入不借重新授權復活，
    /// 等授權後的新 fix 才重建道路層。
    private func clearLocationInputs() {
        locationKalman.reset()
        lastLoc = nil; lastLocAt = -1e9
        lastLocContAt = -1e9
        headingDeg = nil; headingAccuracyDeg = nil
        headingMagnetic = false
        headingAt = -1e9; headingContAt = -1e9
    }
    /// 統一道路資料失效：授權撤銷/精確定位關閉/
    /// 關閉車路開關/hot 參數變更共用。generation+1
    /// 作廢在途 completion、transport.cancel() 同步
    /// 釋放槽位（非只 task?.cancel()）、清快取/空間
    /// 閂/move candidate/道路遲滯/pending evaluate/
    /// 定位朝向輸入。保留 429 deadline/backoff/fail
    /// streak/endpoint 選擇/way-only 冷卻/最小間隔
    /// （開關與授權來回切不得繞過伺服器承諾）。
    /// 只在轉換或仍有 task/cache/輸入時執行，每秒
    /// recompute 複核不重複 bump generation。
    @discardableResult
    private func invalidateRoadData() -> Bool {
        let hasWork = task != nil || queryCenter != nil
            || !ways.isEmpty || cacheIncomplete
            || cacheDroppedNearestDistFromCenterM != nil
            || spatialValidLatched
            || moveCandidateFirstFixAt != nil
            || pendingEvaluation != nil
            || lastLoc != nil || headingDeg != nil
        guard hasWork else { return false }
        generation += 1
        transport.cancel(); task = nil
        ways = []; queryCenter = nil
        lastSuccessAt = -1e9
        cacheIncomplete = false
        cacheDroppedNearestDistFromCenterM = nil
        cacheIncompleteRelevanceUnknown = false
        cacheStrideMaxDeviationM = nil
        cacheStrideDeviationDistFromCenterM = nil
        queryCenterShiftM = 0
        spatialValidLatched = false
        spatialInvalidSince = nil
        moveCandidateFirstFixAt = nil
        moveCandidateCoord = nil
        resetHysteresisState()
        pendingEvaluation = nil
        clearLocationInputs()
        return true
    }

    // MARK: 429/backoff 持久化（不存座標）
    private static let rateLimitDefaultsKey =
        "roadAhead.rateLimit.v1"
    /// 載入持久化 deadline：remaining 夾限後轉連續
    /// 時鐘；損壞/過期紀錄丟棄並回寫清理後狀態。
    /// 往後調鐘 remaining 夾 duration 不延長，往前
    /// 調鐘可繞過（牆鐘持久化殘留，見
    /// EndpointBlockRecord 註解）。
    private func loadPersistedRateLimit() {
        let defaults = UserDefaults.standard
        guard let raw = defaults.dictionary(
            forKey: Self.rateLimitDefaultsKey) else { return }
        let nowEpoch = Date().timeIntervalSince1970
        let t = netNow
        var dirty = false
        if let list = raw["endpoints"] as? [[String: Any]] {
            for item in list {
                guard let host = item["host"] as? String,
                      let issued = (item["issuedAtEpoch"]
                          as? NSNumber)?.doubleValue,
                      let duration = (item["durationS"]
                          as? NSNumber)?.doubleValue,
                      let deadline = (item["deadlineEpoch"]
                          as? NSNumber)?.doubleValue,
                      let idx = RoadAhead.endpoints
                          .firstIndex(where: {
                              URL(string: $0)?.host == host
                          })
                else { dirty = true; continue }
                let record = RoadAhead.EndpointBlockRecord(
                    host: host, issuedAtEpoch: issued,
                    durationS: duration,
                    deadlineEpoch: deadline)
                guard let remaining = RoadAhead
                    .blockRemainingS(record,
                                     nowEpoch: nowEpoch)
                else { dirty = true; continue }
                endpointBlockRecords[idx] = record
                endpointBlockedUntil[idx] = max(
                    endpointBlockedUntil[idx], t + remaining)
            }
        } else if raw["endpoints"] != nil { dirty = true }
        if let g = raw["global"] as? [String: Any],
           let issued = (g["issuedAtEpoch"]
               as? NSNumber)?.doubleValue,
           let duration = (g["durationS"]
               as? NSNumber)?.doubleValue,
           let deadline = (g["deadlineEpoch"]
               as? NSNumber)?.doubleValue {
            if let remaining = RoadAhead
                .globalBackoffRemainingS(
                    issuedAtEpoch: issued,
                    durationS: duration,
                    deadlineEpoch: deadline,
                    nowEpoch: nowEpoch) {
                globalBackoffRecord = RoadAhead
                    .makeBlockRecord(
                        host: "-",
                        issuedAtEpoch: issued,
                        durationS: min(
                            duration,
                            RoadAhead.Parameters
                                .backoffMaxS))
                backoffUntil = max(backoffUntil,
                                   t + remaining)
                // consume-once marker：載入套用即標記
                // 並回寫；未到期前衰減/重啟都不清
                // record，remaining 由 deadline 把關。
                if (g["consumed"] as? NSNumber)?.boolValue
                    != true {
                    dirty = true
                }
                persistedGlobalBackoffConsumed = true
            } else { dirty = true }
        } else if raw["global"] != nil { dirty = true }
        if dirty { persistRateLimitState() }
    }
    /// 每次 deadline 更新原子寫入：單一 key 整包
    /// 一次 set，只含 host/issued/duration/deadline，
    /// 不含座標/查詢內容；全空即移除 key。
    private func persistRateLimitState() {
        let nowEpoch = Date().timeIntervalSince1970
        var endpoints: [[String: Any]] = []
        for record in endpointBlockRecords {
            guard let record,
                  RoadAhead.blockRemainingS(
                      record, nowEpoch: nowEpoch) != nil
            else { continue }
            endpoints.append([
                "host": record.host,
                "issuedAtEpoch": record.issuedAtEpoch,
                "durationS": record.durationS,
                "deadlineEpoch": record.deadlineEpoch])
        }
        var payload: [String: Any] = [:]
        if !endpoints.isEmpty {
            payload["endpoints"] = endpoints
        }
        if let g = globalBackoffRecord,
           RoadAhead.globalBackoffRemainingS(
               issuedAtEpoch: g.issuedAtEpoch,
               durationS: g.durationS,
               deadlineEpoch: g.deadlineEpoch,
               nowEpoch: nowEpoch) != nil {
            payload["global"] = [
                "issuedAtEpoch": g.issuedAtEpoch,
                "durationS": g.durationS,
                "deadlineEpoch": g.deadlineEpoch,
                "consumed": persistedGlobalBackoffConsumed]
        }
        if payload.isEmpty {
            UserDefaults.standard.removeObject(
                forKey: Self.rateLimitDefaultsKey)
        } else {
            UserDefaults.standard.set(
                payload, forKey: Self.rateLimitDefaultsKey)
        }
    }
    /// 記錄 per-endpoint 封鎖（Retry-After 原值或
    /// 429 下限60s）並持久化；只延長不縮短既有
    /// deadline（伺服器承諾不因後續短值被削）。
    private func recordEndpointBlock(
        index: Int, durationS: Double) {
        let host = URL(string: RoadAhead.endpoints[index])?
            .host ?? RoadAhead.endpoints[index]
        guard let record = RoadAhead.makeBlockRecord(
            host: host,
            issuedAtEpoch: Date().timeIntervalSince1970,
            durationS: durationS) else { return }
        if let existing = endpointBlockRecords[index],
           existing.deadlineEpoch >= record.deadlineEpoch {
            return
        }
        endpointBlockRecords[index] = record
        endpointBlockedUntil[index] = max(
            endpointBlockedUntil[index],
            netNow + record.durationS)
        persistRateLimitState()
    }
    /// 記錄全域 backoff（夾300s）並持久化。
    private func recordGlobalBackoff(waitS: Double) {
        let duration = min(max(waitS, 0),
                           RoadAhead.Parameters.backoffMaxS)
        // 只延長不縮短既有未到期全域退避。
        backoffUntil = max(backoffUntil, netNow + duration)
        persistedGlobalBackoffConsumed = false
        globalBackoffRecord = duration > 0
            ? RoadAhead.makeBlockRecord(
                host: "-",
                issuedAtEpoch:
                    Date().timeIntervalSince1970,
                durationS: duration)
            : nil
        persistRateLimitState()
    }
    /// 清除全域 backoff 持久化（成功/路徑恢復/
    /// 懲罰衰減）；per-endpoint deadline 不清。
    private func clearGlobalBackoffRecord() {
        persistedGlobalBackoffConsumed = false
        guard globalBackoffRecord != nil else { return }
        globalBackoffRecord = nil
        persistRateLimitState()
    }

    /// hot 變更 pending 重查派工：授權/backoff/
    /// endpoint 封鎖/精度/定位年齡/降載閘門全過才
    /// 以新半徑發出（繞最小間隔與移動觸發，但例外
    /// 查詢進同一預算：不繞 interval floor、
    /// Retry-After 退避與 way-only 意圖 notBefore）；
    /// startQuery 接受後才提交節流時間。
    private func dispatchPendingHotQuery(
        _ loc: CLLocation) -> Bool {
        guard running, task == nil,
              authorizationIssue == nil,
              currentAuthorizationIssue() == nil,
              netNow - pendingHotLocContAt
                  <= RoadAhead.Parameters.queryLocMaxAgeS
        else { return false }
        refreshLoadParams()
        let load = appliedLoad ?? currentLoadParams()
        let t = netNow
        guard !load.suspended, t >= backoffUntil,
              t - lastAttemptAt >= load.queryIntervalFloorS,
              !pendingWayOnlyIntent || t >= wayOnlyNotBefore,
              loc.horizontalAccuracy.isFinite,
              loc.horizontalAccuracy >= 0,
              loc.horizontalAccuracy
                  <= load.queryMaxAccuracyM,
              let usedIndex = RoadAhead.chooseEndpoint(
                  preferred: endpointIndex,
                  blockedUntil: endpointBlockedUntil,
                  now: t,
                  nextPrimaryProbeAt: nextPrimaryProbeAt)
        else { return false }
        let endpoint = RoadAhead.endpoints[usedIndex]
        let host = URL(string: endpoint)?.host ?? endpoint
        let lat = (loc.coordinate.latitude * 1e5)
            .rounded() / 1e5
        let lon = (loc.coordinate.longitude * 1e5)
            .rounded() / 1e5
        setQuery(phase: "querying", host: host,
                 detail: "hotRequery=1")
        let wayOnly = t < wayOnlyUntil || pendingWayOnlyIntent
        let accepted = startQuery(
            lat: lat, lon: lon,
            userLat: loc.coordinate.latitude,
            userLon: loc.coordinate.longitude,
            shiftM: 0, endpoint: endpoint,
            usedIndex: usedIndex, host: host,
            gen: generation, wayOnly: wayOnly,
            loadFloorS: load.queryIntervalFloorS)
        if accepted {
            lastAttemptAt = t
            if pendingWayOnlyIntent {
                pendingWayOnlyIntent = false
                wayOnlyUntil = max(
                    wayOnlyUntil,
                    t + RoadAhead.Parameters
                        .degradedWayOnlyCooldownS)
            }
            if usedIndex == 0 {
                nextPrimaryProbeAt = t + RoadAhead
                    .Parameters.primaryProbeIntervalS
            }
        }
        return accepted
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
        // 精度/暫停/filter 與 SpeedFusion 同一共用
        // 政策（第21項後半）：distance/heading filter
        // None（filter 抑制回呼會假過期，羅盤便宜、
        // CPU 由 recompute 節流把關）、pauses 一律
        // false、activityType fitness、背景關閉。
        SharedLocationPolicy.configure(m, load: load)
        manager = m
        return m
    }

    private func currentLoadParams() -> RoadAhead.LoadParams {
        RoadAhead.loadParams(
            thermal: ProcessInfo.processInfo.thermalState,
            lowPower: ProcessInfo.processInfo
                .isLowPowerModeEnabled,
            hot: hotParameters)
    }

    /// 熱/低電量變化時套用降載（第18項）。計時器每秒
    /// 輪詢（critical 停定位後無回呼，靠計時器偵測
    /// 恢復）；參數未變即 no-op，不重設 manager。
    /// critical：停定位/羅盤、縮回 6m 明示（查詢由
    /// maybeQuery 的 suspended 閘門擋下，在途查詢
    /// 背景 parse 有界、不取消）；恢復：重啟定位，
    /// 等新 fix 進來才 recompute，不拿停更前舊值復活。
    private func refreshLoadParams() {
        // 背靠刷新共用中心（通知遺漏時 SpeedFusion
        // 也同步降載；中心去重，廣播回本層 handler
        // 時下方 guard 擋下不重複套用）。
        SharedLocationAuthorization.shared.refreshLoad()
        let load = currentLoadParams()
        guard load != appliedLoad else { return }
        let wasSuspended = appliedLoad?.suspended ?? false
        appliedLoad = load
        guard let manager else { return }
        SharedLocationPolicy.applyLoad(manager, load: load)
        guard running else { return }
        if load.suspended {
            manager.stopUpdatingLocation()
            manager.stopUpdatingHeading()
            // critical 取消 in-flight 查詢（本地取消
            // 語意，不計失敗/不寫快取）：parse 熱成本
            // 與舊投影一併停，恢復後以新 fix 重查。
            transport.cancel(); task = nil
            resetHysteresisState()
            emit(status: "waiting",
                 text: "前方車路：裝置過熱，道路層已暫停並縮回 6 公尺",
                 waitingReason: .loadShed)
        } else if wasSuspended {
            // 停更期間的定位/朝向已過期，清掉等新回呼，
            // 不讓恢復瞬間拿舊投影冒充即時；遲滯閂一併
            // 重置，恢復後新輸入須重進進入門檻。
            resetHysteresisState()
            locationKalman.reset()
            lastLoc = nil; lastLocAt = -1e9; lastLocContAt = -1e9
            headingDeg = nil; headingAccuracyDeg = nil
            headingMagnetic = false
            headingAt = -1e9; headingContAt = -1e9
            courseState = RoadAhead.CourseState()
            authorizationIssue = currentAuthorizationIssue()
            if SharedLocationPolicy
                .shouldRunLocationUpdates(
                    issue: authorizationIssue, load: load) {
                manager.startUpdatingLocation()
                if CLLocationManager.headingAvailable() {
                    manager.startUpdatingHeading()
                }
            }
            // 授權問題優先於「定位中」：拒絕/精確關閉
            // 時溫度恢復也不會開始定位，不得假等。
            if let authorizationIssue {
                emit(status: "error",
                     text: RoadAhead.authorizationText(
                    authorizationIssue,
                    deferred: authorizationRequestDeferred))
            } else {
                emit(status: "waiting",
                     text: "前方車路：溫度恢復，定位中…",
                     waitingReason: .locating)
            }
        }
    }
    func start() {
        activateIfNeeded()
        guard !running else { return }
        running = true; generation += 1
        failureAt = nil; pendingState = nil
        noteMailboxDrops(callbackMailbox.clear())
        resetHysteresisState()
        // 隔>1h 重開不背舊 streak/備援偏好（連續時鐘
        // 計，睡眠也算）；快速開關切換不衰減。
        applyPenaltyDecay()
        startPathMonitor()
        let m = ensureManager()
        wantsAuthorizationGuidance = true
        // 新 session 首筆授權回呼須完整套用，不被
        // 上一 session 同值去重擋下。
        lastAuthorizationState = nil
        refreshLoadParams()
        authorizationIssue = currentAuthorizationIssue()
        // critical 降載中不啟動定位（第18項），計時器
        // 偵測溫度恢復後由 refreshLoadParams 重啟。
        // 授權拒絕/受限/精確關閉/未決定亦不啟動：
        // 粗略座標不查不用，等授權變更回呼或計時器
        // 複核到恢復才啟動（recompute 授權閘門）。
        if SharedLocationPolicy.shouldRunLocationUpdates(
            issue: authorizationIssue,
            load: appliedLoad ?? currentLoadParams()) {
            m.startUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                m.startUpdatingHeading()
            }
        }
        // 首發文案分流：降載>授權問題>定位中。舊法
        // 拒絕時永遠「定位中…」無設定引導（第21項）。
        if appliedLoad?.suspended == true {
            emit(status: "waiting",
                 text: "前方車路：裝置過熱，道路層已暫停並縮回 6 公尺",
                 waitingReason: .loadShed)
        } else if let authorizationIssue {
            latchFailure(
                status: "error",
                text: RoadAhead.authorizationText(
                    authorizationIssue,
                    deferred: authorizationRequestDeferred))
        } else {
            emit(status: "waiting",
                 text: "前方車路：定位中…",
                 waitingReason: .locating)
        }
        // 過期計時器：靜止/GPS斷訊/羅盤停更/背景PiP時
        // 道路層過期縮回6m，不凍結冒充即時。
        expiryTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) {
            [weak self] _ in
            Task(priority: .utility) { @MainActor [weak self] in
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
                if self.pendingHotRequery,
                   let loc = self.pendingHotLoc,
                   self.netNow - self.pendingHotLocContAt
                       > RoadAhead.Parameters
                           .queryLocMaxAgeS {
                    // pending 快照過期：清快照保留重查
                    // 意圖，等新 fix 走 maybeQuery 繞間隔，
                    // 不擋計時器一般查詢。
                    self.pendingHotLoc = nil
                }
                if self.pendingHotRequery,
                   let loc = self.pendingHotLoc,
                   self.dispatchPendingHotQuery(loc) {
                    self.pendingHotRequery = false
                    self.pendingHotLoc = nil
                } else if let loc = self.lastLoc {
                    self.maybeQuery(
                        loc, locAgeS: self.now - self.lastLocAt)
                }
                self.recompute()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        expiryTimer = t
    }
    /// 停止道路層：idle 狀態維持 off（segments 清、
    /// display 6m）。guidance 為 Engine 純推導，
    /// 停止偵測不清（開關仍開時引導保留）；只有
    /// 關開關（clearAuthorizationGuidance）才撤
    /// 引導意圖與 deferred，不殘留設定按鈕。
    func stop(clearAuthorizationGuidance: Bool = false) {
        // 未啟用（首幀前 suspend/stop）：不讀授權現值
        // （會建立 CLLocationManager），只定版 off。
        guard activated else {
            if clearAuthorizationGuidance {
                wantsAuthorizationGuidance = false
                authorizationIssue = nil
                authorizationRequestDeferred = false
                lastAuthorizationState = nil
            }
            state = offState(); onState?(state); return
        }
        if clearAuthorizationGuidance {
            wantsAuthorizationGuidance = false
            authorizationIssue = nil
            authorizationRequestDeferred = false
            lastAuthorizationState = nil
        } else {
            authorizationIssue = currentAuthorizationIssue()
        }
        guard running else {
            invalidateRoadData()
            pendingHotRequery = false; pendingHotLoc = nil
            state = offState(); onState?(state); return
        }
        running = false
        expiryTimer?.invalidate(); expiryTimer = nil
        trailingRecompute?.cancel(); trailingRecompute = nil
        lastRecomputeAt = -1e9
        pendingState = nil; failureAt = nil
        pendingHotRequery = false; pendingHotLoc = nil
        // 統一失效：取消在途、清快取/輸入/遲滯，
        // 保留退避/deadline/streak（下方註解）。
        invalidateRoadData()
        generation += 1  // 無 task/cache 時亦作廢舊 completion
        pathMonitor?.cancel(); pathMonitor = nil
        // 退避/熔斷/最小間隔/當前站不因關閉而重置：
        // 開關來回切不得繞過 429 退避或熔斷冷卻。
        // 但懲罰有時間衰減：距上次嘗試>1h（連續時鐘，
        // 睡眠也計）下次 start/maybeQuery 重置 streak
        // 並回主站，不跨 session 無限懲罰；per-endpoint
        // Retry-After deadline 不衰減。這裡只保留時間
        // 與計數，不留座標/快取（下方清）。
        if netNow < backoffUntil {
            setQuery(phase: "circuitOpen", detail:
                "retryIn=\(Int((backoffUntil - netNow).rounded(.up)))")
        } else {
            setQuery(phase: "idle")
        }
        manager?.stopUpdatingLocation()
        manager?.stopUpdatingHeading()
        noteMailboxDrops(callbackMailbox.clear())
        state = offState(); onState?(state)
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
        // 共用失敗分類（第21項後半，與 SpeedFusion
        // 同）：locationUnknown 暫時性不 latch、靠
        // 定位新鮮度過期降級（舊法一律清定位＋朝向
        // 上閂，室內暫時無訊號即縮回）；denied 走
        // 授權路徑（信箱授權 payload＋回報中心，
        // 文案引導設定，不以 poorGPS 掩蓋）；heading
        // 失敗只清朝向；其餘 latch 清投影（明示差異：
        // SpeedFusion 靠估計過期回設定步速）。
        let uptime = ProcessInfo.processInfo.systemUptime
        switch SharedLocationPolicy.failureKind(error: error) {
        case .transient:
            return
        case .denied:
            let payload = RoadAheadCallbackMailbox
                .AuthorizationPayload(
                    status: m.authorizationStatus,
                    accuracy: m.accuracyAuthorization,
                    callbackUptime: uptime)
            if callbackMailbox.offerAuthorization(payload) {
                scheduleCallbackDrain()
            }
            Task(priority: .utility) { @MainActor in
                SharedLocationAuthorization.shared
                    .noteAuthorizationChange()
            }
        case .headingFailure, .other:
            let payload = RoadAheadCallbackMailbox
                .FailurePayload(
                    callbackUptime: uptime,
                    headingOnly: SharedLocationPolicy
                        .failureKind(error: error)
                        == .headingFailure)
            if callbackMailbox.offerFailure(payload) {
                scheduleCallbackDrain()
            }
        }
    }
    nonisolated func locationManagerDidChangeAuthorization(
        _ m: CLLocationManager) {
        let payload = RoadAheadCallbackMailbox
            .AuthorizationPayload(
                status: m.authorizationStatus,
                accuracy: m.accuracyAuthorization,
                callbackUptime:
                    ProcessInfo.processInfo.systemUptime)
        if callbackMailbox.offerAuthorization(payload) {
            scheduleCallbackDrain()
        }
        // 回報共用中心去重廣播：SpeedFusion 同步
        // 反應同一授權變化（第21項後半）。
        Task(priority: .utility) { @MainActor in
            SharedLocationAuthorization.shared
                .noteAuthorizationChange()
        }
    }
    /// 合併排程：信箱已有未排空 payload 時回呼只換
    /// 最新一筆、不再 spawn Task；drain 依到達序號
    /// 跨類排空，整批只 recompute 一次。
    nonisolated private func scheduleCallbackDrain() {
        Task(priority: .utility) { @MainActor [weak self] in
            self?.drainCallbacks()
        }
    }
    private func drainCallbacks() {
        let actions = callbackMailbox.take()
        noteMailboxDrops(callbackMailbox.takeDropCounts())
        // 未偵測但開關開啟：只處理授權變更更新
        // 設定引導（自系統設定返回即時消失/出現），
        // 定位/羅盤/失敗不進未啟動的道路層。
        guard running else {
            if wantsAuthorizationGuidance {
                for action in actions {
                    if case .authorization(let payload)
                        = action {
                        applyAuthorization(payload)
                    }
                }
            }
            return
        }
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
                // 撤銷/關精確/重新授權即時重繪：整批
                // force recompute，舊投影不靠節流或
                // 過期計時器多活（第21項重繪延遲）。
                applyAuthorization(payload)
                needsRecompute = true
                needsForce = true
            }
        }
        if needsRecompute { recompute(force: needsForce) }
    }
    /// 回 true 表示須 recompute；亂序/未來樣本被水位
    /// 忽略時不動舊值、不重算。
    private func applyLocation(
        _ payload: RoadAheadCallbackMailbox
            .LocationPayload) -> Bool {
        // 時間閘：failure 前的 location payload 不得
        // 復活（信箱排空已擋同批，跨批舊 payload
        // 在此擋）；failure 後新 payload 照常恢復。
        if let failureAt,
           payload.callbackUptime <= failureAt {
            WebDiagnostics.shared.noteMapDrop(
                consumer: "mailbox",
                reason: "preFailureLocation")
            return false
        }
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
        guard step.decision == .process else {
            WebDiagnostics.shared.noteMapDrop(
                consumer: "watermarkLocation",
                reason: step.decision == .ignoreFuture
                    ? "ignoreFuture" : "ignoreStale")
            return false
        }
        guard payload.valid else {
            // 無效/過期 fix：清舊值不沿用，水位已留，
            // 更舊的有效 fix 不得復活；遲滯閂一致重置
            // （含 courseState），下一筆有效輸入須重進
            // 進入門檻，不得借退出帶復活。drain 端對
            // 無效輸入 force recompute 即時降級。
            locationKalman.reset()
            lastLoc = nil; lastLocAt = -1e9
            lastLocContAt = -1e9
            resetHysteresisState()
            return true
        }
        // GPS Kalman 平滑：前置過濾拒絕（accuracy>50m/
        // 跳變等）保留上一筆平滑值、不更新錨點，靠
        // 既有 5s 新鮮度過期降級，不清 lastLoc。
        let smoothed: CLLocation
        if let filtered = locationKalman
            .process(payload.loc) {
            smoothed = filtered
        } else if payload.loc.horizontalAccuracy
                    > locationKalman.parameters
                        .maxAccuracyM {
            // 粗定位被前置過濾拒絕更新濾波器，但 fix
            // 本身照常進狀態機（poorGPS 文案/precise
            // latch 推進與平滑前一致），不吞 fix。
            smoothed = payload.loc
        } else {
            // 跳變拒絕：保留上一筆平滑值、不更新錨點，
            // 靠既有 5s 新鮮度過期降級。
            WebDiagnostics.shared.noteMapDrop(
                consumer: "kalman", reason: "jumpReject")
            return false
        }
        lastLoc = smoothed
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
        // 時間閘：heading/location failure 前的
        // heading payload 不得復活朝向。
        let failureGate = max(failureAt ?? -1e9,
                              headingFailureAt ?? -1e9)
        if payload.callbackUptime <= failureGate {
            WebDiagnostics.shared.noteMapDrop(
                consumer: "mailbox",
                reason: "preFailureHeading")
            return false
        }
        let step = RoadAhead.watermarkStep(
            previous: headingWatermark,
            sampleTimestamp: payload.stamp,
            sampleAccuracy: payload.valid
                ? payload.accuracy : .infinity,
            callbackUptime: payload.callbackUptime,
            callbackWall: payload.callbackWall,
            expiryS: RoadAhead.Parameters.headingExpiryS)
        headingWatermark = step.watermark
        guard step.decision == .process else {
            WebDiagnostics.shared.noteMapDrop(
                consumer: "watermarkHeading",
                reason: step.decision == .ignoreFuture
                    ? "ignoreFuture" : "ignoreStale")
            return false
        }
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
        if payload.headingOnly {
            // 羅盤失敗只清朝向：定位/查詢照常，drain
            // force recompute 以朝向資料過期降級。
            // 只清 failure 前的朝向；failure 後新
            // heading 已進來者保留，anchor 不被
            // heading failure 往後推（不改 headingAt）。
            headingFailureAt = max(
                headingFailureAt ?? -1e9,
                payload.callbackUptime)
            if headingAt <= payload.callbackUptime {
                headingDeg = nil; headingAccuracyDeg = nil
                headingMagnetic = false
                headingAt = -1e9; headingContAt = -1e9
            }
            return
        }
        // 定位失敗：清 failure 前舊值（水位保留），
        // 過期計時器不得把失敗前的定位/朝向復活成
        // 道路層；failure 後新輸入保留，recompute
        // 以 lastLocAt > failureAt 解閂恢復。
        if lastLocAt <= payload.callbackUptime {
            locationKalman.reset()
            lastLoc = nil; lastLocAt = -1e9
            lastLocContAt = -1e9
        }
        if headingAt <= payload.callbackUptime {
            headingDeg = nil; headingAccuracyDeg = nil
            headingMagnetic = false
            headingAt = -1e9; headingContAt = -1e9
        }
        setQuery(phase: "locationError")
        latchFailure(
            status: "poorGPS",
            text: "前方車路：定位失敗，資料過期，道路層已縮回 6 公尺",
            at: payload.callbackUptime)
    }
    private func applyAuthorization(
        _ payload: RoadAheadCallbackMailbox
            .AuthorizationPayload) {
        let issue = RoadAhead.authorizationIssue(
            status: payload.status, accuracy: payload.accuracy)
        // 廣播/信箱雙路徑同 (status, accuracy) 去重
        // no-op：已套用同值不重複失效/重發（授權
        // 已可用且偵測中只確保定位在跑）。
        let appliedState = SharedLocationAuthorizationState(
            status: payload.status,
            accuracy: payload.accuracy)
        if appliedState == lastAuthorizationState,
           authorizationIssue == issue {
            if issue == nil, running,
               SharedLocationPolicy
                .shouldRunLocationUpdates(
                    issue: issue,
                    load: appliedLoad
                        ?? currentLoadParams()) {
                manager?.startUpdatingLocation()
                if CLLocationManager.headingAvailable() {
                    manager?.startUpdatingHeading()
                }
            }
            return
        }
        lastAuthorizationState = appliedState
        let previousIssue = authorizationIssue
        authorizationIssue = issue
        if let issue {
            // 撤銷/受限/關精確/未決定：立即清輸入、
            // 上閂、縮回 6m 並明示下一步。舊法關
            // 精確走 authorized 分支只重啟定位，粗略
            // fix 之後只剩「精度不足」靜默死亡；
            // 拒絕文案亦無設定引導（第21項）。統一
            // 失效：取消在途查詢、清快取/輸入/遲滯，
            // 保留退避/deadline；撤銷後 completion
            // generation 作廢，不得寫快取/way-only。
            invalidateRoadData()
            pendingHotRequery = false; pendingHotLoc = nil
            manager?.stopUpdatingLocation()
            manager?.stopUpdatingHeading()
            if running {
                latchFailure(
                    status: "error",
                    text: RoadAhead.authorizationText(
                    issue,
                    deferred: authorizationRequestDeferred),
                    at: payload.callbackUptime)
            } else if state.status != "off" {
                // idle 維持 off（segments 清、display
                // 6m）；guidance 由 Engine 純推導，
                // 不保留舊 error snapshot。
                state = offState(); onState?(state)
            }
            return
        }
        // 無變化回呼（manager 建立時系統首發
        // authorized）：不清除已進來的 fix、不重繪，
        // 只確保定位在跑。
        if previousIssue == nil, failureStatus != "error" {
            guard running else { return }
            refreshLoadParams()
            guard SharedLocationPolicy
                .shouldRunLocationUpdates(
                    issue: authorizationIssue,
                    load: appliedLoad
                        ?? currentLoadParams()) else {
                return
            }
            manager?.startUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                manager?.startUpdatingHeading()
            }
            return
        }
        // 授權恢復（fullAccuracy）：輸入已在失效時
        // 清空、此處再清一次，授權失敗閂可安全解除
        // 不復活舊投影；立即發「定位中」重繪，不讓
        // 未授權文案殘留到新 fix 進來。定位失敗閂
        // （poorGPS）不解除，仍等失敗後新定位。
        // 撤銷時已失效清快取；若回呼遺漏致舊快取
        // 殘留，此處統一失效，必須新 fix＋新查詢，
        // 不復活舊路。backoff/最小間隔不重置。
        invalidateRoadData()
        clearLocationInputs()
        if failureStatus == "error" {
            failureAt = nil; failureText = ""
        }
        guard running else {
            // 未偵測：引導狀態清除回 off，設定列
            // 按鈕即時消失。
            state = offState(); onState?(state)
            return
        }
        // critical 降載中不啟動（第18項），恢復時
        // refreshLoadParams 會重啟。
        refreshLoadParams()
        guard SharedLocationPolicy.shouldRunLocationUpdates(
            issue: authorizationIssue,
            load: appliedLoad ?? currentLoadParams())
        else { return }
        manager?.startUpdatingLocation()
        if CLLocationManager.headingAvailable() {
            manager?.startUpdatingHeading()
        }
        // 偵測中自動恢復定位顯示定位中；退避未到期
        // 明示等待秒數（不重置 backoff/最小間隔）。
        if netNow < backoffUntil {
            let retryIn = Int(
                (backoffUntil - netNow).rounded(.up))
            emit(status: "waiting",
                 text: "前方車路：定位中…，地圖查詢退避中，約 "
                     + "\(retryIn) 秒後重查，維持 6 公尺",
                 waitingReason: .backoff,
                 retryInS: retryIn)
        } else {
            emit(status: "waiting",
                 text: "前方車路：定位中…",
                 waitingReason: .locating)
        }
    }

    private func maybeQuery(_ loc: CLLocation,
                            locAgeS: TimeInterval = 0) {
        // 失敗閂未解（無失敗後的新定位）不查：計時器拿
        // 失敗前座標重查等於把失敗狀態復活。
        if let failureAt, lastLocAt <= failureAt { return }
        // 授權問題不查（第21項）：以共用中心現值
        // 複核，撤銷/關精確回呼未排空前同批粗略
        // fix 也不得送出查詢座標。
        guard authorizationIssue == nil,
              currentAuthorizationIssue() == nil else {
            // 撤銷/關精確：統一失效清在途/快取，
            // 不送出座標、不復活舊路。
            invalidateRoadData()
            return
        }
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
        // course 方向品質：對齊 ≤25° 或已入 course
        // 閂，且定位新鮮（過期 course 不用，原 ≤45°
        // 直接用是繞過品質把關）。
        let locAgeEffS = max(locAgeS, t - lastLocContAt)
        let courseValid = loc.course.isFinite
            && loc.course >= 0 && loc.course < 360
            && RoadAhead.courseUsableForQuery(
                courseAccuracyDeg: loc.courseAccuracy,
                latched: courseState.useCourse,
                locAgeS: locAgeEffS)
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
            accuracyM: acc, stationary: stationary,
            hot: hotParameters)
        let cacheFresh = movedM != nil
            && t - lastSuccessAt
                <= RoadAhead.Parameters.cacheTTLS
        // 空間閂與失效持續追蹤（排程覆寫靜止觸發
        // 用）：以 fix 連續時刻計持續，計時器同 fix
        // 重算不灌水；回到恢復半徑內清持續起點。
        if let movedM, cacheFresh {
            spatialValidLatched = RoadAhead.updateSpatialLatch(
                previous: spatialValidLatched,
                distFromCenterM: movedM, accuracyM: acc,
                hot: hotParameters)
            if spatialValidLatched {
                spatialInvalidSince = nil
            } else if spatialInvalidSince == nil {
                spatialInvalidSince = lastLocContAt
            }
        }
        let spatialInvalidAgeS = spatialInvalidSince
            .map { max(lastLocContAt - $0, 0) } ?? 0
        // 跳點候選：達觸發，或靜止且空間失效持續
        // （覆寫路徑同須候選確認 3s）。
        let candidateDue = cacheFresh && !moving
            && movedM.map {
                $0 >= trigger
                    || (stationary && !spatialValidLatched)
            } == true
        if candidateDue {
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
            moveCandidateNewFix: candidateAgeS > 0,
            spatialValid: spatialValidLatched,
            spatialInvalidAgeS: spatialInvalidAgeS,
            hot: hotParameters)
        if !schedule.shouldQuery {
            // 例外查詢（hot pending 重查/way-only
            // 意圖）：繞最小間隔與移動觸發，但進同一
            // 查詢預算——interval floor、Retry-After
            // 退避、way-only notBefore、在途/精度/
            // 定位年齡閘門全不繞（硬承諾）。
            let exceptionBypass = (pendingHotRequery
                    || pendingWayOnlyIntent)
                && task == nil && t >= backoffUntil
                && t - lastAttemptAt
                    >= load.queryIntervalFloorS
                && (!pendingWayOnlyIntent
                    || t >= wayOnlyNotBefore)
                && acc.isFinite && acc >= 0
                && acc <= load.queryMaxAccuracyM
                && locAgeEffS
                    <= RoadAhead.Parameters.queryLocMaxAgeS
            guard exceptionBypass else { return }
        }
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
            setQuery(phase: "endpointBlocked")
            return
        }
        let endpoint = RoadAhead.endpoints[usedIndex]
        let host = URL(string: endpoint)?.host ?? endpoint
        setQuery(phase: "querying", host: host,
                 detail: "shiftM=\(Int(shiftM.rounded()))")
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
        let accepted = startQuery(
            lat: lat, lon: lon,
            userLat: loc.coordinate.latitude,
            userLon: loc.coordinate.longitude,
            shiftM: shiftM,
            endpoint: endpoint,
            usedIndex: usedIndex, host: host,
            gen: generation,
            wayOnly: t < wayOnlyUntil || pendingWayOnlyIntent,
            loadFloorS: load.queryIntervalFloorS)
        // startQuery 接受後才提交節流時間：本地
        // busy 不吃最小間隔/主站探測額度。
        if accepted {
            lastAttemptAt = t
            if usedIndex == 0 {
                nextPrimaryProbeAt = t + RoadAhead
                    .Parameters.primaryProbeIntervalS
            }
            pendingHotRequery = false
            pendingHotLoc = nil
            if pendingWayOnlyIntent {
                pendingWayOnlyIntent = false
                wayOnlyUntil = max(
                    wayOnlyUntil,
                    t + RoadAhead.Parameters
                        .degradedWayOnlyCooldownS)
            }
        }
    }

    /// 發起一次查詢（完整或 way-only 降級）：
    /// maybeQuery 過閘後呼叫；完整查詢被父
    /// relation 膨脹打死時，失敗分支同週期改呼叫
    /// 本函式 wayOnly 版（見 shouldDegradeToWayOnly）。
    @discardableResult
    private func startQuery(
        lat: Double, lon: Double, userLat: Double,
        userLon: Double, shiftM: Double,
        endpoint: String,
        usedIndex: Int, host: String, gen: Int,
        wayOnly: Bool,
        loadFloorS: Double = RoadAhead.Parameters
            .queryMinIntervalFloorS) -> Bool {
        // loadFloorS 為派工當下 load 快照：降級
        // way-only 重查的 interval floor 以同一快照
        // 把關，不在 completion 重讀降載表漂移。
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
        // 查詢半徑走熱參數 queryRadiusM（舊法 QL 寫死
        // 30、Parameters.queryRadiusM 只被降載精度門檻
        // 借用，改常數不改查詢——死參數已接通）。
        let radiusText = String(
            format: "%.4f", hotParameters.queryRadiusM)
            .replacingOccurrences(
                of: "0+$", with: "",
                options: .regularExpression)
            .replacingOccurrences(
                of: "\\.$", with: "",
                options: .regularExpression)
        // QL 收緊（parse/relation 組）：父 relation 只查
        // type=multipolygon 且帶過濾標籤者（route/bridge
        // 等不繼承限制，見 relationInheritsRestrictions，
        // 不再把長路線 relation 的全成員清單 out body
        // 撐爆 maxsize 打死整層）；multipolygon 成員 way
        // 另以 way(r.roads) 後 out tags 輸出（set 語意
        // 去重、不重複輸出幾何撐爆 maxsize），補
        // out geom 成員無 tags 的死碼（成員自身橋面/
        // 分類標籤逐段判定才有效；巢狀 subrelation 的
        // 成員 way 不在此輸出，tags 查表 miss 時該
        // relation 隔離＋Relevant、中心線 way 照常，
        // 見 parse collect）。父 relation 查詢失敗
        // 仍走 way-only 降級（道路層不打死、標
        // degraded/incomplete Relevant），單一 QL
        // 無法只失敗父 relation 一段，此為殘留。
        // wayOnly 降級：只查 way 路面，不查任何 relation。
        // QL 分號（2026-12-21 實測 error400 根因）：
        // print 是獨立 statement，union/query 後必須
        // 先分號再 out，否則伺服器回 parse error
        // （';' expected - 'out' found）。
        // union 內每個子 statement 也各需 `;`，故
        // wayOnly 結尾是 `];); out geom qt;`。
        let q = wayOnly ? """
        [out:json][timeout:5][maxsize:16777216];\
        (way(around:\(radiusText),\(lat),\(lon))[~"\(highwayKeyRe)"~"\(roadRe)",i];\
        way(around:\(radiusText),\(lat),\(lon))[~"\(highwayKeyRe)"~"\(slowRe)",i][~"^motor[-_ ]?cycle(:forward|:backward)?$"~"\(designatedRe)",i];\
        way(around:\(radiusText),\(lat),\(lon))[~"\(highwayKeyRe)"~"\(trackPedRe)",i][~"^motor[ _-]vehicle(:forward|:backward)?$"~"\(yesRe)",i];); out geom qt;
        """ : """
        [out:json][timeout:5][maxsize:16777216];\
        (way(around:\(radiusText),\(lat),\(lon))[~"\(highwayKeyRe)"~"\(roadRe)",i];\
        rel(around:\(radiusText),\(lat),\(lon))[~"\(highwayKeyRe)"~"\(roadRe)",i];\
        way(around:\(radiusText),\(lat),\(lon))[~"\(highwayKeyRe)"~"\(slowRe)",i][~"^motor[-_ ]?cycle(:forward|:backward)?$"~"\(designatedRe)",i];\
        rel(around:\(radiusText),\(lat),\(lon))[~"\(highwayKeyRe)"~"\(slowRe)",i][~"^motor[-_ ]?cycle(:forward|:backward)?$"~"\(designatedRe)",i];\
        way(around:\(radiusText),\(lat),\(lon))[~"\(highwayKeyRe)"~"\(trackPedRe)",i][~"^motor[ _-]vehicle(:forward|:backward)?$"~"\(yesRe)",i];\
        rel(around:\(radiusText),\(lat),\(lon))[~"\(highwayKeyRe)"~"\(trackPedRe)",i][~"^motor[ _-]vehicle(:forward|:backward)?$"~"\(yesRe)",i];)->.roads;\
        rel(bw.roads)["type"~"^ *multipolygon *$",i][~"^(access|vehicle|motor[ _-]vehicle|motor[-_ ]?cycle|bridge|tunnel|covered|indoor|location|layer|level|motorroad|expressway|service|amenity|man_made|disused|abandoned|razed|demolished|destroyed|removed|nonexistent|ruined|erased|construction|proposed|planned|opening_date|start_date|end_date)(:.*)?$"~".",i]; out body qt;\
        .roads out geom qt;\
        way(r.roads); out tags qt;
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
        // 明設固定 Accept-Language: en：Overpass
        // 不需中文，縮小請求指紋、不洩漏裝置語言。
        req.setValue("en",
                     forHTTPHeaderField: "Accept-Language")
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
        let hot = hotParameters
        // 第28項：幾何集合比對（Set 雜湊全 ways 點列）
        // 與寬度摘要掃描在 completion 背景佇列做，
        // 不佔 MainActor 延遲警告聲震；previous 快照
        // 以 COW 捕捉，查詢期間 ways 只可能被 stop/
        // hot 變更換掉，兩者皆 bump generation 使本
        // completion 在套用前被丟棄。
        let previousWays = ways
        let previousCenter = queryCenter
        let startedTask = transport.start(request: req) { [weak self] result in
            let parsed: RoadAhead.ParsedResponse? =
                result.code == 200
                ? result.data.flatMap {
                    Self.parse($0, center: center, user: userENU, hot: hot)
                }
                : nil
            let geometryChanged = parsed.map {
                previousCenter == nil
                    || center.latitude
                        != previousCenter!.latitude
                    || center.longitude
                        != previousCenter!.longitude
                    || Set($0.ways) != Set(previousWays)
            } ?? false
            let widthSummary = parsed.map {
                RoadAhead.widthSourceSummary(ways: $0.ways)
            } ?? ""
            Task(priority: .utility) { @MainActor [weak self] in
                guard let self, self.running,
                      self.generation == gen else { return }
                // busy：槽位被另一在途查詢占用，不清
                // 其 task 標記、不計任何失敗。
                if result.note == "busy" { return }
                self.task = nil
                // 本地取消（cancelled）：不計
                // streak、不輪替、不 backoff、不觸發
                // way-only，節流時間未提交不吃額度。
                if RoadAhead.isLocalCancel(
                    note: result.note,
                    urlErrorCode: result.urlErrorCode) {
                    return
                }
                // 寫快取/降級重查前複核授權仍有效：
                // 撤銷回呼未排空時也不得寫快取或觸發
                // way-only 重查，統一失效清舊路。
                guard self.currentAuthorizationIssue()
                        == nil else {
                    self.invalidateRoadData()
                    return
                }
                guard result.code == 200, let parsed
                else {
                    // 父 relation 膨脹打死完整查詢：改查
                    // way-only 降級（429/離線不降級，見
                    // shouldDegradeToWayOnly）。Retry-
                    // After>0 不立即降級重打（同站換站
                    // 都不行）：走 handleQueryFailure 記
                    // endpoint block 原值＋global wait
                    // 夾 300s，設退避後 way-only 意圖，
                    // 退避後首查 way-only。interval
                    // floor（load 快照）未滿或降載停查
                    // 同樣延後為意圖，不繞同一查詢預算。
                    // 立即降級接受後上冷卻，後續週期
                    // 直接 way-only，到期才探測完整
                    // 查詢；降級再失敗才走原失敗處理
                    // （streak 只計一次）。
                    let degradeEligible = RoadAhead
                        .shouldDegradeToWayOnly(
                            code: result.code,
                            parseFailed: result.code == 200,
                            alreadyWayOnly: wayOnly,
                            urlErrorCode: result.urlErrorCode)
                    if degradeEligible,
                       let retryAfterS = result.retryAfterS,
                       retryAfterS > 0 {
                        self.handleQueryFailure(
                            code: result.code,
                            retryAfterS: retryAfterS,
                            urlErrorCode: result.urlErrorCode,
                            usedIndex: usedIndex, host: host,
                            note: result.note)
                        self.pendingWayOnlyIntent = true
                        self.wayOnlyNotBefore = self.backoffUntil
                        return
                    }
                    if degradeEligible,
                       self.appliedLoad?.suspended == true {
                        self.handleQueryFailure(
                            code: result.code,
                            retryAfterS: result.retryAfterS,
                            urlErrorCode: result.urlErrorCode,
                            usedIndex: usedIndex, host: host,
                            note: result.note)
                        self.pendingWayOnlyIntent = true
                        self.wayOnlyNotBefore = self.backoffUntil
                        return
                    }
                    if degradeEligible,
                       self.netNow - self.lastAttemptAt
                           < loadFloorS {
                        self.pendingWayOnlyIntent = true
                        self.wayOnlyNotBefore =
                            self.lastAttemptAt + loadFloorS
                        self.setQuery(
                            phase: "degradedWayOnly",
                            host: host,
                            detail: "retryIn=\(Int((self.wayOnlyNotBefore - self.netNow).rounded(.up)))")
                        self.recompute(force: true)
                        return
                    }
                    if degradeEligible {
                        self.setQuery(
                            phase: "degradedWayOnly",
                            host: host, detail: "retry=1")
                        let accepted = self.startQuery(
                            lat: lat, lon: lon,
                            userLat: userLat,
                            userLon: userLon,
                            shiftM: shiftM,
                            endpoint: endpoint,
                            usedIndex: usedIndex, host: host,
                            gen: gen, wayOnly: true,
                            loadFloorS: loadFloorS)
                        // 接受後才上冷卻/提交節流：本地
                        // busy 不吃冷卻與間隔額度。
                        if accepted {
                            self.wayOnlyUntil = self.netNow
                                + RoadAhead.Parameters
                                    .degradedWayOnlyCooldownS
                            self.lastAttemptAt = self.netNow
                        }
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
                // 舊資料降級接受：標 incomplete，
                // 查無路只判 waiting 不判 noRoad，
                // 不再整筆拒用導致永遠沒地圖。
                self.failStreak = 0
                self.lastFailureWasOffline = false
                self.clearGlobalBackoffRecord()
                self.endpointIndex = usedIndex
                if freshness == .unknown, usedIndex != 0 {
                    self.nextPrimaryProbeAt = min(
                        self.nextPrimaryProbeAt,
                        self.netNow
                            + RoadAhead.Parameters.cacheTTLS)
                }
                self.setQuery(
                    phase: "ok", host: host,
                    detail: "ways=\(parsed.ways.count)"
                        + ",widthSrc:" + widthSummary
                        + (wayOnly
                           ? ",degraded=wayOnly" : "")
                        + (parsed.incomplete
                           ? ",incomplete=1" : "")
                        + (freshness == .unknown
                           ? ",dataAge=unknown"
                           : freshness == .stale
                           ? ",dataAge=stale" : ""))
                // 換幾何重置路段遲滯：查詢中心或幾何集合
                // 改變時，舊幾何的車路閂/hold/角度狀態不
                // 得帶進新幾何（新幾何最近邊在退出帶內也
                // 須重進 9.5m）；同中心同幾何重查不重置，
                // 靜止邊界不因 TTL 重查閃爍。精度/course
                // 為輸入側遲滯，與幾何無關，不在此清。
                // geometryChanged 已在背景 completion
                // 算好（見 startQuery），MainActor 只套用。
                // cache TTL 自回應到達起算（非派工
                // 時刻）：查詢延遲預算已在排程封頂
                // 預留，到達後給滿 TTL 不雙重扣減。
                self.lastSuccessAt = self.netNow
                self.ways = parsed.ways
                // way-only 降級缺 relation 路面/限制：
                // cacheIncomplete 傳播不完整，找到路
                // 可顯示標降級，查無路只能 waiting
                // 不能 noRoad；queryDetail 保留
                // degraded=wayOnly。
                self.cacheIncomplete = parsed.incomplete || wayOnly || freshness == .stale
                self.cacheDroppedNearestDistFromCenterM =
                    parsed.droppedNearestDistFromCenterM
                self.cacheIncompleteRelevanceUnknown =
                    parsed.incompleteRelevanceUnknown || wayOnly
                self.cacheStrideMaxDeviationM =
                    parsed.strideMaxDeviationM
                self.cacheStrideDeviationDistFromCenterM =
                    parsed.strideDeviationDistFromCenterM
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
                        <= self.hotParameters.cacheValidRadiusM
                            - RoadAhead.spatialGPSTermM(
                                accuracyM:
                                    $0.horizontalAccuracy,
                                hot: self.hotParameters)
                } ?? false
                if self.spatialValidLatched {
                    self.spatialInvalidSince = nil
                } else if self.spatialInvalidSince == nil {
                    self.spatialInvalidSince = self.netNow
                }
                self.recompute(force: true)
            }
        }
        // busy 時不覆寫在途 task 標記（本地取消
        // completion 亦不清除新查詢的 task，見
        // completion 世代/local-cancel 把關）。
        if let startedTask { task = startedTask }
        return startedTask != nil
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
        // 本地取消防禦：不計 streak/輪替/backoff。
        if RoadAhead.isLocalCancel(
            note: note, urlErrorCode: urlErrorCode) {
            return
        }
        let kind = RoadAhead.failureKind(
            code: code, urlErrorCode: urlErrorCode)
        let t = netNow
        if kind == .offline {
            lastFailureWasOffline = true
            recordGlobalBackoff(
                waitS: RoadAhead.Parameters.offlineRetryS)
            setQuery(phase: "offline", host: host,
                     detail: "retryIn=\(Int(RoadAhead.Parameters.offlineRetryS))")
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
            recordEndpointBlock(index: usedIndex,
                                durationS: retryAfterS)
        } else if code == 429 {
            recordEndpointBlock(index: usedIndex,
                                durationS: 60)
        }
        if RoadAhead.shouldRotateEndpoint(kind: kind) {
            endpointIndex = (usedIndex + 1)
                % RoadAhead.endpoints.count
        }
        let nextHost = URL(string: RoadAhead.endpoints[
            endpointIndex])?.host ?? ""
        let label = note.map { "error\(code):\($0)" }
            ?? "error\(code)"
        setQuery(
            phase: failStreak
                >= RoadAhead.Parameters.circuitOpenStreak
                ? "circuitOpen" : "error",
            host: host,
            detail: "label=\(label)"
                + ",retryIn=\(Int(wait.rounded(.up)))"
                + ",next=\(nextHost)")
        recordGlobalBackoff(waitS: wait)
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
    /// 截窗保留、不跳過改留遠的小 way。兩階段＋全域
    /// work budget：先廉價排名（tags 接受、bbox/抽樣
    /// 距離、近處優先），配額分開（一般 way/area
    /// relation/父 relation 不互相吃光），再做
    /// merge/完整幾何/stitch/clip；所有迴圈先扣
    /// work token（element/duplicate merge/member
    /// 掃描/幾何點/tag 字元/stitch 比較與複製/clip
    /// 點），截斷一律 incomplete 並記錄
    /// droppedNearestDistFromCenterM。父 relation 只
    /// 與本地 way ID 交集，tags 正規化走快取。
    nonisolated private static func parse(
        _ data: Data, center: CLLocationCoordinate2D,
        user: RoadAhead.ENU,
        hot: RoadAhead.HotParameters = .defaults)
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
        // 全域 work budget＋分開配額：一般 way 幾何
        // 3/4、area relation 幾何 1/4、area 工作子
        // 預算，父 relation members 另計（下方）。
        var workBudget = p.parseWorkBudget
        var areaWorkBudget = p.parseAreaWorkBudget
        var wayGeometryBudget = p.maxGeometryPoints * 3 / 4
        var areaGeometryBudget = p.maxGeometryPoints / 4
        var rankSampleBudget = p.parseRankSampleBudget
        // 截斷/預算超支丟掉可用幾何或限制即標不完整：
        // 查無路降 waiting，不拿截斷結果假判 noRoad。
        // 洗 Far 封死：所有丟棄一律經 noteDropped，
        // 參數是下界（全原始點 bbox 距查詢中心 −
        // 最大半寬×miter；area 環 bbox 距離即下界
        // 不扣半寬），抽樣弦距離只排序不判級。
        // 無下界證據一律 noteDropped(nil)＝
        // relevanceUnknown sticky，不得被遠處丟棄
        // 洗掉。禁止裸 incomplete=true（靜態測試掃描）。
        var incomplete = false
        var incompleteRelevanceUnknown = false
        var droppedNearestDistFromCenterM: Double?
        func noteDropped(distFromCenterM: Double?) {
            incomplete = true
            if distFromCenterM == nil {
                incompleteRelevanceUnknown = true
            }
            if let d = distFromCenterM, d.isFinite {
                droppedNearestDistFromCenterM = min(
                    droppedNearestDistFromCenterM ?? .infinity,
                    max(d, 0))
            }
        }
        // stride 抽稀弦偏差實算填入（不再恆 nil）：
        // 最大偏差＋該點距中心距離；算不出（掃描
        // 預算不足/點無效）以 .infinity 編碼 unknown，
        // classifyIncomplete 保守 Relevant。
        var strideMaxDeviationM: Double? = nil
        var strideDeviationDistFromCenterM: Double? = nil
        func noteStride(deviationM: Double,
                        distFromCenterM: Double?) {
            guard deviationM.isFinite, deviationM >= 0
            else {
                strideMaxDeviationM = .infinity
                strideDeviationDistFromCenterM = nil
                return
            }
            if let current = strideMaxDeviationM {
                if !current.isFinite { return }
                if deviationM <= current { return }
            }
            strideMaxDeviationM = deviationM
            strideDeviationDistFromCenterM = distFromCenterM
        }
        func noteStrideUnknown() {
            strideMaxDeviationM = .infinity
            strideDeviationDistFromCenterM = nil
        }
        // 原始點列保留 keptIndices 時，被省略點到
        // 相鄰保留弦的最大偏差（實算，非估計）。
        func noteStrideDeviation(
            original: [RoadAhead.ENU],
            keptIndices: [Int]) {
            guard keptIndices.count >= 2,
                  original.count > keptIndices.count
            else { return }
            var maxDev = 0.0
            var maxDist: Double? = nil
            for k in 0..<(keptIndices.count - 1) {
                let lo = keptIndices[k]
                let hi = keptIndices[k + 1]
                guard hi > lo + 1, hi < original.count
                else { continue }
                let a = original[lo], b = original[hi]
                let dx = b.e - a.e, dy = b.n - a.n
                let lenSq = dx * dx + dy * dy
                for i in (lo + 1)..<hi {
                    let pt = original[i]
                    let t = lenSq > 0
                        ? min(max(((pt.e - a.e) * dx
                                       + (pt.n - a.n) * dy)
                                      / lenSq, 0), 1) : 0
                    let dev = hypot(
                        pt.e - (a.e + t * dx),
                        pt.n - (a.n + t * dy))
                    if dev > maxDev {
                        maxDev = dev
                        maxDist = hypot(pt.e, pt.n)
                    }
                }
            }
            noteStride(deviationM: maxDev,
                       distFromCenterM: maxDist)
        }
        /// 先扣 work token 才做迴圈工作；超支經
        /// noteDropped(nil) 標 unknown 並回 false，
        /// 呼叫端跳過/截斷。
        func spendWork(_ n: Int, area: Bool = false) -> Bool {
            guard n > 0 else { return true }
            if n > workBudget
                || (area && n > areaWorkBudget) {
                noteDropped(distFromCenterM: nil)
                return false
            }
            workBudget -= n
            if area { areaWorkBudget -= n }
            return true
        }
        // 丟棄下界（誠實 Far 證據）：全原始點 bbox
        // 距查詢中心 − 擴張量（中心線最大半寬×
        // miter 上限；area 環擴張 0，bbox 距離即
        // 下界）。bbox 掃描扣 work token，掃不完/
        // 點無效回 nil＝未知保守 Relevant。抽樣弦
        // 距離只排序、永不當下界（U 型凸出會被弦
        // 切掉、假 Far）。
        func enuBBoxLowerBound(
            points: [RoadAhead.ENU],
            expandM: Double) -> Double? {
            guard !points.isEmpty else { return nil }
            var loE = Double.infinity
            var hiE = -Double.infinity
            var loN = Double.infinity
            var hiN = -Double.infinity
            for pt in points {
                guard pt.e.isFinite, pt.n.isFinite
                else { return nil }
                loE = min(loE, pt.e); hiE = max(hiE, pt.e)
                loN = min(loN, pt.n); hiN = max(hiN, pt.n)
            }
            let dist = hypot(max(loE, -hiE, 0),
                             max(loN, -hiN, 0))
            return max(dist - max(expandM, 0), 0)
        }
        func geomBBoxLowerBound(
            _ geom: [[String: Any]],
            expandM: Double) -> Double? {
            guard !geom.isEmpty, geom.count <= 65_536,
                  spendWork(geom.count) else { return nil }
            var loE = Double.infinity
            var hiE = -Double.infinity
            var loN = Double.infinity
            var hiN = -Double.infinity
            for pt in geom {
                guard let la = pt["lat"] as? Double,
                      let lo = pt["lon"] as? Double,
                      la.isFinite, lo.isFinite,
                      abs(la) <= 90, abs(lo) <= 180
                else { return nil }
                let e = (lo - center.longitude)
                    * 111320 * cosLat
                let n = (la - center.latitude) * 110540
                loE = min(loE, e); hiE = max(hiE, e)
                loN = min(loN, n); hiN = max(hiN, n)
            }
            let dist = hypot(max(loE, -hiE, 0),
                             max(loN, -hiN, 0))
            return max(dist - max(expandM, 0), 0)
        }
        // 元素丟棄下界：way 幾何或 relation 全部
        // member 幾何的 bbox 下界最小值；任一
        // member 無幾何（父 relation out body）或
        // members 截斷時回 nil 未知，不拿部分幾何
        // 冒充全體下界。
        func elementBBoxLowerBound(
            _ el: [String: Any],
            expandM: Double) -> Double? {
            if let geom = el["geometry"]
                as? [[String: Any]] {
                return geomBBoxLowerBound(
                    geom, expandM: expandM)
            }
            guard let members = el["members"]
                as? [[String: Any]],
                  members.count <= p.maxRelationMembers
            else { return nil }
            var best: Double? = nil
            for m in members {
                guard spendWork(1) else { return nil }
                if m["type"] as? String == "relation" {
                    return nil
                }
                guard let geom = m["geometry"]
                    as? [[String: Any]] else { return nil }
                guard let bound = geomBBoxLowerBound(
                    geom, expandM: expandM) else {
                    return nil
                }
                best = min(best ?? .infinity, bound)
            }
            return best
        }
        // 同 way id 幾何轉換快取：重複幾何（成員 way
        // 與 way 元素重複輸出）只轉換一次、不重複
        // 吃幾何預算；點數不符不重用。
        var enuCache: [Int64: (count: Int,
                               enu: [RoadAhead.ENU])] = [:]
        func enuOf(_ geom: [[String: Any]],
                   cacheKey: Int64? = nil,
                   area: Bool = false,
                   expandM: Double = 0) -> [RoadAhead.ENU] {
            if let cacheKey, cacheKey != 0,
               let hit = enuCache[cacheKey],
               hit.count == geom.count {
                return hit.enu
            }
            let quota = area ? areaGeometryBudget
                             : wayGeometryBudget
            guard quota > 0, !geom.isEmpty else {
                if !geom.isEmpty {
                    // 幾何配額耗盡丟棄：全點 bbox 下界
                    // 判級（area 不扣半寬、中心線扣
                    // 半寬×miter），掃不完 nil 未知。
                    noteDropped(distFromCenterM:
                        geomBBoxLowerBound(
                            geom,
                            expandM: area ? 0 : expandM))
                }
                return []
            }
            let cap = min(p.maxRawPointsPerWay, quota)
            // 長 way 先抽樣 4 倍候選、裁保留半徑附近
            // 再計幾何預算：遠處點列不吃近處額度，
            // 近處點不被全程 stride 抽稀掉。抽樣弦
            // 偏差全點實算填入 strideMaxDeviationM；
            // 掃描預算不足標 unknown（Relevant）。
            let sampleCount = min(geom.count, cap * 4)
            guard spendWork(sampleCount, area: area) else {
                return []
            }
            func convert(_ pt: [String: Any])
                -> RoadAhead.ENU? {
                guard let la = pt["lat"] as? Double,
                      let lo = pt["lon"] as? Double,
                      la.isFinite, lo.isFinite,
                      abs(la) <= 90, abs(lo) <= 180
                else { return nil }
                return RoadAhead.ENU(
                    e: (lo - center.longitude) * 111320 * cosLat,
                    n: (la - center.latitude) * 110540)
            }
            let sampledIndices: [Int]
            if geom.count > sampleCount {
                let step = Double(geom.count - 1)
                    / Double(max(sampleCount - 1, 1))
                sampledIndices = (0..<sampleCount).map {
                    Int((Double($0) * step).rounded())
                }
                if spendWork(geom.count, area: area) {
                    var all: [RoadAhead.ENU] = []
                    all.reserveCapacity(geom.count)
                    var valid = true
                    for pt in geom {
                        if let enu = convert(pt) {
                            all.append(enu)
                        } else {
                            valid = false
                            break
                        }
                    }
                    if valid {
                        noteStrideDeviation(
                            original: all,
                            keptIndices: sampledIndices)
                    } else {
                        noteStrideUnknown()
                        noteDropped(distFromCenterM: nil)
                    }
                } else {
                    noteStrideUnknown()
                }
            } else {
                sampledIndices = Array(geom.indices)
            }
            var converted: [RoadAhead.ENU] = []
            converted.reserveCapacity(sampledIndices.count)
            for i in sampledIndices {
                if let enu = convert(geom[i]) {
                    converted.append(enu)
                } else {
                    // 無效點跳過＝幾何破損，相關性未知。
                    noteDropped(distFromCenterM: nil)
                }
            }
            // 裁到保留半徑＋邊界鄰點（進出各留一點）。
            // 被裁點偏差實算（位置在裁切半徑外，
            // classify 以距離判 Far/Relevant）。
            let cropR = hot.keepRadiusM + 50
            let cropSq = cropR * cropR
            var cropped: [RoadAhead.ENU] = []
            var croppedIndices: [Int] = []
            for i in converted.indices {
                let pt = converted[i]
                let inside = pt.e * pt.e + pt.n * pt.n <= cropSq
                let nearInside = inside
                    || (i > 0 && converted[i - 1].e
                            * converted[i - 1].e
                        + converted[i - 1].n
                            * converted[i - 1].n <= cropSq)
                    || (i + 1 < converted.count
                        && converted[i + 1].e
                            * converted[i + 1].e
                        + converted[i + 1].n
                            * converted[i + 1].n <= cropSq)
                if nearInside {
                    cropped.append(pt)
                    croppedIndices.append(i)
                }
            }
            let kept0: [RoadAhead.ENU]
            if cropped.count >= 2 {
                kept0 = cropped
                noteStrideDeviation(
                    original: converted,
                    keptIndices: croppedIndices)
            } else {
                kept0 = converted
            }
            let kept: [RoadAhead.ENU]
            if kept0.count > cap {
                // 保留半徑內仍超 cap 抽稀：弦偏差
                // 實算填入（≤0.3 只 Far、>0.3 以
                // 位置判級），不靜默。
                let step = Double(kept0.count - 1)
                    / Double(max(cap - 1, 1))
                let keptIndices = (0..<cap).map {
                    Int((Double($0) * step).rounded())
                }
                noteStrideDeviation(
                    original: kept0,
                    keptIndices: keptIndices)
                kept = keptIndices.map { kept0[$0] }
            } else {
                kept = kept0
            }
            if area { areaGeometryBudget -= kept.count }
            else { wayGeometryBudget -= kept.count }
            if let cacheKey, cacheKey != 0,
               enuCache.count < 2_048 {
                enuCache[cacheKey] = (geom.count, kept)
            }
            return kept
        }
        // 正規化快取（本 parse 內）：relation tags 被逐
        // member merge/accept/width 重用，只正規化一次。
        var normCache: [[String: String]: [String: String]] = [:]
        func cachedNormalized(
            _ tags: [String: String]) -> [String: String] {
            if let hit = normCache[tags] { return hit }
            // tag 正規化字元扣 work token。
            let chars = tags.reduce(0) {
                $0 + $1.key.count + $1.value.count
            }
            _ = spendWork(chars / 16 + tags.count)
            let out = RoadAhead.normalizedTags(tags)
            if normCache.count < 1_024 { normCache[tags] = out }
            return out
        }
        /// tags 三態（fail-open 只修 restriction 鍵）：
        /// present=有 tags 且有界；absent=無 tags 鍵
        /// （成員查表補）；invalid=tags 型別錯誤/
        /// 條目/字元超限（restriction 相關鍵可能
        /// 遺失），元素/成員隔離＋noteDropped(nil)，
        /// 不得當乾淨道路放行。merge 不得把 invalid
        /// 變空（invalidElementKeys 記錄，後段隔離）。
        enum TagsState {
            case present([String: String])
            case absent
            case invalid
        }
        var invalidElementKeys: Set<String> = []
        var truncatedRelationKeys: Set<String> = []
        func tagsStateOf(_ el: [String: Any]) -> TagsState {
            guard el["tags"] != nil else { return .absent }
            guard let tags = el["tags"]
                as? [String: String] else { return .invalid }
            guard tags.count <= p.maxTagEntriesPerElement
            else { return .invalid }
            var chars = 0
            for (k, v) in tags {
                chars += k.count + v.count
                if chars > p.maxTagCharsPerElement {
                    return .invalid
                }
            }
            return .present(tags)
        }
        func tagsOf(_ el: [String: Any]) -> [String: String]? {
            switch tagsStateOf(el) {
            case .present(let tags): return tags
            case .absent: return [:]
            case .invalid: return nil
            }
        }
        // key 是否屬 restriction/分類相關（merge 截斷
        // 遺失此類 key＝invalid 隔離；name 等遺失
        // 不影響判定，不標 incomplete）。
        func isRestrictionKey(_ rawKey: String) -> Bool {
            let nk = cachedNormalized([rawKey: "x"]).keys.first
                ?? rawKey.lowercased()
            return RoadAhead.isFilterOrAccessKey(nk)
                || ["highway", "area:highway", "type",
                    "area"].contains(nk)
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
                // 只掃封頂量找幾何版，不全掃海量 members。
                let scan = members.prefix(p.maxRelationMembers)
                _ = spendWork(scan.count)
                return scan.contains {
                    $0["geometry"] != nil
                } ? 2 : 1
            }
            return 0
        }
        /// duplicate merge：member index 由呼叫端 per
        /// element 只建一次並跨重複 merge 重用（不在
        /// 每次 merge 重建 O(members)）；tags union
        /// 條目/總長封頂、members 累積封頂，超限標
        /// incomplete；每 member/tag 字元扣 work。
        func mergedElement(_ a: [String: Any],
                           _ b: [String: Any],
                           elementKey: String,
                           indexByKey: inout [String: Int])
            -> [String: Any] {
            let bWins = geometryScore(b) > geometryScore(a)
            var out = bWins ? b : a
            let other = bWins ? a : b
            // invalid 不得被 merge 洗成空 tags 放行。
            if case .invalid = tagsStateOf(out) {
                invalidElementKeys.insert(elementKey)
            }
            if case .invalid = tagsStateOf(other) {
                invalidElementKeys.insert(elementKey)
            }
            var tags = tagsOf(out) ?? [:]
            for (k, v) in tagsOf(other) ?? [:] {
                _ = spendWork((k.count + v.count) / 16 + 1)
                if let old = tags[k], old != v {
                    let joined = old + ";" + v
                    if joined.count
                        > p.maxMergedTagValueChars {
                        if isRestrictionKey(k) {
                            invalidElementKeys
                                .insert(elementKey)
                        }
                        tags[k] = String(joined.prefix(
                            p.maxMergedTagValueChars))
                    } else {
                        tags[k] = joined
                    }
                } else if tags[k] == nil {
                    if tags.count
                        >= p.maxTagEntriesPerElement {
                        if isRestrictionKey(k) {
                            invalidElementKeys
                                .insert(elementKey)
                        }
                    } else {
                        tags[k] = v
                    }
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
                if members.count > p.maxRelationMembers {
                    truncatedRelationKeys.insert(elementKey)
                    noteDropped(distFromCenterM: nil)
                    members = Array(
                        members.prefix(p.maxRelationMembers))
                }
                // index 只在首次 merge（或勝出版本換邊
                // 致 members 來源改變）時建一次。
                if indexByKey.isEmpty, !members.isEmpty {
                    guard spendWork(members.count) else {
                        out["members"] = members
                        return out
                    }
                    for (idx, m) in members.enumerated() {
                        indexByKey[memberKey(m)] = idx
                    }
                }
                for m in otherMembers {
                    guard spendWork(2) else { break }
                    let key = memberKey(m)
                    if let idx = indexByKey[key],
                       idx < members.count,
                       memberKey(members[idx]) == key {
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
                    } else if members.count
                        < p.maxRelationMembers {
                        indexByKey[key] = members.count
                        members.append(m)
                    } else {
                        truncatedRelationKeys
                            .insert(elementKey)
                        noteDropped(distFromCenterM: nil)
                    }
                }
                out["members"] = members
            }
            return out
        }
        // 廉價排名距離（第一階段）：每 element 抽樣
        // 點數與全 parse 抽樣總量封頂，抽樣弦距離
        // 只排序（到使用者），永不當丟棄下界判級
        // （下界一律全點 bbox，見 geomBBoxLowerBound）。
        func sampledPoints(_ geom: [[String: Any]],
                           cap: Int) -> [RoadAhead.ENU] {
            let n = min(geom.count, cap)
            guard n > 0, rankSampleBudget >= n,
                  spendWork(n) else {
                if !geom.isEmpty {
                    noteDropped(distFromCenterM: nil)
                }
                return []
            }
            rankSampleBudget -= n
            let indices: [Int] = geom.count > n
                ? (0..<n).map {
                    Int((Double($0)
                        * Double(geom.count - 1)
                        / Double(max(n - 1, 1))).rounded())
                  }
                : Array(geom.indices)
            return indices.compactMap { i in
                let pt = geom[i]
                guard let la = pt["lat"] as? Double,
                      let lo = pt["lon"] as? Double,
                      la.isFinite, lo.isFinite,
                      abs(la) <= 90, abs(lo) <= 180
                else { return nil }
                return RoadAhead.ENU(
                    e: (lo - center.longitude) * 111320 * cosLat,
                    n: (la - center.latitude) * 110540)
            }
        }
        func segDistSqRank(_ a: RoadAhead.ENU,
                           _ b: RoadAhead.ENU,
                           to u: RoadAhead.ENU) -> Double {
            let dx = b.e - a.e, dy = b.n - a.n
            let lenSq = dx * dx + dy * dy
            let t = lenSq > 0
                ? min(max(((u.e - a.e) * dx
                               + (u.n - a.n) * dy)
                              / lenSq, 0), 1) : 0
            let cx = a.e + t * dx - u.e
            let cy = a.n + t * dy - u.n
            return cx * cx + cy * cy
        }
        func geometryRank(_ geom: [[String: Any]])
            -> Double {
            let pts = sampledPoints(
                geom, cap: p.parseRankSamplesPerElement)
            var userSq = Double.infinity
            for i in pts.indices {
                if i > 0 {
                    userSq = min(userSq, segDistSqRank(
                        pts[i - 1], pts[i], to: user))
                } else {
                    userSq = min(userSq,
                        (pts[i].e - user.e) * (pts[i].e - user.e)
                        + (pts[i].n - user.n)
                        * (pts[i].n - user.n))
                }
            }
            return userSq
        }
        func elementRank(_ el: [String: Any]) -> Double {
            if let geom = el["geometry"]
                as? [[String: Any]] {
                return geometryRank(geom)
            }
            guard let members = el["members"]
                as? [[String: Any]] else {
                return .infinity
            }
            var userSq = Double.infinity
            // members 掃描封頂＋每 member 少量抽樣。
            for m in members.prefix(p.maxRelationMembers) {
                guard spendWork(1) else { break }
                if let geom = m["geometry"]
                    as? [[String: Any]] {
                    userSq = min(userSq, geometryRank(geom))
                }
            }
            return userSq
        }
        var deduped: [String: [String: Any]] = [:]
        var dedupOrder: [String] = []
        var memberIndexByElement: [String: [String: Int]] = [:]
        for el in elements {
            guard spendWork(2) else {
                // 排名前預算耗盡：spendWork 已標
                // unknown Relevant。
                break
            }
            guard let type = el["type"] as? String,
                  type == "way" || type == "relation"
            else { continue }
            let key = type + ":" + String(idOf(el))
            if let existing = deduped[key] {
                var index = memberIndexByElement[key] ?? [:]
                deduped[key] = mergedElement(
                    existing, el, elementKey: key,
                    indexByKey: &index)
                memberIndexByElement[key] = index
            } else {
                var stored = el
                if let members = stored["members"]
                    as? [[String: Any]],
                   members.count > p.maxRelationMembers {
                    truncatedRelationKeys.insert(key)
                    noteDropped(distFromCenterM: nil)
                    stored["members"] = Array(
                        members.prefix(p.maxRelationMembers))
                }
                deduped[key] = stored
                dedupOrder.append(key)
            }
        }
        // 配額買回（廉價 tags accept 前置）：way 先以
        // 正規化快取 accept 分級再排名/配額——
        // tier0 合格車路、tier1 無 highway token
        // （可能 multipolygon 成員環）、tier2 有
        // token 但不合格（停車場/人行道等）。配額
        // 先給 tier0/1，不合格幾何不吃額、被配額
        // 丟棄不標 incomplete（非可用幾何）。
        // way/relation 分開額度，area/父 relation
        // 各保留一半，不互相吃光。成員 way tags
        // 查表在截斷前建好。tags invalid 元素隔離
        // ＋noteDropped(nil)，不進候選/查表。
        var wayTagsById: [Int64: [String: String]] = [:]
        var wayScored: [(el: [String: Any], distSq: Double,
                         tier: Int, expandM: Double)] = []
        var areaRelScored: [(el: [String: Any],
                             distSq: Double,
                             key: String)] = []
        var parentCandidates: [(el: [String: Any],
                                key: String,
                                ntags: [String: String])] = []
        for key in dedupOrder {
            guard let el = deduped[key] else { continue }
            guard spendWork(2) else { break }
            if invalidElementKeys.contains(key) {
                // merge/tags invalid：隔離＋unknown，
                // 中心線/其他 relation 照常。
                noteDropped(distFromCenterM: nil)
                continue
            }
            if key.hasPrefix("way:") {
                guard let tags = tagsOf(el) else {
                    noteDropped(distFromCenterM: nil)
                    continue
                }
                wayTagsById[idOf(el)] = tags
                // 無幾何 way（out tags 成員）只供查表，
                // 不佔配額。
                guard el["geometry"] != nil else { continue }
                let ntags = cachedNormalized(tags)
                let accepted = RoadAhead
                    .acceptNormalized(ntags)
                let hasToken = !RoadAhead.enumTokens(
                        ntags["highway"]).isEmpty
                    || !RoadAhead.enumTokens(
                        ntags["area:highway"]).isEmpty
                let tier = accepted ? 0 : (hasToken ? 2 : 1)
                let isAreaTag = ntags["area:highway"] != nil
                    || RoadAhead.enumTokens(ntags["area"])
                        .contains { $0 == "yes" || $0 == "true" }
                let expandM = isAreaTag ? 0
                    : RoadAhead
                        .widthEstimateWithSourceNormalized(
                            ntags).widthM / 2
                        * p.miterLimitRatio
                wayScored.append(
                    (el, elementRank(el), tier, expandM))
            } else {
                guard let tags = tagsOf(el) else {
                    noteDropped(distFromCenterM: nil)
                    continue
                }
                let ntags = cachedNormalized(tags)
                guard RoadAhead
                    .relationIsRoadNormalized(ntags)
                else { continue }
                let hasHighway = ntags["highway"] != nil
                    || ntags["area:highway"] != nil
                let hasFilter = ntags.keys.contains {
                    RoadAhead.isFilterOrAccessKey($0)
                }
                if hasHighway,
                   RoadAhead.acceptNormalized(ntags) {
                    areaRelScored.append(
                        (el, elementRank(el), key))
                } else if hasFilter {
                    // 父 relation（含被拒 area 的限制
                    // 繼承）：以成員交集排名，見下。
                    parentCandidates.append((el, key, ntags))
                }
                // 無分類無限制的 multipolygon 不可用，
                // 不佔配額、不標 incomplete。
            }
        }
        wayScored.sort {
            $0.tier != $1.tier
                ? $0.tier < $1.tier
                : $0.distSq < $1.distSq
        }
        if wayScored.count > p.maxElements {
            for dropped in wayScored[p.maxElements...]
            where dropped.tier < 2 {
                noteDropped(distFromCenterM:
                    elementBBoxLowerBound(
                        dropped.el,
                        expandM: dropped.expandM))
            }
            wayScored = Array(wayScored.prefix(p.maxElements))
        }
        let wayEls = wayScored.map { $0.el }
        // 父 relation 排名：成員 ref 交集本地 way
        // （tier0/1 候選）的最近距離；無交集者丟棄
        // 不佔配額不標 incomplete（限制不影響本地
        // 道路）；members 截斷且交集存在/未知
        // → unknown Relevant。
        var localWayDistSq: [Int64: Double] = [:]
        var localWayExpandM: [Int64: Double] = [:]
        var localWayElById: [Int64: [String: Any]] = [:]
        for scored in wayScored where scored.tier < 2 {
            let wid = idOf(scored.el)
            localWayDistSq[wid] = min(
                localWayDistSq[wid] ?? .infinity,
                scored.distSq)
            localWayExpandM[wid] = scored.expandM
            localWayElById[wid] = scored.el
        }
        var parentRelScored: [(el: [String: Any],
                               distSq: Double, key: String,
                               memberWayIds: [Int64])] = []
        for candidate in parentCandidates {
            guard let members = candidate.el["members"]
                as? [[String: Any]] else { continue }
            let truncated = members.count
                    > p.maxRelationMembers
                || truncatedRelationKeys
                    .contains(candidate.key)
            var bestSq = Double.infinity
            var memberWayIds: [Int64] = []
            for m in members.prefix(p.maxRelationMembers) {
                guard spendWork(1) else { break }
                guard m["type"] as? String == "way",
                      RoadAhead
                        .relationInheritsRestrictions(
                            normalizedTags: candidate.ntags,
                            role: m["role"] as? String ?? "")
                else { continue }
                let mid = (m["ref"] as? NSNumber)?
                    .int64Value ?? 0
                if let distSq = localWayDistSq[mid] {
                    bestSq = min(bestSq, distSq)
                    if !memberWayIds.contains(mid) {
                        memberWayIds.append(mid)
                    }
                }
            }
            if memberWayIds.isEmpty {
                if truncated {
                    noteDropped(distFromCenterM: nil)
                }
                continue
            }
            if truncated {
                noteDropped(distFromCenterM: nil)
            }
            parentRelScored.append(
                (candidate.el, bestSq, candidate.key,
                 memberWayIds))
        }
        let relationQuota = p.maxRelationElements / 2
        areaRelScored.sort { $0.distSq < $1.distSq }
        if areaRelScored.count > relationQuota {
            for dropped in areaRelScored[relationQuota...] {
                noteDropped(distFromCenterM:
                    truncatedRelationKeys.contains(dropped.key)
                        ? nil
                        : elementBBoxLowerBound(
                            dropped.el, expandM: 0))
            }
            areaRelScored = Array(
                areaRelScored.prefix(relationQuota))
        }
        parentRelScored.sort { $0.distSq < $1.distSq }
        if parentRelScored.count > relationQuota {
            for dropped in parentRelScored[relationQuota...] {
                if truncatedRelationKeys
                    .contains(dropped.key) {
                    noteDropped(distFromCenterM: nil)
                    continue
                }
                var bound: Double? = nil
                for wid in dropped.memberWayIds {
                    guard let wel = localWayElById[wid],
                          let b = elementBBoxLowerBound(
                              wel,
                              expandM: localWayExpandM[wid]
                                  ?? 0)
                    else { bound = nil; break }
                    bound = min(bound ?? .infinity, b)
                }
                noteDropped(distFromCenterM: bound)
            }
            parentRelScored = Array(
                parentRelScored.prefix(relationQuota))
        }
        let relations = areaRelScored.map { $0.el }
            + parentRelScored.map { $0.el }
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
            guard let relTags = tagsOf(rel) else {
                noteDropped(distFromCenterM: nil)
                continue
            }
            let rtagsN = cachedNormalized(relTags)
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
                // members 截斷：未掃成員限制未知。
                noteDropped(distFromCenterM: nil)
            }
            for m in members.prefix(memberBudget)
            where m["type"] as? String == "way" {
                guard spendWork(2) else { break }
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
        var candidates: [(way: RoadAhead.Way,
                          minDistSq: Double)] = []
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
            let keptIndices = (0..<cap).map {
                Int((Double($0) * step).rounded())
            }
            // 弦偏差實算填入，不靜默抽稀。
            noteStrideDeviation(original: pts,
                                keptIndices: keptIndices)
            return keptIndices.map { pts[$0] }
        }
        // tags 須已正規化（呼叫端走 cachedNormalized）。
        func addCandidate(id: Int64, tags: [String: String],
                          raw: [RoadAhead.ENU], isArea: Bool,
                          holes: [[RoadAhead.ENU]] = []) {
            guard raw.count >= 2 else { return }
            // clip/切段工作扣 work token（area 子預算）。
            let expandM = isArea ? 0
                : RoadAhead
                    .widthEstimateWithSourceNormalized(tags)
                    .widthM / 2 * p.miterLimitRatio
            guard spendWork(raw.count * (isArea ? 24 : 2),
                            area: isArea) else {
                noteDropped(distFromCenterM:
                    enuBBoxLowerBound(
                        points: raw + holes.flatMap { $0 },
                        expandM: expandM))
                return
            }
            // inner 洞超限整 way 隔離並標 incomplete，
            // 不丟洞把交通島當路面（evaluate 再擋）。
            guard holes.count <= p.maxHolesPerWay,
                  holes.reduce(0, { $0 + $1.count })
                      <= p.maxHolePointsPerWay
            else {
                noteDropped(distFromCenterM:
                    enuBBoxLowerBound(
                        points: raw + holes.flatMap { $0 },
                        expandM: expandM))
                return
            }
            let keepSq = hot.keepRadiusM * hot.keepRadiusM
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
                        let curIn = curD <= hot.keepRadiusM
                        let prevIn = prevD <= hot.keepRadiusM
                        if curIn != prevIn {
                            let t = (hot.keepRadiusM - prevD)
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
                _ = spendWork(candidates.count)
                candidates.sort { $0.minDistSq < $1.minDistSq }
                for dropped in candidates[(p.maxWays * 2)...] {
                    noteDropped(distFromCenterM:
                        enuBBoxLowerBound(
                            points: dropped.way.enu
                                + dropped.way.holes
                                    .flatMap { $0 },
                            expandM: dropped.way.isArea ? 0
                                : dropped.way.widthM / 2
                                    * p.miterLimitRatio))
                }
                candidates = Array(
                    candidates.prefix(p.maxWays * 2))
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
            guard let relTags = tagsOf(rel) else {
                noteDropped(distFromCenterM: nil)
                continue
            }
            let rtagsN = cachedNormalized(relTags)
            guard RoadAhead.relationIsRoadNormalized(rtagsN),
                  RoadAhead.acceptNormalized(rtagsN),
                  let members = rel["members"] as? [[String: Any]]
            else { continue }
            var segments: [[RoadAhead.ENU]] = []
            var innerSegments: [[RoadAhead.ENU]] = []
            var segmentIds: [Int64] = []
            // 成員 tags 查表 miss/invalid：relation
            // 隔離（不建 area、不 consume 成員），
            // 中心線 way 照常評估；Relevant 標記。
            var relationIsolated = false
            func collect(_ members: [[String: Any]], depth: Int,
                         forceInner: Bool = false) {
                for m in members {
                    guard collectBudget > 0,
                          segments.count + innerSegments.count
                              < p.maxWays,
                          spendWork(2, area: true) else {
                        noteDropped(distFromCenterM: nil)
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
                    let refId = (m["ref"] as? NSNumber)?
                        .int64Value ?? 0
                    if isInner {
                        let enu = enuOf(geom, cacheKey: refId,
                                        area: true)
                        guard enu.count >= 2 else { continue }
                        innerSegments.append(enu)
                        segmentIds.append(refId)
                        continue
                    }
                    // tags 接受先於完整幾何轉換（兩階段）：
                    // 被拒成員不吃幾何/work 預算。out geom
                    // 成員無 tags：以 QL way(r.roads)
                    // out tags 查表補上，成員自身橋面/
                    // 分類判定不再是死碼。查表 miss 且
                    // 成員可能含 restriction/分類標籤：
                    // relation 隔離＋Relevant，中心線
                    // way 照常（不 consume）。invalid
                    // 同理隔離，不得當乾淨成員放行。
                    let memberTags: [String: String]
                    switch tagsStateOf(m) {
                    case .invalid:
                        relationIsolated = true
                        noteDropped(distFromCenterM: nil)
                        continue
                    case .present(let own) where !own.isEmpty:
                        memberTags = own
                    case .present, .absent:
                        guard let looked = wayTagsById[refId]
                        else {
                            relationIsolated = true
                            noteDropped(
                                distFromCenterM: nil)
                            continue
                        }
                        memberTags = looked
                    }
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
                    let enu = enuOf(geom, cacheKey: refId,
                                    area: true)
                    guard enu.count >= 2 else { continue }
                    segments.append(enu)
                    segmentIds.append(refId)
                }
            }
            collect(members, depth: 0)
            if relationIsolated {
                segments = []
                innerSegments = []
                segmentIds = []
            }
            // 端點拼接：OSM 共用節點座標相同，逐段接龍
            // （含反向）；接不成的段自成一環近似路面。
            // outer/inner 同法拼接。
            func stitch(_ segs0: [[RoadAhead.ENU]])
                -> [[RoadAhead.ENU]] {
                // endpoint hash index：端點精確座標鍵
                // 查候選段，不做 O(n²) 全掃比較；每次
                // 拼接複製扣 work token（area 子預算），
                // 超支停拼、未拼段自成環並標 incomplete。
                struct EndKey: Hashable {
                    var eBits: UInt64; var nBits: UInt64
                }
                func keyOf(_ pt: RoadAhead.ENU) -> EndKey {
                    EndKey(eBits: pt.e.bitPattern,
                           nBits: pt.n.bitPattern)
                }
                var byEndpoint: [EndKey: [Int]] = [:]
                for (i, seg) in segs0.enumerated() {
                    guard spendWork(2, area: true) else {
                        noteDropped(distFromCenterM: nil)
                        break
                    }
                    if let f = seg.first {
                        byEndpoint[keyOf(f), default: []]
                            .append(i)
                    }
                    if let l = seg.last, seg.count > 1 {
                        byEndpoint[keyOf(l), default: []]
                            .append(i)
                    }
                }
                var used = Array(repeating: false,
                                 count: segs0.count)
                var rings: [[RoadAhead.ENU]] = []
                for startIdx in segs0.indices where !used[startIdx] {
                    used[startIdx] = true
                    var ring = segs0[startIdx]
                    var changed = true
                    while changed,
                          ring.first?.e != ring.last?.e
                            || ring.first?.n != ring.last?.n {
                        changed = false
                        guard let head = ring.first,
                              let tail = ring.last
                        else { break }
                        var candidates: [Int] = []
                        for k in [keyOf(head), keyOf(tail)] {
                            candidates += byEndpoint[k] ?? []
                        }
                        for i in candidates where !used[i] {
                            guard spendWork(
                                ring.count + segs0[i].count,
                                area: true) else {
                                noteDropped(
                                    distFromCenterM: nil)
                                break
                            }
                            let seg = segs0[i]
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
                            used[i] = true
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
                // 洞歸屬以幾何包含判（不只首點/
                // centroid）：centroid 在 ring 內或
                // 洞頂點過半在 ring 內才歸屬，取面積
                // 最小歸屬者。ownerless/跨 ring/部分
                // 在外＝歸屬不明：noteDropped 洞 bbox
                // 下界判級，且洞套到所有 bbox 相交的
                // ring 扣除（島不是車道，該區不宣稱
                // onRoad）；無相交 ring 時只標記。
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
                    guard spendWork(hole.count
                                        + rings.reduce(0) {
                                            $0 + $1.count
                                        }, area: true),
                          !hole.isEmpty else {
                        noteDropped(distFromCenterM: nil)
                        continue
                    }
                    let centroidE = hole.reduce(0) {
                        $0 + $1.e
                    } / Double(hole.count)
                    let centroidN = hole.reduce(0) {
                        $0 + $1.n
                    } / Double(hole.count)
                    var owners: [Int] = []
                    var insideVertexCount = 0
                    for (idx, ring) in rings.enumerated() {
                        let outer = ring.map {
                            RoadAhead.Pt(lat: $0.e, fwd: $0.n)
                        }
                        let insideCount = hole.filter {
                            RoadAhead.pointInPolygon(
                                RoadAhead.Pt(lat: $0.e,
                                             fwd: $0.n),
                                outer, inclusive: true)
                        }.count
                        insideVertexCount += insideCount
                        if RoadAhead.pointInPolygon(
                               RoadAhead.Pt(lat: centroidE,
                                            fwd: centroidN),
                               outer, inclusive: true)
                            || insideCount * 2 >= hole.count {
                            owners.append(idx)
                        }
                    }
                    let uncertain = owners.isEmpty
                        || owners.count > 1
                        || insideVertexCount < hole.count
                    if uncertain {
                        noteDropped(distFromCenterM:
                            enuBBoxLowerBound(
                                points: hole, expandM: 0))
                        let holeLoE = hole.map(\.e).min() ?? 0
                        let holeHiE = hole.map(\.e).max() ?? 0
                        let holeLoN = hole.map(\.n).min() ?? 0
                        let holeHiN = hole.map(\.n).max() ?? 0
                        for (idx, ring) in rings.enumerated() {
                            let loE = ring.map(\.e).min() ?? 0
                            let hiE = ring.map(\.e).max() ?? 0
                            let loN = ring.map(\.n).min() ?? 0
                            let hiN = ring.map(\.n).max() ?? 0
                            if hiE >= holeLoE, loE <= holeHiE,
                               hiN >= holeLoN, loN <= holeHiN {
                                holesByRing[idx].append(hole)
                            }
                        }
                    } else if let best = owners.min(by: {
                        abs(ringArea2(rings[$0]))
                            < abs(ringArea2(rings[$1]))
                    }) {
                        holesByRing[best].append(hole)
                    }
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
            guard let elTags = tagsOf(el) else {
                noteDropped(distFromCenterM: nil)
                continue
            }
            var ntags = cachedNormalized(elTags)
            if let parent = parentTags[id] {
                ntags = RoadAhead.mergeNormalizedFilterTags(
                    base: ntags, extra: parent)
            }
            guard RoadAhead.acceptNormalized(ntags)
            else { continue }
            let isArea = ntags["area:highway"] != nil
                || RoadAhead.enumTokens(ntags["area"]).contains(
                    where: { $0 == "yes" || $0 == "true" })
            addCandidate(
                id: id, tags: ntags,
                raw: enuOf(
                    geom, cacheKey: id, area: isArea,
                    expandM: isArea ? 0
                        : RoadAhead
                            .widthEstimateWithSourceNormalized(
                                ntags).widthM / 2
                            * p.miterLimitRatio),
                isArea: isArea)
        }
        // 總點封頂依使用者距離（minDistSq 已是段到
        // user）：近的大 way 放不下時截窗保留（中心線
        // 取離使用者最近點周圍連續子路徑、area 均勻
        // 抽稀保環），不再 continue 跳過它、改留遠的
        // 小 way——遠幾何不得擠掉近幾何。
        _ = spendWork(candidates.count)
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
                    // 截窗省略點下界判級（最後候選
                    // 被截亦不沉默）。
                    let omitted = Array(
                        way.enu[..<start])
                        + Array(way.enu[(start + remaining)...])
                    if !omitted.isEmpty {
                        noteDropped(distFromCenterM:
                            enuBBoxLowerBound(
                                points: omitted,
                                expandM: way.widthM / 2
                                    * p.miterLimitRatio))
                    }
                    way.enu = Array(
                        way.enu[start..<(start + remaining)])
                }
                if way.isArea {
                    // area stride 偏差已由 strideSample
                    // 實算填入；此處不另標 bound 避免
                    // 把 ≤0.3 偏差誤升 Relevant。
                }
                totalPoints += way.enu.count + holePts
                out.append(way)
                break  // 預算已滿，遠者一律不留
            }
            totalPoints += way.enu.count + holePts
            out.append(way)
        }
        if candidates.count > out.count {
            // 未保留候選（總點/ways 封頂）以全點
            // bbox 下界判級（area 不扣半寬、中心線
            // 扣半寬×miter），不以抽樣弦距離判 Far。
            for dropped in candidates[out.count...] {
                noteDropped(distFromCenterM:
                    enuBBoxLowerBound(
                        points: dropped.way.enu
                            + dropped.way.holes.flatMap { $0 },
                        expandM: dropped.way.isArea ? 0
                            : dropped.way.widthM / 2
                                * p.miterLimitRatio))
            }
        }
        return RoadAhead.ParsedResponse(
            ways: out, osmBaseTimestamp: osmBaseTimestamp,
            incomplete: incomplete,
            droppedNearestDistFromCenterM:
                droppedNearestDistFromCenterM,
            incompleteRelevanceUnknown:
                incompleteRelevanceUnknown
                || (incomplete
                    && droppedNearestDistFromCenterM == nil),
            strideMaxDeviationM: strideMaxDeviationM,
            strideDeviationDistFromCenterM:
                strideDeviationDistFromCenterM)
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
        // recompute 節流只用 load 間隔保 pending
        // 快照新鮮；evaluate duty 退避只在 dispatch
        // 閘門把關（兩者拆開，慢評估不讓 pending
        // 快照跟著變舊）。force 降級 emit 不受此擋。
        let effectiveInterval = load.recomputeIntervalS
        let elapsed = now - lastRecomputeAt
        if !force, elapsed < effectiveInterval {
            if trailingRecompute != nil {
                // 節流合併丟棄（第29項）：尾隨補跑已排，
                // 本筆輸入被合併不另算，計數不沉默。
                WebDiagnostics.shared.noteMapDrop(
                    consumer: "recompute",
                    reason: "coalesced")
            }
            if trailingRecompute == nil {
                let delay = effectiveInterval - elapsed
                trailingRecompute = Task(priority: .utility) { @MainActor [weak self] in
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
        // 授權閘門（第21項）：每秒以 manager 現值
        // 複核，撤銷/關精確即使回呼遺漏也至多 1 秒
        // 縮回 6m 明示，不等舊投影過期。持續問題
        // 以當下錨點重發（狀態經現值驗證為真，
        // 非舊投影洗新鮮度），膠囊不因錨點逾
        // freshnessWindowS 退化成「資料過期」丟失
        // 設定引導。恢復時清授權閂並重啟定位，
        // 輸入已清空、等新 fix，不復活舊投影。
        let currentIssue = currentAuthorizationIssue()
        if let currentIssue {
            authorizationIssue = currentIssue
            // 統一失效（只在仍有 task/cache/輸入時
            // bump，每秒複核不重複）：取消在途、清
            // 快取，保留退避/deadline。
            invalidateRoadData()
            pendingHotRequery = false; pendingHotLoc = nil
            latchFailure(
                status: "error",
                text: RoadAhead.authorizationText(
                    currentIssue,
                    deferred: authorizationRequestDeferred),
                at: now)
            return
        }
        if authorizationIssue != nil {
            authorizationIssue = nil
            // 恢復不復活舊路：殘留快取統一失效，
            // 等新 fix＋新查詢（backoff 不重置）。
            invalidateRoadData()
            clearLocationInputs()
            if failureStatus == "error" {
                failureAt = nil; failureText = ""
            }
            if appliedLoad?.suspended != true {
                manager?.startUpdatingLocation()
                if CLLocationManager.headingAvailable() {
                    manager?.startUpdatingHeading()
                }
            }
        }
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
                 waitingReason: .locating,
                 suppression: "noLocation")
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
                 text: "前方車路：定位資料過期，道路層已縮回 6 公尺",
                 accuracy: acc >= 0 ? acc : nil,
                 anchor: max(lastLocAt, 0),
                 suppression: "locExpired")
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
        // 朝向來源診斷（第29項）：course/true/magnetic/
        // none，log 不再只看 headingDeg 猜來源。
        let headingSource = heading == nil ? "none"
            : useCourse
                ? RoadAhead.HeadingSource.course.rawValue
                : headingMagneticUsed
                    ? RoadAhead.HeadingSource
                        .compassMagnetic.rawValue
                    : RoadAhead.HeadingSource
                        .compassTrue.rawValue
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
                 text: "前方車路：朝向資料過期或不明，不畫道路",
                 accuracy: acc, anchor: max(anchor, 0))
            return
        }
        guard let center = queryCenter,
              contNow - lastSuccessAt
                <= RoadAhead.Parameters.cacheTTLS
        else {
            // waiting 不清 precise 閂但照常推進：精度
            // 遲滯是 GPS/朝向誤差狀態，資料回來時以
            // 退出門檻續判，不必重進嚴格進入門檻；
            // 車路/延伸仍清（無幾何），空間閂重置
            // （無有效快取中心，舊空間狀態不殘留）。
            latch.precise = RoadAhead.updatePreciseLatch(
                previous: latch.precise, accuracyM: acc,
                headingAccuracyDeg: headingAcc)
            spatialValidLatched = false
            spatialInvalidSince = nil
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
                 retryInS: info.retryInS,
                 suppression: "cacheExpired",
                 headingSource: headingSource)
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
            distFromCenterM: distFromCenter,
            accuracyM: acc, hot: hotParameters)
        if spatialValidLatched {
            spatialInvalidSince = nil
        } else if spatialInvalidSince == nil {
            spatialInvalidSince = lastLocContAt
        }
        guard spatialValidLatched
        else {
            // waiting 照常推進 precise 閂（同快取
            // 過期分支），空間閂保留失效狀態供遲滯
            // 帶恢復判定與持續覆寫計時。
            latch.precise = RoadAhead.updatePreciseLatch(
                previous: latch.precise, accuracyM: acc,
                headingAccuracyDeg: headingAcc)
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
                 retryInS: info.retryInS,
                 suppression: "spatialExpired",
                 headingSource: headingSource)
            return
        }
        let cosLat = cos(center.latitude * .pi / 180)
        let userE = (loc.coordinate.longitude - center.longitude)
            * 111320 * cosLat
        let userN = (loc.coordinate.latitude - center.latitude) * 110540
        // 第28項：閘門全過後只快照派工背景 evaluate，
        // MainActor 立即返回處理警告 publish；結果
        // 經 completeEvaluation 複核後才套用發布。
        evaluationSeq += 1
        dispatchEvaluation(EvaluationContext(
            seq: evaluationSeq, generation: generation,
            epoch: evaluationEpoch, ways: ways,
            userE: userE, userN: userN, heading: heading,
            headingAcc: headingAcc,
            headingMagneticUsed: headingMagneticUsed,
            headingSource: headingSource, acc: acc,
            anchor: anchor, dispatchUpNow: upNow,
            dispatchContNow: contNow,
            cacheIncomplete: cacheIncomplete,
            droppedNearestDistFromCenterM:
                cacheDroppedNearestDistFromCenterM,
            incompleteRelevanceUnknown:
                cacheIncompleteRelevanceUnknown,
            strideMaxDeviationM: cacheStrideMaxDeviationM,
            strideDeviationDistFromCenterM:
                cacheStrideDeviationDistFromCenterM,
            inputFingerprint: String(
                format: "%.3f|%.2f|%.2f|%.2f|%.2f|%.3f|%d",
                anchor, heading, acc, userE, userN,
                lastSuccessAt, ways.count),
            hot: hotParameters, latch: latch,
            centerLat: center.latitude,
            centerLon: center.longitude,
            lastSuccessAt: lastSuccessAt,
            cacheAgeS: max(0, Int(contNow - lastSuccessAt)),
            cacheWays: ways.count, queryPhase: queryPhase,
            queryHost: queryHost, queryDetail: queryDetail))
    }

    /// 背景 evaluate 派工（第28項）：同時一筆在途，
    /// 在途期間新快照只保留最新 pending（被合併的
    /// 中間筆計數），utility queue 不與警告推論/
    /// MainActor publish 搶優先級。入口 guard
    /// running+generation+epoch+seq，不符計 drop
    /// superseded 不派。派工 duty 退避閘門：距上次
    /// 派工須達 max(load 間隔, min(2s, 1.5×上次
    /// 耗時))，失效同輸入另退避；未到期快照留
    /// pending 並排 wakeup，錨點不洗新鮮度。
    private func dispatchEvaluation(
        _ ctx: EvaluationContext) {
        guard running, ctx.generation == generation,
              ctx.epoch == evaluationEpoch,
              ctx.seq == evaluationSeq else {
            WebDiagnostics.shared.noteMapDrop(
                consumer: "evaluate", reason: "superseded")
            return
        }
        if evaluationInFlightSeq != nil {
            if pendingEvaluation != nil {
                WebDiagnostics.shared.noteMapDrop(
                    consumer: "evaluate",
                    reason: "coalesced")
            }
            pendingEvaluation = ctx
            return
        }
        // 新輸入/換查詢（指紋變）重置失效退避；
        // 耗時間隔退避不重置（perf 保護）。
        if let invalid = invalidEvaluationFingerprint,
           invalid != ctx.inputFingerprint {
            invalidEvaluationFingerprint = nil
            invalidEvaluationBackoffUntil = 0
        }
        let load = appliedLoad ?? currentLoadParams()
        let interval = RoadAhead.evaluateDispatchIntervalS(
            loadIntervalS: load.recomputeIntervalS,
            lastDurationS: lastEvaluateDurationS)
        var allowedAt = lastEvaluationDispatchAt + interval
        if invalidEvaluationFingerprint
            == ctx.inputFingerprint {
            allowedAt = max(allowedAt,
                            invalidEvaluationBackoffUntil)
        }
        if now < allowedAt {
            if pendingEvaluation != nil,
               pendingEvaluation?.seq != ctx.seq {
                WebDiagnostics.shared.noteMapDrop(
                    consumer: "evaluate",
                    reason: "coalesced")
            }
            pendingEvaluation = ctx
            scheduleEvaluationWakeup(at: allowedAt)
            return
        }
        evaluationWakeup?.cancel()
        evaluationWakeup = nil
        lastEvaluationDispatchAt = now
        evaluationInFlightSeq = ctx.seq
        evaluationQueue.async { [weak self] in
            var trigger = ctx.latch.triggerState
            let started = RoadAhead.continuousNow()
            let evaluation = RoadAhead.evaluateDetailed(
                ways: ctx.ways, userE: ctx.userE,
                userN: ctx.userN, headingDeg: ctx.heading,
                triggerState: &trigger, hot: ctx.hot,
                accuracyM: ctx.acc,
                cacheIncomplete: ctx.cacheIncomplete,
                droppedNearestDistFromCenterM:
                    ctx.droppedNearestDistFromCenterM,
                incompleteRelevanceUnknown:
                    ctx.incompleteRelevanceUnknown,
                strideMaxDeviationM: ctx.strideMaxDeviationM,
                strideDeviationDistFromCenterM:
                    ctx.strideDeviationDistFromCenterM,
                headingAccuracyDeg: ctx.headingAcc)
            let duration = max(
                RoadAhead.continuousNow() - started, 0)
            Task(priority: .utility) { @MainActor [weak self] in
                self?.completeEvaluation(
                    ctx, evaluation: evaluation,
                    updatedTriggerState: trigger,
                    durationS: duration)
            }
        }
    }

    /// 退避到期喚醒 pending 派工：只派仍為最新且
    /// 世代/epoch 相符者；閘門未開由 dispatch 再排。
    private func scheduleEvaluationWakeup(
        at allowedAt: TimeInterval) {
        evaluationWakeup?.cancel()
        let delay = max(allowedAt - now, 0)
        evaluationWakeup = Task(priority: .utility) { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(delay * 1e9))
            guard !Task.isCancelled, let self,
                  self.running,
                  self.evaluationInFlightSeq == nil,
                  let pending = self.pendingEvaluation
            else { return }
            self.evaluationWakeup = nil
            self.pendingEvaluation = nil
            guard pending.generation == self.generation,
                  pending.epoch == self.evaluationEpoch,
                  pending.seq == self.evaluationSeq else {
                WebDiagnostics.shared.noteMapDrop(
                    consumer: "evaluate", reason: "superseded")
                return
            }
            self.dispatchEvaluation(pending)
        }
    }

    /// 背景 evaluate 完成套用（第28項）：先
    /// refreshLoadParams（critical 轉換先清 pending/
    /// epoch，舊投影不借未刷新降載表發布），再取
    /// pending 算 valid。完成決策分 publish（錨點
    /// ≤2s 正常、2–5s 降級發布）/skipStale（>5s
    /// 不發布）/invalid(reason)：只有前兩類以
    /// advanceLatches 推進遲滯鏈並整包注入 pending；
    /// invalid 不注入任何閂。globalGate 丟 pending
    /// ＋force 降級 recompute 不派；localStale 派
    /// pending（保留其自己快照）。valid 含目前
    /// spatial/center/ways 一致性複核。
    private func completeEvaluation(
        _ ctx: EvaluationContext,
        evaluation: RoadAhead.Evaluation,
        updatedTriggerState: RoadAhead.TriggerState,
        durationS: Double) {
        guard evaluationInFlightSeq == ctx.seq else { return }
        evaluationInFlightSeq = nil
        lastEvaluateDurationS = durationS
        refreshLoadParams()
        var pending = pendingEvaluation
        pendingEvaluation = nil
        let pendingValid = pending.map {
            running
                && $0.generation == generation
                && $0.epoch == evaluationEpoch
                && $0.seq > ctx.seq
                && $0.seq == evaluationSeq
        } ?? false
        if pending != nil, !pendingValid {
            WebDiagnostics.shared.noteMapDrop(
                consumer: "evaluate", reason: "superseded")
            pending = nil
        }
        // 錨點有效年齡取 uptime/連續兩鐘較大者：背景
        // 計算期間睡眠，醒來舊投影立即過期不套用。
        let anchorAge = max(
            now - ctx.anchor,
            (netNow - ctx.dispatchContNow)
                + (ctx.dispatchUpNow - ctx.anchor))
        // 目前空間一致性：以目前定位/中心/精度重算
        // 空間閂（不寫回，recompute 才是寫入端）；
        // 目前已空間失效則本筆與 pending 同受影響。
        let spatialCurrentlyValid: Bool = {
            guard let center = queryCenter,
                  let loc = lastLoc else { return false }
            let dist = loc.distance(from: CLLocation(
                latitude: center.latitude,
                longitude: center.longitude))
            return RoadAhead.updateSpatialLatch(
                previous: spatialValidLatched,
                distFromCenterM: dist,
                accuracyM: loc.horizontalAccuracy,
                hot: hotParameters)
        }()
        let globalGate = !running
            || generation != ctx.generation
            || evaluationEpoch != ctx.epoch
            || appliedLoad?.suspended == true
            || currentAuthorizationIssue() != nil
            || failureAt != nil
            || queryCenter == nil
            || netNow - lastSuccessAt
                > RoadAhead.Parameters.cacheTTLS
            || !spatialCurrentlyValid
        // center/ways 一致性：查詢已換中心或新成功
        // 時刻（ways 已換）而本筆快照是舊幾何，
        // pending 可能已是新快照，屬 local stale。
        let localStale = !globalGate
            && (queryCenter.map {
                    $0.latitude != ctx.centerLat
                        || $0.longitude != ctx.centerLon
                } ?? true
                || lastSuccessAt != ctx.lastSuccessAt)
        let decision = RoadAhead.evaluationCompletionDecision(
            globalGate: globalGate, localStale: localStale,
            anchorAgeS: anchorAge)
        switch decision {
        case .publish(let degraded):
            invalidEvaluationFingerprint = nil
            invalidEvaluationBackoffUntil = 0
            let advanced = RoadAhead.advanceLatches(
                previous: ctx.latch,
                updatedTriggerState: updatedTriggerState,
                evaluation: evaluation, accuracyM: ctx.acc,
                headingAccuracyDeg: ctx.headingAcc,
                anchor: ctx.anchor, hot: ctx.hot)
            latch = advanced.latch
            finishEvaluation(
                ctx, evaluation: evaluation,
                advanced: advanced, degraded: degraded)
            if var pending {
                pending.latch = latch
                dispatchEvaluation(pending)
            }
        case .skipStale:
            // 舊投影不發布，但遲滯鏈推進並整包注入
            // pending；無 pending 時主動 emit waiting
            // ＋recompute(force) 取新輸入，不留舊
            // extended 等下游過期。
            WebDiagnostics.shared.noteMapDrop(
                consumer: "evaluate",
                reason: "staleProjection")
            invalidEvaluationFingerprint = nil
            invalidEvaluationBackoffUntil = 0
            let advanced = RoadAhead.advanceLatches(
                previous: ctx.latch,
                updatedTriggerState: updatedTriggerState,
                evaluation: evaluation, accuracyM: ctx.acc,
                headingAccuracyDeg: ctx.headingAcc,
                anchor: ctx.anchor, hot: ctx.hot)
            latch = advanced.latch
            if var pending {
                pending.latch = latch
                dispatchEvaluation(pending)
            } else if running {
                emit(status: "waiting",
                     text: "前方車路：投影資料過期，等待新輸入，維持 6 公尺",
                     accuracy: ctx.acc, heading: ctx.heading,
                     headingAcc: ctx.headingAcc,
                     waitingReason: .querying,
                     suppression: "staleProjection",
                     headingSource: ctx.headingSource)
                recompute(force: true)
            }
        case .invalid(let reason):
            WebDiagnostics.shared.noteMapDrop(
                consumer: "evaluate",
                reason: !running
                    || generation != ctx.generation
                    ? "staleGeneration"
                    : evaluationEpoch != ctx.epoch
                        ? "staleEpoch"
                        : reason == .globalGate
                            ? "globalGate" : "localStale")
            // 同 anchor/input 失效退避：間隔取 duty
            // 退避公式，成功/換查詢/新輸入重置。
            if running, generation == ctx.generation,
               evaluationEpoch == ctx.epoch {
                let load = appliedLoad
                    ?? currentLoadParams()
                invalidEvaluationFingerprint =
                    ctx.inputFingerprint
                invalidEvaluationBackoffUntil = now
                    + RoadAhead.evaluateDispatchIntervalS(
                        loadIntervalS:
                            load.recomputeIntervalS,
                        lastDurationS: durationS)
            }
            switch reason {
            case .globalGate:
                // pending 同受全域閘門影響：丟棄不派，
                // force 降級 recompute 以目前輸入發
                // 正確降級狀態（授權/降載/失敗/waiting）。
                if pending != nil {
                    WebDiagnostics.shared.noteMapDrop(
                        consumer: "evaluate",
                        reason: "globalGate")
                }
                if running { recompute(force: true) }
            case .localStale:
                // pending 保留自己快照（不注入本筆
                // 任何閂）直接派；無 pending 以當下
                // 輸入重算，派工閘門退避把關。
                if let pending {
                    dispatchEvaluation(pending)
                } else if running {
                    recompute(force: true)
                }
            }
        }
    }

    /// evaluate 結果套用與狀態組裝（MainActor 輕量段）：
    /// 只讀快照 ctx 與背景結果，遲滯閂寫回 service
    /// 供下一筆 pending 續接，發布走既有 publish
    /// 節流/錨點不重蓋章。
    private func finishEvaluation(
        _ ctx: EvaluationContext,
        evaluation: RoadAhead.Evaluation,
        advanced: RoadAhead.LatchAdvance,
        degraded: Bool) {
        // 遲滯已由 advanceLatches 整包推進並寫回
        // service latch（completeEvaluation）；本函式
        // 只組 State。degraded=錨點 2–5s 降級發布。
        let p = RoadAhead.Parameters.self
        let segs = evaluation.segments
        let nearest = evaluation.nearest
        let onRoad = evaluation.onRoad
        let nearestInfo = evaluation.nearestInfo
        let onRoadInfo = evaluation.onRoadInfo
        let sideHint = evaluation.sideHint
        let precise = advanced.precise
        let hasRoad = advanced.hasRoad
        // hold 期間 extended 為真只維持 10m 縮放；多邊形
        // 與最近邊仍須當下有路才給，不拿舊路冒充即時。
        let extended = advanced.extended
        var s = RoadAhead.State()
        // 不精確一律 poorGPS（含沒查到路）：主畫面靠此
        // 狀態顯示降級膠囊，不可被 noRoad 吞掉假裝正常。
        // onRoad 已含深入/退出遲滯，不再被 hasRoad 閂
        // 二次把關造成閃爍（nearest 恆0 時 hasRoad 必真）。
        s.onRoad = onRoad
        s.sideRoad = sideHint != nil && !s.onRoad
        // 兩級 incomplete：只有 Relevant（丟棄幾何
        // 可能交決策區）且無正證據（前方/在路/側邊
        // 皆無）才擋 noRoad 降 waiting 縮回 6m；
        // Far 只 diag 不影響 status。有正證據維持
        // ok/onRoad/sideRoad，文案加「·地圖不完整」。
        let incompleteNoRoad = evaluation.incompleteRelevant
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
        s.accuracyM = ctx.acc
        s.headingDeg = ctx.heading
        s.headingAccuracyDeg = ctx.headingAcc
        // 結構化診斷（第29項）：rawNearest 不被精確/
        // 車路閂吞、抑制原因明示、cache/heading 來源/
        // trigger miss 一併帶出供 map log 與 export。
        s.rawNearestRoadM = nearest
        s.precise = precise
        s.suppressionReason =
            incompleteNoRoad ? "incomplete"
            : (s.nearestRoadM != nil
                || (precise && s.onRoad)) ? "none"
            : !precise ? "imprecise"
            : s.sideRoad ? "sideOnly"
            : extended ? "holdAbsent" : "roadLatch"
        s.headingSource = ctx.headingSource
        s.triggerDiag = evaluation.triggerDiag
        // 診斷欄用快照值（第28項）：套用當下 query
        // 狀態可能已進下一輪，不混入本筆投影。
        s.cacheAgeS = ctx.cacheAgeS
        s.cacheWays = ctx.cacheWays
        s.cacheIncomplete = ctx.cacheIncomplete
            || evaluation.incompleteFar
            || evaluation.incompleteRelevant
        s.incompleteFar = evaluation.incompleteFar
        s.incompleteRelevant = evaluation.incompleteRelevant
        s.queryPhase = ctx.queryPhase
        s.queryHost = ctx.queryHost
        s.queryDetail = ctx.queryDetail
        s.updatedUptime = ctx.anchor
        if degraded {
            // 錨點 2–5s 只降級發布：無 polygon、無
            // 整數/區間距離、waiting 降級文案、錨點
            // 不洗新鮮度（updatedUptime 維持舊錨點，
            // 下游 freshness 自錨點起算照常到期）。
            s.status = "waiting"
            s.waitingReason =
                RoadAhead.WaitingReason.querying.rawValue
            s.onRoad = false; s.sideRoad = false
            s.displayRangeM =
                RoadAhead.Parameters.visionRangeM
            s.segments = []
            s.nearestRoadM = nil
            s.displayNearestM = nil
            s.uncertaintyM = nil
            s.intervalLoM = nil; s.intervalHiM = nil
            s.distanceKind = hasRoad || onRoad
                || sideHint != nil ? "unknown" : "none"
            s.suppressionReason = "staleProjection"
            s.statusText = hasRoad || onRoad
                ? "前方車路：投影資料較舊，附近可能有車路，無法定距，維持 6 公尺"
                : sideHint != nil
                    ? "前方車路：投影資料較舊，側方可能有車路邊緣，僅供參考，維持 6 公尺"
                    : "前方車路：投影資料較舊，未提示不代表無路口，維持 6 公尺"
            publish(s)
            return
        }
        // 降級原因分流標籤：不精確（poorGPS）依定位/
        // 朝向/磁北分流；precise 但在遲滯帶內（誤差
        // 超進入門檻）同樣前置標籤，降級不可見修復。
        let reasonTag = RoadAhead.degradedReasonLabel(
            accuracyM: ctx.acc, headingAccuracyDeg: ctx.headingAcc,
            headingMagnetic: ctx.headingMagneticUsed) + "·"
        let inHysteresisBand = precise
            && (ctx.acc > p.gpsExtendMaxAccuracyM
                || (ctx.headingAcc ?? .infinity)
                    > p.headingExtendMaxAccuracyDeg)
        if hasRoad {
            // 文案數字平滑值已由 advanceLatches
            // 同源算出（只影響顯示數字，真值
            // nearest/nearestRoadM/閂全用未平滑值）。
            let shownNearest = advanced.shownNearestM
            // 結構化顯示語意與文案同源（distanceDisplay
            // 單一判定 kind/區間/不確定度）：PiP/DTO
            // 消費 State 欄位，不解析 statusText。
            // nearest 缺失（hold 無當下路）不給距離
            // 宣稱：kind=none、顯示欄清空，文案維持
            // 未提示語意不假報腳邊。
            if nearest == nil, !s.onRoad {
                s.statusText = (precise && !inHysteresisBand)
                    ? "前方車路：未提示不代表無路口"
                    : reasonTag
                        + "前方車路：未提示不代表無路口"
            } else {
                let display = RoadAhead.distanceDisplay(
                    nearestM: nearest ?? 0, accuracyM: ctx.acc,
                    headingAccuracyDeg: ctx.headingAcc,
                    precise: precise, onRoad: s.onRoad,
                    angleDeg: nearestInfo?.angleDeg ?? 90,
                    widthM: nearestInfo?.widthM,
                    widthErrorCoeff:
                        nearestInfo?.widthErrorCoeff ?? 0,
                    headingMagnetic: ctx.headingMagneticUsed,
                    roadExitM: ctx.hot.roadExitM,
                    displayNearestM: shownNearest)
                s.statusText = display.text
                s.displayNearestM = display.displayNearestM
                s.uncertaintyM = display.uncertaintyM
                s.distanceKind = display.kind
                s.intervalLoM = display.intervalLoM
                s.intervalHiM = display.intervalHiM
            }
            // 側邊結構化方向（與前方距離並存，消費端
            // 組合後綴不互斥吞距離）；onRoad 時不帶。
            if let sideHint, !s.onRoad {
                s.sideDirection = sideHint.direction
                s.sideShallow = sideHint.shallow
            }
            // 前方入路距離之外，側緣迫近另行附加（不報
            // 距離）；路緣已在腳邊（nearest<1）不重複。
            if let sideHint, !s.onRoad,
               (nearest ?? 0) >= 1 {
                s.statusText += RoadAhead.sideRoadText(
                    sideHint, accuracyM: ctx.acc,
                    headingAccuracyDeg: ctx.headingAcc,
                    precise: precise,
                    headingMagnetic: ctx.headingMagneticUsed,
                    appendix: true)
            }
        } else if let sideHint {
            // 路只到側邊：弱提示文案區分側邊/前方，
            // 不進 nearest、不擴大雷達顯示、不假報距離。
            // 結構化 kind=sideOnly＋方向，消費端不猜字串。
            s.distanceKind = "sideOnly"
            s.sideDirection = sideHint.direction
            s.sideShallow = sideHint.shallow
            s.statusText = RoadAhead.sideRoadText(
                sideHint, accuracyM: ctx.acc,
                headingAccuracyDeg: ctx.headingAcc,
                precise: precise,
                headingMagnetic: ctx.headingMagneticUsed)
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
        // 有正證據＋Relevant：狀態照常，文案短後綴
        // 明示地圖不完整（無正證據已走 incomplete
        // waiting 文案，不重複加）。
        if evaluation.incompleteRelevant,
           hasRoad || s.onRoad || s.sideRoad,
           !s.statusText.contains("地圖不完整") {
            s.statusText += "·地圖不完整"
        }
        publish(s)
    }

    /// waiting 原因分類（文案/DTO 同源）：以目前排程
    /// 有效間隔算下次可查時間，區分查詢中/退避中
    /// retryIn/定位精度不足/降載間隔。load 用已套用
    /// 快照（recompute/complete 已先 refresh），與
    /// maybeQuery 同一 load snapshot；retryIn 取
    /// 間隔/way-only notBefore/候選確認/endpoint
    /// 解封/退避最大者，不低報等待。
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
            moveCandidateAgeS: moveCandidateFirstFixAt
                .map { max(lastLocContAt - $0, 0) } ?? 0,
            moveCandidateNewFix: moveCandidateFirstFixAt != nil,
            spatialValid: spatialValidLatched,
            spatialInvalidAgeS: spatialInvalidSince
                .map { max(lastLocContAt - $0, 0) } ?? 0,
            hot: hotParameters)
        let candidateConfirmInS = moveCandidateFirstFixAt
            .map {
                $0 + RoadAhead.Parameters.moveConfirmS
                    - lastLocContAt
            } ?? 0
        let nextQueryInS = RoadAhead.waitingNextQueryInS(
            intervalInS: lastAttemptAt
                + schedule.effectiveIntervalS - netNow,
            wayOnlyInS: pendingWayOnlyIntent
                ? wayOnlyNotBefore - netNow : 0,
            candidateConfirmInS: candidateConfirmInS,
            endpointBlockedInS:
                (endpointBlockedUntil.min() ?? 0) - netNow,
            backoffInS: backoffUntil - netNow)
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
    /// suppression/headingSource 為第29項診斷欄：
    /// 未明示時依 status/waitingReason 與羅盤磁北
    /// 旗標推定（course 來源呼叫端須明示）。
    private func emit(status: String, text: String,
                      accuracy: Double? = nil,
                      heading: Double? = nil,
                      headingAcc: Double? = nil,
                      anchor: TimeInterval? = nil,
                      waitingReason: RoadAhead.WaitingReason? = nil,
                      retryInS: Int? = nil,
                      suppression: String? = nil,
                      headingSource: String? = nil) {
        var s = RoadAhead.State()
        s.status = status; s.statusText = text
        s.accuracyM = accuracy
        s.headingDeg = heading
        s.headingAccuracyDeg = headingAcc
        s.waitingReason = waitingReason?.rawValue
        s.retryInS = retryInS
        s.precise = latch.precise
        s.suppressionReason = suppression ?? {
            switch status {
            case "off": return "off"
            case "headingUnknown": return "headingUnknown"
            case "waiting":
                return waitingReason == .loadShed
                    ? "loadShed"
                    : waitingReason == .locating
                        ? "noLocation" : "waiting"
            default: return "failure"
            }
        }()
        s.headingSource = headingSource
            ?? (heading == nil ? "none"
                : headingMagnetic ? "magnetic" : "true")
        fillDiag(&s)
        s.updatedUptime = anchor ?? now
        publish(s, force: true)
    }
    /// 上失敗閂並立即縮回 6m；解閂條件見 recompute。
    /// 路段側遲滯重置：車路閂/hold/綁定路段/角度狀態/
    /// hold 錨點下限全清。換幾何時用（精度/course 為
    /// 輸入側，不在此清）。
    private func resetRoadLatch(
        clearAngleModes: Bool = false) {
        // 第28項：任一遲滯重置（降級早退/換幾何/hot/
        // start/stop）即作廢在途與 pending evaluate，
        // 背景算完的舊投影不得在降級後復活延伸。
        evaluationEpoch += 1
        pendingEvaluation = nil
        evaluationWakeup?.cancel()
        evaluationWakeup = nil
        invalidEvaluationFingerprint = nil
        invalidEvaluationBackoffUntil = 0
        // 路段側整包重置（precise 為輸入側不在此清，
        // resetHysteresisState 另清）。
        latch.hasRoad = false
        latch.extendedSince = nil; latch.absentSince = nil
        latch.latchedRoadID = nil
        latch.displayNearestM = nil
        latch.displayNearestRoadID = nil
        latch.displayNearestAnchor = -1e9
        latch.triggerState.resetTriggerLatches()
        if clearAngleModes {
            latch.triggerState.angleModes = [:]
        }
        latch.displayAnchorFloor = -1e9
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
        latch.precise = false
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
        // generation 把關：hot/授權/stop 世代切換後
        // 的舊 pending 不補送冒充目前狀態。
        guard pendingStateGeneration == generation else {
            WebDiagnostics.shared.noteMapDrop(
                consumer: "publish",
                reason: "pendingStaleGeneration")
            return
        }
        // 補送保留原錨點不蓋新章：pending 的新鮮度自
        // 原輸入起算。已逾統一窗的 pending 直接丟棄，
        // 緊接的 recompute 會發正確的降級狀態，不把
        // 過期道路投影補送出去冒充即時。
        guard pendingState != state,
              now - pendingState.updatedUptime
                  <= RoadAhead.Parameters.freshnessWindowS
        else {
            // 補送丟棄（第29項）：過期/與現值相同
            // 分開計數，不再靜默 return。
            WebDiagnostics.shared.noteMapDrop(
                consumer: "publish",
                reason: pendingState == state
                    ? "flushDuplicate" : "flushStale")
            return
        }
        lastEmitAt = now
        state = pendingState; onState?(pendingState)
    }
    private func publish(_ s0: RoadAhead.State, force: Bool = false) {
        // 降載 label 進文案與 log：砍 GPS 精度/降頻後
        // 精確門檻過不了時，看得出是降載所致，不默默
        // 關閉道路層。note 空（nominal）不加文案，
        // loadLabel 欄一律帶 label 供 log 對照（第29項
        // 拆欄，不再拼進 query 字串）。
        var s = s0
        // 授權問題注入（第21項）：以共用中心現值
        // 為準（單一路徑，不以 manager 是否建立
        // 雙重阻擋），降載文案期間亦帶引導欄位；
        // off 不帶。
        authorizationIssue = currentAuthorizationIssue()
        s.authorizationIssue = s.status == "off"
            ? nil : authorizationIssue?.rawValue
        let load = appliedLoad ?? currentLoadParams()
        if !load.note.isEmpty,
           !s.statusText.hasSuffix(load.note) {
            s.statusText += load.note
        }
        s.loadLabel = load.label
        // 同錨點同內容重算（計時器拿舊輸入 recompute）
        // 不重發、不續命；pending 中間態已被本筆取代。
        if s == state {
            if pendingState != nil {
                WebDiagnostics.shared.noteMapDrop(
                    consumer: "publish",
                    reason: "pendingSuperseded")
            }
            pendingState = nil
            WebDiagnostics.shared.noteMapDrop(
                consumer: "publish", reason: "dedup")
            return
        }
        // 節流發布（朝向更新頻繁），狀態變化即時
        if !force, now - lastEmitAt < 0.2,
           s.displayRangeM == state.displayRangeM,
           s.status == state.status {
            // 節流不吞最後一筆：存 pending（含原錨點），
            // 計時器補送時保留原時間戳；覆蓋舊 pending
            // 的中間態丟棄計數（第29項）。
            if pendingState != nil {
                WebDiagnostics.shared.noteMapDrop(
                    consumer: "publish",
                    reason: "pendingOverwritten")
            }
            pendingState = s
            pendingStateGeneration = generation
            return
        }
        pendingState = nil
        lastEmitAt = now
        // 不重蓋章：updatedUptime 是輸入錨點，發布時刻
        // 只記 lastEmitAt 做節流，不進新鮮度計算。
        state = s
        onState?(s)
    }
}
