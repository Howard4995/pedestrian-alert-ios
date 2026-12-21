#!/usr/bin/env python3
"""前方車路幾何合成測試（鏡像 RoadAhead.evaluate / accept /
widthEstimate 與 RoadAheadService 過期/重查邏輯）。

鏡像設計（Swift 需同步，否則本檔只是規格）：
1. 前方入路距離：走廊中心線（lat=0）與路面多邊形交集的
   入路距離 nearest = max(0, 交集區間近端 fwd)，回報至退出
   門檻10.5m，文案「前方入路約X」不稱最近邊（側緣迫近另
   以側邊弱提示附加，不假報距離）。交集全域合併（同 way
   相鄰段、跨 way、area＋中心線同路皆合併，節點切段不
   誤判），只計 fwd≥0 長度、區間 hi>1e-9 才算（身後止於
   腳邊 hi=0 不觸發），合併前方長進≥0.5m/退<0.25m 遲滯
   綁貢獻路段且嚴格跨中心線兩側才觸發；只擦角落/邊恰壓
   中心線不進前方判定。路只到側邊（平行路緣 lat0.2 進
   走廊±0.9、T字出口止於側邊）給側邊弱提示：走廊前方
   矩形交集面積進≥0.25m²/退<0.05m、侵入≥0.1m、近端
   fwd 進≤9.5/退≤10.5，文案分左右側前方、不報距離、
   不延伸雷達；夾角<15°淺角降級「可能…接近平行」，
   且淺角側路（fwd=0 平面整段在中心線一側、原點在路面
   外）不進前方判定（人行道偏航9-10°平行路投影跨線
   不誤報前方入路）。onRoad 深度遲滯：signed depth
   （內正外負、扣洞）深入>0.3m 才進、出邊緣外（<0）才
   退，淺入只 nearest=0 貼邊文案不宣稱在車道，文案依
   GPS acc 分級。顯示多邊形不裁到走廊（只算距離/觸發）。
2. 寬度：width:carriageway/width 實測（單位解析含全形/
   範圍單位繼承、1.8–60m 且參考寬 0.25–5 倍相對檢查，
   不再 clamp 25 低估寬路）> est_width 推估（參考寬
   0.5–2 倍，有 lanes 時不得窄於 lanes/預設候選）>
   max(lanes×法規車道寬, 等級預設) > 等級預設；無效標籤
   往下 fallback，lanes 另受等級上限。單一車道面
   （dual_carriageway/divided/圓環，或 oneway+車道數
   證據；oneway 本身不減半）：trunk/primary/secondary/
   tertiary 雙向預設取半、下限 4.5（_link 與巷道不減）。
   來源（width/est_width/lanes/default）全程保留供 log/文案。
   等級預設
   為原預設與法規下限推估取最大值：trunk13/primary12/
   secondary10/tertiary7/unclassified5.6/service5.6/
   residential4.5/living_street4，_link 取所屬等級半寬下限4.5。
   法規車道寬：trunk3.25、primary/secondary/tertiary3.0、其餘2.8。
3. 分類：service / living_street / road 納入車路；停車場排除
   （service=parking_aisle 或 amenity=parking）。台灣組放寬：
   cycleway/path+motorcycle=designated（機慢車道）、
   track/pedestrian+motor_vehicle=yes 亦納入（無明確機車證據
   仍排除）；layer -1/0/1、level 0/1、covered=arcade（騎樓）
   單獨出現不排除，bridge/tunnel 等強證據仍排除。
   注意 Overpass 查詢 regex 也要同步（多 token/連字號變體）。
4. 快取（統一 TTL 60s）：顯示可用期限與靜止重查期限同一個
   cacheTTLS，age≤60s 可用、>60 過期（不畫、縮回 6m）且
   立刻可重查，不再有 60–120s 死區。失敗不寫快取（不更新
   成功時間/查詢中心/幾何，只記 attempt 節流＋backoff），
   退避結束或 TTL 到期由 1s 計時器主動重試，不靠定位回呼
   （定位年齡>15s 不拿舊座標查，不吃最小間隔預算擋新
   定位）。空間過期：離查詢中心>20m（查詢半徑30−顯示
   10）前方已超出查詢覆蓋，舊幾何判 waiting 不判假
   noRoad；空間遲滯失效後回≤18m 才恢復，waiting 不清
   precise 閂。移動觸發/最小間隔見第10點、GPS 精度
   ≤查詢門檻、backoff 未到期不查。waiting 文案依原因
   分流（查詢中/退避retryIn/精度不足/降載），DTO 帶
   waitingReason/retryInS。
5. area:highway 多邊形與中心線都評估，nearest 取最近邊最小
   者；area 命中不全域 return（遠處 area 不得藏近處巷道）。
   同路雙表示關聯去重：中心線段落入 area（扣洞）比例
   ≥0.8 只採 area；≥0.5 且同 highway 等級、與 area 主軸
   對齊 ≤35° 亦同路；長段比例 ≥0.25 且同等級/對齊/段
   最近原點落在 area 內（本地覆蓋）亦只採 area，推估寬
   不得壓真實 area 搶 nearest/onRoad/段額度/來源標示。
   area 在遠處另一截不抑制近處中心線。nearest 貢獻者
   widthSource/widthM/way 與 onRoad 來源 way 由
   evaluate 同源回傳（nearest_info/on_road_info），
   recompute 不以顯示段反推歸屬。
6. 顯示段封頂 24：先全掃收集全部候選（area＋中心線），
   同形重複段去重（量化 0.1m 旋轉/反向不變鍵，同距
   area 優先）後依 (最近邊距離, 段自身到原點距離,
   min fwd) 排序取最近 24 段；不可按 Overpass 順序
   先到先截，同距最近段不被同距遠段擠掉。中心線段
   miter 接頭（共用頂點偏移、封頂 2.5×半寬，短段
   自交退 butt），彎道外側無 butt-cap 楔形缺口；
   合格/已在路面 way 的鄰段在顯示裁剪內一併畫
   （同 nearest、area 覆蓋者抑制、弱提示 way 不
   擴展），不再只有跨走廊段路面缺塊（第32項前半）。
7. 平行/淺角（夾角<35°）不再一律抑制：路面多邊形切入前方
   走廊 ±0.9m 就入候選（已在車道 near=0、前方同向車道、
   Y 型匯入、淺角穿越），最近邊/觸發再由中心線交集判定
   （第1點，只擦走廊側邊不進前方判定、改側邊弱提示）。35–55° 斜交放寬入廊：
   不須完整橫跨走廊，與走廊 lat 重疊≥0.9m（半個走廊寬、
   至少觸及中線）即入候選。35°/55° 邊界帶角度遲滯（每路段
   狀態跨輪保留）：淺角已觸發升至40°才解除、橫切已觸發
   退至50°才解除、斜交重疊退至0.45m才解除，朝向抖動
   跨硬邊界不閃爍。Swift 狀態鍵=OSM id+段序+端點指紋，
   鏡像以 (way序, 段序) 代替；未傳 angle_state=每輪全新。
8. 精度/車路門檻遲滯與距離分級：精度進入 GPS≤5m/朝向
   ≤15°、退出 6.5m/20°；車路進入前方入路≤9.5m、退出
   >10.5m，消失後顯示延伸 hold 3s 才縮回（hold 內回
   ≤10.5m 直接恢復，evaluate 回報至 10.5m 不截斷）。
   距離文案禁止 0.1m 假精確：不確定度
   hypot(GPS誤差, 距離×sin(朝向誤差), 路寬×來源係數/2)
   /sin(入路邊夾角)（evaluate 回傳夾角/寬度來源係數），
   精確且≤1.5m 才報整數，其餘報區間（hi 夾10.5m、
   lo=0 明示可能在腳邊），>6m/朝向誤差未知無法定距。
   降級原因（定位/朝向/磁北未校正）標籤放文案最前，
   precise 遲滯帶內/不確定度大同樣標籤＋膠囊降級色；
   不精確（含沒查到路）狀態 poorGPS，主畫面膠囊在
   rangeM=6 時仍可見（bridge.js roadStatusVisible），
   bridge 不補 nearest<1.5 的最近邊距離。
9. 已在車道判定（onRoad）：原點在路面多邊形內部（邊界
   上不算）才 true，獨立於角度/走廊過濾（平行沿路走亦
   然）。nearest=0 混同在車道內與路緣貼腳兩狀態，靠
   onRoad＋文案區分；精確時 status=onRoad，
   誤差大時 status 維持 poorGPS、文案只說「可能已在」。
10. 顯示多邊形真裁剪（Sutherland–Hodgman）：上游裁到
   lat ±10、fwd [-0.5, 10]（RoadAhead.clipDisplay，area
   先裁剪再抽稀 ≤8 點）；2D/PiP 再裁到 lat ±3.8、fwd
   [-0.5, rangeM]（bridge.js clipRoadPoly / PiPController
   clipRoadPoly 同範圍同算法）。禁止逐點 clamp：長斜段
   界外遠角被拉回界邊會畫成貼腳邊大三角形或退化成線。
20. area 多邊形：抽稀保最近邊（保護入路邊端點，
   Visvalingam 逐點移除、弦不自交、入點不漂移，不再
   均勻 stride 切凸出最近邊）；凹多邊形 JS 3D 耳切
   三角化（triangulatePolygon）不再 fan 溢出凹口；
   平行側路/身後路面不觸發（中心線嚴格跨越＋交集
   hi>0，斜交細長套走廊重疊≥0.9m 主軸過濾，淺角
   同向車道/Y 型匯入依第7項放行）；退化環（自交/
   共線/NaN）只隔離該 way，JS 驗證逐段過濾畸形段
   （sanitizeRoadSegments）不殺整層。
10. Overpass 降頻/限流/熔斷/備援/網路組：最小間隔12s
   （≤5次/分）、移動觸發15m 且位移須超過 GPS 誤差半徑
   （上限18m<空間有效20m），靜止抖動不狂查。自建
   ephemeral session＋delegate：總期限15s、串流上限
   2MiB 超限 abort、重導向只准同 host https 307/308、
   無 cookie/快取。Retry-After 收 delta-seconds 與
   HTTP-date，原值保留為 per-endpoint deadline（只夾
   30天），不夾300s 打回原站；全域退避另夾300s。
   失敗指數退避10→20→40…＋0–25%抖動，連敗≥3熔斷
   至少60s、退避後單次探測、成功閉合；429 下限60s。
   失敗分類：離線（NSURLError -1009/-1005/-1018/
   -1019/-1020）不輪替不累積熔斷、路徑恢復探測；
   其餘（含站別4xx/3xx/200內容不可用）輪替，退避
   全域先行不繞限流。osm3s.timestamp_osm_base 超過
   24h 視失敗不黏站、未知不黏備援、備援每15分鐘回
   主站探測。關閉開關不立即重置退避/熔斷（防繞），
   但距上次嘗試>1h（連續時鐘含睡眠）衰減重置 streak
   並回主站，per-endpoint deadline 不衰減。UA 版號
   隨殼 CFBundleShortVersionString。
OSM 過濾矩陣（第19項＋台灣組）：正規化（key/列舉值大小寫、
   空白、連字號）後判定；access 階層 access<vehicle<
   motor_vehicle<motorcycle 最特定者決定有效機車權限，
   方向標籤逐向、任一向一般可走才收，受限值含
   destination/delivery/customers/permit 等（access=
   destination 有效值即 destination，一併排除，推翻舊
   「access=destination 收」）；unknown=無資訊不覆蓋其他
   標籤。條件標籤逐向判定、同階層 conditional 生效
   （condRank>=無條件階層），基本時段（星期/時間/跨夜）
   以本機時間評估、不全天殺；與機車無關條件（weight/
   height 等尺寸、hgv/bus/maxweight 等階層外 conditional）
   不排除；無法解析的條件降級保留（限制型不殺、許可型
   不救援），舊式 hour_on 等同降級。bridge/tunnel/indoor/
   location/motorroad/expressway 強證據仍排除；單
   layer -1/0/1（橋下地面/短橋）、level 0/1（地面層）、
   covered=arcade（騎樓）不排除，layer 絕對值≥2、level
   其他值、covered 其他值仍排除。cycleway/path 須
   motorcycle=designated、track/pedestrian 須
   motor_vehicle=yes、road 直接納入。relation 只收
   multipolygon 路面（outer 拼接、inner 洞保留扣洞）；
   父 relation 限制只認 multipolygon 的 outer/空 role
   成員繼承（route/bridge/restriction 等不繼承，成員
   以自身標籤判定，轉彎限制不刪路）。QL 父 relation
   收緊 type=multipolygon，成員 way 另查 tags+geom
   補 out geom 成員無 tags；完整查詢被父 relation
   膨脹打死（200不可用/400/408/504）同週期改查
   way-only 降級＋300s 冷卻，429/離線不降級。parse
   去重合併優先幾何版，way/relation 分開額度先依
   距離排序再截斷，截到可用幾何標 incomplete，
   查無路降 waiting 不假判 noRoad。regex 不分大小寫、
   容忍多 token（;分隔）與連字號/空白變體
   （trunk-link、living street 等），條件型 highway
   以 access 證據過濾查詢避免灌爆。
"""
import math, pathlib, re, unittest
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime

CORRIDOR_HALF = 0.9
# 中心線接頭 miter 長度上限（×半寬，鏡像
# RoadAhead.Parameters.miterLimitRatio）：銳角封頂
# 切平外角，相鄰段仍共用接頭邊無缺口。
MITER_LIMIT_RATIO = 2.5
CENTERLINE_MIN_OVERLAP_M = 0.5
# 中心線交集遲滯進0.5/退0.25綁路段；交集長只計
# fwd>=0、hi>1e-9。onRoad 深入>0.3進、出邊緣外退。
# 側邊弱提示：路緣進走廊±0.9且在前方至少提示，
# 不報距離；淺角<15°文案降級。
CENTERLINE_EXIT_OVERLAP_M = 0.25
ON_ROAD_ENTER_DEPTH_M = 0.3
SIDE_HINT_MIN_AREA_M2 = 0.25
SIDE_HINT_EXIT_AREA_M2 = 0.05
SIDE_HINT_MIN_PENETRATION_M = 0.1
SIDE_HINT_SHALLOW_DEG = 15.0
ROAD_ENTER_M = 9.5
ROAD_EXIT_M = 10.5
ROAD_HOLD_S = 3.0
CACHE_TTL_S = 300.0
QUERY_RADIUS_M = 30.0
DISPLAY_ROAD_M = 10.0
# 空間有效半徑（鏡像 HotParameters.cacheValidRadiusM）：
# 半徑−顯示=20；判定時再扣 corner excess＋GPS 項
# （spatial_gps_term_m），判定半徑≈19.46。
CACHE_VALID_RADIUS_M = QUERY_RADIUS_M - DISPLAY_ROAD_M
QUERY_MIN_INTERVAL_S = 12.0
QUERY_MIN_INTERVAL_FLOOR_S = 8.0
QUERY_LATENCY_BUDGET_S = 3.0
PREFETCH_LEAD_S = 6.0
PREFETCH_MAX_SHIFT_M = 10.0
PREFETCH_MIN_SPEED_MPS = 1.0
QUERY_LOC_MAX_AGE_S = 15.0
STATIONARY_SPEED_MAX_MPS = 0.5
MOVING_SPEED_MIN_MPS = 0.7
MOVING_SPEED_LOWER_BOUND_MPS = 0.35
STATIONARY_MOVE_TRIGGER_M = 25.0
MOVE_CONFIRM_S = 3.0
STATIONARY_QUERY_MIN_INTERVAL_S = 30.0
CACHE_VALID_ENTER_RADIUS_M = 18.0
QUERY_MOVE_TRIGGER_M = 15.0
QUERY_MOVE_TRIGGER_MAX_M = 18.0
BACKOFF_BASE_S = 10.0
BACKOFF_MAX_S = 300.0
RETRY_AFTER_MAX_S = 300.0
RETRY_AFTER_ENDPOINT_MAX_S = 30.0 * 86400.0
CIRCUIT_OPEN_STREAK = 3
CIRCUIT_OPEN_MIN_S = 60.0
REQUEST_TIMEOUT_S = 8.0
TOTAL_DEADLINE_S = 15.0
MAX_REDIRECTS = 3
MAX_RESPONSE_BYTES = 2_097_152
MAX_DATA_AGE_S = 24.0 * 3600.0
DATA_FUTURE_SKEW_S = 3600.0
PRIMARY_PROBE_INTERVAL_S = 900.0
STREAK_DECAY_S = 3600.0
OFFLINE_RETRY_S = 30.0
OFFLINE_URL_ERROR_CODES = {-1009, -1005, -1018, -1019, -1020}
ENDPOINTS = ["https://overpass-api.de/api/interpreter",
             "https://z.overpass-api.de/api/interpreter",
             "https://lz4.overpass-api.de/api/interpreter",
             "https://overpass.private.coffee/api/interpreter",
             "https://ovp.dresel.systems/api-as/interpreter"]
GPS_QUERY_MAX_ACCURACY_M = 20.0
GPS_FIX_MAX_AGE_S = 5.0
GPS_ENTER_ACCURACY_M = 5.0
GPS_EXIT_ACCURACY_M = 6.5
HEADING_ENTER_ACCURACY_DEG = 15.0
HEADING_EXIT_ACCURACY_DEG = 20.0
DISTANCE_INTEGER_MAX_UNCERTAINTY_M = 1.5
DISTANCE_MAX_UNCERTAINTY_M = 6.0
DISTANCE_MIN_ANGLE_DEG = 10.0
# course 組（鏡像 RoadAhead.courseStep/watermarkStep）：
# 進下界1.0且相對品質 courseAcc≤25 且（羅盤缺失或
# ≤羅盤+5）、退上界<0.8或羅盤改善（>羅盤+10且>15）、
# 退出容忍2筆/2s；水位未來容忍1s。
COURSE_ENTER_SPEED_MPS = 1.0
COURSE_EXIT_SPEED_MPS = 0.8
COURSE_ENTER_SUSTAIN_S = 1.0
COURSE_MAX_SPEED_ACCURACY_MPS = 0.8
COURSE_ENTER_MAX_ACCURACY_DEG = 25.0
COURSE_MAX_ACCURACY_DEG = 45.0
COURSE_EXIT_TOLERANCE_SAMPLES = 2
COURSE_EXIT_TOLERANCE_S = 2.0
SAMPLE_FUTURE_SKEW_S = 1.0
LOC_EXPIRY_S = 5.0
# 路寬來源誤差係數/縮短註記（鏡像 WidthSource）：
# 近緣誤差=寬×係數/2 再除 sin(入路邊夾角)；
# display-only 啟發值，非校準量測。
WIDTH_ERROR_COEFF = {"width:carriageway": 0.05, "width": 0.05,
                     "est_width": 0.20, "lanes": 0.25,
                     "default": 0.35, "area": 0.0}
WIDTH_SOURCE_NOTE = {"width:carriageway": "（寬依地圖）",
                     "width": "（寬依地圖）",
                     "est_width": "（寬推估）",
                     "lanes": "（寬依車道推估）",
                     "default": "（寬依等級推估）",
                     "area": "（路面範圍）"}

CAR_HIGHWAYS = {
    "trunk", "trunk_link", "primary",
    "primary_link", "secondary", "secondary_link", "tertiary",
    "tertiary_link", "unclassified", "residential",
    "service", "living_street", "road",
}
# 條件型車路：須有明確機車證據才納入（台灣機慢車道等）
CONDITIONAL_HIGHWAYS = {"cycleway", "path", "track", "pedestrian"}
# QL regex（鏡像 RoadAheadService.maybeQuery 的 roadRe 等）：
# 多 token（;分隔任一 token 命中即查，accept 再把關全 token）、
# 連字號/空白變體（trunk-link、living street）、不分大小寫。
QL_ROAD_RE = (r"(^|;) *(trunk[ _-]+link|trunk|primary[ _-]+link|"
              r"primary|secondary[ _-]+link|secondary|"
              r"tertiary[ _-]+link|tertiary|unclassified|"
              r"residential|living[ _-]+street|service|road) *(;|$)")
QL_SLOW_RE = r"(^|;) *(cycleway|path) *(;|$)"
QL_TRACK_PED_RE = r"(^|;) *(track|pedestrian) *(;|$)"
QL_DESIGNATED_RE = r"(^|;) *designated *(;|$)"
QL_YES_RE = r"(^|;) *yes *(;|$)"

def to_user(e, n, heading):
    h = math.radians(heading)
    return (e*math.cos(h)-n*math.sin(h), e*math.sin(h)+n*math.cos(h))

def poly_bbox(poly):
    """包圍盒 (min_lat, max_lat, min_fwd, max_fwd)
    （鏡像 PolyBBox）：record 建構算一次共用。"""
    if not poly:
        return (math.inf, -math.inf, math.inf, -math.inf)
    return (min(p[0] for p in poly), max(p[0] for p in poly),
            min(p[1] for p in poly), max(p[1] for p in poly))

def bbox_intersects(box, lat_lo, lat_hi, fwd_lo, fwd_hi):
    return (box[1] >= lat_lo and box[0] <= lat_hi
            and box[3] >= fwd_lo and box[2] <= fwd_hi)

def bbox_contains_origin(box):
    return box[0] <= 0 <= box[1] and box[2] <= 0 <= box[3]

def bbox_origin_distance(box):
    return math.hypot(max(box[0], -box[1], 0),
                      max(box[2], -box[3], 0))

def bbox_intersects_relevant(box):
    """相關盒 display∪走廊∪原點（鏡像
    intersectsRelevantBox）：不交者空間 cull。"""
    return bbox_contains_origin(box) or bbox_intersects(
        box, -DISPLAY_LAT_M, DISPLAY_LAT_M,
        DISPLAY_FWD_MIN_M, max(DISPLAY_ROAD_M, ROAD_EXIT_M))

def bbox_intersects_decision(box, accuracy_m=0.0,
                             heading_accuracy_deg=0.0):
    """決策區（鏡像 intersectsDecisionZone）：走廊
    矩形以朝向誤差 θ 旋轉包圍盒 lat 半寬
    0.9cosθ+exit·sinθ、fwd[-0.9sinθ,
    exit·cosθ+0.9sinθ] 再以 GPS acc 擴張，或原點
    acc 圓。heading 未知（None/非有限）保守用
    半徑 exit+acc 圓盤，不假 Far。"""
    acc = max(accuracy_m, 0.0) \
        if math.isfinite(accuracy_m) else 0.0
    if heading_accuracy_deg is None or \
            not math.isfinite(heading_accuracy_deg):
        return bbox_origin_distance(box) <= \
            ROAD_EXIT_M + acc
    theta = math.radians(
        min(max(heading_accuracy_deg, 0.0), 90.0))
    if theta >= math.pi / 2 - 1e-12:
        return bbox_origin_distance(box) <= \
            ROAD_EXIT_M + acc
    c, sn = math.cos(theta), math.sin(theta)
    half = CORRIDOR_HALF * c + ROAD_EXIT_M * sn + acc
    return bbox_intersects(
        box, -half, half, -CORRIDOR_HALF * sn - acc,
        ROAD_EXIT_M * c + CORRIDOR_HALF * sn + acc) \
        or bbox_origin_distance(box) <= acc

def bbox_expand(box, m):
    d = max(m, 0.0) if math.isfinite(m) else 0.0
    return (box[0] - d, box[1] + d, box[2] - d, box[3] + d)

def enu_bbox_lower_bound(points, expand_m=0.0):
    """丟棄下界（鏡像 enuBBoxLowerBound）：全原始點
    bbox 距查詢中心 − 擴張（中心線半寬×miter；
    area 環 expand=0）。空/非有限回 None 未知。"""
    pts = list(points)
    if not pts or any(not (math.isfinite(x)
                           and math.isfinite(y))
                      for x, y in pts):
        return None
    box = (min(x for x, _ in pts), max(x for x, _ in pts),
           min(y for _, y in pts), max(y for _, y in pts))
    return max(bbox_origin_distance(box)
               - max(expand_m, 0.0), 0.0)

def stride_deviation(original, kept_indices):
    """stride 弦偏差實算（鏡像 noteStrideDeviation）：
    回傳 (最大偏差, 該點距中心)；無省略回 (0, None)。"""
    max_dev, max_dist = 0.0, None
    for lo, hi in zip(kept_indices, kept_indices[1:]):
        if hi <= lo + 1:
            continue
        a, b = original[lo], original[hi]
        dx, dy = b[0] - a[0], b[1] - a[1]
        len_sq = dx * dx + dy * dy
        for i in range(lo + 1, hi):
            pt = original[i]
            t = (min(max(((pt[0] - a[0]) * dx
                          + (pt[1] - a[1]) * dy) / len_sq,
                         0), 1) if len_sq > 0 else 0)
            dev = math.hypot(pt[0] - (a[0] + t * dx),
                             pt[1] - (a[1] + t * dy))
            if dev > max_dev:
                max_dev = dev
                max_dist = math.hypot(pt[0], pt[1])
    return max_dev, max_dist

MAX_TAG_ENTRIES = 64
MAX_TAG_CHARS = 4096

def tags_state(el):
    """tags 三態（鏡像 tagsStateOf）：present dict /
    absent None 鍵缺席以 ("absent", {}) / invalid
    ("invalid", None)。型別錯誤/超限＝invalid，
    restriction 可能遺失，隔離＋unknown。"""
    if "tags" not in el or el.get("tags") is None:
        return "absent", {}
    tags = el["tags"]
    if not isinstance(tags, dict) or any(
            not isinstance(k, str)
            or not isinstance(v, str)
            for k, v in tags.items()):
        return "invalid", None
    if len(tags) > MAX_TAG_ENTRIES or sum(
            len(k) + len(v) for k, v in tags.items()) \
            > MAX_TAG_CHARS:
        return "invalid", None
    return "present", tags

def decision_zone_radius_m(accuracy_m=0.0):
    acc = max(accuracy_m, 0.0) \
        if math.isfinite(accuracy_m) else 0.0
    return math.hypot(ROAD_EXIT_M + acc, CORRIDOR_HALF + acc)

def classify_incomplete(incomplete=False,
                        dropped_nearest_dist_from_center_m=None,
                        relevance_unknown=False,
                        stride_max_deviation_m=None,
                        stride_deviation_dist_from_center_m=None,
                        user_dist_from_center_m=0.0,
                        accuracy_m=0.0):
    """兩級 incomplete（鏡像 classifyIncomplete）：
    回傳 (far, relevant)；未知保守 Relevant，距離
    已知以三角不等式下界判 Far，stride ≤0.3 只 Far。"""
    far = relevant = False
    radius = decision_zone_radius_m(accuracy_m)
    def definitely_far(dist):
        return (dist is not None and math.isfinite(dist)
                and math.isfinite(user_dist_from_center_m)
                and dist - user_dist_from_center_m > radius)
    if incomplete:
        if relevance_unknown or not definitely_far(
                dropped_nearest_dist_from_center_m):
            relevant = True
        else:
            far = True
    dev = stride_max_deviation_m
    if dev is not None:
        # 偏差未知以 inf 編碼：非有限/負值 Relevant，
        # 不被遠處丟棄洗掉（sticky）。
        if not math.isfinite(dev) or dev < 0:
            relevant = True
        elif dev > 0 and dev <= SIMPLIFY_MAX_DEVIATION_M:
            far = True
        elif dev > 0 and definitely_far(
                stride_deviation_dist_from_center_m):
            far = True
        elif dev > 0:
            relevant = True
    return far, relevant

def evaluate_dispatch_interval_s(load_interval_s,
                                 last_duration_s):
    """派工最小間隔 start-to-start（鏡像
    evaluateDispatchIntervalS）：max(load,
    min(2s, 1.5×耗時))，duty≤66%。"""
    load = max(load_interval_s, 0.0) \
        if math.isfinite(load_interval_s) else 0.0
    if not math.isfinite(last_duration_s) \
            or last_duration_s <= 0:
        return load
    return max(load, min(EVALUATE_DISPATCH_MAX_INTERVAL_S,
                         1.5 * last_duration_s))

def evaluation_completion_decision(global_gate, local_stale,
                                   anchor_age_s):
    """完成決策（鏡像 evaluationCompletionDecision）：
    publish/publish_degraded/skip_stale/
    invalid_global/invalid_local；只有 publish 與
    skip_stale 推進遲滯鏈，invalid 不注入。"""
    if global_gate:
        return "invalid_global"
    if local_stale:
        return "invalid_local"
    if anchor_age_s > DEGRADED_PROJECTION_MAX_ANCHOR_AGE_S:
        return "skip_stale"
    if anchor_age_s > STALE_PROJECTION_ANCHOR_AGE_S:
        return "publish_degraded"
    return "publish"

def completion_advances_latches(decision):
    """鏡像 EvaluationCompletionDecision.advancesLatches。"""
    return decision in ("publish", "publish_degraded",
                        "skip_stale")

def ring_has_area(poly):
    """環是否有實質面積（鏡像 RoadAhead.ringHasArea）：
    對稱 bowtie signed area 抵銷為 0，以包圍盒＋
    非共線點判定，洞清理失敗不可誤判零面積丟洞。"""
    if len(poly) < 3:
        return False
    lats = [pt[0] for pt in poly]
    fwds = [pt[1] for pt in poly]
    if (max(lats) - min(lats)) * (max(fwds) - min(fwds)) <= 1e-6:
        return False
    p0 = poly[0]
    p1 = max(poly, key=lambda pt: math.hypot(
        pt[0] - p0[0], pt[1] - p0[1]))
    return any(abs(_cross(p0, p1, pt)) > 1e-6 for pt in poly)

def centerline_intervals(poly, holes=None):
    """中心線 lat=0 與多邊形交集區間（鏡像 Swift
    centerlineIntervals）：邊跨 lat=0 內插交點，排序兩兩
    配對（even-odd，非凸多邊形可有多段）。holes 給定時
    扣掉 inner 洞區間（交通島段不算路面，島後保留）。"""
    if len(poly) < 3:
        return []
    crossings = []
    for prev, cur in zip(poly, poly[1:] + poly[:1]):
        if (prev[0] < 0) != (cur[0] < 0):
            t = (0 - prev[0]) / (cur[0] - prev[0])
            crossings.append(prev[1] + t * (cur[1] - prev[1]))
    crossings.sort()
    ivs = [(crossings[j], crossings[j + 1])
           for j in range(0, len(crossings) - 1, 2)]
    for hole in holes or []:
        for cut_lo, cut_hi in centerline_intervals(hole):
            nxt = []
            for lo, hi in ivs:
                if cut_hi <= lo or cut_lo >= hi:
                    nxt.append((lo, hi))
                    continue
                if cut_lo > lo:
                    nxt.append((lo, cut_lo))
                if cut_hi < hi:
                    nxt.append((cut_hi, hi))
            ivs = nxt
    return sorted(ivs)

def centerline_qualifying(polys, max_m=ROAD_EXIT_M,
                          keys=None, latched=None,
                          holes_list=None, bboxes=None):
    """合格交集區間（鏡像 Swift centerlineQualifying）：
    全部候選（跨 way/area）交集合併後，前方交集長
    （只計 fwd>=0）進≥0.5m/已觸發路段退0.25m
    （keys/latched 綁交集貢獻路段遲滯，touches 併入
    者不繼承 latch）、多邊形嚴格跨中心線兩側、
    hi>1e-9 且近端≤max_m。per-poly bbox 預篩
    hits/touches/lat 跨度，idx 以 set 去重。
    回傳 (near, lo, hi, contributor_idx,
    display_idx)：latch/qualified/displayWayNear
    只認 contributor，touches 只顯示；跨側證據只認
    contributor 在合併區間 fwd slab 內 lat 範圍。"""
    boxes = bboxes if bboxes is not None \
        and len(bboxes) == len(polys) else \
        [poly_bbox(poly) for poly in polys]
    hits = []
    for idx, poly in enumerate(polys):
        box = boxes[idx]
        if not (box[0] < 0 and box[1] >= 0
                and box[2] <= max_m):
            continue
        holes = holes_list[idx] if holes_list \
            and idx < len(holes_list) else None
        for lo, hi in centerline_intervals(poly, holes):
            hits.append((lo, hi, idx))
    hits.sort(key=lambda h: h[0])
    merged = []
    for lo, hi, idx in hits:
        if merged and lo <= merged[-1][1] + 1e-9:
            mlo, mhi, midx, mset = merged[-1]
            if idx not in mset:
                mset.add(idx)
                midx = midx + [idx]
            merged[-1] = (mlo, max(mhi, hi), midx, mset)
        else:
            merged.append((lo, hi, [idx], {idx}))
    out = []
    for lo, hi, idxs, idx_set in merged:
        if hi <= 1e-9 or lo > max_m:
            continue
        # touches 併入只供顯示/lat 跨度，不繼承 latch。
        contributors = list(idxs)
        idxs = list(idxs)
        idx_set = set(idx_set)
        for i, poly in enumerate(polys):
            if i in idx_set:
                continue
            box = boxes[i]
            if not (box[0] <= 0 and box[1] >= 0
                    and box[2] <= hi + 1e-9
                    and box[3] >= lo - 1e-9):
                continue
            touches = False
            for a, b in zip(poly, poly[1:] + poly[:1]):
                if a[0] == 0 and b[0] == 0:
                    if min(a[1], b[1]) <= hi \
                            and max(a[1], b[1]) >= lo:
                        touches = True
                elif (a[0] <= 0) != (b[0] <= 0) \
                        or (a[0] >= 0) != (b[0] >= 0):
                    t = (0 - a[0]) / (b[0] - a[0])
                    f = a[1] + t * (b[1] - a[1])
                    if lo - 1e-9 <= f <= hi + 1e-9:
                        touches = True
            if touches:
                idxs.append(i)
                idx_set.add(i)
        # 跨側證據限 slab 內裁剪 lat（節點在中心線
        # 時 touches 段 slab 內另一側延伸是真證據；
        # latch 仍只認 contributor）。
        lat_lo, lat_hi = math.inf, -math.inf
        for i in idxs:
            slab = clip_rect(polys[i], -math.inf, math.inf,
                             lo, hi)
            for pt in slab:
                lat_lo = min(lat_lo, pt[0])
                lat_hi = max(lat_hi, pt[0])
        if not (lat_lo < 0 and lat_hi > 0):
            continue
        forward_overlap = hi - max(lo, 0.0)
        # latch 只看交集貢獻者（touches 前的 idxs）。
        was_latched = bool(keys) and any(
            i < len(keys) and keys[i] in (latched or set())
            for i in contributors)
        threshold = CENTERLINE_EXIT_OVERLAP_M \
            if was_latched else CENTERLINE_MIN_OVERLAP_M
        if forward_overlap < threshold - 1e-9:
            continue
        out.append((max(0.0, lo), lo, hi, contributors,
                    idxs))
    return out

DISPLAY_LAT_M = 10.0
DISPLAY_FWD_MIN_M = -0.5
# 2D/PiP 顯示範圍（bridge.js clipRoadPoly / PiPController 同值）
VIEW_LAT_M = 3.8

def clip_rect(poly, lat_lo, lat_hi, fwd_lo, fwd_hi):
    """Sutherland–Hodgman 真裁剪到 lat/fwd 矩形（鏡像
    RoadAhead.clipDisplay 與 2D/PiP clipRoadPoly）：
    界外頂點不逐點 clamp 拉回界邊，只留範圍內交集，
    界邊交點由原邊內插；頂點恰在界上時去重（含首尾）。"""
    def clip_axis(pts, axis, keep_le, bound):
        out = []
        for cur, prv in zip(pts, pts[-1:] + pts[:-1]):
            cur_in = cur[axis] <= bound if keep_le else cur[axis] >= bound
            prv_in = prv[axis] <= bound if keep_le else prv[axis] >= bound
            if cur_in != prv_in:
                t = (bound - prv[axis]) / (cur[axis] - prv[axis])
                pt = [prv[0] + t * (cur[0] - prv[0]),
                      prv[1] + t * (cur[1] - prv[1])]
                pt[axis] = bound  # snap：內插浮點差不越界
                out.append(tuple(pt))
            if cur_in:
                out.append(cur)
        return out
    pts = clip_axis(poly, 0, False, lat_lo)
    pts = clip_axis(pts, 0, True, lat_hi)
    pts = clip_axis(pts, 1, False, fwd_lo)
    pts = clip_axis(pts, 1, True, fwd_hi)
    dedup = []
    for pt in pts:
        if dedup and abs(pt[0] - dedup[-1][0]) <= 1e-9 \
                and abs(pt[1] - dedup[-1][1]) <= 1e-9:
            continue
        dedup.append(pt)
    if len(dedup) > 1 and abs(dedup[0][0] - dedup[-1][0]) <= 1e-9 \
            and abs(dedup[0][1] - dedup[-1][1]) <= 1e-9:
        dedup.pop()
    return dedup

def clip_display(poly):
    """上游顯示裁剪：lat ±10、fwd [-0.5, 10]（JS 契約範圍）。"""
    return clip_rect(poly, -DISPLAY_LAT_M, DISPLAY_LAT_M,
                     DISPLAY_FWD_MIN_M, DISPLAY_ROAD_M)

def clip_road_poly(poly, range_m=DISPLAY_ROAD_M):
    """2D/PiP 顯示裁剪：lat ±3.8、fwd [-0.5, range_m]。"""
    return clip_rect(poly, -VIEW_LAT_M, VIEW_LAT_M,
                     DISPLAY_FWD_MIN_M, range_m)

DISPLAY_ROAD_M = 10.0
MAX_SEGMENTS = 24
MAX_WAYS = 256
MAX_POINTS_PER_WAY = 256
MAX_TOTAL_POINTS = 8192
MAX_ELEMENTS = 512
MAX_RELATION_ELEMENTS = 128
MAX_RELATION_MEMBERS = 4096
DEGRADED_WAY_ONLY_COOLDOWN_S = 300.0
# area 工作量預算/抽稀偏差/洞上限（鏡像 Parameters）：
# clean 全範圍分格檢查超支 fail-closed 隔離，simplify
# 超支只不畫段，弦偏差 >0.3m 不准填凹口，洞超限整
# way 隔離不丟洞。
AREA_CLEAN_WORK_BUDGET = 300_000
# clean 單 way 子上限/covered 邊測試預算/派工退避
# （鏡像 Parameters）：巨環不吃光全輪、covered
# 超支 fail-open 不抑制、慢 evaluate 派工間隔
# max(load, min(2s, 1.5×上次耗時)) duty≤66%、
# 舊投影 ≤2s 正常/2–5s 降級發布/>5s 不發布。
AREA_CLEAN_WORK_PER_WAY = 100_000
COVERED_WORK_BUDGET = 400_000
EVALUATE_DISPATCH_MAX_INTERVAL_S = 2.0
STALE_PROJECTION_ANCHOR_AGE_S = 2.0
DEGRADED_PROJECTION_MAX_ANCHOR_AGE_S = 5.0
SPATIAL_INVALID_OVERRIDE_S = 3.0
AREA_SIMPLIFY_WORK_BUDGET = 180_000
AREA_SIMPLIFY_WORK_PER_SEGMENT = 60_000
SIMPLIFY_MAX_DEVIATION_M = 0.3
MAX_HOLES_PER_WAY = 8
MAX_HOLE_POINTS_PER_WAY = 256
# 同路雙表示關聯去重（鏡像 Parameters.areaCover*）：
# 中心線段落入 area 比例 ≥0.8 只採 area；≥0.5 且同
# highway 等級、與 area 主軸對齊 ≤35° 亦同路。
AREA_COVER_INSIDE_FRACTION = 0.8
AREA_COVER_ALIGNED_FRACTION = 0.5
# 長段穿過同路 area 比例低至 0.25：同等級＋對齊＋
# 段最近原點落在 area 內（且不在洞內）亦只採 area。
AREA_COVER_LOCAL_FRACTION = 0.25

def contains_origin(poly, holes=None):
    """原點在多邊形內部（鏡像 RoadAhead.containsOrigin）：
    邊界上不算在內，路緣貼腳與已在車道內分開。holes
    給定時原點在洞內（含洞邊界）不算在路面（交通島
    不誤判 on_road）。"""
    if holes and any(point_in_polygon((0.0, 0.0), hole)
                     for hole in holes):
        return False
    if len(poly) < 3:
        return False
    inside = False
    for a, b in zip(poly, poly[1:] + poly[:1]):
        dx, dy = b[0] - a[0], b[1] - a[1]
        len2 = dx * dx + dy * dy
        if len2 > 0:
            tt = min(max(-(a[0] * dx + a[1] * dy) / len2, 0), 1)
            if math.hypot(a[0] + tt * dx, a[1] + tt * dy) < 1e-9:
                return False
        if (a[1] > 0) != (b[1] > 0) and \
                0 < (b[0] - a[0]) * (0 - a[1]) / (b[1] - a[1]) + a[0]:
            inside = not inside
    return inside

def signed_depth_origin(poly, holes=None, bbox=None):
    """原點 signed depth（鏡像 Swift signedDepthOrigin）：
    正=深入、0=邊緣、負=路面外/洞內（封頂-2）；
    bbox 共用預濾，盒離原點 >2 直接封頂。"""
    if len(poly) < 3:
        return -2.0
    if bbox_origin_distance(
            bbox if bbox is not None else poly_bbox(poly)) > 2:
        return -2.0
    def edge_dist(ring):
        dist = math.inf
        for a, b in zip(ring, ring[1:] + ring[:1]):
            dx, dy = b[0] - a[0], b[1] - a[1]
            len2 = dx * dx + dy * dy
            tt = min(max(-(a[0] * dx + a[1] * dy) / len2,
                         0), 1) if len2 > 0 else 0
            dist = min(dist, math.hypot(a[0] + tt * dx,
                                        a[1] + tt * dy))
        return dist
    dist = edge_dist(poly)
    for hole in holes or []:
        if len(hole) >= 3:
            dist = min(dist, edge_dist(hole))
    if dist < 1e-9:
        return 0.0
    return dist if contains_origin(poly, holes) \
        else -min(dist, 2.0)

def update_on_road_latch(previous, depth_m):
    """onRoad 遲滯（鏡像 Swift updateOnRoadLatch）：
    深入>0.3進、出邊緣外退、淺入/貼邊維持。"""
    if not math.isfinite(depth_m):
        return False
    if depth_m > ON_ROAD_ENTER_DEPTH_M:
        return True
    if depth_m < 0:
        return False
    return previous

def side_hint_candidate(poly, angle_deg, was_latched,
                        holes=None, bbox=None):
    """側邊弱提示候選（鏡像 Swift sideHintCandidate）：
    與前方走廊矩形交集面積（扣洞）/侵入深度/最近
    fwd 進9.5退10.5 達門檻回 dict，否則 None；
    bbox 與走廊不交直接 None 不裁剪。"""
    if bbox is not None and not bbox_intersects(
            bbox, -CORRIDOR_HALF, CORRIDOR_HALF,
            0.0, ROAD_EXIT_M):
        return None
    def corridor_clip(ring):
        return clip_rect(ring, -CORRIDOR_HALF, CORRIDOR_HALF,
                         0.0, ROAD_EXIT_M)
    clipped = corridor_clip(poly)
    if len(clipped) < 3:
        return None
    area = abs(_signed_area2(clipped)) / 2
    for hole in holes or []:
        if len(hole) >= 3:
            hole_clip = corridor_clip(hole)
            if len(hole_clip) >= 3:
                area -= abs(_signed_area2(hole_clip)) / 2
    if area < (SIDE_HINT_EXIT_AREA_M2 if was_latched
               else SIDE_HINT_MIN_AREA_M2):
        return None
    clipped_box = poly_bbox(clipped)
    lat_lo, lat_hi, fwd_lo = \
        clipped_box[0], clipped_box[1], clipped_box[2]
    edge_lat = 0.0 if lat_lo <= 0 <= lat_hi else (
        lat_lo if abs(lat_lo) < abs(lat_hi) else lat_hi)
    if CORRIDOR_HALF - abs(edge_lat) \
            < SIDE_HINT_MIN_PENETRATION_M - 1e-9:
        return None
    if fwd_lo > (ROAD_EXIT_M if was_latched
                 else ROAD_ENTER_M):
        return None
    cx = cross_sum = 0.0
    for p, q in zip(clipped, clipped[1:] + clipped[:1]):
        cr = p[0] * q[1] - q[0] * p[1]
        cx += (p[0] + q[0]) * cr
        cross_sum += cr
    centroid_lat = cx / (3 * cross_sum) \
        if abs(cross_sum) > 1e-12 else (lat_lo + lat_hi) / 2
    direction = "right" if centroid_lat > 0.1 else \
        "left" if centroid_lat < -0.1 else "center"
    return {"direction": direction,
            "shallow": angle_deg < SIDE_HINT_SHALLOW_DEG,
            "edge_lat_m": edge_lat, "front_fwd_m": fwd_lo}

def shallow_side_only(poly, angle_deg, inside):
    """淺角側路只給側邊弱提示（鏡像 Swift
    shallowSideOnly）：夾角<15°、原點在路面外、路面
    在 fwd=0 平面整段位於中心線一側時，中心線交集
    只是淺角投影跨線（人行道偏航9-10°平行路誤報
    前方入路），降級側邊弱提示。"""
    if inside or angle_deg >= SIDE_HINT_SHALLOW_DEG:
        return False
    lats_at_zero = []
    for a, b in zip(poly, poly[1:] + poly[:1]):
        if (a[1] < 0) != (b[1] < 0):
            tt = (0 - a[1]) / (b[1] - a[1])
            lats_at_zero.append(a[0] + tt * (b[0] - a[0]))
        elif a[1] == 0:
            lats_at_zero.append(a[0])
    if not lats_at_zero:
        return False
    return min(lats_at_zero) > 0 or max(lats_at_zero) < 0

SHALLOW_MAX_DEG = 35.0
SHALLOW_EXIT_DEG = 40.0
CROSS_ENTER_DEG = 55.0
CROSS_EXIT_DEG = 50.0
DIAGONAL_ENTER_OVERLAP_M = 0.9
DIAGONAL_EXIT_OVERLAP_M = 0.45

def next_angle_mode(prev, angle_deg, overlap_m):
    """角度遲滯轉移（鏡像 RoadAhead.nextAngleMode）：
    回傳 'shallow'/'diagonal'/'cross'，None=不入廊。"""
    eps = 1e-9
    if angle_deg >= CROSS_ENTER_DEG and overlap_m >= -eps:
        return "cross"
    if prev == "cross" and angle_deg >= CROSS_EXIT_DEG \
            and overlap_m >= -eps:
        return "cross"
    if angle_deg < SHALLOW_MAX_DEG and overlap_m >= -eps:
        return "shallow"
    if prev == "shallow" and angle_deg < SHALLOW_EXIT_DEG \
            and overlap_m >= -eps:
        return "shallow"
    if prev == "diagonal" \
            and overlap_m >= DIAGONAL_EXIT_OVERLAP_M - eps:
        return "diagonal"
    if overlap_m >= DIAGONAL_ENTER_OVERLAP_M - eps:
        return "diagonal"
    return None

# --- area 多邊形（第20項：抽稀保最近邊/平行過濾/退化隔離）---
def _cross(a, b, c):
    return ((b[0] - a[0]) * (c[1] - a[1])
            - (b[1] - a[1]) * (c[0] - a[0]))

def _signed_area2(poly):
    return sum(poly[i][0] * poly[(i + 1) % len(poly)][1]
               - poly[(i + 1) % len(poly)][0] * poly[i][1]
               for i in range(len(poly)))

def _point_on_segment(p, a, b):
    return (abs(_cross(a, b, p)) <= 1e-9
            and min(a[0], b[0]) - 1e-9 <= p[0]
            <= max(a[0], b[0]) + 1e-9
            and min(a[1], b[1]) - 1e-9 <= p[1]
            <= max(a[1], b[1]) + 1e-9)

def _segments_intersect(a, b, c, d):
    d1, d2 = _cross(c, d, a), _cross(c, d, b)
    d3, d4 = _cross(a, b, c), _cross(a, b, d)
    if ((d1 > 1e-12 and d2 < -1e-12)
            or (d1 < -1e-12 and d2 > 1e-12)) and \
            ((d3 > 1e-12 and d4 < -1e-12)
             or (d3 < -1e-12 and d4 > 1e-12)):
        return True
    return ((abs(d1) <= 1e-12 and _point_on_segment(a, c, d))
            or (abs(d2) <= 1e-12 and _point_on_segment(b, c, d))
            or (abs(d3) <= 1e-12 and _point_on_segment(c, a, b))
            or (abs(d4) <= 1e-12 and _point_on_segment(d, a, b)))

def clean_area_polygon(poly):
    """area 環清理（鏡像 RoadAhead.cleanAreaPolygon）：
    回傳第一葉或 []；完整拆葉見 clean_area_polygons。"""
    lobes = clean_area_polygons(poly)
    return lobes[0] if lobes else []

def clean_area_polygons(poly, budget=None):
    return clean_area_polygons_detailed(poly, budget)[0]

def clean_area_polygons_detailed(poly, budget=None):
    """area 環清理＋隔離證據（鏡像
    cleanAreaPolygonsDetailed）：回傳 (lobes,
    discarded)；discarded=輸入有面積證據而產出
    減少（整環隔離/壞 lobe/lobe 截斷/預算/非有限/
    超量），呼叫端以全環 bbox 判級。零面積退化
    discarded=False。"""
    if budget is None:
        budget = [AREA_CLEAN_WORK_BUDGET]
    if len(poly) > 1024:
        return [], True
    out = []
    for pt in poly:
        if not (math.isfinite(pt[0]) and math.isfinite(pt[1])
                and abs(pt[0]) <= 1e7 and abs(pt[1]) <= 1e7):
            return [], True
        if out and math.hypot(pt[0] - out[-1][0],
                              pt[1] - out[-1][1]) <= 1e-6:
            continue
        out.append((float(pt[0]), float(pt[1])))
    while len(out) > 1 and math.hypot(
            out[0][0] - out[-1][0],
            out[0][1] - out[-1][1]) <= 1e-6:
        out.pop()
    if len(out) < 3:
        return [], False
    return _clean_lobes(out, 0, budget)

def _edge_grid(pts):
    """空間分格（鏡像 RoadAhead.edgeGrid）：邊依包圍盒
    入格，跨 >32 格長邊另列逐一比對。"""
    lats = [pt[0] for pt in pts]
    fwds = [pt[1] for pt in pts]
    min_lat, min_fwd = min(lats), min(fwds)
    span = max(max(lats) - min_lat, max(fwds) - min_fwd)
    per_axis = max(1, math.ceil(math.sqrt(len(pts))))
    cell_size = span / per_axis if span > 0 else 1.0
    def axis_index(v, origin):
        return min(max(math.floor((v - origin) / cell_size), 0),
                   per_axis - 1)
    def key(lat, fwd):
        return (axis_index(lat, min_lat) * per_axis
                + axis_index(fwd, min_fwd))
    def keys(lat_lo, lat_hi, fwd_lo, fwd_hi):
        return [x * per_axis + y
                for x in range(axis_index(lat_lo, min_lat),
                               axis_index(lat_hi, min_lat) + 1)
                for y in range(axis_index(fwd_lo, min_fwd),
                               axis_index(fwd_hi, min_fwd) + 1)]
    cells, long_edges = {}, []
    for i in range(len(pts)):
        a, b = pts[i], pts[(i + 1) % len(pts)]
        ks = keys(min(a[0], b[0]), max(a[0], b[0]),
                  min(a[1], b[1]), max(a[1], b[1]))
        if len(ks) > 32:
            long_edges.append(i)
        else:
            for k in ks:
                cells.setdefault(k, []).append(i)
    return cells, long_edges, set(long_edges), key, keys

def _clean_lobes(ring, depth, budget):
    def isolated(pts):
        return [], ring_has_area(pts)
    budget[0] -= len(ring) * 4
    if len(ring) < 3 or depth > 8 or budget[0] < 0:
        return isolated(ring)
    pts = []
    for pt in ring:
        if pts and math.hypot(pt[0] - pts[-1][0],
                              pt[1] - pts[-1][1]) <= 1e-6:
            continue
        pts.append(pt)
    while len(pts) > 3 and math.hypot(
            pts[0][0] - pts[-1][0],
            pts[0][1] - pts[-1][1]) <= 1e-6:
        pts.pop()
    # 回折尖刺只移除尖點，整環不陪葬
    removed = True
    while removed and len(pts) > 3:
        removed = False
        budget[0] -= len(pts)
        if budget[0] < 0:
            return isolated(pts)
        for i in range(len(pts)):
            a, b = pts[i - 1], pts[i]
            c = pts[(i + 1) % len(pts)]
            v1 = (a[0] - b[0], a[1] - b[1])
            v2 = (c[0] - b[0], c[1] - b[1])
            if abs(v1[0] * v2[1] - v1[1] * v2[0]) <= 1e-12 \
                    and v1[0] * v2[0] + v1[1] * v2[1] > 0:
                del pts[i]
                # a==c 時留下連續重複點，去重防零長邊誤殺
                deduped = []
                for pt in pts:
                    if deduped and math.hypot(
                            pt[0] - deduped[-1][0],
                            pt[1] - deduped[-1][1]) <= 1e-6:
                        continue
                    deduped.append(pt)
                pts = deduped
                removed = True
                break
    if len(pts) < 3:
        return isolated(pts)
    n = len(pts)
    # 自觸重複頂點拆葉（量化雜湊 3x3 鄰格）
    seen = {}
    for j in range(n):
        cx = math.floor(pts[j][0] / 1e-6)
        cy = math.floor(pts[j][1] / 1e-6)
        for dx in (-1, 0, 1):
            for dy in (-1, 0, 1):
                for i in seen.get((cx + dx, cy + dy), []):
                    if j - i > 1 and math.hypot(
                            pts[j][0] - pts[i][0],
                            pts[j][1] - pts[i][1]) <= 1e-6:
                        left = _clean_lobes(
                            pts[i:j], depth + 1, budget)
                        right = _clean_lobes(
                            pts[j:] + pts[:i], depth + 1, budget)
                        all_lobes = left[0] + right[0]
                        return (all_lobes[:16],
                                left[1] or right[1]
                                or len(all_lobes) > 16)
        seen.setdefault((cx, cy), []).append(j)
    cells, long_edges, long_set, key_of, keys_of = \
        _edge_grid(pts)
    # 頂點落在非相鄰邊（自觸 T 點）拆葉，面積檢查前
    for k in range(n):
        in_cell = cells.get(key_of(*pts[k]), [])
        budget[0] -= len(in_cell) + len(long_edges)
        if budget[0] < 0:
            return isolated(pts)
        for i in sorted(set(in_cell) | set(long_edges)):
            if i == k or i == (k - 1) % n:
                continue
            a, b = pts[i], pts[(i + 1) % n]
            if math.hypot(pts[k][0] - a[0],
                          pts[k][1] - a[1]) <= 1e-6 \
                    or math.hypot(pts[k][0] - b[0],
                                  pts[k][1] - b[1]) <= 1e-6:
                continue
            if _point_on_segment(pts[k], a, b):
                def chain(frm, to):
                    out, idx = [], frm
                    while idx != to:
                        out.append(pts[idx])
                        idx = (idx + 1) % n
                    return out
                lobe_a = [pts[k]] + chain((i + 1) % n, k)
                lobe_b = [pts[k]] + chain((k + 1) % n,
                                          (i + 1) % n)
                left = _clean_lobes(lobe_a, depth + 1, budget)
                right = _clean_lobes(lobe_b, depth + 1, budget)
                all_lobes = left[0] + right[0]
                return (all_lobes[:16],
                        left[1] or right[1]
                        or len(all_lobes) > 16)
    if abs(_signed_area2(pts)) <= 2e-6:
        return isolated(pts)
    # proper 自交全範圍檢查（分格候選＋長邊，預算封頂）
    for i in range(n):
        a, b = pts[i], pts[(i + 1) % n]
        if i in long_set:
            budget[0] -= n
            cand = set(range(i + 1, n))
        else:
            cand = set()
            for key in keys_of(min(a[0], b[0]), max(a[0], b[0]),
                               min(a[1], b[1]),
                               max(a[1], b[1])):
                in_cell = cells.get(key, [])
                budget[0] -= len(in_cell)
                cand.update(e for e in in_cell if e > i)
            budget[0] -= len(long_edges)
            cand.update(e for e in long_edges if e > i)
        if budget[0] < 0:
            return isolated(pts)
        for j in sorted(cand):
            if j == i + 1 or (i == 0 and j == n - 1):
                continue
            d, e = pts[j], pts[(j + 1) % n]
            if max(min(a[0], b[0]), min(d[0], e[0])) > \
                    min(max(a[0], b[0]),
                        max(d[0], e[0])) + 1e-12:
                continue
            if max(min(a[1], b[1]), min(d[1], e[1])) > \
                    min(max(a[1], b[1]),
                        max(d[1], e[1])) + 1e-12:
                continue
            if _segments_intersect(a, b, d, e):
                return isolated(pts)
    return [pts], False

def area_principal(poly):
    """area 主軸（鏡像 RoadAhead.areaPrincipal）：回傳
    (與前向夾角, 長寬比, 有向主軸) 或 None。"""
    area = _signed_area2(poly) / 2
    if abs(area) <= 1e-12:
        return None
    cx = cy = cxx = cyy = cxy = 0.0
    for i in range(len(poly)):
        x1, y1 = poly[i]
        x2, y2 = poly[(i + 1) % len(poly)]
        cr = x1 * y2 - x2 * y1
        cx += (x1 + x2) * cr
        cy += (y1 + y2) * cr
        cxx += cr * (x1 * x1 + x1 * x2 + x2 * x2)
        cyy += cr * (y1 * y1 + y1 * y2 + y2 * y2)
        cxy += cr * (2 * x1 * y1 + x1 * y2 + x2 * y1
                     + 2 * x2 * y2)
    cx /= 6 * area
    cy /= 6 * area
    cxx = cxx / (12 * area) - cx * cx
    cyy = cyy / (12 * area) - cy * cy
    cxy = cxy / (24 * area) - cx * cy
    disc = math.sqrt(max(0, (cxx - cyy) ** 2 / 4 + cxy * cxy))
    lambda_max = (cxx + cyy) / 2 + disc
    lambda_min = max(0, (cxx + cyy) / 2 - disc)
    if lambda_max <= 1e-12:
        return None
    aspect = math.inf if lambda_min <= 1e-12 else \
        math.sqrt(lambda_max / lambda_min)
    v1 = (lambda_max - cyy, cxy)
    v2 = (cxy, lambda_max - cxx)
    axis = v1 if v1[0] ** 2 + v1[1] ** 2 >= \
        v2[0] ** 2 + v2[1] ** 2 else v2
    if axis == (0, 0):
        axis = (1, 0) if cxx >= cyy else (0, 1)
    angle = math.degrees(math.atan2(abs(axis[0]), abs(axis[1])))
    return angle, aspect, axis

def area_angle_allows(poly, inside, principal=None,
                      bbox=None):
    """area 平行/斜交過濾（鏡像 RoadAhead.areaAngleAllows）：
    面積二階矩主軸判走向；平行側路/身後已由中心線交集
    擋下，淺角細長放行（前方同向車道/Y 型匯入，第7項），
    斜交細長套走廊重疊 ≥0.9m 門檻，非細長放行。"""
    if inside:
        return True
    if principal is None:
        principal = area_principal(poly)
    if principal is None:
        return False
    angle, aspect, _axis = principal
    if aspect < 1.8:
        return True
    if angle < SHALLOW_MAX_DEG or angle >= CROSS_ENTER_DEG:
        return True
    box = bbox if bbox is not None else poly_bbox(poly)
    overlap = min(box[1], CORRIDOR_HALF) \
        - max(box[0], -CORRIDOR_HALF)
    return overlap >= DIAGONAL_ENTER_OVERLAP_M - 1e-9

def point_in_polygon(point, poly):
    """點在多邊形內含邊界（鏡像 RoadAhead.pointInPolygon）。"""
    if len(poly) < 3:
        return False
    inside = False
    for a, b in zip(poly, poly[1:] + poly[:1]):
        if _point_on_segment(point, a, b):
            return True
        if (a[1] > point[1]) != (b[1] > point[1]):
            lat_at = (b[0] - a[0]) * (point[1] - a[1]) / \
                (b[1] - a[1]) + a[0]
            if point[0] < lat_at:
                inside = not inside
    return inside

def segment_inside_fraction(a, b, poly, work_budget=None):
    """中心線段落入 area 多邊形的長度比例（鏡像
    RoadAhead.segmentInsideFraction）；work_budget
    為 [int] 時逐邊/逐中點扣 poly 邊數，超支回 None
    供 covered fail-open。"""
    dx, dy = b[0] - a[0], b[1] - a[1]
    len2 = dx * dx + dy * dy
    if work_budget is not None:
        work_budget[0] -= len(poly)
        if work_budget[0] < 0:
            return None
    if len2 <= 0 or len(poly) < 3:
        return 1.0 if point_in_polygon(a, poly) else 0.0
    ts = [0.0, 1.0]
    for c, d in zip(poly, poly[1:] + poly[:1]):
        ex, ey = d[0] - c[0], d[1] - c[1]
        denom = dx * ey - dy * ex
        if abs(denom) <= 1e-12:
            if abs((c[0] - a[0]) * dy
                   - (c[1] - a[1]) * dx) <= 1e-9:
                for q in (c, d):
                    t = ((q[0] - a[0]) * dx
                         + (q[1] - a[1]) * dy) / len2
                    if 0 < t < 1:
                        ts.append(t)
            continue
        t = ((c[0] - a[0]) * ey - (c[1] - a[1]) * ex) / denom
        u = ((c[0] - a[0]) * dy - (c[1] - a[1]) * dx) / denom
        if 0 < t < 1 and -1e-9 <= u <= 1 + 1e-9:
            ts.append(t)
    ts.sort()
    inside_len = 0.0
    for lo, hi in zip(ts, ts[1:]):
        if hi - lo <= 1e-12:
            continue
        if work_budget is not None:
            work_budget[0] -= len(poly)
            if work_budget[0] < 0:
                return None
        mid = (lo + hi) / 2
        if point_in_polygon((a[0] + mid * dx,
                             a[1] + mid * dy), poly):
            inside_len += hi - lo
    return min(max(inside_len, 0.0), 1.0)

def centerline_covered_by_area(a, b, highway, surfaces,
                               work_budget=None,
                               exhausted=None,
                               half_width_m=0.0,
                               road_exit_m=ROAD_EXIT_M):
    """同路雙表示判定（鏡像 Swift
    centerlineCoveredByArea）：比例以決策子段計
    （段與決策盒 lat±(0.9+半寬×miter)、
    fwd[-半寬×miter, exit+半寬×miter] 交集），
    整段比例不吞前方段。surfaces 為 (poly,
    highway, axis, aspect, bbox, holes[, eligible])
    清單；eligible=False（不合格斜交 area）不抑制。
    ≥0.8 須同等級或對齊；≥0.5/本地 ≥0.25 須
    同等級＋對齊。預算超支 fail-open 回 False
    並標 exhausted（onRoad fail-closed 在 evaluate）。"""
    if work_budget is None:
        work_budget = [COVERED_WORK_BUDGET]
    if exhausted is None:
        exhausted = [False]
    expand = max(half_width_m, 0.0) * MITER_LIMIT_RATIO \
        if math.isfinite(half_width_m) else 0.0
    lat_half = CORRIDOR_HALF + expand
    fwd_lo, fwd_hi = -expand, road_exit_m + expand
    dx0, dy0 = b[0] - a[0], b[1] - a[1]
    t_lo, t_hi = 0.0, 1.0
    def clip_t(pp, q):
        nonlocal t_lo, t_hi
        if abs(pp) <= 1e-12:
            return q >= 0
        r = q / pp
        if pp < 0:
            t_lo = max(t_lo, r)
        else:
            t_hi = min(t_hi, r)
        return t_lo <= t_hi
    if not (clip_t(-dx0, a[0] + lat_half)
            and clip_t(dx0, lat_half - a[0])
            and clip_t(-dy0, a[1] - fwd_lo)
            and clip_t(dy0, fwd_hi - a[1])
            and t_hi >= t_lo):
        return False
    da = (a[0] + t_lo * dx0, a[1] + t_lo * dy0)
    db = (a[0] + t_hi * dx0, a[1] + t_hi * dy0)
    for surface in surfaces:
        poly, surf_highway, axis, aspect, bbox, holes = \
            surface[:6]
        eligible = surface[6] if len(surface) > 6 else True
        if not eligible:
            continue
        if max(da[0], db[0]) < bbox[0] or \
                min(da[0], db[0]) > bbox[1] or \
                max(da[1], db[1]) < bbox[2] or \
                min(da[1], db[1]) > bbox[3]:
            continue
        fraction = segment_inside_fraction(
            da, db, poly, work_budget)
        if fraction is None:
            exhausted[0] = True
            return False
        for hole in holes:
            hole_fraction = segment_inside_fraction(
                da, db, hole, work_budget)
            if hole_fraction is None:
                exhausted[0] = True
                return False
            fraction -= hole_fraction
        if fraction < AREA_COVER_LOCAL_FRACTION - 1e-9:
            continue
        dx, dy = db[0] - da[0], db[1] - da[1]
        if aspect < 1.8:
            aligned = True
        elif axis is None:
            aligned = False
        else:
            aligned = math.degrees(math.atan2(
                abs(axis[0] * dy - axis[1] * dx),
                abs(axis[0] * dx + axis[1] * dy))) \
                <= SHALLOW_MAX_DEG + 1e-9
        same = bool(highway) and \
            highway.lower() == surf_highway.lower()
        if fraction >= AREA_COVER_INSIDE_FRACTION - 1e-9 \
                and (same or aligned):
            return True
        if not (same and aligned):
            continue
        if fraction >= AREA_COVER_ALIGNED_FRACTION - 1e-9:
            return True
        len2 = dx * dx + dy * dy
        t = (min(max(-(da[0] * dx + da[1] * dy) / len2, 0), 1)
             if len2 > 0 else 0)
        closest = (da[0] + t * dx, da[1] + t * dy)
        work_budget[0] -= len(poly) + sum(
            len(hole) for hole in holes)
        if work_budget[0] < 0:
            exhausted[0] = True
            return False
        if point_in_polygon(closest, poly) and not any(
                point_in_polygon(closest, hole)
                for hole in holes):
            return True
    return False

def segment_origin_distance(poly):
    """段多邊形到原點距離（鏡像
    RoadAhead.segmentOriginDistanceM）：段排序次鍵。"""
    if len(poly) < 3:
        return min((math.hypot(*p) for p in poly),
                   default=math.inf)
    if contains_origin(poly):
        return 0.0
    best = math.inf
    for a, b in zip(poly, poly[1:] + poly[:1]):
        dx, dy = b[0] - a[0], b[1] - a[1]
        len2 = dx * dx + dy * dy
        t = (min(max(-(a[0] * dx + a[1] * dy) / len2, 0), 1)
             if len2 > 0 else 0)
        best = min(best, math.hypot(a[0] + t * dx,
                                    a[1] + t * dy))
    return best

def _segment_normalized_pts(poly):
    """去重正規化點列（鏡像 segmentNormalizedPts）：
    量化 0.1m、去連續重複（含首尾）與共線中間點。"""
    def quantize(v):
        return int(math.copysign(
            math.floor(abs(v) * 10 + 0.5), v))
    pts = []
    for p in poly:
        q = (quantize(p[0]), quantize(p[1]))
        if not pts or pts[-1] != q:
            pts.append(q)
    if len(pts) > 1 and pts[0] == pts[-1]:
        pts.pop()
    changed = True
    while changed and len(pts) > 3:
        changed = False
        for i in range(len(pts)):
            prev = pts[i - 1]
            cur = pts[i]
            nxt = pts[(i + 1) % len(pts)]
            cross = ((cur[0] - prev[0]) * (nxt[1] - prev[1])
                     - (cur[1] - prev[1]) * (nxt[0] - prev[0]))
            between = ((cur[0] - prev[0]) * (cur[0] - nxt[0])
                       + (cur[1] - prev[1])
                       * (cur[1] - nxt[1]) <= 0)
            if cross == 0 and between:
                pts.pop(i)
                changed = True
                break
    return pts

def _segment_polygon_key(poly):
    """重複段鍵：正規化點列旋轉/反向不變（鏡像
    RoadAhead.segmentPolygonKey）。"""
    pts = _segment_normalized_pts(poly)
    if not pts:
        return ()
    best = None
    for seq in (pts, pts[::-1]):
        for start in range(len(seq)):
            flat = tuple(
                v for pt in seq[start:] + seq[:start]
                for v in pt)
            if best is None or flat < best:
                best = flat
    return best

def _segment_centroid_area(poly):
    """質心/面積預算（鏡像 segmentCentroidArea）。"""
    if not poly:
        return (0.0, 0.0), 0.0
    centroid = (sum(p[0] for p in poly) / len(poly),
                sum(p[1] for p in poly) / len(poly))
    area = abs(sum(
        cur[0] * nxt[1] - nxt[0] * cur[1]
        for cur, nxt in zip(poly, poly[1:] + poly[:1]))) / 2
    return centroid, area

def _segments_near_duplicate(a, b, stats_a=None,
                             stats_b=None):
    """近似重複段（鏡像 segmentsNearDuplicate）：
    質心距 ≤0.25m、面積差 ≤max(0.5,15%)、雙向
    頂點到對方邊界 ≤0.2m。"""
    if len(a) < 3 or len(b) < 3:
        return False
    def area(poly):
        return _segment_centroid_area(poly)[1]
    ca, area_a = stats_a or _segment_centroid_area(a)
    cb, area_b = stats_b or _segment_centroid_area(b)
    if math.hypot(ca[0] - cb[0], ca[1] - cb[1]) > 0.25:
        return False
    if abs(area_a - area_b) > max(0.5, 0.15 * max(area_a, area_b)):
        return False
    def vertex_to_boundary(pt, poly):
        best = math.inf
        for p0, p1 in zip(poly, poly[1:] + poly[:1]):
            dx, dy = p1[0] - p0[0], p1[1] - p0[1]
            len2 = dx * dx + dy * dy
            t = (min(max(((pt[0] - p0[0]) * dx
                          + (pt[1] - p0[1]) * dy) / len2, 0), 1)
                 if len2 > 0 else 0)
            best = min(best, math.hypot(
                pt[0] - (p0[0] + t * dx),
                pt[1] - (p0[1] + t * dy)))
        return best
    if not (all(vertex_to_boundary(p, b) <= 0.2 for p in a)
            and all(vertex_to_boundary(p, a) <= 0.2
                    for p in b)):
        return False
    # 對稱差面積比 ≤12%（鏡像 Swift）：小段偏移
    # 0.1m 重疊九成不誤併；b 非凸退回嚴門檻。
    def cross(o, p, q):
        return ((p[0] - o[0]) * (q[1] - o[1])
                - (p[1] - o[1]) * (q[0] - o[0]))
    sign, convex = 0.0, True
    for i in range(len(b)):
        c = cross(b[i], b[(i + 1) % len(b)],
                  b[(i + 2) % len(b)])
        if abs(c) > 1e-12:
            if sign == 0:
                sign = c
            elif (c < 0) != (sign < 0):
                convex = False
    if not convex or sign == 0:
        return (all(vertex_to_boundary(p, b) <= 0.1
                    for p in a)
                and all(vertex_to_boundary(p, a) <= 0.1
                        for p in b))
    clipped = list(a)
    for i in range(len(b)):
        e0, e1 = b[i], b[(i + 1) % len(b)]
        def inside(pt, e0=e0, e1=e1):
            return cross(e0, e1, pt) * sign >= -1e-12
        out = []
        for j in range(len(clipped)):
            cur = clipped[j]
            prev = clipped[j - 1]
            if inside(cur) != inside(prev):
                d_prev = cross(e0, e1, prev)
                d_cur = cross(e0, e1, cur)
                t = d_prev / (d_prev - d_cur)
                out.append((prev[0] + t * (cur[0] - prev[0]),
                            prev[1] + t * (cur[1] - prev[1])))
            if inside(cur):
                out.append(cur)
        clipped = out
        if not clipped:
            break
    inter = area(clipped) if len(clipped) >= 3 else 0
    return (area_a + area_b - 2 * inter
            <= 0.12 * max(area_a, area_b))

def nearest_segments(entries, work=None):
    """顯示段封頂（鏡像 RoadAhead.nearestSegments）：
    entries=(near, poly, source)；同形/近似同形段
    去重（同距 area 優先，近重複只比 centroid
    0.25m 格 3x3 鄰格），decorate-sort 鍵 (near,
    段到原點距離, min fwd) 每段算一次，取最近
    MAX_SEGMENTS 段。work dict 計 near_dup_checks
    供 perf 確定性斷言。"""
    deduped, stats, index_by_key = [], [], {}
    buckets = {}
    def cell(centroid):
        return (math.floor(centroid[0] / 0.25),
                math.floor(centroid[1] / 0.25))
    for entry in entries:
        key = _segment_polygon_key(entry[1])
        entry_stats = _segment_centroid_area(entry[1])
        idx = index_by_key.get(key)
        if idx is None:
            c = cell(entry_stats[0])
            candidates = []
            for dx in (-1, 0, 1):
                for dy in (-1, 0, 1):
                    candidates += buckets.get(
                        (c[0] + dx, c[1] + dy), [])
            idx = None
            for i in sorted(candidates):
                if work is not None:
                    work["near_dup_checks"] = \
                        work.get("near_dup_checks", 0) + 1
                if _segments_near_duplicate(
                        deduped[i][1], entry[1],
                        stats[i], entry_stats):
                    idx = i
                    break
        if idx is not None:
            kept = deduped[idx]
            if entry[0] < kept[0] - 1e-9 or (
                    abs(entry[0] - kept[0]) <= 1e-9
                    and entry[2] == "area"
                    and kept[2] != "area"):
                old_cell = cell(stats[idx][0])
                buckets[old_cell] = [
                    i for i in buckets.get(old_cell, [])
                    if i != idx]
                deduped[idx] = entry
                stats[idx] = entry_stats
                buckets.setdefault(
                    cell(entry_stats[0]), []).append(idx)
            index_by_key[key] = idx
        else:
            index_by_key[key] = len(deduped)
            buckets.setdefault(
                cell(entry_stats[0]), []).append(len(deduped))
            deduped.append(entry)
            stats.append(entry_stats)
    decorated = [(e[0], segment_origin_distance(e[1]),
                  poly_bbox(e[1])[2], e) for e in deduped]
    decorated.sort(key=lambda d: (d[0], d[1], d[2]))
    return [d[3][1] for d in decorated[:MAX_SEGMENTS]]

def simplify_area_display(ring, near, inside, budget=None):
    """area 顯示抽稀 ≤8 點保最近邊（鏡像
    RoadAhead.simplifyAreaDisplay）：保護入路邊端點（已在
    路面內保護離原點最近兩點），Visvalingam 最小耳逐點
    移除，弦不自交、中心線入點不漂移 >0.01m；弦與原
    折線鏈累計偏差 >0.3m 的移除不准（凹口不被弦填
    假覆蓋）；排序/試探/偏差鏈扣工作量預算（budget
    [剩餘] 全輪共享＋單段子上限），超支回 [] 只不畫
    該段。減不到 8 點或退化回 []。"""
    if len(ring) < 3 or len(ring) > 1024:
        return []
    if budget is None:
        budget = [AREA_SIMPLIFY_WORK_BUDGET]
    spent = [0]
    exhausted = [False]
    def spend(count):
        budget[0] -= count
        spent[0] += count
        if budget[0] < 0 or \
                spent[0] > AREA_SIMPLIFY_WORK_PER_SEGMENT:
            exhausted[0] = True
            return False
        return True
    orig = list(ring)
    pts = list(ring)
    orig_idx = list(range(len(ring)))
    protected = [False] * len(pts)
    if inside:
        order = sorted(range(len(pts)),
                       key=lambda i: math.hypot(*pts[i]))
        for i in order[:2]:
            protected[i] = True
    elif near <= DISPLAY_ROAD_M:
        for i in range(len(pts)):
            a, b = pts[i], pts[(i + 1) % len(pts)]
            if (a[0] < 0) != (b[0] < 0):
                t = (0 - a[0]) / (b[0] - a[0])
                if abs(a[1] + t * (b[1] - a[1]) - near) <= 1e-6:
                    protected[i] = True
                    protected[(i + 1) % len(pts)] = True
                    break
            elif a[0] == 0 and abs(a[1] - near) <= 1e-6:
                protected[i - 1] = True
                protected[i] = True
                protected[(i + 1) % len(pts)] = True
                break
    # 共線中間點單趟移除（鏡像 Swift，逐點重掃 O(n²)）
    if len(pts) > 3:
        if not spend(len(pts)):
            return []
        kept = [(pts[i], protected[i], orig_idx[i])
                for i in range(len(pts))
                if protected[i] or not _point_on_segment(
                    pts[i], pts[i - 1],
                    pts[(i + 1) % len(pts)])]
        if len(kept) >= 3:
            pts = [k[0] for k in kept]
            protected = [k[1] for k in kept]
            orig_idx = [k[2] for k in kept]
    def entry_ok(trial):
        if inside:
            return contains_origin(trial)
        if near > DISPLAY_ROAD_M:
            return True
        return any(abs(lo - near) <= 0.01 and hi > lo
                   for lo, hi in centerline_intervals(trial))
    def deviation_ok(prev, nxt):
        a, b = pts[prev], pts[nxt]
        dx, dy = b[0] - a[0], b[1] - a[1]
        len2 = dx * dx + dy * dy
        k = (orig_idx[prev] + 1) % len(orig)
        steps = 0
        while k != orig_idx[nxt]:
            steps += 1
            if steps > len(orig):
                return False
            pt = orig[k]
            if len2 > 0:
                t = min(max(((pt[0] - a[0]) * dx
                             + (pt[1] - a[1]) * dy) / len2,
                            0), 1)
                dist = math.hypot(pt[0] - (a[0] + t * dx),
                                  pt[1] - (a[1] + t * dy))
            else:
                dist = math.hypot(pt[0] - a[0], pt[1] - a[1])
            if dist > SIMPLIFY_MAX_DEVIATION_M + 1e-9:
                spend(steps)
                return False
            k = (k + 1) % len(orig)
        return spend(steps)
    while len(pts) > 8:
        if not spend(len(pts) * 4):
            return []
        ears = [abs(_cross(pts[i - 1], pts[i],
                           pts[(i + 1) % len(pts)]))
                for i in range(len(pts))]
        cand = sorted(range(len(pts)), key=lambda i: ears[i])
        removed = False
        for i in cand:
            if protected[i]:
                continue
            if exhausted[0]:
                return []
            n = len(pts)
            prev, nxt = (i - 1) % n, (i + 1) % n
            if not deviation_ok(prev, nxt):
                if exhausted[0]:
                    return []
                continue
            if not spend(n * 2):
                return []
            a, b = pts[prev], pts[nxt]
            bad = False
            for j in range(n):
                if j in (i, prev, nxt, (i - 2) % n):
                    continue
                if _segments_intersect(a, b, pts[j],
                                       pts[(j + 1) % n]):
                    bad = True
                    break
            if bad:
                continue
            trial = pts[:i] + pts[i + 1:]
            if not entry_ok(trial):
                continue
            del pts[i]
            del protected[i]
            del orig_idx[i]
            removed = True
            break
        if not removed:
            break
    if len(pts) < 3 or len(pts) > 8 \
            or abs(_signed_area2(pts)) <= 2e-9:
        return []
    if any(not (math.isfinite(pt[0]) and math.isfinite(pt[1]))
           or abs(pt[0]) > DISPLAY_LAT_M + 1e-9
           or pt[1] < DISPLAY_FWD_MIN_M - 1e-9
           or pt[1] > DISPLAY_ROAD_M + 1e-9 for pt in pts):
        return []
    return pts

def entry_angle_deg(poly, entry_fwd, fallback=90.0):
    """入路邊夾角（鏡像 RoadAhead.entryAngleDeg）：
    中心線入路點所在邊與前向夾角，斜交穿越=路段
    夾角、同向起點入路=端蓋夾角≈90−路段夾角。"""
    best = None
    for a, b in zip(poly, poly[1:] + poly[:1]):
        if (a[0] < 0) != (b[0] < 0):
            t = (0 - a[0]) / (b[0] - a[0])
            f = a[1] + t * (b[1] - a[1])
        elif a[0] == 0:
            f = a[1]
        else:
            continue
        angle = math.degrees(math.atan2(abs(b[0] - a[0]),
                                        abs(b[1] - a[1])))
        diff = abs(f - entry_fwd)
        if best is None or diff < best[0]:
            best = (diff, angle)
    return best[1] if best else fallback

def nearest_edge_angle_deg(poly):
    """已在路面內以離原點最近邊夾角代表路角
    （鏡像 RoadAhead.nearestEdgeAngleDeg）。"""
    best = None
    for a, b in zip(poly, poly[1:] + poly[:1]):
        dx, dy = b[0] - a[0], b[1] - a[1]
        len2 = dx * dx + dy * dy
        t = (min(max(-(a[0] * dx + a[1] * dy) / len2, 0), 1)
             if len2 > 0 else 0)
        dist = math.hypot(a[0] + t * dx, a[1] + t * dy)
        if best is None or dist < best[0]:
            best = (dist, math.degrees(
                math.atan2(abs(dx), abs(dy))))
    return best[1] if best else 90.0

def centerline_polygons(points, half_width):
    """中心線折線逐段路面多邊形（鏡像 Swift
    centerlinePolygons，第32項前半）：miter 接頭
    共用頂點偏移點（法線角平分線、長
    half/cos(半轉角) 封頂 MITER_LIMIT_RATIO×half），
    相鄰段共用接頭邊、彎道外側無 butt-cap 楔形
    缺口；way 兩端 butt、閉合環首尾接頭。退化段
    （長≤0.01）回 None；短段 miter 四邊形自交/
    翻面退回 butt 矩形。"""
    if len(points) < 2:
        return []
    edge_count = len(points) - 1
    dirs = []
    for i in range(edge_count):
        dx = points[i + 1][0] - points[i][0]
        dy = points[i + 1][1] - points[i][1]
        length = math.hypot(dx, dy)
        dirs.append((dx / length, dy / length)
                    if length > 0.01 else None)
    def butt(i):
        if dirs[i] is None:
            return None
        nx, ny = -dirs[i][1] * half_width, \
            dirs[i][0] * half_width
        a, b = points[i], points[i + 1]
        return [(a[0] + nx, a[1] + ny),
                (b[0] + nx, b[1] + ny),
                (b[0] - nx, b[1] - ny),
                (a[0] - nx, a[1] - ny)]
    if not math.isfinite(half_width) or half_width <= 0:
        return [butt(i) for i in range(edge_count)]
    closed = len(points) >= 4 and math.hypot(
        points[0][0] - points[edge_count][0],
        points[0][1] - points[edge_count][1]) <= 1e-9
    offsets = []
    for v in range(edge_count + 1):
        prev = dirs[v - 1] if v > 0 else \
            (dirs[edge_count - 1] if closed else None)
        nxt = dirs[v] if v < edge_count else \
            (dirs[0] if closed else None)
        def normal(d):
            return (-d[1], d[0])
        if prev is not None and nxt is not None:
            n1, n2 = normal(prev), normal(nxt)
            sx, sy = n1[0] + n2[0], n1[1] + n2[1]
            sum_len = math.hypot(sx, sy)
            if sum_len <= 1e-9:
                offsets.append((n2[0] * half_width,
                                n2[1] * half_width))
            else:
                mx, my = sx / sum_len, sy / sum_len
                cos_half = mx * n1[0] + my * n1[1]
                scale = half_width / max(
                    cos_half, 1.0 / MITER_LIMIT_RATIO)
                offsets.append((mx * scale, my * scale))
        elif prev is not None:
            n = normal(prev)
            offsets.append((n[0] * half_width,
                            n[1] * half_width))
        elif nxt is not None:
            n = normal(nxt)
            offsets.append((n[0] * half_width,
                            n[1] * half_width))
        else:
            offsets.append((0.0, 0.0))
    out = []
    for i in range(edge_count):
        fallback = butt(i)
        if fallback is None:
            out.append(None)
            continue
        a, b = points[i], points[i + 1]
        oa, ob = offsets[i], offsets[i + 1]
        quad = [(a[0] + oa[0], a[1] + oa[1]),
                (b[0] + ob[0], b[1] + ob[1]),
                (b[0] - ob[0], b[1] - ob[1]),
                (a[0] - oa[0], a[1] - oa[1])]
        area2 = _signed_area2(quad)
        if abs(area2) <= 1e-9 \
                or (area2 < 0) != (_signed_area2(fallback) < 0) \
                or _segments_intersect(
                    quad[0], quad[1], quad[2], quad[3]) \
                or _segments_intersect(
                    quad[1], quad[2], quad[3], quad[0]):
            out.append(fallback)
        else:
            out.append(quad)
    return out

def evaluate_detail(ways, heading=0.0, angle_state=None,
                    trigger_state=None, accuracy_m=0.0,
                    cache_incomplete=False,
                    dropped_nearest_dist_from_center_m=None,
                    incomplete_relevance_unknown=False,
                    stride_max_deviation_m=None,
                    stride_deviation_dist_from_center_m=None,
                    user_dist_from_center_m=0.0,
                    heading_accuracy_deg=None,
                    covered_work_budget=None):
    # ways 元素：(enu, width[, is_area[, width_source
    # [, highway[, holes]]]])；area 先掃、中心線後掃
    # （鏡像 Swift evaluateDetailed 順序，同距 area
    # 優先）；同路 area＋中心線雙表示關聯去重只採
    # area（SegmentKey 快取＋邊測試預算 fail-open）。
    # record bbox 建構算一次共用，空間 cull 不交
    # 相關盒者不進 depth/side/qualifying/display
    # （seen/angle 照插保遲滯鏈）。兩級 incomplete：
    # parse 丟棄 classify_incomplete、evaluate 隔離
    # 以 bbox 交決策區判級。回傳 dict 另含
    # incomplete_far/incomplete_relevant/work 計數。
    if angle_state is None:
        angle_state = {}
    if trigger_state is None:
        trigger_state = {}
    trigger_state.setdefault("centerline_latched", set())
    trigger_state.setdefault("side_latched", set())
    trigger_state.setdefault("on_road_latched", False)
    records, surfaces = [], []
    seen, seen_keys = set(), set()
    bounded = list(enumerate(ways[:MAX_WAYS]))
    # 依 bbox 原點距離排序（近→遠，預算先花近處；
    # 排序只影響優先序，判級用全點 bbox）。
    def approx_dist(way):
        pts = way[0][:MAX_POINTS_PER_WAY]
        if not pts:
            return math.inf
        box = (min(x for x, _ in pts), max(x for x, _ in pts),
               min(y for _, y in pts), max(y for _, y in pts))
        return bbox_origin_distance(box)
    bounded.sort(key=lambda item: approx_dist(item[1]))
    ordered = [(i, w) for i, w in bounded
               if len(w) > 2 and w[2]] + \
        [(i, w) for i, w in bounded
         if not (len(w) > 2 and w[2])]
    clean_budget = [AREA_CLEAN_WORK_BUDGET]
    simplify_budget = [AREA_SIMPLIFY_WORK_BUDGET]
    covered_budget = [COVERED_WORK_BUDGET
                      if covered_work_budget is None
                      else covered_work_budget]
    covered_exhausted = [False]
    covered_cache = {}
    work = {"culled": 0, "covered_checks": 0,
            "covered_cache_hits": 0, "clean_exhausted": 0,
            "simplify_miss": 0, "near_dup_checks": 0,
            "records": 0}
    incomplete_far, incomplete_relevant = \
        classify_incomplete(
            incomplete=cache_incomplete,
            dropped_nearest_dist_from_center_m=
                dropped_nearest_dist_from_center_m,
            relevance_unknown=incomplete_relevance_unknown,
            stride_max_deviation_m=stride_max_deviation_m,
            stride_deviation_dist_from_center_m=
                stride_deviation_dist_from_center_m,
            user_dist_from_center_m=user_dist_from_center_m,
            accuracy_m=accuracy_m)
    edge_budget = [MAX_TOTAL_POINTS]
    # 預算分級保留：area/centerline 各保留一半
    # （只有一類時可用全額），不互相餓死。
    has_centerline = any(not (len(w) > 2 and w[2])
                         for _i, w in bounded)
    area_edge_budget = [MAX_TOTAL_POINTS // 2
                        if has_centerline
                        else MAX_TOTAL_POINTS]
    area_edge_used = [0]
    def note_incomplete(box):
        nonlocal incomplete_far, incomplete_relevant
        if box is not None and not \
                bbox_intersects_decision(
                    box, accuracy_m, heading_accuracy_deg):
            incomplete_far = True
        else:
            incomplete_relevant = True
    if len(ways) > MAX_WAYS:
        note_incomplete(None)
    def full_bbox(enu, holes_enu):
        # 全點＋全部 holes 串流 bbox（不用 prefix）；
        # 掃描上限 8192，超限/非有限回 None 未知。
        pts = []
        count = 0
        for ring in [enu] + list(holes_enu):
            for e, n in ring:
                count += 1
                if count > 8192 or not (
                        math.isfinite(e)
                        and math.isfinite(n)):
                    return None
                pts.append(to_user(e, n, heading))
        return poly_bbox(pts) if pts else None
    def covered_by_area(key, a, b, highway, half_width_m):
        # 回傳 (covered, unknown)；unknown=預算耗盡
        # fail-open＋Relevant，onRoad fail-closed。
        if key in covered_cache:
            work["covered_cache_hits"] += 1
            return covered_cache[key], False
        work["covered_checks"] += 1
        result = centerline_covered_by_area(
            a, b, highway, surfaces, covered_budget,
            covered_exhausted, half_width_m=half_width_m)
        if covered_exhausted[0]:
            note_incomplete(None)
            return result, True
        covered_cache[key] = result
        return result, False
    for way_idx, way in ordered:
        enu, width = way[0], way[1]
        width_source = way[3] if len(way) > 3 else "default"
        highway = way[4] if len(way) > 4 else ""
        if len(way) > 2 and way[2]:
            if not enu:
                note_incomplete(None)
                continue
            raw_holes_enu = way[5] if len(way) > 5 else []
            raw_poly = [to_user(e, n, heading)
                        for e, n in enu[:MAX_POINTS_PER_WAY]]
            raw_box = full_bbox(enu, raw_holes_enu)
            # 決策區＋邊距外不做 clean（已證明無關）。
            if raw_box is not None and not \
                    bbox_intersects_relevant(raw_box) and not \
                    bbox_intersects_decision(
                        raw_box, accuracy_m,
                        heading_accuracy_deg):
                work["culled"] += 1
                continue
            if area_edge_budget[0] <= 0:
                note_incomplete(raw_box)
                continue
            if len(raw_holes_enu) > MAX_HOLES_PER_WAY or \
                    sum(len(h) for h in raw_holes_enu) \
                    > MAX_HOLE_POINTS_PER_WAY:
                # 洞超限整 way 隔離＋標 incomplete 判級。
                note_incomplete(raw_box)
                continue
            if len(enu) > MAX_POINTS_PER_WAY:
                note_incomplete(raw_box)
            way_edge_cost = min(len(enu),
                                MAX_POINTS_PER_WAY) + sum(
                len(h) for h in raw_holes_enu)
            area_edge_budget[0] -= way_edge_cost
            area_edge_used[0] += way_edge_cost
            edge_budget[0] -= way_edge_cost
            # clean 單 way 子上限，實際花費回扣共享。
            way_budget = [min(clean_budget[0],
                              AREA_CLEAN_WORK_PER_WAY)]
            way_start = way_budget[0]
            lobes, discarded = \
                clean_area_polygons_detailed(
                    raw_poly, way_budget)
            if way_budget[0] < 0:
                work["clean_exhausted"] += 1
                note_incomplete(raw_box)
            elif discarded:
                note_incomplete(raw_box)
            if not lobes:
                clean_budget[0] -= way_start - way_budget[0]
                if not discarded and raw_box is not None \
                        and bbox_intersects_decision(
                            raw_box, accuracy_m,
                            heading_accuracy_deg):
                    note_incomplete(raw_box)
                continue
            holes, hole_invalid = [], False
            for raw_hole_enu in raw_holes_enu:
                raw_hole = [to_user(e, n, heading)
                            for e, n in raw_hole_enu]
                cleaned, hole_discarded = \
                    clean_area_polygons_detailed(
                        raw_hole, way_budget)
                if way_budget[0] < 0:
                    work["clean_exhausted"] += 1
                    note_incomplete(raw_box)
                if ring_has_area(raw_hole) and (
                        not cleaned or hole_discarded):
                    hole_invalid = True
                    break
                holes += cleaned
            clean_budget[0] -= way_start - way_budget[0]
            if hole_invalid:
                note_incomplete(raw_box)
                continue
            # 洞歸屬幾何包含判（centroid 或頂點過半）；
            # ownerless/跨 lobe/部分在外＝不明：標
            # incomplete 且洞套所有 bbox 相交 lobe
            # 扣除（島不是車道，不宣稱 onRoad）。
            holes_by_lobe = [[] for _ in lobes]
            for hole in holes:
                centroid = _segment_centroid_area(hole)[0]
                owners, inside_count = [], 0
                for i, lobe in enumerate(lobes):
                    cnt = sum(1 for pt in hole
                              if point_in_polygon(pt, lobe))
                    inside_count += cnt
                    if point_in_polygon(centroid, lobe) \
                            or cnt * 2 >= len(hole):
                        owners.append(i)
                uncertain = (not owners or len(owners) > 1
                             or inside_count < len(hole))
                if uncertain:
                    note_incomplete(poly_bbox(hole))
                    hole_box = poly_bbox(hole)
                    for i, lobe in enumerate(lobes):
                        if bbox_intersects(
                                poly_bbox(lobe), hole_box[0],
                                hole_box[1], hole_box[2],
                                hole_box[3]):
                            holes_by_lobe[i].append(hole)
                else:
                    for owner in owners:
                        holes_by_lobe[owner].append(hole)
            for lobe_idx, poly in enumerate(lobes):
                lobe_holes = holes_by_lobe[lobe_idx]
                principal = area_principal(poly)
                box = poly_bbox(poly)
                inside = bbox_contains_origin(box) and \
                    contains_origin(poly, lobe_holes)
                angle = principal[0] if principal \
                    and principal[1] >= 1.8 else 90.0
                angle_ok = area_angle_allows(
                    poly, inside, principal, box)
                # coverEligible：front/inside/淺角側邊
                # 證據才抑制；不合格斜交不雙否決。
                surfaces.append((
                    poly, highway,
                    principal[2] if principal else None,
                    principal[1] if principal else 0,
                    box, lobe_holes,
                    inside or angle_ok))
                key = (way_idx, -(lobe_idx + 1))
                seen_keys.add(key)
                if not bbox_intersects_relevant(box):
                    work["culled"] += 1
                    continue
                hole_in_display = any(
                    bbox_intersects(
                        poly_bbox(hole), -DISPLAY_LAT_M,
                        DISPLAY_LAT_M, DISPLAY_FWD_MIN_M,
                        DISPLAY_ROAD_M)
                    and len(clip_display(hole)) >= 3
                    and abs(_signed_area2(clip_display(hole)))
                    > 2e-9 for hole in lobe_holes)
                records.append({
                    "poly": poly, "holes": lobe_holes,
                    "bbox": box, "key": key,
                    "width_source": "area", "width_m": None,
                    "angle_deg": angle, "is_area": True,
                    "front_eligible": angle_ok
                        and not shallow_side_only(
                            poly, angle, inside),
                    "inside": inside, "way_idx": way_idx,
                    "hole_in_display": hole_in_display,
                    "covered_unknown": False})
            continue
        # centerline 預算保留：總額扣 area 實際用量
        # （area 已封頂半額，至少半額可用）。
        centerline_budget = edge_budget
        if centerline_budget[0] <= 0:
            note_incomplete(bbox_expand(
                full_bbox(enu, []) or (0, 0, 0, 0),
                width / 2 * MITER_LIMIT_RATIO)
                if full_bbox(enu, []) is not None else None)
            continue
        point_count = min(len(enu), MAX_POINTS_PER_WAY)
        if point_count < 2:
            continue
        trunc_box = full_bbox(enu, [])
        if trunc_box is not None:
            trunc_box = bbox_expand(
                trunc_box, width / 2 * MITER_LIMIT_RATIO)
        if len(enu) > MAX_POINTS_PER_WAY:
            note_incomplete(trunc_box)
        edge_count = min(point_count - 1,
                         centerline_budget[0])
        if edge_count < point_count - 1:
            note_incomplete(trunc_box)
        edge_budget[0] -= edge_count
        # miter 接頭逐段多邊形（彎道外側無楔形缺口）
        pts = [to_user(e, n, heading)
               for e, n in enu[:edge_count + 1]]
        polys = centerline_polygons(pts, width / 2)
        for seg_idx in range(edge_count):
            a, b = pts[seg_idx], pts[seg_idx + 1]
            dx, dy = b[0]-a[0], b[1]-a[1]
            length = math.hypot(dx, dy)
            poly = polys[seg_idx]
            if length <= 0.01 or poly is None:
                continue
            angle = math.degrees(math.atan2(abs(dx), abs(dy)))
            box = poly_bbox(poly)
            overlap = min(box[1], CORRIDOR_HALF) \
                - max(box[0], -CORRIDOR_HALF)
            key = (way_idx, seg_idx)
            seen.add(key)
            seen_keys.add(key)
            mode = next_angle_mode(
                angle_state.get(key), angle, overlap)
            if mode is None:
                angle_state.pop(key, None)
            else:
                angle_state[key] = mode
            if not bbox_intersects_relevant(box):
                work["culled"] += 1
                continue
            inside = bbox_contains_origin(box) and \
                contains_origin(poly)
            covered, covered_unknown = (False, False)
            if mode is not None or inside or overlap > 0:
                covered, covered_unknown = covered_by_area(
                    key, a, b, highway, width / 2)
                if covered:
                    continue
            records.append({
                "poly": poly, "holes": [], "bbox": box,
                "key": key,
                "width_source": width_source, "width_m": width,
                "angle_deg": angle, "is_area": False,
                "front_eligible": mode is not None
                and not shallow_side_only(poly, angle, inside),
                "inside": inside, "way_idx": way_idx,
                "hole_in_display": False,
                "center_a": a, "center_b": b,
                "highway": highway,
                "covered_unknown": covered_unknown})
    work["records"] = len(records)
    work["covered_exhausted"] = covered_exhausted[0]
    work["covered_budget_left"] = covered_budget[0]
    # covered unknown 段不進 onRoad 閂（fail-closed）。
    depths = [(-2.0 if r.get("covered_unknown")
               else signed_depth_origin(r["poly"], r["holes"],
                                        r["bbox"]))
              for r in records]
    depth = max(depths, default=-2.0)
    trigger_state["on_road_latched"] = update_on_road_latch(
        trigger_state["on_road_latched"], depth)
    on_road = trigger_state["on_road_latched"]
    raw_inside = any(r["inside"]
                     and not r.get("covered_unknown")
                     for r in records)
    out, nearest = [], None
    def append_candidate(entry):
        # 候選定期封頂（鏡像 Swift appendCandidate）：
        # 達 512 只留最近 MAX_SEGMENTS 段 entry，
        # 候選陣列與排序成本有界、最終最近段不變。
        out.append(entry)
        if len(out) >= 512:
            kept_polys = nearest_segments(out, work)
            kept_ids = {id(poly) for poly in kept_polys}
            out[:] = [e for e in out
                      if id(e[1]) in kept_ids]
    nearest_info = None
    on_road_info = None
    def make_info(distance_m, angle_deg, width_m, source,
                  way_idx):
        return {
            "distance_m": distance_m,
            "angle_deg": angle_deg,
            "width_m": width_m,
            "width_source": source,
            "width_error_coeff":
                WIDTH_ERROR_COEFF.get(source, 0.35),
            "way_id": way_idx, "is_area": source == "area"}
    def consider(distance_m, angle_deg, width_m, source,
                 way_idx):
        nonlocal nearest_info
        if nearest_info is None or \
                distance_m < nearest_info["distance_m"] - 1e-9 or (
                    abs(distance_m
                        - nearest_info["distance_m"]) <= 1e-9
                    and source == "area"
                    and nearest_info["width_source"] != "area"):
            nearest_info = make_info(
                distance_m, angle_deg, width_m, source, way_idx)
    def note_on_road(angle_deg, width_m, source, way_idx):
        nonlocal on_road_info
        if on_road_info is None or (
                source == "area"
                and on_road_info["width_source"] != "area"):
            on_road_info = make_info(
                0.0, angle_deg, width_m, source, way_idx)
    for record in records:
        if record["inside"] and not record.get(
                "covered_unknown"):
            angle = nearest_edge_angle_deg(record["poly"]) \
                if record["is_area"] else record["angle_deg"]
            consider(0.0, angle, record["width_m"],
                     record["width_source"], record["way_idx"])
            note_on_road(angle, record["width_m"],
                         record["width_source"],
                         record["way_idx"])
    front_idx = [i for i, r in enumerate(records)
                 if r["front_eligible"]]
    quals = centerline_qualifying(
        [records[i]["poly"] for i in front_idx],
        keys=[records[i]["key"] for i in front_idx],
        latched=trigger_state["centerline_latched"],
        holes_list=[records[i]["holes"] for i in front_idx],
        bboxes=[records[i]["bbox"] for i in front_idx])
    intervals_cache = {}
    def intervals_of(ri):
        if ri not in intervals_cache:
            record = records[ri]
            intervals_cache[ri] = centerline_intervals(
                record["poly"], record["holes"])
        return intervals_cache[ri]
    # latch 只認 contributor，touches 只顯示。
    trigger_state["centerline_latched"] = {
        records[front_idx[fi]]["key"]
        for _near, _lo, _hi, contrib, _disp in quals
        for fi in contrib}
    displayed = set()
    # 鄰段補齊對象：合格/已在路面的中心線 way →
    # 入路距離（鏡像 Swift displayWayNear）。
    display_way_near = {}
    for near, lo, hi, contrib, idxs in quals:
        nearest = near if nearest is None else min(nearest, near)
        def entry_diff(fi, lo=lo):
            diffs = [abs(iv[0] - lo)
                     for iv in intervals_of(front_idx[fi])]
            return min(diffs) if diffs else math.inf
        if contrib:
            record = records[front_idx[min(contrib,
                                           key=entry_diff)]]
            consider(near, entry_angle_deg(
                record["poly"], lo, record["angle_deg"]),
                record["width_m"], record["width_source"],
                record["way_idx"])
        for fi in contrib:
            record = records[front_idx[fi]]
            if not record["is_area"]:
                display_way_near[record["way_idx"]] = min(
                    display_way_near.get(
                        record["way_idx"], math.inf), near)
        for fi in idxs:
            ri = front_idx[fi]
            record = records[ri]
            if ri in displayed:
                continue
            displayed.add(ri)
            if record["is_area"]:
                if record["hole_in_display"]:
                    continue
                own_near = min(
                    (max(0.0, iv[0]) for iv in intervals_of(ri)
                     if iv[1] > 1e-9), default=near)
                sampled = simplify_area_display(
                    clip_display(record["poly"]), own_near,
                    record["inside"], simplify_budget) \
                    if bbox_intersects(
                        record["bbox"], -DISPLAY_LAT_M,
                        DISPLAY_LAT_M, DISPLAY_FWD_MIN_M,
                        DISPLAY_ROAD_M) else []
                if len(sampled) < 3:
                    # simplify 耗盡只 diag 不標 incomplete。
                    work["simplify_miss"] += 1
                if len(sampled) >= 3:
                    append_candidate((near, sampled, "area"))
            else:
                clipped_disp = clip_display(record["poly"])
                if len(clipped_disp) >= 3:
                    append_candidate((near, clipped_disp,
                                record["width_source"]))
    for record in records:
        if record["inside"] and not record["is_area"] \
                and not record.get("covered_unknown"):
            display_way_near[record["way_idx"]] = 0.0
    for ri, record in enumerate(records):
        if not record["inside"] or ri in displayed:
            continue
        displayed.add(ri)
        if record["is_area"]:
            if record["hole_in_display"]:
                continue
            sampled = simplify_area_display(
                clip_display(record["poly"]), 0.0, True,
                simplify_budget)
            if len(sampled) < 3:
                work["simplify_miss"] += 1
            if len(sampled) >= 3:
                append_candidate((0.0, sampled, "area"))
        else:
            clipped_disp = clip_display(record["poly"])
            if len(clipped_disp) >= 3:
                append_candidate((0.0, clipped_disp,
                            record["width_source"]))
    # 鄰段補齊（第32項前半，鏡像 Swift）：合格/所在
    # way 其餘中心線段與顯示裁剪有交集就畫，不再
    # 只有跨中心線那截；area 覆蓋者仍抑制，未合格
    # way 不擴展。封頂排序同 nearest_segments。
    for ri, record in enumerate(records):
        if ri in displayed or record["is_area"] \
                or record["way_idx"] not in display_way_near:
            continue
        if not bbox_intersects(
                record["bbox"], -DISPLAY_LAT_M,
                DISPLAY_LAT_M, DISPLAY_FWD_MIN_M,
                DISPLAY_ROAD_M):
            continue
        if covered_by_area(
                record["key"], record["center_a"],
                record["center_b"], record["highway"],
                (record["width_m"] or 0) / 2)[0]:
            continue
        clipped_disp = clip_display(record["poly"])
        if len(clipped_disp) >= 3:
            displayed.add(ri)
            append_candidate((display_way_near[record["way_idx"]],
                        clipped_disp,
                        record["width_source"]))
    side_hint = None
    if on_road or raw_inside:
        trigger_state["side_latched"] = set()
    else:
        qualified_way_ids = {
            key[0] for key in
            trigger_state["centerline_latched"]}
        candidates = []
        for record in records:
            if record["inside"] or \
                    record["way_idx"] in qualified_way_ids:
                continue
            hint = side_hint_candidate(
                record["poly"], record["angle_deg"],
                record["key"] in trigger_state["side_latched"],
                record["holes"], record["bbox"])
            if hint is not None:
                candidates.append((record["key"], hint))
        trigger_state["side_latched"] = {
            key for key, _hint in candidates}
        if candidates:
            side_hint = min(
                (hint for _key, hint in candidates),
                key=lambda h: (h["shallow"], h["front_fwd_m"],
                               abs(h["edge_lat_m"])))
    for key in list(angle_state):
        if key not in seen:
            del angle_state[key]
    trigger_state["centerline_latched"] &= seen_keys
    trigger_state["side_latched"] &= seen_keys
    if on_road or raw_inside:
        nearest = 0.0
        if on_road_info is None and records and \
                max(depths, default=-2.0) > 0:
            record = records[max(
                range(len(records)), key=lambda i: depths[i])]
            note_on_road(record["angle_deg"],
                         record["width_m"],
                         record["width_source"],
                         record["way_idx"])
        if on_road and on_road_info is not None:
            nearest_info = on_road_info
        elif nearest_info is not None:
            nearest_info = dict(nearest_info, distance_m=0.0)
        else:
            nearest_info = on_road_info
    work["covered_exhausted"] = covered_exhausted[0]
    work["covered_budget_left"] = covered_budget[0]
    return {"segs": nearest_segments(out, work),
            "nearest": nearest,
            "on_road": on_road, "nearest_info": nearest_info,
            "on_road_info": on_road_info,
            "on_road_depth_m": depth, "side_hint": side_hint,
            "incomplete_far": incomplete_far,
            "incomplete_relevant": incomplete_relevant,
            "work": work}

def evaluate_full(ways, heading=0.0, angle_state=None,
                  trigger_state=None):
    result = evaluate_detail(ways, heading, angle_state,
                             trigger_state)
    return (result["segs"], result["nearest"],
            result["on_road"], result["nearest_info"],
            result["on_road_info"])

def evaluate(ways, heading=0.0, angle_state=None,
             trigger_state=None):
    segs, nearest, on_road, _info, _on_info = evaluate_full(
        ways, heading, angle_state, trigger_state)
    return segs, nearest, on_road

def _parse_float(value):
    try:
        v = float(value)
    except (TypeError, ValueError):
        return None
    return v if math.isfinite(v) else None

DEFAULT_WIDTH = {"trunk": 13, "primary": 12, "secondary": 10,
                 "tertiary": 7, "unclassified": 5.6, "service": 5.6,
                 "residential": 4.5, "living_street": 4,
                 "trunk_link": 6.5, "primary_link": 6,
                 "secondary_link": 5, "tertiary_link": 4.5,
                 "cycleway": 3.0, "path": 3.0, "track": 3.5}
LANE_WIDTH = {"trunk": 3.25, "trunk_link": 3.25,
              "primary": 3.0, "primary_link": 3.0,
              "secondary": 3.0, "secondary_link": 3.0,
              "tertiary": 3.0, "tertiary_link": 3.0}

MIN_PLAUSIBLE_WIDTH_M = 1.8
MAX_PLAUSIBLE_WIDTH_M = 60.0
MAX_PLAUSIBLE_LANES = 16
# 車道數等級上限（鏡像 RoadAhead.maxLanes）：超限整組
# lanes 拒絕 fallback，不 clamp；trunk 保留 16。
MAX_LANES = {"trunk": 16, "primary": 12, "secondary": 10,
             "tertiary": 8, "trunk_link": 8,
             "unclassified": 6, "residential": 6,
             "primary_link": 6, "secondary_link": 6,
             "service": 4, "tertiary_link": 4,
             "living_street": 3}
def max_lanes(highway):
    return MAX_LANES.get(highway, 8)

_FULLWIDTH = {0x3000: " "}
_FULLWIDTH.update({0xFF01 + i: chr(0x21 + i) for i in range(94)})
def normalize_fullwidth(s):
    return str(s).translate(_FULLWIDTH)

def parse_length_m(raw):
    """鏡像 RoadAhead.parseLengthM：單位/小數逗號/約值/
    全形數字/範圍多值取最大、裸端繼承相鄰明示單位
    （18-20ft=20ft、550-600cm=6m）；全字串吻合，
    雜字/負值/指數拒絕。"""
    if raw is None:
        return None
    s = normalize_fullwidth(raw).strip().lower()
    s = s.replace(" ", "").replace("\t", "")
    if s[:1] in ("~", "≈"):
        s = s[1:]
    if not s or s[0] in "-+":
        return None
    for sep in (";", "–", "—", "-"):
        if sep in s:
            parts = s.split(sep)
            if len(parts) < 2:
                return None
            def explicit_unit(part):
                p = part[1:] if part[:1] in ("~", "≈") else part
                if "'" in p or "ft" in p:
                    return "ft"
                for suffix in ("millimeters", "millimetres",
                               "centimeters", "centimetres",
                               "metres", "meters", "metre",
                               "meter", "inches", "inch",
                               "feet", "foot", "mm", "cm",
                               "in", "m", '"'):
                    if p.endswith(suffix):
                        return suffix
                return None
            def is_bare(part):
                p = part[1:] if part[:1] in ("~", "≈") else part
                t = p.replace(",", ".")
                return (bool(t) and t.count(".") <= 1
                        and all(c in "0123456789." for c in t)
                        and any(c in "0123456789" for c in t))
            units = [explicit_unit(p) for p in parts]
            for i, part in enumerate(parts):
                if not is_bare(part):
                    continue
                inherited = next(
                    (u for u in units[i + 1:] if u), None)
                if inherited is None:
                    inherited = next(
                        (u for u in reversed(units[:i]) if u),
                        None)
                if inherited:
                    parts[i] = part + inherited
            vals = [parse_length_m(part) for part in parts]
            if any(v is None for v in vals):
                return None
            return max(vals)
    s = s.replace(",", ".")
    def plain(t):
        if (not t or t.count(".") > 1
                or not all(c in "0123456789." for c in t)
                or not any(c in "0123456789" for c in t)):
            return None
        return float(t)
    def inches_part(rest):
        for suffix in ("inches", "inch", "in", '"'):
            if rest.endswith(suffix):
                rest = rest[:-len(suffix)]
                break
        v = plain(rest)
        return v if v is not None and v < 12 else None
    if "'" in s:
        feet_s, _, rest = s.partition("'")
        feet = plain(feet_s)
        if feet is None:
            return None
        if not rest:
            return feet * 0.3048
        inches = inches_part(rest)
        return None if inches is None else feet*0.3048 + inches*0.0254
    if "ft" in s:
        feet_s, _, rest = s.partition("ft")
        feet = plain(feet_s)
        if feet is None:
            return None
        if not rest:
            return feet * 0.3048
        inches = inches_part(rest)
        return None if inches is None else feet*0.3048 + inches*0.0254
    for suffix, factor in (
            ("millimeters", 0.001), ("millimetres", 0.001),
            ("centimeters", 0.01), ("centimetres", 0.01),
            ("mm", 0.001), ("cm", 0.01),
            ("metres", 1), ("meters", 1), ("metre", 1),
            ("meter", 1), ("inches", 0.0254), ("inch", 0.0254),
            ("feet", 0.3048), ("foot", 0.3048), ("ft", 0.3048),
            ("in", 0.0254), ("m", 1), ('"', 0.0254)):
        if s.endswith(suffix):
            v = plain(s[:-len(suffix)])
            return None if v is None else v * factor
    return plain(s)

def parse_lane_count(raw):
    if raw is None:
        return None
    s = normalize_fullwidth(raw).strip()
    if not s or not all(c in "0123456789" for c in s):
        return None
    v = int(s)
    return v if v <= MAX_PLAUSIBLE_LANES else None

def total_lanes(tags, highway):
    # 總數優先但須在等級上限內；超限/無效改看方向
    # 分項合計（同受上限）救援，都不行回 None。
    cap = max_lanes(highway)
    total = parse_lane_count(tags.get("lanes"))
    if total and total <= cap:
        return total
    parts = [parse_lane_count(tags.get(k)) for k in
             ("lanes:forward", "lanes:backward", "lanes:both_ways")]
    parts = [v for v in parts if v is not None]
    if not parts:
        return None
    total = sum(parts)
    return total if 0 < total <= cap else None

def is_single_carriageway(tags):
    # oneway 本身不是分隔證據（台灣整條單行道全寬）；
    # 須 dual_carriageway/divided、圓環，或 oneway
    # 加等級上限內的車道數證據才算單一車道面。
    def val(k):
        return str(tags.get(k, "")).strip().lower()
    if (val("dual_carriageway") in ("yes", "true", "1")
            or val("divided") in ("yes", "true", "1")
            or val("junction") == "roundabout"):
        return True
    if val("oneway") not in ("yes", "true", "1", "-1"):
        return False
    highway = (_tokens(tags.get("highway"))
               or _tokens(tags.get("area:highway"))
               or [""])[0]
    return total_lanes(tags, highway) is not None

def default_width(highway, single_carriageway=False):
    base = DEFAULT_WIDTH.get(highway, 4.5)
    if single_carriageway and highway in (
            "trunk", "primary", "secondary", "tertiary"):
        # 減半下限 4.5：不低於 residential，保等級排序
        return max(base / 2, 4.5)
    return base

def width_estimate_with_source(tags):
    tags = normalize_tags(tags)
    highway = (_tokens(tags.get("highway"))
               or _tokens(tags.get("area:highway"))
               or [""])[0]
    fallback = default_width(highway, is_single_carriageway(tags))
    lanes = total_lanes(tags, highway)
    by_lanes = (lanes * LANE_WIDTH.get(highway, 2.8)
                if lanes else None)
    reference = max(by_lanes or 0, fallback)
    # 實測寬鬆相對檢查 0.25–5 倍參考寬（residential
    # 60、primary 2 拒絕；trunk 60 接受）
    for key, source in (("width:carriageway", "width:carriageway"),
                        ("width", "width")):
        w = parse_length_m(tags.get(key))
        if w is not None and MIN_PLAUSIBLE_WIDTH_M <= w \
                <= MAX_PLAUSIBLE_WIDTH_M \
                and reference * 0.25 <= w <= reference * 5:
            return w, source
    # est 收緊 0.5–2 倍，且有 lanes 時不得窄於
    # lanes/預設候選（lanes 優先，est 只能加寬）
    w = parse_length_m(tags.get("est_width"))
    if (w is not None and MIN_PLAUSIBLE_WIDTH_M <= w
            <= MAX_PLAUSIBLE_WIDTH_M
            and reference * 0.5 <= w <= reference * 2
            and (by_lanes is None or w >= reference)):
        return w, "est_width"
    if by_lanes is not None:
        return (max(by_lanes, fallback),
                "lanes" if by_lanes >= fallback else "default")
    return fallback, "default"

def width_estimate(tags):
    return width_estimate_with_source(tags)[0]

# --- OSM 過濾矩陣（第19項，Swift RoadAhead 同步）---
# 正規化：key 去空白/小寫/全形冒號/連字號與空白轉底線；
# 列舉值小寫、空白與連字號轉底線（drive-through=drive_through、
# living street=living_street）。正規化後重複 key 以 ";" 合併，
# 下游一律限制優先，不靠 dict 順序覆寫。
_ACCESS_RANKS = ("access", "vehicle", "motor_vehicle", "motorcycle")
_ACCESS_ALLOW = {"yes", "permissive", "designated", "official",
                 "public", "discouraged", "allowed", "true", "1", "open"}
_GROUND_NO = {"no", "false", "0", "none"}
_LIFECYCLE_KEYS = {"disused", "abandoned", "razed", "demolished",
                   "destroyed", "removed", "nonexistent",
                   "ruined", "erased", "construction",
                   "proposed", "planned"}
_LIFECYCLE_GONE_PREFIXES = {"disused", "abandoned", "razed",
                            "demolished", "destroyed", "removed",
                            "nonexistent", "ruined", "erased"}
_ENUM_KEYS = {"highway", "area:highway", "service", "amenity",
              "bridge", "tunnel", "covered", "indoor", "location",
              "motorroad", "expressway", "type", "route", "man_made",
              "area"} | _LIFECYCLE_KEYS

def _norm_key(k):
    k = str(k).strip().lower().replace("：", ":")
    k = re.sub(r"\s*:\s*", ":", k)
    k = re.sub(r"[\s\-]+", "_", k)
    k = re.sub(r"_+", "_", k).strip("_:")
    # 連字號 key 變體：motor-cycle→motorcycle、
    # area-highway→area:highway（motor-vehicle 已由上轉
    # motor_vehicle，不需別名）
    if k == "motor_cycle" or k.startswith("motor_cycle:"):
        k = "motorcycle" + k[len("motor_cycle"):]
    if k == "area_highway":
        k = "area:highway"
    return k

def _norm_enum(v):
    v = re.sub(r"[\s\-]+", "_", str(v).strip().lower())
    return re.sub(r"_+", "_", v).strip("_")

def _is_access_key(k):
    return any(k == r or k.startswith(r + ":") for r in _ACCESS_RANKS)

def normalize_tags(tags):
    out = {}
    for k, v in (tags or {}).items():
        nk = _norm_key(k)
        if not nk or v is None:
            continue
        if nk in _ENUM_KEYS or _is_access_key(nk):
            # conditional 值含 @ 與括號條件，只小寫去頭尾空白，
            # token 正規化在解析條件時做。
            nv = (str(v).strip().lower() if nk.endswith(":conditional")
                  else _norm_enum(v))
        else:
            nv = str(v).strip()
        if not nv:
            continue
        out[nk] = out[nk] + ";" + nv if nk in out else nv
    return out

def _tokens(v):
    return [t for t in (_norm_enum(x) for x in str(v or "").split(";"))
            if t]

def _access_value_allows(v):
    """None=未標/無資訊；True=一般可走；False=受限。
    受限含 no/private/destination/delivery/customers/permit/
    agricultural/forestry/emergency/dismount/use_sidepath
    與一切不在 allow 清單的值；多 token 任一受限即受限。
    unknown=mapper 無資訊，直接忽略、不覆蓋其他階層標籤
    （access=yes+motorcycle=unknown 仍收；unknown;no 仍受限）。"""
    toks = [t for t in _tokens(v) if t != "unknown"]
    if not toks:
        return None
    return all(t in _ACCESS_ALLOW for t in toks)

def _conditional_entries(v):
    """條件值切分：括號內 ";" 是 opening_hours 分隔，不切。
    回傳 [(value_token, condition_or_None)]；unknown 值忽略。"""
    parts, depth, cur = [], 0, ""
    for ch in str(v or ""):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth = max(0, depth - 1)
        if ch == ";" and depth == 0:
            parts.append(cur); cur = ""
        else:
            cur += ch
    parts.append(cur)
    out = []
    for part in parts:
        if not part.strip():
            continue
        head, sep, cond = part.partition("@")
        tok = _norm_enum(head)
        if tok and tok != "unknown":
            out.append((tok, cond.strip() if sep else None))
    return out

_WEEKDAYS = {"mo": 0, "tu": 1, "we": 2, "th": 3,
             "fr": 4, "sa": 5, "su": 6}
# 與一般機車無關的車輛屬性條件：尺寸/重量門檻（>）一般機車
# 不會觸發；hazmat/trailer 非一般機車屬性。
_DIMENSION_KEYS = ("weight", "height", "length", "width",
                   "axleload", "axles", "wheels")

def _time_condition_state(s, now):
    """基本時段評估：星期（Mo-Fr、Sa,Su）/時間範圍
    （07:00-09:00、跨夜 22:00-06:00）/24/7，多規則以
    ";" 分隔。回 True=現在生效、False=未生效、None=
    無法解析（日期/PH/sunrise 等，呼叫端降級）。
    同規則內星期與時間取聯集（基本評估，非完整
    opening_hours）；時間起含、迄不含，跨夜迄段屬前一日。"""
    if re.sub(r"\s+", "", s) == "24/7":
        return True
    states = []
    for rule in s.split(";"):
        rule = rule.strip()
        if not rule:
            return None
        weekdays, ranges = set(), []
        for token in rule.split():
            for item in token.split(","):
                if not item:
                    continue
                if ":" in item:
                    m = re.fullmatch(
                        r"(\d{1,2}):(\d{2})-(\d{1,2}):(\d{2})", item)
                    if not m:
                        return None
                    h1, m1, h2, m2 = (int(x) for x in m.groups())
                    if (h1 > 23 or m1 > 59 or h2 > 24 or m2 > 59
                            or (h2 == 24 and m2 != 0)):
                        return None
                    start, end = h1 * 60 + m1, h2 * 60 + m2
                    if start == end:
                        return None
                    ranges.append((start, end))
                else:
                    m = re.fullmatch(
                        r"(mo|tu|we|th|fr|sa|su)"
                        r"(?:-(mo|tu|we|th|fr|sa|su))?", item)
                    if not m:
                        return None
                    a = _WEEKDAYS[m.group(1)]
                    b = _WEEKDAYS[m.group(2)] if m.group(2) else a
                    d = a
                    while True:
                        weekdays.add(d)
                        if d == b:
                            break
                        d = (d + 1) % 7
        if not weekdays and not ranges:
            return None
        wd, mins = now.weekday(), now.hour * 60 + now.minute
        if not ranges:
            states.append(wd in weekdays)
            continue
        active = False
        for start, end in ranges:
            if start < end:
                if (not weekdays or wd in weekdays) \
                        and start <= mins < end:
                    active = True
            else:  # 跨夜
                if (not weekdays or wd in weekdays) \
                        and mins >= start:
                    active = True
                if (not weekdays or (wd - 1) % 7 in weekdays) \
                        and mins < end:
                    active = True
        states.append(active)
    if any(states):
        return True
    return False if states else None

def _condition_state(cond, now):
    """條件現在是否生效：True/False/None（無法解析）。
    or 任一生效即生效、and 任一不生效即不生效；尺寸/重量
    門檻條件（weight>3.5 等）對一般機車不生效，含 "<"
    或無運算子者無法判定回 None。"""
    if cond is None:
        return True
    s = cond.strip().lower()
    # 去一層外括號（須整串被同一對括號包住）
    if s.startswith("(") and s.endswith(")"):
        depth, outer = 0, True
        for i, ch in enumerate(s):
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0 and i < len(s) - 1:
                    outer = False
        if outer and depth == 0:
            s = s[1:-1].strip()
    if not s:
        return None
    parts = re.split(r"\|\||\bor\b", s)
    if len(parts) > 1:
        states = [_condition_state(p, now) for p in parts]
        if any(x is True for x in states):
            return True
        return None if any(x is None for x in states) else False
    parts = re.split(r"&&|\band\b", s)
    if len(parts) > 1:
        states = [_condition_state(p, now) for p in parts]
        if any(x is False for x in states):
            return False
        return None if any(x is None for x in states) else True
    if "hazmat" in s or "trailer" in s:
        return False
    if any(k in s for k in _DIMENSION_KEYS):
        return False if ">" in s and "<" not in s else None
    return _time_condition_state(s, now)

def _conditional_active_allow(raw, now):
    """一個 conditional 標籤現在的有效值：True=許可生效、
    False=限制生效、None=無條目生效（含無法解析條件，
    降級：限制型不殺、許可型不救援）。同標籤多條目同時
    生效時限制優先。"""
    active = [tok in _ACCESS_ALLOW
              for tok, cond in _conditional_entries(raw)
              if _condition_state(cond, now) is True]
    return all(active) if active else None

def _motorcycle_general(tags, now=None):
    """access 階層：access<vehicle<motor_vehicle<motorcycle，
    最特定者決定；:forward/:backward 逐向判定（同階層方向
    標籤較特定），任一向一般可走即收。條件標籤逐向判定
    （:forward:conditional 只影響該向）、同階層 conditional
    生效（condRank>=無條件決定階層才覆蓋，更特定的無條件
    標籤仍覆蓋一般條件）；基本時段以本機時間評估，不全天
    殺；無法解析/尺寸條件降級不生效。階層外 conditional
    （hgv/bus/maxweight 等）不參與判定。舊式 date_on/
    hour_on 等語意不明，同降級不生效（不殺、不救援）。"""
    now = now or datetime.now()
    for direction in ("forward", "backward"):
        best_rank, best = -1.0, None
        for rank, key in enumerate(_ACCESS_RANKS):
            for suffix, bonus in (("", 0.0), (":" + direction, 0.5)):
                val = _access_value_allows(tags.get(key + suffix))
                if val is not None and rank + bonus > best_rank:
                    best_rank, best = rank + bonus, val
        cond_rank, cond_allow = -1.0, None
        for rank, key in enumerate(_ACCESS_RANKS):
            for suffix, bonus in (
                    (":conditional", 0.0),
                    (":" + direction + ":conditional", 0.5)):
                raw = tags.get(key + suffix)
                if raw is None:
                    continue
                allow = _conditional_active_allow(raw, now)
                if allow is None:
                    continue
                r = rank + bonus
                if r > cond_rank:
                    cond_rank, cond_allow = r, allow
                elif r == cond_rank:
                    cond_allow = cond_allow and allow
        if cond_allow is not None and cond_rank >= best_rank:
            if cond_allow:
                return True
        elif best is None or best:
            return True
    return False

def _ground_level(tags):
    """地面判定（台灣組放寬）：bridge/tunnel/indoor/
    motorroad/expressway 非 no 值（含 viaduct/
    building_passage/room 等變體）與 location 非地面值、
    man_made=bridge/tunnel 仍為強證據排除。單 layer
    -1/0/1 不排除（橋下地面路 layer=-1、短橋/高架下
    layer=1 常無 bridge 標籤，單 layer 不是非地面證據；
    絕對值≥2 或不可解析才排除）；level 0/1 為地面層
    （台灣 1F）不排除，其他值排除；covered=arcade
    （騎樓）不排除，covered 其他值（yes/building_passage
    等）仍排除。bridge/tunnel=yes 與 layer 並存時強證據
    優先，仍排除。"""
    for key in ("bridge", "tunnel", "indoor",
                "motorroad", "expressway"):
        if any(t not in _GROUND_NO for t in _tokens(tags.get(key))):
            return False
    if any(t not in _GROUND_NO and t != "arcade"
           for t in _tokens(tags.get("covered"))):
        return False
    if any(t not in ("surface", "on_ground", "ground", "outdoor",
                     "outside")
           for t in _tokens(tags.get("location"))):
        return False
    if any(t in ("bridge", "tunnel")
           for t in _tokens(tags.get("man_made"))):
        return False
    for key, allowed in (("layer", (-1.0, 0.0, 1.0)),
                         ("level", (0.0, 1.0))):
        raw = tags.get(key)
        if raw is None:
            continue
        for tok in re.split(r"[;,]", str(raw)):
            tok = tok.strip()
            if not tok:
                continue
            num = _parse_float(tok)
            if num is None or num not in allowed:
                return False
    return True

def _highway_token_acceptable(token, tags):
    """單一 highway token 是否為機車車路：一般車路直接收；
    cycleway/path 須 motorcycle=designated（機慢車道，含
    方向標籤）；track/pedestrian 須 motor_vehicle=yes
    （含方向標籤）；其餘（footway/steps/高速公路等）拒。
    tags 須已正規化。"""
    if token in CAR_HIGHWAYS:
        return True
    if token in ("cycleway", "path"):
        keys = ("motorcycle", "motorcycle:forward",
                "motorcycle:backward")
        return any("designated" in _tokens(tags.get(k))
                   for k in keys)
    if token in ("track", "pedestrian"):
        keys = ("motor_vehicle", "motor_vehicle:forward",
                "motor_vehicle:backward")
        return any("yes" in _tokens(tags.get(k)) for k in keys)
    return False

_FILTER_KEYS = {"bridge", "tunnel", "covered", "indoor", "location",
                "layer", "level", "motorroad", "expressway",
                "service", "amenity", "man_made", "opening_date",
                "start_date", "end_date"} | _LIFECYCLE_KEYS

def _is_filter_or_access_key(k):
    """鏡像 isFilterOrAccessKey：含前綴形生命週期
    （disused:highway 等）relation 繼承範圍。"""
    if k in _FILTER_KEYS or _is_access_key(k):
        return True
    if ":" not in k:
        return False
    head, rest = k.split(":", 1)
    return (head in _LIFECYCLE_KEYS
            and rest in ("highway", "area:highway"))

def merge_filter_tags(base, extra):
    """relation 限制標籤併入成員 way：只併過濾相關 key，
    衝突以 ";" 合併讓限制優先。是否併入由
    relation_inherits_restrictions 把關（type/role）。"""
    out = normalize_tags(base)
    for k, v in normalize_tags(extra).items():
        if _is_filter_or_access_key(k):
            out[k] = out[k] + ";" + v if k in out and out[k] != v else v
    return out

def relation_inherits_restrictions(tags, role):
    """父 relation 限制是否繼承給成員 way（鏡像
    relationInheritsRestrictions）：只認 multipolygon
    的 outer/空 role 成員；route/bridge/restriction/
    boundary 等不繼承，inner 洞邊界不繼承。"""
    if _tokens(normalize_tags(tags).get("type")) != ["multipolygon"]:
        return False
    return _norm_enum(role or "") in ("", "outer")

def apply_parent_restrictions(way_id, way_tags, relations):
    """relations=[(tags, [(role, ref), ...]), ...]：把
    繼承成立的父 relation 限制標籤併入成員 way。"""
    out = dict(way_tags)
    for rel_tags, members in relations:
        if any(ref == way_id
               and relation_inherits_restrictions(rel_tags, role)
               for role, ref in members):
            out = merge_filter_tags(out, rel_tags)
    return out

def _geometry_score(el):
    if el.get("geometry") is not None:
        return 2
    members = el.get("members")
    if members is not None:
        return 2 if any(m.get("geometry") is not None
                        for m in members) else 1
    return 0

def _merged_element(a, b):
    """重複元素合併（鏡像 mergedElement）：優先幾何版，
    tags/members 聯集，衝突 ";" 合併限制優先。回傳
    (merged, truncated, invalid)；任一版 tags
    invalid 或合併超限可能遺失 restriction/分類
    key＝invalid，不得洗成空 tags。"""
    invalid = tags_state(a)[0] == "invalid" \
        or tags_state(b)[0] == "invalid"
    b_wins = _geometry_score(b) > _geometry_score(a)
    out = dict(b if b_wins else a)
    other = a if b_wins else b
    tags = dict(out.get("tags") or {})
    for k, v in (other.get("tags") or {}).items():
        if k in tags and tags[k] != v:
            tags[k] = tags[k] + ";" + v
        elif k not in tags:
            tags[k] = v
    if tags:
        out["tags"] = tags
    if len(tags) > MAX_TAG_ENTRIES or sum(
            len(k) + len(v) for k, v in tags.items()) \
            > MAX_TAG_CHARS:
        if any(is_restriction_key(k) for k in tags):
            invalid = True
    if out.get("geometry") is None and other.get("geometry") is not None:
        out["geometry"] = other["geometry"]
    truncated = False
    if other.get("members") is not None:
        members = [dict(m) for m in (out.get("members") or [])]
        index = {(m.get("type"), m.get("ref"), m.get("role", "")): i
                 for i, m in enumerate(members)}
        for scanned, m in enumerate(other["members"], 1):
            if scanned > MAX_RELATION_MEMBERS:
                truncated = True
                break
            key = (m.get("type"), m.get("ref"), m.get("role", ""))
            if key in index:
                cur = members[index[key]]
                if cur.get("geometry") is None \
                        and m.get("geometry") is not None:
                    merged = dict(m)
                    if merged.get("tags") is None \
                            and cur.get("tags") is not None:
                        merged["tags"] = cur["tags"]
                    members[index[key]] = merged
                elif cur.get("tags") is None \
                        and m.get("tags") is not None:
                    cur["tags"] = m["tags"]
            else:
                index[key] = len(members)
                members.append(dict(m))
        out["members"] = members
    return out, truncated, invalid

def is_restriction_key(raw_key):
    key = next(iter(normalize_tags({raw_key: "x"})), raw_key)
    return key in ("highway", "area:highway", "type", "area") \
        or "filter" in key or "access" in key \
        or key.split(":")[0] in ("motorcycle", "vehicle",
                                "motor_vehicle")

def _geom_min_dist_sq(geom, user):
    """geometry 為 [(e, n), ...] ENU 點列（鏡像以 lat/lon
    轉 ENU 後同算法）：段到使用者最近距離平方。"""
    best = math.inf
    prev = None
    for cur in geom or []:
        if prev is not None:
            dx, dy = cur[0] - prev[0], cur[1] - prev[1]
            len_sq = dx * dx + dy * dy
            t = (min(max(((user[0] - prev[0]) * dx
                          + (user[1] - prev[1]) * dy) / len_sq, 0), 1)
                 if len_sq > 0 else 0)
            cx = prev[0] + t * dx - user[0]
            cy = prev[1] + t * dy - user[1]
            best = min(best, cx * cx + cy * cy)
        else:
            best = min(best, (cur[0] - user[0]) ** 2
                       + (cur[1] - user[1]) ** 2)
        prev = cur
    return best

def _element_min_dist_sq(el, user):
    if el.get("geometry") is not None:
        return _geom_min_dist_sq(el["geometry"], user)
    return min((_geom_min_dist_sq(m.get("geometry"), user)
                for m in el.get("members") or []),
               default=math.inf)

def _element_lower_bound(el, user, expand_m):
    """元素全原始點 bbox 距 user − expand 下界；
    任一 member 無幾何/巢狀回 None 未知。"""
    geoms = []
    if el.get("geometry") is not None:
        geoms = [el["geometry"]]
    elif el.get("members") is not None:
        for m in el["members"]:
            if m.get("type") == "relation" or \
                    m.get("geometry") is None:
                return None
            geoms.append(m["geometry"])
    else:
        return None
    pts = [pt for geom in geoms for pt in geom]
    if not pts:
        return None
    box = (min(x for x, _ in pts) - user[0],
           max(x for x, _ in pts) - user[0],
           min(y for _, y in pts) - user[1],
           max(y for _, y in pts) - user[1])
    return max(bbox_origin_distance(box)
               - max(expand_m, 0.0), 0.0)

def select_elements(elements, user=(0.0, 0.0),
                    max_ways=MAX_ELEMENTS,
                    max_relations=MAX_RELATION_ELEMENTS):
    """parse 元素去重/額度（鏡像 parse 前段）：廉價
    tags accept 分級提前到配額前（tier0 合格、
    tier1 無 highway token 可能成員環、tier2 有
    token 不合格沉默不吃額）；tags invalid 隔離＋
    incomplete；無幾何 way（out tags）只供查表；
    父 relation 以成員 ref 交集本地 way 最近距離
    排名，無交集沉默不佔額、截斷 unknown；area/
    parent 各保留半額。丟棄以全點 bbox 下界判級
    （下界在決策半徑外不標，內/未知標）。
    回傳 (ways, relations, incomplete, tags_by_id)。"""
    deduped, order = {}, []
    invalid_keys, truncated_keys = set(), set()
    incomplete = False
    def note_dropped(lower_bound):
        nonlocal incomplete
        if lower_bound is None or \
                lower_bound <= ROAD_EXIT_M + CORRIDOR_HALF:
            incomplete = True
    for el in elements:
        if el.get("type") not in ("way", "relation"):
            continue
        key = (el["type"], el.get("id", 0))
        if key in deduped:
            deduped[key], truncated, invalid = \
                _merged_element(deduped[key], el)
            if truncated:
                truncated_keys.add(key)
                note_dropped(None)
            if invalid:
                invalid_keys.add(key)
        else:
            deduped[key] = el
            order.append(key)
            if tags_state(el)[0] == "invalid":
                invalid_keys.add(key)
    way_tags_by_id = {}
    way_scored, area_cands, parent_cands = [], [], []
    local_way_dist = {}
    for key in order:
        el = deduped[key]
        if key in invalid_keys:
            note_dropped(None)
            continue
        _state, tags = tags_state(el)
        if key[0] == "way":
            way_tags_by_id[el.get("id", 0)] = tags
            if el.get("geometry") is None:
                continue
            norm = normalize_tags(tags)
            if accept(tags):
                tier = 0
            elif not _tokens(norm.get("highway")) and \
                    not _tokens(norm.get("area:highway")):
                tier = 1
            else:
                tier = 2
            dist_sq = _element_min_dist_sq(el, user)
            way_scored.append((tier, dist_sq, el))
            if tier < 2:
                local_way_dist[el.get("id", 0)] = dist_sq
        else:
            norm = normalize_tags(tags)
            is_multi = _tokens(norm.get("type")) == \
                ["multipolygon"]
            has_highway = bool(
                _tokens(norm.get("highway"))
                or _tokens(norm.get("area:highway")))
            has_filter = any("filter" in k or "access" in k
                             or k.split(":")[0] in (
                                 "motorcycle", "vehicle",
                                 "motor_vehicle")
                             for k in norm)
            if is_multi and has_highway and accept(tags):
                area_cands.append(el)
            elif has_filter:
                parent_cands.append(el)
            # 無分類無限制 relation 沉默不佔額。
    way_scored.sort(key=lambda item: (item[0], item[1]))
    ways = []
    for tier, _dist, el in way_scored:
        if len(ways) < max_ways:
            ways.append(el)
        elif tier < 2:
            _state, tags = tags_state(el)
            norm = normalize_tags(tags)
            is_area = "area:highway" in norm
            expand = 0.0 if is_area else 6.5 * MITER_LIMIT_RATIO
            note_dropped(_element_lower_bound(
                el, user, expand))
    parent_scored = []
    for el in parent_cands:
        key = ("relation", el.get("id", 0))
        refs = [m.get("ref") for m in el.get("members") or []
                if m.get("type") == "way"]
        hits = [local_way_dist[r] for r in refs
                if r in local_way_dist]
        if not hits:
            if key in truncated_keys:
                note_dropped(None)
            continue
        if key in truncated_keys:
            note_dropped(None)
        parent_scored.append((min(hits), el))
    area_scored = sorted(
        ((_element_min_dist_sq(el, user), el)
         for el in area_cands), key=lambda item: item[0])
    parent_scored.sort(key=lambda item: item[0])
    area_cap = max_relations // 2 if parent_scored \
        else max_relations
    parent_cap = max_relations - area_cap if area_scored \
        else max_relations
    relations = []
    for _dist, el in area_scored:
        if len([r for r in relations
                if r in area_cands]) < area_cap:
            relations.append(el)
        else:
            key = ("relation", el.get("id", 0))
            note_dropped(None if key in truncated_keys
                         else _element_lower_bound(el, user, 0.0))
    parent_kept = 0
    for _dist, el in parent_scored:
        if parent_kept < parent_cap:
            relations.append(el)
            parent_kept += 1
        else:
            key = ("relation", el.get("id", 0))
            if key in truncated_keys:
                note_dropped(None)
            else:
                refs = [m.get("ref")
                        for m in el.get("members") or []
                        if m.get("type") == "way"
                        and m.get("ref") in local_way_dist]
                bounds = []
                for ref in refs:
                    way_el = deduped.get(("way", ref))
                    if way_el is not None:
                        bounds.append(_element_lower_bound(
                            way_el, user,
                            6.5 * MITER_LIMIT_RATIO))
                note_dropped(min(bounds)
                             if bounds and None not in bounds
                             else None)
    return ways, relations, incomplete, way_tags_by_id

def resolve_member_tags(member, way_tags_by_id):
    """multipolygon 成員 tags（鏡像 collect 查表）：
    自帶非空 present 用自帶；invalid 或查表 miss
    （可能含 restriction）回 None＝relation 隔離，
    中心線 way 照常。"""
    state, tags = tags_state(member)
    if state == "invalid":
        return None
    if state == "present" and tags:
        return tags
    return way_tags_by_id.get(member.get("ref", 0))

def should_degrade_to_way_only(code, parse_failed,
                               already_way_only,
                               url_error_code=None,
                               retry_after_s=None):
    """完整查詢失敗是否可立即改查 way-only（鏡像
    shouldDegradeToWayOnly）：200不可用/400/408/504/
    transport 逾時 -1001 降級；Retry-After>0 不立即
    降級重打（同站換站都不行，走退避＋way-only
    意圖）；429/離線/其餘不降級；已 way-only 不迴圈。"""
    if (retry_after_s is not None
            and math.isfinite(retry_after_s)
            and retry_after_s > 0):
        return False
    if already_way_only:
        return False
    if code == 200:
        return bool(parse_failed)
    if url_error_code == -1001:
        return True
    return code in (400, 408, 504)

def _lifecycle_date(raw, latest):
    """OSM 日期解析（鏡像 lifecycleDate）：YYYY /
    YYYY-MM / YYYY-MM-DD 回期起點；多值限制優先
    （opening 取最晚、end 取最早）；爛日期回 None。"""
    if not raw:
        return None
    best = None
    for part in str(raw).split(";"):
        date_part = part.strip().split("T")[0]
        fields = date_part.split("-")
        if not 1 <= len(fields) <= 3 or len(fields[0]) != 4:
            continue
        try:
            year = int(fields[0])
            month = int(fields[1]) if len(fields) >= 2 else 1
            day = int(fields[2]) if len(fields) == 3 else 1
            if len(fields) >= 2 and len(fields[1]) != 2:
                continue
            if len(fields) == 3 and len(fields[2]) != 2:
                continue
            if not 1900 <= year <= 2200:
                continue
            date = datetime(year, month, day)
        except ValueError:
            continue
        if best is None or (date > best if latest
                            else date < best):
            best = date
    return best

def accept(tags, now=None):
    tags = normalize_tags(tags)
    # highway / area:highway 雙標籤任一非車路即拒；多 token
    # （residential;service）須全為車路（條件型 token 須有
    # 機車證據，見 _highway_token_acceptable）。now 供
    # conditional 基本時段評估（預設本機現在時間）。
    seen = False
    for key in ("highway", "area:highway"):
        toks = _tokens(tags.get(key))
        if toks:
            seen = True
            if any(not _highway_token_acceptable(t, tags)
                   for t in toks):
                return False
    if not seen:
        return False
    if "area:highway" in tags and any(
            t in _GROUND_NO for t in _tokens(tags.get("area"))):
        return False
    # 生命週期（第32項後半，鏡像 Swift accept）：
    # standalone 非 no 一律拒（未通車 construction/
    # proposed/planned＋已不存在 disused…erased）；
    # 前綴形只拒已不存在組（proposed:/construction:/
    # was:highway 是既有路未來/過去分類，不拒）；
    # opening/start_date 未來、end_date 已過拒，
    # 日期不精確以期起點判、無法解析不殺。
    for key in _LIFECYCLE_KEYS:
        if any(t not in _GROUND_NO for t in _tokens(tags.get(key))):
            return False
    if any(k.split(":")[0] in _LIFECYCLE_GONE_PREFIXES
           and k.split(":", 1)[1] in ("highway", "area:highway")
           for k in tags if ":" in k):
        return False
    now_dt = now or datetime.now()
    for key in ("opening_date", "start_date"):
        d = _lifecycle_date(tags.get(key), latest=True)
        if d is not None and d > now_dt:
            return False
    d = _lifecycle_date(tags.get("end_date"), latest=False)
    if d is not None and d < now_dt:
        return False
    # service 只收一般巷道/社區道路，停車場內部不顯示。
    if any(t in ("parking_aisle", "driveway", "emergency_access",
                 "drive_through", "parking", "parking_space")
           for t in _tokens(tags.get("service"))):
        return False
    if any(t in ("parking", "parking_space", "parking_entrance")
           for t in _tokens(tags.get("amenity"))):
        return False
    if not _ground_level(tags):
        return False
    # 一般機車可走才顯示；不為 bus/psv=yes 開例外（階層外
    # 標籤不參與判定）。
    return _motorcycle_general(tags, now=now)

def relation_road_rings(tags, members, now=None):
    """relation 本體成路只限 multipolygon 路面：outer 成員
    （空 role 視為 outer）拼接成環，inner 環保留為洞
    歸屬到包含它且面積最小的 outer（交通島不誤判
    on_road）；inner 本就是非路面，不套車路分類判定。
    成員 way 的過濾標籤併入 relation 標籤逐環判定。
    route/restriction 等其他 relation 不當路面、限制
    不繼承成員 way（轉彎限制不刪路）。members 為
    (role, member_tags,
    [(e, n), ...]) 清單，回傳 [(outer, [holes]), ...]；
    洞超限的 outer 整環隔離（鏡像 addCandidate 上限），
    無 outer 包含的洞不歸屬。"""
    tags = normalize_tags(tags)
    if _tokens(tags.get("type")) != ["multipolygon"]:
        return []
    segments, inner_segments = [], []
    for role, member_tags, geom in members:
        if member_tags is None and \
                _norm_enum(role or "outer") != "inner":
            # 成員 tags invalid/查表 miss：relation
            # 隔離（中心線 way 照常，呼叫端標 Relevant）。
            return []
        if _norm_enum(role or "outer") == "inner":
            if len(geom) >= 2:
                inner_segments.append(list(geom))
            continue
        merged = merge_filter_tags(tags, member_tags)
        # 成員自身 highway 非車路（如行人環）不得借 relation
        # 通過；條件型 token 的機車證據可來自 relation 併入
        # 的 access 標籤（merged）。
        for key in ("highway", "area:highway"):
            toks = _tokens(normalize_tags(member_tags).get(key))
            if toks and any(
                    not _highway_token_acceptable(t, merged)
                    for t in toks):
                merged = None
        if merged is not None and accept(merged, now=now) \
                and len(geom) >= 2:
            segments.append(list(geom))
    def stitch(segs):
        # 端點拼接：OSM 共用節點座標相同，逐段接龍（含反向）
        segs = list(segs)
        rings = []
        while segs:
            ring = segs.pop(0)
            changed = True
            while changed and ring[0] != ring[-1]:
                changed = False
                for i, seg in enumerate(segs):
                    if seg[0] == ring[-1]:
                        ring += seg[1:]
                    elif seg[-1] == ring[-1]:
                        ring += list(reversed(seg))[1:]
                    elif seg[-1] == ring[0]:
                        ring = seg[:-1] + ring
                    elif seg[0] == ring[0]:
                        ring = list(reversed(seg))[:-1] + ring
                    else:
                        continue
                    segs.pop(i); changed = True; break
            if len(ring) >= 3:
                rings.append(ring)
        return rings
    rings = stitch(segments)
    holes_by_ring = [[] for _ in rings]
    for hole in stitch(inner_segments):
        # 幾何包含判（centroid 或頂點過半），不只首點；
        # ownerless/跨 ring/部分在外套所有 bbox 相交
        # ring 扣除，島不給 onRoad。
        centroid = (sum(x for x, _ in hole) / len(hole),
                    sum(y for _, y in hole) / len(hole))
        owners, inside_count = [], 0
        for idx, ring in enumerate(rings):
            cnt = sum(1 for pt in hole
                      if point_in_polygon(pt, ring))
            inside_count += cnt
            if point_in_polygon(centroid, ring) \
                    or cnt * 2 >= len(hole):
                owners.append(idx)
        uncertain = (not owners or len(owners) > 1
                     or inside_count < len(hole))
        if uncertain:
            hole_box = poly_bbox(hole)
            for idx, ring in enumerate(rings):
                if bbox_intersects(poly_bbox(ring),
                                   hole_box[0], hole_box[1],
                                   hole_box[2], hole_box[3]):
                    holes_by_ring[idx].append(hole)
        elif owners:
            best = min(owners, key=lambda idx: abs(
                _signed_area2(rings[idx])))
            holes_by_ring[best].append(hole)
    return [(ring, holes) for ring, holes
            in zip(rings, holes_by_ring)
            if len(holes) <= MAX_HOLES_PER_WAY
            and sum(len(h) for h in holes)
            <= MAX_HOLE_POINTS_PER_WAY]

def is_fresh(now, last_success_at):
    """統一 TTL：顯示可用與靜止重查同期限，age≤60s 新鮮；
    從未成功視為不新鮮。"""
    return (last_success_at is not None
            and now - last_success_at <= CACHE_TTL_S)

def spatial_gps_term_m(accuracy_m):
    """空間判定保守項（鏡像 spatialGPSTermM）：GPS
    誤差封頂 5m＋決策區遠角 corner excess
    hypot(max(顯示,roadExit),走廊半寬)−顯示≈0.54。"""
    gps = (min(accuracy_m, GPS_ENTER_ACCURACY_M)
           if math.isfinite(accuracy_m) and accuracy_m >= 0
           else GPS_ENTER_ACCURACY_M)
    corner = max(math.hypot(
        max(DISPLAY_ROAD_M, ROAD_EXIT_M), CORRIDOR_HALF)
        - DISPLAY_ROAD_M, 0.0)
    return gps + corner

def course_usable_for_query(course_accuracy_deg, latched,
                            loc_age_s):
    """maybeQuery course 方向品質（鏡像
    courseUsableForQuery）：定位新鮮且 courseAcc≤25
    或已入閂（≤45 容忍期）；過期 course 不用。"""
    return (math.isfinite(loc_age_s)
            and loc_age_s <= LOC_EXPIRY_S
            and math.isfinite(course_accuracy_deg)
            and course_accuracy_deg >= 0
            and (course_accuracy_deg
                 <= COURSE_ENTER_MAX_ACCURACY_DEG
                 or (latched and course_accuracy_deg
                     <= COURSE_MAX_ACCURACY_DEG)))

def update_spatial_latch(previous, dist_from_center_m,
                         accuracy_m=0.0):
    """空間有效遲滯（鏡像 updateSpatialLatch）：有效時
    >有效半徑−GPS項才失效，失效後 ≤恢復半徑−GPS項
    才恢復，邊界抖動不閃爍。"""
    if not math.isfinite(dist_from_center_m):
        return False
    gps_term = spatial_gps_term_m(accuracy_m)
    return (dist_from_center_m
            <= CACHE_VALID_RADIUS_M - gps_term
            if previous else
            dist_from_center_m
            <= CACHE_VALID_ENTER_RADIUS_M - gps_term)

def cache_valid(now, last_success_at, dist_from_center_m,
                spatial_latched=True, accuracy_m=0.0):
    """時間未逾 TTL 且空間閂有效，快取幾何才可用。"""
    return (is_fresh(now, last_success_at)
            and update_spatial_latch(spatial_latched,
                                     dist_from_center_m,
                                     accuracy_m))

def no_road_status(now, last_success_at, dist_from_center_m,
                   spatial_latched=True, incomplete=False,
                   accuracy_m=0.0):
    """查不到路時的狀態：快取有效且幾何完整才准判
    noRoad；時間/空間過期或 parse 截斷不完整一律
    waiting，不拿舊/截斷幾何假裝沒路。"""
    if incomplete:
        return "waiting"
    return ("noRoad" if cache_valid(now, last_success_at,
                                    dist_from_center_m,
                                    spatial_latched,
                                    accuracy_m)
            else "waiting")

def apply_query_result(cache, success, now, center, ways):
    """成功才寫快取（時間/中心/幾何）；失敗原樣保留舊快取。"""
    if not success:
        return cache
    return {"success_at": now, "center": center, "ways": ways}

def display_range_m(extended, now, last_success_at):
    """過期即縮回視覺範圍 6m，即使先前已延伸到 10m。"""
    return 10.0 if extended and is_fresh(now, last_success_at) else 6.0

def location_usable(age_s, accuracy_m):
    return accuracy_m >= 0 and age_s <= GPS_FIX_MAX_AGE_S

def trusted_speed_mps(speed_mps, speed_accuracy_mps):
    """速度可信（鏡像 trustedSpeedMps）：有限、非負、
    speedAccuracy≤0.8；不可信回 None，不判靜止/移動。"""
    if speed_mps is None or speed_accuracy_mps is None:
        return None
    if not (math.isfinite(speed_mps) and speed_mps >= 0
            and math.isfinite(speed_accuracy_mps)
            and 0 <= speed_accuracy_mps <= 0.8):
        return None
    return speed_mps

def is_stationary(speed_mps, speed_accuracy_mps):
    speed = trusted_speed_mps(speed_mps, speed_accuracy_mps)
    return (speed is not None
            and speed + speed_accuracy_mps
            < STATIONARY_SPEED_MAX_MPS)

def is_moving_confirmed(speed_mps, speed_accuracy_mps):
    speed = trusted_speed_mps(speed_mps, speed_accuracy_mps)
    return (speed is not None
            and speed >= MOVING_SPEED_MIN_MPS
            and speed - speed_accuracy_mps
            >= MOVING_SPEED_LOWER_BOUND_MPS)

def prefetch_shift_m(speed_mps, speed_accuracy_mps):
    """prefetch 中心前移（鏡像 prefetchShiftM）：速度
    ≥1m/s 才移，速度×6s、上限10m。"""
    speed = trusted_speed_mps(speed_mps, speed_accuracy_mps)
    if speed is None or speed < PREFETCH_MIN_SPEED_MPS:
        return 0.0
    return min(PREFETCH_MAX_SHIFT_M, speed * PREFETCH_LEAD_S)

def effective_query_interval_s(load_interval_s, load_floor_s,
                               speed_mps, speed_accuracy_mps,
                               center_shift_m, accuracy_m=0.0):
    """依速度封頂間隔（鏡像 effectiveQueryIntervalS）：
    移動中間隔≤(shift+有效半徑−GPS項)/速度−延遲
    預算，下限防429；慢行/靜止/速度不可信不以速度
    封頂（達觸發 floor 由排程補）。"""
    if not math.isfinite(load_interval_s):
        return math.inf
    speed = trusted_speed_mps(speed_mps, speed_accuracy_mps)
    if speed is None or speed < PREFETCH_MIN_SPEED_MPS:
        return load_interval_s
    shift = (min(max(center_shift_m, 0), PREFETCH_MAX_SHIFT_M)
             if math.isfinite(center_shift_m) else 0.0)
    cap = ((shift + CACHE_VALID_RADIUS_M
            - spatial_gps_term_m(accuracy_m)) / speed
           - QUERY_LATENCY_BUDGET_S)
    return min(load_interval_s, max(load_floor_s, cap))

def query_schedule(now, last_attempt_at, last_success_at, moved_m,
                   backoff_until=0.0, task_running=False,
                   accuracy_m=5.0, loc_age_s=0.0,
                   query_max_accuracy_m=GPS_QUERY_MAX_ACCURACY_M,
                   suspended=False,
                   load_interval_s=QUERY_MIN_INTERVAL_S,
                   load_floor_s=QUERY_MIN_INTERVAL_FLOOR_S,
                   speed_mps=None, speed_accuracy_mps=None,
                   radial_speed_mps=None, center_shift_m=0.0,
                   move_candidate_age_s=0.0,
                   move_candidate_new_fix=False,
                   spatial_valid=True,
                   spatial_invalid_age_s=0.0):
    """查詢排程判定（鏡像 queryScheduleDecision）：
    回傳 (should_query, effective_interval_s, trigger_m,
    stationary, moving_confirmed)。到期=無快取/TTL到期/
    移動達觸發/預測跨空間半徑/空間失效持續≥3s 覆寫
    靜止觸發；閘門=精度/定位年齡≤15s/退避/在途/停查/
    有效間隔（速度封頂＋達觸發/空間失效 floor，靜止
    冷卻30s 保留）；未確認移動須新 fix 持續3s。"""
    stationary = is_stationary(speed_mps, speed_accuracy_mps)
    moving = is_moving_confirmed(speed_mps, speed_accuracy_mps)
    trigger = effective_move_trigger_m(accuracy_m, stationary)
    fresh = (moved_m is not None
             and is_fresh(now, last_success_at))
    moved = math.inf if moved_m is None else moved_m
    due_by_move = fresh and moved >= trigger
    radial = (radial_speed_mps if radial_speed_mps is not None
              else trusted_speed_mps(speed_mps,
                                     speed_accuracy_mps) or 0.0)
    spatial_radius_m = (CACHE_VALID_RADIUS_M
                        - spatial_gps_term_m(accuracy_m))
    due_by_prediction = (fresh and moving and radial > 0.5
                         and moved + radial
                         * QUERY_LATENCY_BUDGET_S
                         >= spatial_radius_m)
    due_by_spatial = (fresh and not spatial_valid
                      and math.isfinite(spatial_invalid_age_s)
                      and spatial_invalid_age_s
                      >= SPATIAL_INVALID_OVERRIDE_S)
    due = ((not fresh) or due_by_move or due_by_prediction
           or due_by_spatial)
    interval = effective_query_interval_s(
        load_interval_s, load_floor_s, speed_mps,
        speed_accuracy_mps, center_shift_m, accuracy_m)
    if fresh and not stationary and (
            due_by_move or moved > spatial_radius_m):
        interval = min(interval, load_floor_s)
    if stationary and (due_by_move or due_by_spatial):
        interval = max(interval, STATIONARY_QUERY_MIN_INTERVAL_S)
    needs_confirm = due_by_move or (stationary
                                    and due_by_spatial)
    confirmed = (moving or not needs_confirm
                 or (move_candidate_new_fix
                     and move_candidate_age_s >= MOVE_CONFIRM_S))
    gates = (not suspended and not task_running
             and 0 <= accuracy_m <= query_max_accuracy_m
             and loc_age_s <= QUERY_LOC_MAX_AGE_S
             and now >= backoff_until
             and now - last_attempt_at >= interval)
    return (bool(due and confirmed and gates), interval,
            trigger, stationary, moving)

def should_query(now, last_attempt_at, last_success_at, moved_m,
                 **kwargs):
    """moved_m = 離上次成功查詢中心的距離（無快取時
    None/任意值）；定位回呼與計時器共用同一判定。"""
    return query_schedule(now, last_attempt_at, last_success_at,
                          moved_m, **kwargs)[0]

def effective_move_trigger_m(accuracy_m, stationary=False):
    if math.isfinite(accuracy_m) and accuracy_m >= 0:
        base = min(max(QUERY_MOVE_TRIGGER_M, accuracy_m),
                   QUERY_MOVE_TRIGGER_MAX_M)
    else:
        base = QUERY_MOVE_TRIGGER_M
    return (max(base, STATIONARY_MOVE_TRIGGER_M)
            if stationary else base)

def waiting_classification(task_running, backoff_in_s, accuracy_m,
                           query_max_accuracy_m, suspended,
                           load_shed_blocked, next_query_in_s):
    """waiting 分類（鏡像 waitingClassification）：回傳
    (reason, retry_in_s)；降載停查>在途>精度不足>
    退避>降載間隔>查詢間隔等待。"""
    def ceil_s(v):
        return (min(math.ceil(v), 300)
                if math.isfinite(v) and v > 0 else None)
    if suspended:
        return ("loadShed", None)
    if task_running:
        return ("querying", None)
    if not (accuracy_m >= 0) or accuracy_m > query_max_accuracy_m:
        return ("poorAccuracy", None)
    if backoff_in_s > 0:
        return ("backoff", ceil_s(backoff_in_s))
    if load_shed_blocked:
        return ("loadShed", ceil_s(next_query_in_s))
    return ("querying", ceil_s(next_query_in_s))

def waiting_text(base, reason, retry_in_s, accuracy_m):
    """waiting 文案（鏡像 waitingText），與 DTO 原因同源。"""
    if reason == "locating":
        return base + "，定位中，維持 6 公尺"
    if reason == "querying":
        return (base + f"，查詢間隔等待中，約 {retry_in_s} 秒後重查，維持 6 公尺"
                if retry_in_s is not None
                else base + "，地圖查詢中，維持 6 公尺")
    if reason == "backoff":
        return (base + f"，地圖查詢退避中，約 {retry_in_s or 0} 秒後重試，維持 6 公尺")
    if reason == "poorAccuracy":
        acc = (round(accuracy_m)
               if math.isfinite(accuracy_m) and accuracy_m >= 0
               else 0)
        return (base + f"，定位精度不足（誤差約 {acc} 公尺），"
                "暫不查詢，維持 6 公尺")
    return (base + f"，裝置降載，查詢間隔拉長，約 {retry_in_s} 秒後重查，維持 6 公尺"
            if retry_in_s is not None
            else base + "，裝置降載，道路層已暫停，維持 6 公尺")

def authorization_issue(status, accuracy):
    """授權判定（鏡像 RoadAhead.authorizationIssue，
    第21項前半）：未授權先於精確度；已授權但
    reducedAccuracy（精確位置關閉）同樣不可用；
    authorized+fullAccuracy 才 None；未知狀態
    fail-closed 為 restricted。"""
    if status == "denied":
        return "denied"
    if status == "restricted":
        return "restricted"
    if status == "notDetermined":
        return "notDetermined"
    if status in ("authorizedWhenInUse", "authorizedAlways"):
        return ("reducedAccuracy"
                if accuracy == "reducedAccuracy" else None)
    return "restricted"

def authorization_text(issue):
    """授權文案（鏡像 RoadAhead.authorizationText）：
    明示縮回 6 公尺與下一步，不假裝定位中。"""
    return {
        "denied": "前方車路：定位未授權，道路層已縮回 "
                  "6 公尺，請至系統設定開啟定位授權",
        "restricted": "前方車路：定位受系統限制，道路層已"
                      "縮回 6 公尺，請至系統設定檢查定位限制",
        "reducedAccuracy": "前方車路：精確定位已關閉，道路層已"
                           "縮回 6 公尺，請至系統設定開啟精確位置",
        "notDetermined": "前方車路：等待定位授權，道路層維持 "
                         "6 公尺",
    }[issue]

def parse_retry_after_s(value, now=None):
    if value is None:
        return None
    raw = str(value).strip()
    if not raw:
        return None
    try:
        secs = float(raw)
    except ValueError:
        secs = None
    if secs is not None:
        if not math.isfinite(secs) or secs < 0:
            return None
        return min(secs, RETRY_AFTER_ENDPOINT_MAX_S)
    try:
        date = parsedate_to_datetime(raw)
    except (TypeError, ValueError):
        return None
    if date is None:
        return None
    if date.tzinfo is None:
        date = date.replace(tzinfo=timezone.utc)
    now = now or datetime.now(timezone.utc)
    return min(max((date - now).total_seconds(), 0.0),
               RETRY_AFTER_ENDPOINT_MAX_S)

def failure_wait_s(code, retry_after_s, streak, jitter01):
    n = max(streak, 1)
    wait = min(BACKOFF_MAX_S,
               BACKOFF_BASE_S * 2.0 ** (min(n, 6) - 1))
    if n >= CIRCUIT_OPEN_STREAK:
        wait = max(wait, CIRCUIT_OPEN_MIN_S)
    j = min(max(jitter01, 0), 1) if math.isfinite(jitter01) else 0
    wait += wait * 0.25 * j
    if code == 429:
        wait = max(wait, min(max(
            60.0 if retry_after_s is None else retry_after_s, 60.0),
            RETRY_AFTER_MAX_S))
    elif retry_after_s is not None and math.isfinite(retry_after_s):
        wait = max(wait, min(max(retry_after_s, 0.0),
                             RETRY_AFTER_MAX_S))
    return min(wait, BACKOFF_MAX_S)

def failure_kind(code, url_error_code=None):
    """鏡像 RoadAhead.failureKind：offline/content/endpoint。"""
    if code == 0 and url_error_code in OFFLINE_URL_ERROR_CODES:
        return "offline"
    return "content" if code == 200 else "endpoint"

def should_rotate_endpoint(kind):
    return kind != "offline"

def counts_toward_circuit(kind):
    return kind != "offline"

def data_freshness(osm_base, now):
    """鏡像 RoadAhead.dataFreshness（datetime 或 None）。"""
    if osm_base is None:
        return "unknown"
    age = (now - osm_base).total_seconds()
    if age > MAX_DATA_AGE_S:
        return "stale"
    if age < -DATA_FUTURE_SKEW_S:
        return "unknown"
    return "fresh"

def choose_endpoint(preferred, blocked_until, now,
                    next_primary_probe_at):
    """鏡像 RoadAhead.chooseEndpoint（連續時鐘秒）。"""
    count = len(ENDPOINTS)
    def free(i):
        return now >= (blocked_until[i]
                       if i < len(blocked_until) else 0)
    pref = preferred % count
    if pref != 0 and now >= next_primary_probe_at and free(0):
        return 0
    for offset in range(count):
        i = (pref + offset) % count
        if free(i):
            return i
    return None

def should_decay_penalty(last_attempt_at, now):
    return now - last_attempt_at > STREAK_DECAY_S

def penalty_decay_action(last_attempt_at, now,
                         global_backoff_remaining_s):
    """懲罰衰減動作（鏡像 penaltyDecayAction）：衰減
    重置 streak/endpoint，未到期 global backoff
    不得清（重啟繞過防護）。回 (reset, clear_global)。"""
    if not should_decay_penalty(last_attempt_at, now):
        return (False, False)
    remaining = (global_backoff_remaining_s
                 if math.isfinite(global_backoff_remaining_s)
                 else 0.0)
    return (True, remaining <= 0)

def waiting_next_query_in_s(interval_in_s, way_only_in_s,
                            candidate_confirm_in_s,
                            endpoint_blocked_in_s,
                            backoff_in_s):
    """waiting 下次可查秒數（鏡像 waitingNextQueryInS）：
    各等待項取最大，不低報。"""
    return max(v if math.isfinite(v) else 0.0
               for v in (interval_in_s, way_only_in_s,
                         candidate_confirm_in_s,
                         endpoint_blocked_in_s, backoff_in_s))

def user_agent(bundle_version):
    clean = "".join(c for c in (bundle_version or "")
                    if (c.isascii() and c.isalnum())
                    or c in ".-")
    return f"PedestrianAlert/{clean or '0.1.4'} (personal)"


def update_precise_latch(previous, accuracy_m, heading_accuracy_deg):
    if heading_accuracy_deg is None:
        return False
    if previous:
        return (accuracy_m <= GPS_EXIT_ACCURACY_M
                and heading_accuracy_deg
                <= HEADING_EXIT_ACCURACY_DEG)
    return (accuracy_m <= GPS_ENTER_ACCURACY_M
            and heading_accuracy_deg
            <= HEADING_ENTER_ACCURACY_DEG)

def update_road_latch(previous, nearest_m):
    if nearest_m is None or not math.isfinite(nearest_m):
        return False
    return nearest_m <= (ROAD_EXIT_M if previous
                         else ROAD_ENTER_M)

def road_display_step(state, nearest_m, precise, anchor,
                      road_id=None):
    """鏡像 RoadAhead.roadDisplayStep：state=(has_road,
    extended_since, absent_since, road_id)，回新 state。
    進入9.5m、退出10.5m；消失 hold 3s 只維持延伸縮放，
    hold 內同路段回≤10.5m 直接恢復，逾 hold 須重進
    9.5m；不精確立即縮。anchor 為新鮮度錨點（最舊輸入
    時刻）：hold 計時與下游 freshness 窗同基準，不用
    recompute 牆鐘，避免先縮後伸。閂綁路段：最近路段
    換成另一條（road_id 不同且在場）舊閂/hold 不轉移，
    新路段須重進9.5m；消失（road_id=None）保留身分。"""
    has_road, extended_since, absent_since, prev_id = state
    if road_id is not None and prev_id is not None \
            and road_id != prev_id:
        has_road, extended_since, absent_since, prev_id = \
            False, None, None, None
    if absent_since is not None \
            and anchor - absent_since >= ROAD_HOLD_S:
        has_road, extended_since, absent_since, prev_id = \
            False, None, None, None
    has_road = update_road_latch(
        has_road or absent_since is not None, nearest_m)
    if has_road and precise:
        if extended_since is None:
            extended_since = anchor
        absent_since = None
        if road_id is not None:
            prev_id = road_id
    elif extended_since is not None and precise \
            and not has_road:
        if absent_since is None:
            absent_since = anchor
        if anchor - absent_since >= ROAD_HOLD_S:
            extended_since, absent_since, prev_id = \
                None, None, None
    else:
        extended_since, absent_since = None, None
        if has_road:
            if road_id is not None:
                prev_id = road_id
        else:
            prev_id = None
    return (has_road, extended_since, absent_since, prev_id)

def display_basis(anchor, floor, road_id=None,
                  prev_road_id=None, hold_s=ROAD_HOLD_S):
    """鏡像 RoadAhead.displayAnchorBasis：floor 擋錨點
    倒退拉長 hold，但只同路段身分有效（換路不繼承），
    基準至多超前錨點 hold_s，floor 不延長 hold。"""
    if (road_id is not None and prev_road_id is not None
            and road_id != prev_road_id):
        return anchor
    return max(anchor, min(floor, anchor + hold_s))

def advance_latches(previous, updated_trigger, nearest_m,
                    on_road, road_id, accuracy_m,
                    heading_accuracy_deg, anchor):
    """遲滯打包推進（鏡像 RoadAhead.advanceLatches）：
    previous dict 鍵 trigger/precise/has_road/
    extended_since/absent_since/road_id/anchor_floor/
    display_nearest/display_road_id/display_anchor。
    回 (new dict, precise, has_road, extended, shown)。
    publish/skip_stale 推進整包注入，invalid 不呼叫。"""
    latch = dict(previous)
    latch["trigger"] = updated_trigger
    latch["precise"] = update_precise_latch(
        previous["precise"], accuracy_m,
        heading_accuracy_deg)
    basis = display_basis(anchor, previous["anchor_floor"],
                          road_id, previous["road_id"])
    latch["anchor_floor"] = basis
    (has_road, extended_since, absent_since,
     bound_id) = road_display_step(
        (previous["has_road"], previous["extended_since"],
         previous["absent_since"], previous["road_id"]),
        nearest_m, latch["precise"], basis, road_id)
    latch["has_road"] = has_road
    latch["extended_since"] = extended_since
    latch["absent_since"] = absent_since
    latch["road_id"] = bound_id
    shown = None
    if has_road and nearest_m is not None and not on_road:
        prior = (previous["display_nearest"]
                 if road_id is not None
                 and road_id == previous["display_road_id"]
                 and basis - previous["display_anchor"] <= 6.0
                 else None)
        shown = smoothed_display_nearest_m(prior, nearest_m)
        latch["display_nearest"] = shown
        latch["display_road_id"] = road_id
        latch["display_anchor"] = basis
    else:
        latch["display_nearest"] = None
        latch["display_road_id"] = None
        latch["display_anchor"] = basis
    return (latch, latch["precise"], has_road,
            extended_since is not None, shown)

def empty_latch_state():
    """鏡像 RoadAhead.LatchState 預設值。"""
    return {"trigger": None, "precise": False,
            "has_road": False, "extended_since": None,
            "absent_since": None, "road_id": None,
            "anchor_floor": -1e9, "display_nearest": None,
            "display_road_id": None,
            "display_anchor": -1e9}

def geometry_changed(old_center, old_ways, new_center,
                     new_ways):
    """鏡像查詢成功換幾何判定：中心或幾何集合改變才
    重置路段遲滯；同中心同幾何重查不重置。ways 元素
    須 hashable（鏡像 Swift Set<Way>）。"""
    return old_center != new_center \
        or set(old_ways) != set(new_ways)

def degraded_reason_label(accuracy_m, heading_accuracy_deg,
                          heading_magnetic=False):
    """poorGPS/降級原因分流（鏡像 degradedReasonLabel）：
    以進入門檻判定位/朝向超標，磁北未校正分開標。"""
    if heading_accuracy_deg is None:
        return "朝向誤差未知"
    parts = []
    if accuracy_m > GPS_ENTER_ACCURACY_M:
        parts.append("定位誤差大")
    if heading_accuracy_deg > HEADING_ENTER_ACCURACY_DEG:
        parts.append("磁北未校正" if heading_magnetic
                     else "朝向誤差大")
    return "＋".join(parts) if parts else "誤差大"

def course_value_valid(course, course_accuracy):
    """鏡像 RoadAhead.courseValueValid：硬上限45°。"""
    return (math.isfinite(course) and 0 <= course < 360
            and math.isfinite(course_accuracy)
            and 0 <= course_accuracy
            <= COURSE_MAX_ACCURACY_DEG)

def course_step(state, sample, now):
    """鏡像 RoadAhead.courseStep：state=(use_course,
    candidate_since, exit_streak, exit_bad_since,
    last_sample_at)，sample=(sample_at, speed,
    speed_accuracy, course, course_accuracy,
    compass_accuracy_deg|None)。進下界≥1.0持續1s且
    相對品質 courseAcc≤25 且（羅盤缺失或≤羅盤+5）；
    退上界<0.8/無效/羅盤改善（>羅盤+10且>15），
    容忍2筆/2s；同筆重算不重複計筆；間隔>5s 重置。"""
    (use_course, candidate_since, exit_streak,
     exit_bad_since, last_sample_at) = state
    (sample_at, speed, speed_accuracy, course,
     course_accuracy, compass) = sample
    if last_sample_at is not None and (
            sample_at < last_sample_at
            or sample_at - last_sample_at > LOC_EXPIRY_S):
        use_course, candidate_since = False, None
        exit_streak, exit_bad_since = 0, None
        last_sample_at = None
    if last_sample_at == sample_at:
        if (use_course and exit_bad_since is not None
                and now - exit_bad_since
                >= COURSE_EXIT_TOLERANCE_S):
            use_course = False
            exit_streak, exit_bad_since = 0, None
        return (use_course, candidate_since, exit_streak,
                exit_bad_since, last_sample_at)
    last_sample_at = sample_at
    speed_valid = (math.isfinite(speed) and speed >= 0
                   and math.isfinite(speed_accuracy)
                   and 0 <= speed_accuracy
                   <= COURSE_MAX_SPEED_ACCURACY_MPS)
    course_valid = course_value_valid(course, course_accuracy)
    if compass is not None and not (
            math.isfinite(compass) and compass >= 0):
        compass = None
    if use_course:
        candidate_since = None
        exit_bad = (not speed_valid or not course_valid
                    or speed + speed_accuracy
                    < COURSE_EXIT_SPEED_MPS
                    or (compass is not None
                        and course_accuracy > compass + 10
                        and course_accuracy > 15))
        if not exit_bad:
            return (True, None, 0, None, last_sample_at)
        exit_streak += 1
        if exit_bad_since is None:
            exit_bad_since = sample_at
        if (exit_streak >= COURSE_EXIT_TOLERANCE_SAMPLES
                or sample_at - exit_bad_since
                >= COURSE_EXIT_TOLERANCE_S):
            return (False, None, 0, None, last_sample_at)
        return (True, None, exit_streak, exit_bad_since,
                last_sample_at)
    quality_ok = (
        course_accuracy <= COURSE_ENTER_MAX_ACCURACY_DEG
        and (compass is None
             or course_accuracy <= compass + 5))
    if not (speed_valid and course_valid and quality_ok
            and speed - speed_accuracy
            >= COURSE_ENTER_SPEED_MPS):
        return (False, None, 0, None, last_sample_at)
    if candidate_since is None:
        candidate_since = sample_at
    elif sample_at - candidate_since >= COURSE_ENTER_SUSTAIN_S:
        return (True, None, 0, None, last_sample_at)
    return (False, candidate_since, 0, None, last_sample_at)

def watermark_step(previous, sample_timestamp, sample_accuracy,
                   callback_uptime, callback_wall, expiry_s):
    """鏡像 RoadAhead.watermarkStep：previous=
    (timestamp, accuracy, set_uptime)|None，回
    (decision, watermark)。未來忽略不進水位；等值比
    精度；水位老化（>expiry+1s）後一律處理自癒；
    被忽略樣本不刷新設定時刻。"""
    if sample_timestamp > callback_wall + SAMPLE_FUTURE_SKEW_S:
        return ("ignoreFuture", previous)
    acc = (sample_accuracy
           if math.isfinite(sample_accuracy)
           and sample_accuracy >= 0 else math.inf)
    if previous is not None and (
            callback_uptime - previous[2]
            <= expiry_s + SAMPLE_FUTURE_SKEW_S):
        if (sample_timestamp < previous[0]
                or (sample_timestamp == previous[0]
                    and acc >= previous[1])):
            return ("ignoreStale", previous)
    return ("process",
            (sample_timestamp, acc, callback_uptime))

def callback_drain_order(seqs):
    """鏡像 RoadAhead.callbackDrainOrder：[(kind, seq)]
    依到達序號排。"""
    return [kind for kind, _seq in
            sorted(seqs, key=lambda item: item[1])]

class CallbackMailboxMirror:
    """鏡像 RoadAheadCallbackMailbox：同類只留最新、
    已排程不重複排程、跨類依序號排空、clear 丟棄；
    heading/location failure 拆兩槽（full 不被
    headingOnly 覆蓋，兩者都套用）；時間閘丟棄
    failure 前 payload（payload 為 (callback_uptime,
    value) 時把關）並計數。"""
    def __init__(self):
        self.seq = 0
        self.scheduled = False
        self.pending = {}
        self.drop_counts = {}
    def _note_drop(self, reason):
        self.drop_counts[reason] = \
            self.drop_counts.get(reason, 0) + 1
    def offer(self, kind, payload):
        self.seq += 1
        if kind in self.pending:
            self._note_drop("coalesced" + kind)
        self.pending[kind] = (self.seq, payload)
        if self.scheduled:
            return False
        self.scheduled = True
        return True
    def offer_failure(self, heading_only, callback_uptime):
        kind = ("headingFailure" if heading_only
                else "locationFailure")
        return self.offer(kind, (callback_uptime, kind))
    def clear(self):
        for kind in self.pending:
            self._note_drop("cleared" + kind)
        self.pending = {}
        self.scheduled = False
    @staticmethod
    def _payload_time(payload):
        if (isinstance(payload, tuple) and len(payload) == 2
                and isinstance(payload[0], (int, float))):
            return payload[0]
        return None
    def take(self):
        self.scheduled = False
        loc_fail = self.pending.get("locationFailure")
        head_fail = self.pending.get("headingFailure")
        loc = self.pending.get("location")
        if loc is not None and loc_fail is not None:
            loc_t = self._payload_time(loc[1])
            fail_t = self._payload_time(loc_fail[1])
            if (loc_t is not None and fail_t is not None
                    and loc_t <= fail_t):
                self._note_drop("preFailureLocation")
                del self.pending["location"]
        head = self.pending.get("heading")
        if head is not None:
            gates = [self._payload_time(f[1])
                     for f in (loc_fail, head_fail)
                     if f is not None]
            gates = [g for g in gates if g is not None]
            head_t = self._payload_time(head[1])
            if (head_t is not None and gates
                    and head_t <= max(gates)):
                self._note_drop("preFailureHeading")
                del self.pending["heading"]
        order = callback_drain_order(
            [(kind, seq) for kind, (seq, _p)
             in self.pending.items()])
        actions = [(kind, self.pending[kind][1])
                   for kind in order]
        self.pending = {}
        return actions

def distance_uncertainty_m(nearest_m, accuracy_m,
                           heading_accuracy_deg, angle_deg=90.0,
                           width_m=None, width_error_coeff=0.0):
    """不確定度（鏡像 distanceUncertaintyM）：
    hypot(GPS, 距離×sin朝向誤差, 寬×係數/2)/sin夾角，
    夾角下限10°封頂 1/sinθ 放大。"""
    lateral = max(nearest_m, 0) * math.sin(math.radians(
        min(max(heading_accuracy_deg, 0), 90)))
    width_term = ((max(width_m, 0)
                   if width_m is not None
                   and math.isfinite(width_m) else 0)
                  * max(width_error_coeff, 0) / 2)
    base = math.hypot(math.hypot(accuracy_m, lateral),
                      width_term)
    angle = min(max(angle_deg if math.isfinite(angle_deg)
                    else 90.0, DISTANCE_MIN_ANGLE_DEG), 90.0)
    return base / math.sin(math.radians(angle))

def smoothed_display_nearest_m(previous, raw_m):
    """顯示距離平滑（鏡像 smoothedDisplayNearestM）：
    接近死區 0.2、遠離死區 0.5、跳變 ≥1.5 採真值；
    只平滑文案數字。"""
    raw = max(raw_m, 0)
    if not math.isfinite(raw) or previous is None \
            or not math.isfinite(previous):
        return raw
    diff = raw - previous
    if abs(diff) >= 1.5:
        return raw
    if diff < -0.2:
        return raw + 0.2
    if diff > 0.5:
        return raw - 0.5
    return previous

def distance_text(nearest_m, accuracy_m, heading_accuracy_deg,
                  precise, on_road=False, angle_deg=90.0,
                  width_m=None, width_error_coeff=0.0,
                  heading_magnetic=False,
                  display_nearest_m=None):
    nearest = max(nearest_m, 0)
    # 文案數字用平滑顯示值；腳邊判定/不確定度用真值
    shown = (max(display_nearest_m, 0)
             if display_nearest_m is not None else nearest)
    tag = degraded_reason_label(
        accuracy_m, heading_accuracy_deg,
        heading_magnetic) + "·"
    if heading_accuracy_deg is None:
        return (tag + "可能已在車道上，僅供參考" if on_road
                else tag + "附近可能有車路，無法定距")
    uncertainty = distance_uncertainty_m(
        nearest, accuracy_m, heading_accuracy_deg, angle_deg,
        width_m, width_error_coeff)
    in_band = precise and (
        accuracy_m > GPS_ENTER_ACCURACY_M
        or heading_accuracy_deg > HEADING_ENTER_ACCURACY_DEG)
    show_tag = (not precise or in_band or uncertainty
                > DISTANCE_INTEGER_MAX_UNCERTAINTY_M)
    prefix = tag if show_tag else ""
    if on_road:
        # 文案依 acc 分級：誤差>3m 明示量級僅供參考
        if math.isfinite(accuracy_m) and accuracy_m > 3:
            return ("可能已在車道上（定位誤差約%d"
                    "公尺，僅供參考）" % math.ceil(accuracy_m))
        if precise and math.isfinite(uncertainty) and \
                uncertainty <= DISTANCE_MAX_UNCERTAINTY_M:
            return prefix + "可能已在車道上（地圖估計）"
        return tag + "可能已在車道上，僅供參考"
    if not math.isfinite(uncertainty) or \
            uncertainty > DISTANCE_MAX_UNCERTAINTY_M:
        return tag + "附近可能有車路，無法定距"
    if precise and uncertainty \
            <= DISTANCE_INTEGER_MAX_UNCERTAINTY_M:
        if nearest < 1:
            return prefix + "車路邊已在腳邊或身旁（未判定在車道上）"
        # nearest 是中心線入路距離：說「前方入路」
        return (prefix + "前方入路約 %d 公尺，請留意"
                % math.floor(shown + 0.5))
    lo = max(0, math.floor(shown - uncertainty))
    hi = min(math.ceil(shown + uncertainty), ROAD_EXIT_M)
    hi = max(hi, 1 if lo == 0 else lo)
    hi_text = "10.5" if hi == ROAD_EXIT_M else str(int(hi))
    if lo == 0:
        return prefix + "前方入路可能在腳邊至 %s 公尺" % hi_text
    return (prefix + "前方入路約 %d–%s 公尺" % (lo, hi_text)
            if precise else
            prefix + "附近可能有車路，前方入路約 %d–%s 公尺"
            % (lo, hi_text))

def side_road_text(hint, accuracy_m, heading_accuracy_deg,
                   precise, heading_magnetic=False,
                   appendix=False):
    """側邊弱提示文案（鏡像 Swift sideRoadText）：
    只說方向/側邊不報距離；淺角/不精確降級。"""
    side = {"right": "右側", "left": "左側"}.get(
        hint["direction"], "側方")
    side_front = "側前方" if hint["direction"] == "center" \
        else side + "前方"
    if appendix:
        return ("；%s可能有車路邊緣（接近平行）" % side
                if hint["shallow"]
                else "；%s車路邊緣接近" % side_front)
    if hint["shallow"]:
        return ("%s可能有車路邊緣"
                "（與行進方向接近平行，僅供參考）" % side)
    if precise and heading_accuracy_deg is not None and \
            accuracy_m <= GPS_ENTER_ACCURACY_M:
        return "%s有車路邊緣，請留意" % side_front
    tag = degraded_reason_label(
        accuracy_m, heading_accuracy_deg,
        heading_magnetic) + "·"
    return tag + "%s可能有車路邊緣，僅供參考" % side_front


class RoadAheadGeometry(unittest.TestCase):
    def test_cross_road_ahead(self):
        # 橫向車路中心線在前方8m，路寬6 -> 近緣5m
        segs, near, _on = evaluate([([(-20, 8), (20, 8)], 6)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 5.0, places=6)
    def test_parallel_side_road_outside_corridor_no_trigger(self):
        # 平行側路在走廊外（路面 lat 2..8）：不觸發
        segs, near, _on = evaluate([([(5, -5), (5, 20)], 6)])
        self.assertEqual(segs, [])
        self.assertIsNone(near)
    def test_parallel_already_in_lane_triggers(self):
        # 已在車道：中心線偏右2m、路寬6，路面 lat -1..5
        # 含使用者，舊 <35° 抑制漏報；現 near=0 提示。
        segs, near, _on = evaluate([([(2, -5), (2, 20)], 6)])
        self.assertTrue(segs)
        self.assertEqual(near, 0.0)
    def test_parallel_ahead_same_direction_triggers(self):
        # 前方同向車道：路段自前方5m起與行進方向平行
        segs, near, _on = evaluate([([(0, 5), (0, 20)], 4.5)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 5.0, places=6)
        # 窄巷偏置（路面 lat -0.45..2.05，未橫跨 ±0.9）
        # 切入走廊一樣提示，不套 35–55° 橫跨條件。
        segs, near, _on = evaluate([([(0.8, 5), (0.8, 20)], 2.5)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 5.0, places=6)
    def test_parallel_behind_or_far_no_trigger(self):
        # 平行路段全在身後 / 近緣在顯示範圍外：不觸發
        for enu in ([(0, -20), (0, -5)], [(0, 11), (0, 20)]):
            with self.subTest(enu=enu):
                segs, near, _on = evaluate([(enu, 4.5)])
                self.assertEqual(segs, [])
                self.assertIsNone(near)
    def test_no_road(self):
        self.assertEqual(evaluate([]), ([], None, False))
    def test_far_road_no_trigger(self):
        segs, _, _on = evaluate([([(-20, 20), (20, 20)], 6)])
        self.assertEqual(segs, [])
    def test_heading_rotation(self):
        # 朝東(90°)時，東邊橫路變前方
        segs, near, _on = evaluate([([(8, -20), (8, 20)], 6)], heading=90)
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 5.0, places=6)
        # 朝北時同一條路是平行側路，不觸發
        segs2, _, _on = evaluate([([(8, -20), (8, 20)], 6)], heading=0)
        self.assertEqual(segs2, [])
    def test_diagonal_crossing(self):
        segs, _, _on = evaluate([([(-10, 2), (10, 12)], 6)])
        self.assertTrue(segs)
    def test_behind_no_trigger(self):
        segs, _, _on = evaluate([([(-20, -8), (20, -8)], 6)])
        self.assertEqual(segs, [])

    # --- 最近邊距離：中心線交集 vs 走廊側緣/AABB ---
    def test_diagonal_nearest_uses_centerline_not_corridor_edge(self):
        # 斜交63°：走廊側緣 lat=-0.9 處 fwd≈3.196 是舊算法
        # 低報值（人沿中心線還沒走到）；中心線 lat=0 入路
        # fwd≈3.646 才是正確最近邊。AABB 近角更在 fwd<0。
        segs, near, _on = evaluate([([(-10, 2), (10, 12)], 6)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 3.6459, places=3)
        # 顯示多邊形不裁到走廊，仍跨出 ±0.9
        self.assertLess(min(p[0] for p in segs[0]), -CORRIDOR_HALF)
    def test_diagonal_45_nearest(self):
        # 45°斜交：走廊側緣 fwd≈4.857 低報，中心線入路
        # fwd≈5.757。
        segs, near, _on = evaluate([([(-10, 0), (10, 20)], 6)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 5.7574, places=3)
    def test_diagonal_aabb_false_trigger_far(self):
        # AABB 近緣 7.32m、走廊側緣 11.20m，中心線入路
        # 11.646m >10.5，實際還沒到，不可觸發。
        segs, near, _on = evaluate([([(-10, 10), (10, 20)], 6)])
        self.assertEqual(segs, [])
        self.assertIsNone(near)
    def test_diagonal_aabb_false_trigger_behind(self):
        # 中心線交集全在身後（區間 hi≈-3.646），走廊側緣
        # 卻伸到 fwd>0，舊算法會誤觸發 near=0。
        segs, near, _on = evaluate([([(-10, -2), (10, -12)], 6)])
        self.assertEqual(segs, [])
        self.assertIsNone(near)
    def test_on_road_nearest_clamps_zero(self):
        _, near, on = evaluate([([(-20, 0), (20, 0)], 6)])
        self.assertEqual(near, 0.0)
        self.assertTrue(on)
        # 斜路穿過使用者：中心線交集近端在身後，clamp 0
        _, near, on = evaluate([([(-10, -5), (10, 5)], 6)])
        self.assertEqual(near, 0.0)
        self.assertTrue(on)

    # --- nearest=0 四狀態區分（onRoad） ---
    def test_on_road_parallel_and_area(self):
        # 平行沿路走：路面在腳下，on_road 不受角度過濾
        segs, near, on = evaluate([([(0, -20), (0, 20)], 6)])
        self.assertTrue(segs); self.assertEqual(near, 0.0)
        self.assertTrue(on)
        # area 路面多邊形含使用者
        segs, near, on = evaluate(
            [([(-10, -3), (10, -3), (10, 3), (-10, 3)], 6, True)])
        self.assertTrue(segs); self.assertEqual(near, 0.0)
        self.assertTrue(on)
        # 平行側路路面不含使用者：不觸發、非 on_road
        segs, near, on = evaluate([([(5, -5), (5, 20)], 6)])
        self.assertEqual(segs, []); self.assertIsNone(near)
        self.assertFalse(on)
    def test_edge_at_feet_nearest_zero_not_on_road(self):
        # 近緣恰在腳邊（中心 fwd=3、寬6，邊界過原點）：
        # nearest=0 但原點在邊界上，不算已在車道內
        segs, near, on = evaluate([([(-20, 3), (20, 3)], 6)])
        self.assertTrue(segs); self.assertEqual(near, 0.0)
        self.assertFalse(on)
        # area 邊界同理
        _, near, on = evaluate(
            [([(-10, 0), (10, 0), (10, 6), (-10, 6)], 6, True)])
        self.assertEqual(near, 0.0); self.assertFalse(on)
    def test_corridor_side_overlap_not_zero_not_on_road(self):
        # 斜交路走廊側緣伸到 fwd<0，舊算法 clamp 成 near=0
        # 混同在路上；中心線入路實際在 fwd≈0.251，原點在
        # 路面外，不是已在車道上。
        segs, near, on = evaluate([([(-10, -4), (10, 8)], 3)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 0.2507, places=3)
        self.assertFalse(on)
        # 身後斜路只有走廊角落伸到 fwd>0、中心線交集全在
        # 身後（hi≈-0.251）：擦側邊不觸發。
        segs, near, on = evaluate([([(-10, -8), (10, 4)], 3)])
        self.assertEqual(segs, []); self.assertIsNone(near)
        self.assertFalse(on)
    def test_approaching_and_no_road_not_on_road(self):
        _, near, on = evaluate([([(-20, 8), (20, 8)], 6)])
        self.assertAlmostEqual(near, 5.0, places=6)
        self.assertFalse(on)
        self.assertEqual(evaluate([]), ([], None, False))
    def test_on_road_copy_distinguishes_zero_states(self):
        # 精確：已在車道 vs 路緣貼腳，文案不同且後者明示
        # 未判定在車道上
        self.assertEqual(
            distance_text(0, 1.0, 5.0, True, on_road=True),
            "可能已在車道上（地圖估計）")
        edge = distance_text(0, 1.0, 5.0, True, on_road=False)
        self.assertEqual(
            edge, "車路邊已在腳邊或身旁（未判定在車道上）")
        self.assertNotIn("已在車道上", edge.replace("未判定在車道上", ""))
        # 誤差大：on_road 只說可能、不報距離；非 on_road
        # 維持附近有車路區間文案
        self.assertEqual(
            distance_text(0, 6.0, 25.0, False, on_road=True),
            "可能已在車道上（定位誤差約6公尺，僅供參考）")
        self.assertIn("前方入路可能在腳邊",
                      distance_text(0, 6.0, 25.0, False))
        # 朝向誤差未知/不確定度爆表：on_road 仍區分
        self.assertIn("可能已在車道上",
                      distance_text(0, 3.0, None, False, on_road=True))
        self.assertIn("可能已在車道上",
                      distance_text(0, 15.0, 30.0, False, on_road=True))
    def test_on_road_swift_bridge_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        self.assertIn("var onRoad: Bool = false", swift)
        self.assertIn("containsOrigin", swift)
        self.assertIn('"onRoad"', swift)
        self.assertIn("可能已在車道上", swift)
        self.assertIn("未判定在車道上", swift)
        bridge_swift = (root / "Sources/WebBridge.swift").read_text()
        self.assertIn("var onRoad: Bool = false", bridge_swift)
        self.assertIn("roadAheadState.onRoad", bridge_swift)
        bridge = (root / "WebUI/bridge.js").read_text()
        # 完整型別子句：帶了 onRoad 須為 bool，畸形
        # 型別整層降級，不得只驗欄位存在。
        self.assertIn('("onRoad" in ra && !isBool(ra.onRoad))',
                      bridge)
        # 膠囊不給 nearest=0 貼「前方入路約 0 公尺」重新混同；
        # onRoad 在 rangeM=6 時仍可見
        self.assertIn("nearest >= 1.5", bridge)
        self.assertIn('ra.status === "onRoad"', bridge)
    def test_nearest_is_min_over_ways(self):
        # 斜交路中心線入路3.646 < 橫路近緣5，取3.646
        _, near, _on = evaluate([([(-20, 8), (20, 8)], 6),
                            ([(-10, 2), (10, 12)], 6)])
        self.assertAlmostEqual(near, 3.6459, places=3)
    # --- area:highway 不得全域抑制中心線 ---
    def test_far_area_does_not_hide_near_alley(self):
        # 遠處 area 近緣9m + 近處巷道中心線（中心4m、寬4.5，
        # 近緣1.75m）：舊邏輯 area 命中即 return，只報9m藏巷道。
        far_area = ([(-10, 9), (10, 9), (10, 15), (-10, 15)], 6, True)
        alley = ([(-10, 4), (10, 4)], 4.5)
        for ways in ([far_area, alley], [alley, far_area]):
            segs, near, _on = evaluate(ways)
            self.assertEqual(len(segs), 2)
            self.assertAlmostEqual(near, 1.75, places=6)
    def test_near_area_wins_over_far_centerline(self):
        near_area = ([(-10, 2), (10, 2), (10, 8), (-10, 8)], 6, True)
        far_line = ([(-10, 12), (10, 12)], 6)  # 近緣9m
        segs, near, _on = evaluate([near_area, far_line])
        self.assertEqual(len(segs), 2)
        self.assertAlmostEqual(near, 2.0, places=6)
    def test_area_only_and_missed_area(self):
        area = ([(-10, 9), (10, 9), (10, 15), (-10, 15)], 6, True)
        segs, near, _on = evaluate([area])
        self.assertEqual(len(segs), 1)
        self.assertAlmostEqual(near, 9.0, places=6)
        # area 超出顯示範圍/在身後不計，中心線照常評估
        alley = ([(-10, 4), (10, 4)], 4.5)
        for missed in ([(-10, 11), (10, 11), (10, 17), (-10, 17)],
                       [(-10, -8), (10, -8), (10, -2), (-10, -2)]):
            segs, near, _on = evaluate([(missed, 6, True), alley])
            self.assertEqual(len(segs), 1)
            self.assertAlmostEqual(near, 1.75, places=6)
    def test_corridor_side_graze_no_trigger(self):
        # 路面只擦走廊側邊（左緣 lat=0.9/0.5，中心線沒進
        # 路）：舊算法觸發 near=5，現不觸發。左側鏡像同理。
        for enu in ([(0.9, 8), (20, 8)], [(0.5, 8), (20, 8)],
                    [(-20, 8), (-0.5, 8)]):
            with self.subTest(enu=enu):
                segs, near, _on = evaluate([(enu, 6)])
                self.assertEqual(segs, [])
                self.assertIsNone(near)
        # 路端越過中心線0.1m（中心線已在路面內）：觸發
        segs, near, _on = evaluate([([(-20, 8), (0.1, 8)], 6)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 5.0, places=6)
    def test_road_end_exactly_at_centerline_no_trigger(self):
        # 路端邊恰壓中心線（latHi=0 或 latLo=0）：擦邊，
        # 左右對稱都不觸發，不因交點配對方向一邊觸發。
        for enu in ([(-20, 8), (0, 8)], [(0, 8), (20, 8)]):
            with self.subTest(enu=enu):
                segs, near, _on = evaluate([(enu, 6)])
                self.assertEqual(segs, [])
                self.assertIsNone(near)
    def test_centerline_overlap_threshold(self):
        # 擦邊門檻：中心線交集長 <0.5m 不觸發，=0.5m 起
        # 觸發（合成窄路寬驗門檻邊界，真路寬≥2m 交集遠
        # 大於門檻）。
        segs, near, _on = evaluate([([(-5, 8), (5, 8)], 0.4)])
        self.assertEqual(segs, []); self.assertIsNone(near)
        segs, near, _on = evaluate([([(-5, 8), (5, 8)], 0.5)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 7.75, places=6)
        segs, near, _on = evaluate([([(-5, 8), (5, 8)], 0.6)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 7.7, places=6)
    def test_node_on_centerline_segments_merge(self):
        # 節點恰在中心線：相鄰兩段交集 [5,11] 與無交集
        # （邊壓中心線）合併判定，觸發且兩段都畫，不因
        # 切段誤判擦邊或缺一塊。
        segs, near, _on = evaluate(
            [([(-20, 8), (0, 8), (20, 8)], 6)])
        self.assertEqual(len(segs), 2)
        self.assertAlmostEqual(near, 5.0, places=6)
        # 斜交節點在中心線：兩段交集 [4,8]/[8,12] 相接
        # 合併，near=4。
        segs, near, _on = evaluate(
            [([(-2, 6), (0, 8), (2, 10)], 6)])
        self.assertEqual(len(segs), 2)
        self.assertAlmostEqual(near, 4.0, places=6)
    def test_miter_joint_no_butt_cap_gap(self):
        # 第32項前半：L 彎外側楔形缺口。中心線
        # (-8,5)->(0,5)->(0,13) 寬4，butt-cap 兩矩形
        # 在彎外側 (1.2,3.4) 留缺口；miter 接頭共用
        # 偏移點 (-2,7)/(2,3)，相鄰段共用接頭邊。
        polys = centerline_polygons(
            [(-8, 5), (0, 5), (0, 13)], 2.0)
        self.assertIn((-2.0, 7.0), polys[0])
        self.assertIn((2.0, 3.0), polys[0])
        self.assertIn((-2.0, 7.0), polys[1])
        self.assertIn((2.0, 3.0), polys[1])
        def covered(segs, pt):
            for poly in segs:
                inside = False
                for a, b in zip(poly, poly[1:] + poly[:1]):
                    if (a[1] > pt[1]) != (b[1] > pt[1]):
                        x = a[0] + (pt[1] - a[1]) \
                            / (b[1] - a[1]) * (b[0] - a[0])
                        if pt[0] < x:
                            inside = not inside
                if inside:
                    return True
            return False
        segs, _near, _on = evaluate(
            [([(-8, 5), (0, 5), (0, 13)], 4)])
        self.assertTrue(covered(segs, (1.2, 3.4)))
        # 站在彎外側缺口：butt 時 nearest=1（次段交集
        # 起點），miter 後原點在路面內 nearest=0、
        # depth>0（淺入不宣稱 on_road 亦可）。
        result = evaluate_detail(
            [([(-9.2, 1.0), (-1.2, 1.0), (-1.2, 9.0)], 4)])
        self.assertEqual(result["nearest"], 0.0)
        self.assertGreater(result["on_road_depth_m"], 0)
        # 銳角 miter 封頂 2.5×半寬，不伸假路面尖角；
        # 180° 回折不爆、退化段回 None。
        sharp = centerline_polygons(
            [(0, 0), (10, 0), (10 - 10 * 0.966, 10 * 0.259)],
            2.0)
        for poly in sharp:
            for pt in poly:
                self.assertLessEqual(
                    math.hypot(pt[0] - 10, pt[1]),
                    2.5 * 2.0 + 10)  # 端點本身距彎≤10
        joint = [pt for pt in sharp[0]
                 if abs(pt[0] - 10) < 6 and abs(pt[1]) < 6]
        for pt in joint:
            self.assertLessEqual(
                math.hypot(pt[0] - 10, pt[1]), 5.0 + 1e-9)
        hairpin = centerline_polygons(
            [(0, 0), (10, 0), (0, 0.001)], 2.0)
        self.assertTrue(all(p and len(p) == 4
                            for p in hairpin))
        self.assertEqual(
            centerline_polygons([(0, 0), (0, 0), (5, 5)], 2.0)[0],
            None)
        # 短段夾兩彎 miter 自交：退回 butt 矩形。
        short = centerline_polygons(
            [(0, 0), (0, 10), (1, 10), (1, 0)], 3.0)
        self.assertEqual(short[1], [(0.0, 13.0), (1.0, 13.0),
                                    (1.0, 7.0), (0.0, 7.0)])
        # 閉合環（圓環）首尾亦 miter 接頭：首段與末段
        # 共用接頭偏移點。
        ring = centerline_polygons(
            [(5, 5), (10, 10), (5, 15), (0, 10), (5, 5)], 2.0)
        self.assertTrue(set(ring[0]) & set(ring[-1]))
    def test_display_neighbor_segments_completed(self):
        # 第32項前半：橫路節點切三段，只有中段跨中心
        # 線合格；舊法只畫中段（lat -3..3）兩側缺塊，
        # 鄰段在顯示範圍內一併補齊。
        segs, near, _on = evaluate(
            [([(-9, 6), (-3, 6), (3, 6), (9, 6)], 4)])
        self.assertEqual(len(segs), 3)
        self.assertAlmostEqual(near, 4.0, places=6)
        self.assertLessEqual(
            min(p[0] for seg in segs for p in seg), -9.0)
        self.assertGreaterEqual(
            max(p[0] for seg in segs for p in seg), 9.0)
        # 已在路面段的鄰段同補齊：人在中段、末段轉北
        # 不跨中心線，仍畫出（nearest=0）。
        segs, near, _on = evaluate(
            [([(-9, 0), (-3, 0), (3, 0), (3, 9)], 4)])
        self.assertEqual(near, 0.0)
        self.assertEqual(len(segs), 3)
        self.assertGreaterEqual(
            max(p[1] for seg in segs for p in seg), 9.0)
        # 未合格 way 不擴展：平行側路仍不畫（弱提示
        # 語意不變），合格路鄰段不帶出另一條側路。
        segs, _near, _on = evaluate([
            ([(-9, 6), (-3, 6), (3, 6), (9, 6)], 4),
            ([(6, -5), (6, 20)], 4)])
        self.assertEqual(len(segs), 3)
        # area 覆蓋的鄰段仍抑制（推估寬不壓真 area）：
        # 右鄰段落入 area 只採 area，area 未合格不畫，
        # 中段＋左鄰段共 2 段。
        segs, near, _on = evaluate([
            ([(3, 3), (10, 3), (10, 9), (3, 9)], 4, True,
             "area", "residential"),
            ([(-9, 6), (-3, 6), (3, 6), (9, 6)], 4,
             False, "default", "residential")])
        self.assertAlmostEqual(near, 4.0, places=6)
        self.assertEqual(len(segs), 2)
        self.assertLess(
            max(p[0] for seg in segs for p in seg), 3.5)
        # 鄰段補齊仍受封頂 24（密集節點橫路）。
        dense = [(x, 6) for x in range(-30, 31, 2)]
        segs, _near, _on = evaluate([(dense, 4)])
        self.assertLessEqual(len(segs), MAX_SEGMENTS)
        self.assertTrue(segs)
    def test_miter_neighbor_swift_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        for needle in ("centerlinePolygons",
                       "miterLimitRatio = 2.5",
                       "displayWayNear",
                       "鄰段補齊"):
            self.assertIn(needle, swift)
    def test_area_centerline_graze_and_intervals(self):
        # area 只擦走廊側邊（lat 0.5..5）：不觸發
        segs, near, _on = evaluate(
            [([(0.5, 5), (5, 5), (5, 11), (0.5, 11)], 6, True)])
        self.assertEqual(segs, []); self.assertIsNone(near)
        # area 中心線交集長0.4m<0.5 擦邊不觸發；0.6m 觸發
        for fwd_lo, fwd_hi, expected in ((7.8, 8.2, None),
                                         (7.7, 8.3, 7.7)):
            area = ([(-5, fwd_lo), (5, fwd_lo),
                     (5, fwd_hi), (-5, fwd_hi)], 6, True)
            segs, near, _on = evaluate([area])
            if expected is None:
                self.assertEqual(segs, [])
                self.assertIsNone(near)
            else:
                self.assertTrue(segs)
                self.assertAlmostEqual(near, expected, places=6)
        # 非凸 area：中心線兩段交集 [5,7]/[9,11]，near=5
        notch = [(-5, 5), (5, 5), (5, 11), (-5, 11),
                 (-5, 9), (1, 9), (1, 7), (-5, 7)]
        self.assertEqual(centerline_intervals(notch),
                         [(5, 7), (9, 11)])
        _segs, near, _on = evaluate([(notch, 6, True)])
        self.assertAlmostEqual(near, 5.0, places=6)
    def test_centerline_swift_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        self.assertIn("centerlineMinOverlapM = 0.5", swift)
        self.assertIn("centerlineQualifying", swift)
        self.assertIn("centerlineIntervals", swift)
        self.assertNotIn("clippedCorridor", swift)
    def test_road_exit_boundary_inclusive(self):
        # 近緣恰10.5m仍回報 nearest（遲滯退出門檻），
        # 10.51m不回報；顯示多邊形裁到 fwd≤10 可為空
        segs, near, _on = evaluate([([(-20, 13.5), (20, 13.5)], 6)])
        self.assertAlmostEqual(near, 10.5, places=6)
        segs, _, _on = evaluate([([(-20, 13.51), (20, 13.51)], 6)])
        self.assertEqual(segs, [])
    def test_shallow_angle_crossing_triggers(self):
        # 與前向夾角約11°的路穿過走廊（淺角穿越）：提示
        segs, near, _on = evaluate([([(-2, -10), (2, 10)], 6)])
        self.assertTrue(segs)
        self.assertEqual(near, 0.0)
    def test_y_merge_shallow_branch_triggers(self):
        # Y 型匯入：支路以約22°自右前方匯入，中心線入路
        # 4.0m（走廊側緣3.64m 是低報），舊 <35° 抑制漏報。
        segs, near, _on = evaluate([([(4, 14), (0, 4)], 4.5)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 4.0, places=6)
    def test_diagonal_grazing_corridor_no_trigger(self):
        # 45°斜路只擦到走廊右側：多邊形 lat∈[0.44, 6.06]，
        # 與走廊重疊僅0.46m<0.9，未觸及中線，不觸發，
        # 避免側邊斜路誤報。
        segs, near, _on = evaluate([([(1.5, 3), (5, 6.5)], 3)])
        self.assertEqual(segs, [])
        self.assertIsNone(near)
    def test_diagonal_entering_corridor_without_spanning(self):
        # 45°斜路自右側進到中心線（latLo=-0.56）但未完整
        # 橫跨 ±0.9：舊橫跨規則漏報；中心線交集長1.12m
        # ≥0.5 觸發，入路3.5m。左側鏡像同理。只擦角落
        # （latLo=-0.06、交集長0.12m<0.5）是擦邊不觸發。
        for enu in ([(0.5, 3), (4.5, 7)], [(-0.5, 3), (-4.5, 7)]):
            with self.subTest(enu=enu):
                segs, near, _on = evaluate([(enu, 3)])
                self.assertTrue(segs)
                self.assertAlmostEqual(near, 3.5, places=6)
        for enu in ([(1, 3), (5, 7)], [(-1, 3), (-5, 7)]):
            with self.subTest(enu=enu):
                segs, near, _on = evaluate([(enu, 3)])
                self.assertEqual(segs, [])
                self.assertIsNone(near)
    def test_diagonal_overlap_boundary(self):
        # 路寬2√2、45°：latLo=0 邊恰壓中心線是擦邊，
        # 即使走廊重疊恰0.9m 也不觸發；整段左移0.5m
        # 中心線交集長1.0m 觸發 near=3.5；右移0.1m
        # 中心線未進路不觸發。
        width = 2 * math.sqrt(2)
        segs, near, _on = evaluate([([(1, 3), (5, 7)], width)])
        self.assertEqual(segs, []); self.assertIsNone(near)
        segs, near, _on = evaluate(
            [([(0.5, 3), (4.5, 7)], width)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 3.5, places=6)
        segs, near, _on = evaluate(
            [([(1.1, 3), (5.1, 7)], width)])
        self.assertEqual(segs, []); self.assertIsNone(near)
    def test_next_angle_mode_transitions(self):
        # 遲滯轉移表（鏡像 Swift nextAngleMode）
        cases = [
            (None, 45, 0.9, "diagonal"),   # 斜交進門檻恰達
            (None, 45, 0.89, None),        # 擦邊不進
            (None, 34, 0.5, "shallow"),
            ("shallow", 39, 0.5, "shallow"),  # 跨35不被踢掉
            ("shallow", 41, 0.5, None),       # 升至40解除
            ("diagonal", 45, 0.45, "diagonal"),  # 重疊退門檻
            ("diagonal", 45, 0.44, None),
            (None, 54, 0.5, None),         # 未達55擦邊不進
            (None, 56, 0.5, "cross"),
            ("cross", 52, 0.5, "cross"),   # 退至50才解除
            ("cross", 49, 0.5, None),
            ("cross", 49, 1.8, "diagonal"),  # 重疊夠降斜交
            ("cross", 52, 0.0, "cross"),   # 恰觸走廊邊算入廊
            ("cross", 52, -0.01, None),    # 離開走廊解除
        ]
        for prev, angle, overlap, expected in cases:
            with self.subTest(prev=prev, angle=angle,
                              overlap=overlap):
                self.assertEqual(
                    next_angle_mode(prev, angle, overlap), expected)
    def _diag_overlap_half(self, theta_deg):
        # 夾角 theta、長0.5寬0.5小段置於中心線（fwd≈6）：
        # 走廊重疊≈0.70m<0.9（斜交全新判定不入廊，隔離
        # 模式門檻），中心線交集長≥0.5m 真正入路。同一
        # (way序,段序) 跨輪改角度模擬朝向轉動。舊 helper
        # latLo=0.4 只擦走廊側邊，中心線判定下永不觸發。
        th = math.radians(theta_deg)
        dx, dy = math.sin(th) * 0.25, math.cos(th) * 0.25
        return ([(-dx, 6 - dy), (dx, 6 + dy)], 0.5)
    def test_shallow_boundary_hysteresis_35(self):
        # 重疊0.5m：34°淺角觸發後角度升到36/39°仍提示
        # （全新判定36°不觸發），升到41°解除；解除後36°
        # 不自動恢復，須回到<35°才再觸發——遲滯環不閃爍。
        state = {}
        seq = [(34, True), (36, True), (39, True), (41, False),
               (36, False), (34, True)]
        for theta, expected in seq:
            with self.subTest(theta=theta):
                segs, _near, _on = evaluate(
                    [self._diag_overlap_half(theta)],
                    angle_state=state)
                self.assertEqual(bool(segs), expected)
        segs, _near, _on = evaluate([self._diag_overlap_half(36)])
        self.assertEqual(segs, [])  # 全新判定對照
    def test_cross_boundary_hysteresis_55(self):
        # 重疊0.5m：54°不觸發、56°橫切觸發、退回52°仍
        # 提示、退到49°解除；解除後52°不恢復，須再達55°。
        state = {}
        seq = [(54, False), (56, True), (52, True), (49, False),
               (52, False), (56, True)]
        for theta, expected in seq:
            with self.subTest(theta=theta):
                segs, _near, _on = evaluate(
                    [self._diag_overlap_half(theta)],
                    angle_state=state)
                self.assertEqual(bool(segs), expected)
    def test_diagonal_centerline_graze_gate(self):
        # 45°斜段逐步右移：中心線交集長1.12→0.52m 仍
        # 提示，移到只擦角落（0.12m<0.5）即解除，即使
        # 走廊重疊0.96m≥0.9 斜交模式仍在；移回交集
        # ≥0.5 恢復。擦邊門檻獨立於角度遲滯模式。
        state = {}
        seq = [(-0.5, True), (-0.2, True), (0.0, False),
               (-0.2, True)]
        for shift, expected in seq:
            with self.subTest(shift=shift):
                segs, _near, _on = evaluate(
                    [([(1 + shift, 3), (5 + shift, 7)], 3)],
                    angle_state=state)
                self.assertEqual(bool(segs), expected)
    def test_angle_state_pruned_when_segment_gone(self):
        # 路段消失（重查換幾何）後舊遲滯狀態被修剪，不留殘留
        state = {}
        evaluate([self._diag_overlap_half(56)], angle_state=state)
        self.assertEqual(len(state), 1)
        evaluate([], angle_state=state)
        self.assertEqual(state, {})

    # --- 顯示段封頂24：全掃依距離排序取最近，不按輸入順序截 ---
    def test_segments_capped_to_nearest_24_not_input_order(self):
        # 30條橫路寬2m，近緣9.9→1.2m（步距0.3）遠到近輸入：
        # 按輸入順序截會留下最遠24段、擠掉最近6段。
        ways = [([(-20, 10.9 - 0.3 * i), (20, 10.9 - 0.3 * i)], 2)
                for i in range(30)]
        segs, near, _on = evaluate(ways)
        self.assertEqual(len(segs), 24)
        self.assertAlmostEqual(near, 1.2, places=6)
        mins = [min(p[1] for p in seg) for seg in segs]
        self.assertEqual(mins, sorted(mins))
        for got, i in zip(mins, range(24)):
            self.assertAlmostEqual(got, 1.2 + 0.3 * i, places=6)
    def test_nearest_24_across_area_and_centerline(self):
        # 24條中心線近緣3.0–9.9m（步距0.3m，大於近似
        # 去重門檻不互併）先到、最近的 area 路面（近緣
        # 1m）最後到：area 須入選，最遠中心線（近緣
        # 9.9m）被擠掉，留到近緣9.6m。
        ways = [([(-20, 4.0 + 0.3 * i), (20, 4.0 + 0.3 * i)], 2)
                for i in range(24)]
        ways.append(([(-5, 1), (5, 1), (5, 3), (-5, 3)], 6, True))
        segs, near, _on = evaluate(ways)
        self.assertEqual(len(segs), 24)
        self.assertAlmostEqual(near, 1.0, places=6)
        mins = [min(p[1] for p in seg) for seg in segs]
        self.assertAlmostEqual(mins[0], 1.0, places=6)
        self.assertAlmostEqual(mins[-1], 9.6, places=6)
    def test_dense_offset_centerlines_dedup_union_no_gap(self):
        # 明文規格（P-B）：24條寬2m中心線間距0.1m，
        # 相鄰段重疊95%、對稱差比0.2/2=10%≤12%，屬
        # 近似重複去重而非誤併：加 area 共留13段，
        # nearest 不受影響；保留的12段同 lat 範圍、
        # fwd 區間逐段重疊連成5.0–9.2m實心帶，聯集
        # 無內部缺塊（最遠0.1m尾條隨去重捨去）。
        ways = [([(-20, 6.0 + 0.1 * i), (20, 6.0 + 0.1 * i)], 2)
                for i in range(24)]
        ways.append(([(-5, 1), (5, 1), (5, 3), (-5, 3)], 6, True))
        segs, near, _on = evaluate(ways)
        self.assertEqual(len(segs), 13)
        self.assertAlmostEqual(near, 1.0, places=6)
        center = [seg for seg in segs
                  if min(p[1] for p in seg) > 3.0]
        self.assertEqual(len(center), 12)
        lat_ranges = {(round(min(p[0] for p in seg), 6),
                       round(max(p[0] for p in seg), 6))
                      for seg in center}
        self.assertEqual(len(lat_ranges), 1)
        bands = sorted((min(p[1] for p in seg),
                        max(p[1] for p in seg))
                       for seg in center)
        merged_lo, merged_hi = bands[0]
        for lo, hi in bands[1:]:
            self.assertLessEqual(lo, merged_hi)  # 無缺口
            merged_hi = max(merged_hi, hi)
        self.assertAlmostEqual(merged_lo, 5.0, places=6)
        self.assertAlmostEqual(merged_hi, 9.2, places=6)


    # --- DTO/歸屬組：同路雙表示去重/歸屬/段排序 ---
    def test_dual_area_centerline_only_area_counts(self):
        # 同路雙表示：area 真路面近緣5m，中心線推估寬
        # 13m 近緣0.5m 壓過真實 area。段全落入 area
        # （比例1）只採 area：nearest=5、來源 area、
        # 只畫一段。中心線先到也不得搶。
        area = ([(-5, 5), (5, 5), (5, 9), (-5, 9)],
                6, True, "area", "residential")
        line = ([(-4, 7), (4, 7)], 13, False,
                "default", "residential")
        for ways in ([area, line], [line, area]):
            segs, near, on, info, _on_info = \
                evaluate_full(ways)
            self.assertEqual(len(segs), 1)
            self.assertAlmostEqual(near, 5.0, places=6)
            self.assertFalse(on)
            self.assertEqual(info["width_source"], "area")
            self.assertIsNone(info["width_m"])
    def test_dual_long_centerline_local_cover(self):
        # 長中心線段穿過同路 area：落入比例僅0.25，
        # 但同等級＋對齊＋段最近原點(0,7)在 area 內，
        # 本地覆蓋只採 area，推估近緣0.5m 不搶。
        area = ([(-5, 5), (5, 5), (5, 9), (-5, 9)],
                6, True, "area", "residential")
        line = ([(-20, 7), (20, 7)], 13, False,
                "default", "residential")
        segs, near, _on, info, _oi = evaluate_full(
            [line, area])
        self.assertEqual(len(segs), 1)
        self.assertAlmostEqual(near, 5.0, places=6)
        self.assertEqual(info["width_source"], "area")
        # 無同等級證據（highway 缺省）長段不抑制：
        # 重疊低只採 area 會吃掉整條路，維持雙評估。
        segs, near, _on = evaluate(
            [([(-20, 7), (20, 7)], 13),
             ([(-5, 5), (5, 5), (5, 9), (-5, 9)], 6, True)])
        self.assertAlmostEqual(near, 0.5, places=6)
        self.assertEqual(len(segs), 2)
    def test_far_area_patch_does_not_eat_near_centerline(self):
        # area 在同路遠處另一截（fwd20–30），段最近
        # 原點不在 area 內：近處中心線 onRoad 不被
        # 遠處 area 吃掉。
        line = ([(0, -5), (0, 30)], 4.5, False,
                "default", "residential")
        far_area = ([(-2, 20), (2, 20), (2, 30), (-2, 30)],
                    6, True, "area", "residential")
        _segs, near, on = evaluate([line, far_area])
        self.assertTrue(on)
        self.assertEqual(near, 0.0)
    def test_crossing_distinct_road_not_suppressed(self):
        # 異路穿越 area（巷道 service 穿 primary
        # area，落入比例低、方向垂直）：不抑制，
        # nearest 取巷道近緣2m、來源巷道。
        area = ([(-10, 5), (10, 5), (10, 9), (-10, 9)],
                6, True, "area", "primary")
        alley = ([(0, 2), (0, 20)], 4.5, False,
                 "lanes", "service")
        _segs, near, _on, info, _oi = evaluate_full(
            [area, alley])
        self.assertAlmostEqual(near, 2.0, places=6)
        self.assertEqual(info["width_source"], "lanes")
        self.assertEqual(info["way_id"], 1)
    def test_parallel_side_dual_no_false_on_road(self):
        # 平行側路真路面 lat1–5，推估寬13四邊形
        # lat-3.5–9.5 含原點假 onRoad；段全落入
        # area 只採 area：不觸發、不 onRoad、無段。
        area = ([(1, -10), (5, -10), (5, 10), (1, 10)],
                6, True, "area", "residential")
        line = ([(3, -8), (3, 8)], 13, False,
                "default", "residential")
        segs, near, on = evaluate([line, area])
        self.assertEqual(segs, [])
        self.assertIsNone(near)
        self.assertFalse(on)
    def test_on_road_attribution_separate_from_nearest(self):
        # 人在 A 路（lanes）上，B 路路緣貼腳 near=0
        # 先到：on_road_info/nearest_info 歸屬 A，
        # 不拿 B 的 width 來源冒充所在路面。
        edge = ([(-20, 3), (20, 3)], 6, False, "width")
        lane = ([(2, -5), (2, 20)], 6, False, "lanes")
        _segs, near, on, info, on_info = evaluate_full(
            [edge, lane])
        self.assertTrue(on)
        self.assertEqual(near, 0.0)
        self.assertEqual(on_info["width_source"], "lanes")
        self.assertEqual(on_info["way_id"], 1)
        self.assertEqual(info["width_source"], "lanes")
        self.assertEqual(info["way_id"], 1)
    def test_nearest_attribution_from_contributor(self):
        # nearest 貢獻者歸屬：近路 width 來源/寬度/
        # way_id 同源回傳，遠路 default 不混入。
        near_way = ([(-20, 8), (20, 8)], 6, False, "width")
        far_way = ([(-20, 12), (20, 12)], 6, False,
                   "default")
        _segs, near, _on, info, on_info = evaluate_full(
            [far_way, near_way])
        self.assertAlmostEqual(near, 5.0, places=6)
        self.assertEqual(info["width_source"], "width")
        self.assertEqual(info["width_m"], 6)
        self.assertEqual(info["way_id"], 1)
        self.assertIsNone(on_info)
    def test_duplicate_segments_do_not_crowd_cap(self):
        # 30 份重複同路＋1 條遠路：同形段去重，
        # 只剩 2 段，遠路不被重複段擠出封頂。
        ways = [([(-20, 8), (20, 8)], 6)
                for _ in range(30)]
        ways.append(([(-20, 11), (20, 11)], 6))
        segs, near, _on = evaluate(ways)
        self.assertEqual(len(segs), 2)
        self.assertAlmostEqual(near, 5.0, places=6)
        mins = sorted(min(p[1] for p in seg) for seg in segs)
        self.assertEqual(mins, [5.0, 8.0])
    def test_near_duplicate_segments_dedup(self):
        # 第32項後半去重強化：同形段多共線頂點、
        # 量化界抖動（1.04 vs 1.06）、微偏移雙表示
        # 皆只留一段；相鄰平行段（質心差 2m）不誤併。
        base = [(-3, 5), (3, 5), (3, 8), (-3, 8)]
        collinear = [(-3, 5), (0, 5), (3, 5), (3, 8),
                     (-3, 8)]
        shifted = [(-2.9, 5.06), (3.1, 5.06), (3.1, 8.06),
                   (-2.9, 8.06)]
        got = nearest_segments(
            [(5.0, base, "default"),
             (5.0, collinear, "default"),
             (5.0, shifted, "area")])
        self.assertEqual(len(got), 1)
        # 同距 area 真幾何優先保留
        self.assertEqual(got[0], shifted)
        parallel = [(-3, 7), (3, 7), (3, 10), (-3, 10)]
        got = nearest_segments(
            [(5.0, base, "default"),
             (7.0, parallel, "default")])
        self.assertEqual(len(got), 2)
    def test_display_nearest_smoothing(self):
        # 第32項後半：整數界抖動不閃、接近不延遲、
        # 遠離保守、跳變採真值。
        shown = None
        seq = []
        for raw in (4.6, 4.4, 4.6, 4.4, 4.55, 4.45):
            shown = smoothed_display_nearest_m(shown, raw)
            seq.append(round(shown))
        self.assertEqual(len(set(seq)), 1)
        # 持續接近：顯示至多比真值遠 0.2m
        shown = 6.0
        for raw in (5.8, 5.5, 5.2, 4.9, 4.6, 4.3, 4.0):
            shown = smoothed_display_nearest_m(shown, raw)
            self.assertLessEqual(shown, raw + 0.2 + 1e-9)
        # 遠離：顯示偏近不假裝退遠；跳變採真值
        self.assertEqual(
            smoothed_display_nearest_m(4.0, 4.4), 4.0)
        self.assertAlmostEqual(
            smoothed_display_nearest_m(4.0, 4.9), 4.4)
        self.assertEqual(
            smoothed_display_nearest_m(6.0, 4.0), 4.0)
        self.assertEqual(
            smoothed_display_nearest_m(None, 4.4), 4.4)
        # 文案數字用平滑值、腳邊判定用真值
        text = distance_text(4.4, 1.0, 5.0, True,
                             display_nearest_m=4.6)
        self.assertIn("前方入路約 5 公尺", text)
        text = distance_text(0.8, 1.0, 5.0, True,
                             display_nearest_m=1.4)
        self.assertIn("腳邊", text)
    def test_segment_sort_secondary_origin_distance(self):
        # 同 nearestM 次鍵=段到原點距離、再 min fwd：
        # 正前方段先於側邊段，掃描序在前也擠不掉。
        ahead = [(-1, 5), (1, 5), (1, 7), (-1, 7)]
        side = [(3, 5), (5, 5), (5, 7), (3, 7)]
        far = [(6, 5), (8, 5), (8, 7), (6, 7)]
        got = nearest_segments(
            [(5.0, far, "default"), (5.0, side, "default"),
             (5.0, ahead, "default")])
        self.assertEqual(got, [ahead, side, far])
        # 原點距離同（5m）以 min fwd 分：fwd4 段在前
        low = [(3, 4), (4, 4), (4, 5), (3, 5)]
        got = nearest_segments(
            [(5.0, ahead, "default"), (5.0, low, "default")])
        self.assertEqual(got, [low, ahead])
        # 封頂：24 段同距側邊段先到＋正前方段最後，
        # 正前方段入選、一段側邊被擠掉。
        entries = []
        for i in range(24):
            lat = 6 + i * 0.1
            entries.append((5.0, [(lat, 5), (lat + 1, 5),
                                  (lat + 1, 7), (lat, 7)],
                            "default"))
        entries.append((5.0, ahead, "default"))
        got = nearest_segments(entries)
        self.assertEqual(len(got), 24)
        self.assertIn(ahead, got)
    def test_swift_dto_attribution_wiring(self):
        # Swift 接線：關聯去重/onRoadInfo/段去重次鍵
        # 在 RoadAhead，recompute 不再 segs.min 反推。
        swift = (pathlib.Path(__file__).resolve().parent
                 .parent / "Sources" / "RoadAhead.swift") \
            .read_text()
        for needle in ("centerlineCoveredByArea",
                       "areaCoverInsideFraction",
                       "areaCoverLocalFraction",
                       "onRoadInfo",
                       "segmentOriginDistanceM",
                       "segmentPolygonKey"):
            self.assertIn(needle, swift)
        self.assertNotIn("= segs.min", swift)
    def test_road_legend_attribution_edge_grades(self):
        # 第31項後半：OSM 歸屬跟到顯示處（3D/2D/PiP）、
        # 圖例解釋深灰面=車路（全版灰底下不混淆）、近/遠邊分級色；裁剪假邊不畫。
        root = pathlib.Path(__file__).resolve().parent.parent
        bridge = (root / "WebUI/bridge.js").read_text()
        pip = (root / "Sources/PiPController.swift").read_text()
        for needle in ("© OpenStreetMap contributors",
                       # 圖例短版（右欄寬度約束）：深邊<3m、
                       # 淡邊≥6m 與 ROAD_EDGE_GRADES 分級
                       # 一致，且只在深灰面實際畫出時宣稱
                       'var legendLine = roadDrawn ?\n'
                       '      "深灰面=車路·深邊<3m·淡邊≥6m" : "";',
                       "roadAttributionText", "drawRoadLegend",
                       "roadEdgesOf", "ROAD_EDGE_GRADES"):
            self.assertIn(needle, bridge)
        # 3D 與 2D 兩處都畫圖例/歸屬，缺一處即回歸
        self.assertEqual(bridge.count("drawRoadLegend(ctx, w, h, road"), 2)
        self.assertEqual(bridge.count("roadEdgesOf(clipped, rangeM).forEach"), 2)
        # 分級門檻 3m/6m、裁剪界邊排除
        self.assertIn("{ maxM: 3,", bridge)
        self.assertIn("{ maxM: 6,", bridge)
        self.assertIn("onBound(a, b, 0, -3.8)", bridge)
        # 歸屬欄位畸形退回固定文案，不上任意字串
        self.assertIn('t.indexOf("OpenStreetMap") >= 0', bridge)
        # PiP 同步：圖例/歸屬＋同門檻分級＋裁剪界排除
        for needle in ("© OpenStreetMap contributors",
                       "深灰面=車路", "深邊=近邊", "淡邊=遠邊",
                       "drawnEdgeGrades",
                       "nearM <= 3", "nearM <= 6",
                       "onBound(0, -3.8)", "roadDrawn"):
            self.assertIn(needle, pip)


class GeometryTriggerRepair(unittest.TestCase):
    """幾何觸發六項修復：側邊弱提示/onRoad 遲滯/
    中心線交集遲滯/hi=0 身後/跨 way 合併/入路文案。"""

    def test_parallel_side_edge_lat02_weak_hint(self):
        # 平行側路路緣 lat0.2 進走廊：前方不觸發
        # （nearest None、不畫段），側邊弱提示至少報，
        # 淺角文案降級且不報距離。
        result = evaluate_detail([([(3.2, -5), (3.2, 20)], 6)])
        self.assertEqual(result["segs"], [])
        self.assertIsNone(result["nearest"])
        hint = result["side_hint"]
        self.assertIsNotNone(hint)
        self.assertEqual(hint["direction"], "right")
        self.assertTrue(hint["shallow"])
        text = side_road_text(hint, 1.0, 5.0, True)
        self.assertIn("右側可能有車路邊緣", text)
        self.assertIn("接近平行", text)
        self.assertNotRegex(text, r"\d")
        # 走廊外平行路/身後側路不提示
        for enu in ([(5, -5), (5, 20)], [(3.2, -20), (3.2, -5)]):
            self.assertIsNone(
                evaluate_detail([(enu, 6)])["side_hint"])

    def test_sidewalk_yaw_parallel_road_not_front(self):
        # 人行道偏航9-10°：平行路投影在前方跨中心線，
        # 不得誤報前方入路；降級側邊弱提示。
        for heading in (9, 10, -10):
            with self.subTest(heading=heading):
                result = evaluate_detail(
                    [([(3.2, -20), (3.2, 20)], 6)],
                    heading=heading)
                self.assertIsNone(result["nearest"])
                self.assertEqual(result["segs"], [])
                self.assertTrue(result["side_hint"]["shallow"])
        # 真淺角穿越（原點在路面內）與前方同向車道
        # （路面 fwd>0 才開始）仍前方觸發，不被降級。
        _segs, near, _on = evaluate([([(-2, -10), (2, 10)], 6)])
        self.assertEqual(near, 0.0)
        _segs, near, _on = evaluate([([(0, 5), (0, 20)], 4.5)])
        self.assertAlmostEqual(near, 5.0, places=6)

    def test_t_junction_exit_stops_at_side(self):
        # T字車道出口止於側邊 lat0.5：中心線未進路，
        # 側邊弱提示（非淺角，文案不降級、不報距離）。
        for enu, direction, side in (
                ([(0.5, 8), (20, 8)], "right", "右側前方"),
                ([(-20, 8), (-0.5, 8)], "left", "左側前方")):
            result = evaluate_detail([(enu, 6)])
            self.assertIsNone(result["nearest"])
            hint = result["side_hint"]
            self.assertEqual(hint["direction"], direction)
            self.assertFalse(hint["shallow"])
            text = side_road_text(hint, 1.0, 5.0, True)
            self.assertEqual(text, side + "有車路邊緣，請留意")
            self.assertNotRegex(text, r"\d")
        # 不精確時降級帶標籤
        hint = evaluate_detail(
            [([(0.5, 8), (20, 8)], 6)])["side_hint"]
        self.assertIn("僅供參考",
                      side_road_text(hint, 6.0, 25.0, False))

    def test_side_hint_enter_exit_hysteresis(self):
        # 進9.5/退10.5：10.2m 處已觸發者維持、未觸發
        # 者不進；退到10.6解除後須重進9.5。
        state = {}
        seq = [(12.4, True), (13.2, True), (13.6, False),
               (13.2, False), (12.4, True)]
        for y, expected in seq:
            with self.subTest(y=y):
                result = evaluate_detail(
                    [([(0.5, y), (20, y)], 6)],
                    trigger_state=state)
                self.assertEqual(
                    result["side_hint"] is not None, expected)

    def test_on_road_depth_hysteresis(self):
        # 深入>0.3進、淺入/貼邊維持、出邊緣外退；
        # 退後淺入不自動恢復，須再深入>0.3。
        state = {}
        seq = [(2.6, True), (2.9, True), (3.0, True),
               (3.1, False), (2.9, False), (2.6, True)]
        for x, expected in seq:
            with self.subTest(x=x):
                result = evaluate_detail(
                    [([(x, -5), (x, 20)], 6)],
                    trigger_state=state)
                self.assertEqual(result["on_road"], expected)
        # 全新判定淺入0.1m：nearest=0 貼邊但非 on_road
        result = evaluate_detail([([(2.9, -5), (2.9, 20)], 6)])
        self.assertFalse(result["on_road"])
        self.assertEqual(result["nearest"], 0.0)
        self.assertAlmostEqual(
            result["on_road_depth_m"], 0.1, places=6)
        # 純函式邊界
        self.assertFalse(update_on_road_latch(False, 0.3))
        self.assertTrue(update_on_road_latch(False, 0.31))
        self.assertTrue(update_on_road_latch(True, 0.0))
        self.assertFalse(update_on_road_latch(True, -0.01))

    def test_on_road_copy_by_accuracy(self):
        # 文案依 acc：誤差>3m 明示量級僅供參考，
        # 誤差小才「地圖估計」。
        self.assertEqual(
            distance_text(0, 4.0, 5.0, True, on_road=True),
            "可能已在車道上（定位誤差約4公尺，僅供參考）")
        self.assertEqual(
            distance_text(0, 1.0, 5.0, True, on_road=True),
            "可能已在車道上（地圖估計）")

    def test_centerline_overlap_hysteresis(self):
        # 交集進0.5/退0.25綁路段：0.4/0.3 維持觸發，
        # 0.2 解除，解除後0.4不自動恢復須重進0.5。
        state = {}
        seq = [(0.6, True), (0.4, True), (0.3, True),
               (0.2, False), (0.4, False), (0.6, True)]
        for width, expected in seq:
            with self.subTest(width=width):
                result = evaluate_detail(
                    [([(-5, 8), (5, 8)], width)],
                    trigger_state=state)
                self.assertEqual(
                    result["nearest"] is not None, expected)

    def test_centerline_behind_stops_at_feet_no_trigger(self):
        # hi=0 身後路面止於腳邊：不觸發、不側邊提示。
        result = evaluate_detail([([(-20, -3), (20, -3)], 6)])
        self.assertEqual(result["segs"], [])
        self.assertIsNone(result["nearest"])
        self.assertIsNone(result["side_hint"])
        # 交集長只計 fwd>=0：區間[-5.8,0.2] 前方長
        # 0.2<0.5 不合格（舊法全長6m 誤觸發）；
        # [-5.4,0.6] 前方長0.6 合格。
        poly = [(-20, -5.8), (20, -5.8), (20, 0.2),
                (-20, 0.2)]
        self.assertEqual(centerline_qualifying([poly]), [])
        poly = [(-20, -5.4), (20, -5.4), (20, 0.6),
                (-20, 0.6)]
        quals = centerline_qualifying([poly])
        self.assertEqual(len(quals), 1)
        self.assertEqual(quals[0][0], 0.0)

    def test_cross_way_intervals_merge(self):
        # 跨 way 交集合併：兩條窄路各交集0.3m 相接，
        # 合併0.6m 觸發且兩段都畫；單條不觸發只弱提示。
        ways = [([(-5, 5.15), (5, 5.15)], 0.3),
                ([(-5, 5.45), (5, 5.45)], 0.3)]
        result = evaluate_detail(ways)
        self.assertAlmostEqual(result["nearest"], 5.0,
                               places=6)
        self.assertEqual(len(result["segs"]), 2)
        single = evaluate_detail(ways[:1])
        self.assertIsNone(single["nearest"])
        self.assertIsNotNone(single["side_hint"])
        # area＋中心線跨表示合併同理
        result = evaluate_detail([
            ([(-5, 5), (5, 5), (5, 5.3), (-5, 5.3)], 6, True),
            ([(-5, 5.45), (5, 5.45)], 0.3)])
        self.assertAlmostEqual(result["nearest"], 5.0,
                               places=6)
        self.assertEqual(len(result["segs"]), 2)

    def test_front_entry_wording_and_side_appendix(self):
        # nearest 文案「前方入路約X」，不再「最近邊」；
        # 前方有路同時側緣迫近，附加側邊句不報距離。
        text = distance_text(5.4, 1.0, 5.0, True)
        self.assertEqual(text, "前方入路約 5 公尺，請留意")
        self.assertNotIn("最近邊", text)
        result = evaluate_detail([
            ([(-20, 8), (20, 8)], 6),
            ([(3.2, -5), (3.2, 20)], 6)])
        self.assertAlmostEqual(result["nearest"], 5.0,
                               places=6)
        self.assertIsNotNone(result["side_hint"])
        appendix = side_road_text(
            result["side_hint"], 1.0, 5.0, True, appendix=True)
        self.assertIn("右側可能有車路邊緣", appendix)
        self.assertNotRegex(appendix, r"\d")

    def test_geometry_trigger_swift_bridge_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        for needle in ("centerlineExitOverlapM = 0.25",
                       "onRoadEnterDepthM = 0.3",
                       "sideHintCandidate",
                       "shallowSideOnly",
                       "evaluateDetailed",
                       "TriggerState",
                       '"sideRoad"',
                       "前方入路約",
                       "sideRoadText"):
            self.assertIn(needle, swift)
        self.assertNotIn("車路最近邊約", swift)
        bridge_swift = (root / "Sources/WebBridge.swift") \
            .read_text()
        self.assertIn("var sideRoad: Bool = false",
                      bridge_swift)
        self.assertIn("roadAheadState.sideRoad", bridge_swift)
        bridge = (root / "WebUI/bridge.js").read_text()
        # 完整型別子句：帶了 sideRoad 須為 bool，畸形
        # 型別整層降級，不得只驗欄位存在。
        self.assertIn('("sideRoad" in ra && !isBool(ra.sideRoad))',
                      bridge)
        self.assertIn('ra.status === "sideRoad"', bridge)
        self.assertIn("前方入路約", bridge)
        self.assertNotIn("最近邊約", bridge)


class WidthEstimate(unittest.TestCase):
    def test_width_tag_beats_lanes_and_default(self):
        self.assertEqual(width_estimate(
            {"highway": "primary", "width": "4", "lanes": "4"}), 4)
        self.assertEqual(width_estimate(
            {"highway": "service", "width": "5.5", "lanes": "1"}), 5.5)
    def test_lanes_beats_default(self):
        # residential 2車道×2.8=5.6 > 預設4.5
        self.assertAlmostEqual(width_estimate(
            {"highway": "residential", "lanes": "2"}), 5.6)
        # service 3車道×2.8=8.4 > 預設5.6
        self.assertAlmostEqual(width_estimate(
            {"highway": "service", "lanes": "3"}), 8.4)
    def test_lanes_below_default_keeps_default(self):
        # lanes常只標快車道，與等級預設取大避免低估
        self.assertEqual(width_estimate(
            {"highway": "primary", "lanes": "2"}), 12)
        self.assertEqual(width_estimate(
            {"highway": "trunk", "lanes": "2"}), 13)
        self.assertEqual(width_estimate(
            {"highway": "service", "lanes": "1"}), 5.6)
    def test_lanes_legal_lane_widths(self):
        self.assertAlmostEqual(width_estimate(
            {"highway": "trunk", "lanes": "6"}), 19.5)
        self.assertAlmostEqual(width_estimate(
            {"highway": "primary", "lanes": "6"}), 18)
        self.assertAlmostEqual(width_estimate(
            {"highway": "secondary", "lanes": "4"}), 12)
        self.assertAlmostEqual(width_estimate(
            {"highway": "primary", "lanes:forward": "3",
             "lanes:backward": "3"}), 18)
    def test_invalid_width_falls_back_to_lanes(self):
        for bad in ("", "abc", "nan", "inf"):
            with self.subTest(width=bad):
                self.assertAlmostEqual(width_estimate(
                    {"highway": "residential", "width": bad,
                     "lanes": "2"}), 5.6)
    def test_invalid_lanes_falls_back_to_default(self):
        for bad in ("", "abc", "0", "-1", "nan"):
            with self.subTest(lanes=bad):
                self.assertEqual(width_estimate(
                    {"highway": "residential", "lanes": bad}), 4.5)
    def test_no_silent_clamp_range_validation(self):
        # 寬路不再 clamp 25 低估；離譜值拒絕 fallback，
        # 不夾成假寬度。lanes=20 錯誤標籤同理。實測
        # 另受等級相對檢查：trunk 40/60 接受，無等級
        # 40 與等級矛盾拒絕（見相對檢查測試）。
        self.assertEqual(width_estimate(
            {"highway": "trunk", "width": "40"}), 40)
        self.assertEqual(width_estimate(
            {"highway": "trunk", "width": "60"}), 60)
        self.assertEqual(width_estimate({"width": "40"}), 4.5)
        self.assertEqual(width_estimate({"width": "1"}), 4.5)
        self.assertEqual(width_estimate(
            {"highway": "trunk", "width": "61"}), 13)
        self.assertEqual(width_estimate(
            {"highway": "trunk", "width": "600"}), 13)
        self.assertEqual(width_estimate({"lanes": "20"}), 4.5)
        self.assertEqual(width_estimate({"lanes": "2.5"}), 4.5)
        # 合法多車道寬路：trunk 10車道×3.25=32.5，不封頂25
        self.assertAlmostEqual(width_estimate(
            {"highway": "trunk", "lanes": "10"}), 32.5)
    def test_width_units(self):
        cases = {"5.5": 5.5, "5.5m": 5.5, "5.5 m": 5.5,
                 "5.5M": 5.5, "5,5": 5.5, "550cm": 5.5,
                 "5500mm": 5.5, "5.5 metres": 5.5,
                 "~5.5": 5.5, "5-6": 6, "5;6": 6,
                 "18ft": 18*0.3048, "18 ft": 18*0.3048,
                 "12'6\"": 12*0.3048+6*0.0254,
                 "12ft6in": 12*0.3048+6*0.0254,
                 "72in": 72*0.0254,
                 # 範圍單位繼承：裸端繼承相鄰明示單位，
                 # 不是裸端當公尺（18-20ft≠18m）也不是
                 # 整組被範圍檢查拒絕（550-600cm=6m）；
                 # 裸端較大者證明繼承方向（20-18ft、
                 # 600-550cm、13-12ft6in 繼承 ft 非 in）
                 "18-20ft": 20*0.3048, "20-18ft": 20*0.3048,
                 "550-600cm": 6, "600-550cm": 6,
                 "5-6m": 6, "6-5m": 6,
                 "13-12ft6in": 13*0.3048,
                 "5500-6000mm": 6, "5;6m": 6,
                 # 全形數字/單位/小數點/連字號同義
                 "５.５": 5.5, "５．５": 5.5,
                 "５５０ｃｍ": 5.5, "１８-２０ｆｔ": 20*0.3048,
                 "５５０－６００ｃｍ": 6}
        for raw, expected in cases.items():
            with self.subTest(width=raw):
                self.assertAlmostEqual(
                    width_estimate({"width": raw}), expected)
                self.assertAlmostEqual(parse_length_m(raw), expected)
    def test_width_parse_rejects_junk(self):
        for bad in ("5abc", "5m6", "m5", "-5", "+5", "1e2",
                    "5..5", "nan", "inf", "5mm6", "12'13\"",
                    "5 m approx", "", "５abc", "5-abcm",
                    "18-20abc", "-18-20ft"):
            with self.subTest(width=bad):
                self.assertIsNone(parse_length_m(bad))
                # 拒絕後 fallback 等級預設，不部分解析
                self.assertEqual(width_estimate(
                    {"highway": "residential", "width": bad}), 4.5)
    def test_oneway_alone_not_halved(self):
        # oneway 本身不是分隔證據：台灣整條單行道全寬，
        # 無 lanes/分隔標籤不減半（tertiary 不再 3.5
        # 窄於 residential 4.5）
        for highway, expected in (("trunk", 13), ("primary", 12),
                                  ("secondary", 10),
                                  ("tertiary", 7)):
            with self.subTest(highway=highway):
                self.assertEqual(width_estimate(
                    {"highway": highway, "oneway": "yes"}), expected)
        self.assertEqual(width_estimate(
            {"highway": "primary", "oneway": "-1"}), 12)
        self.assertEqual(width_estimate(
            {"highway": "primary", "oneway": "no"}), 12)
        self.assertEqual(width_estimate(
            {"highway": "primary_link", "oneway": "yes"}), 6)
        self.assertEqual(width_estimate(
            {"highway": "residential", "oneway": "yes"}), 4.5)
        self.assertEqual(width_estimate(
            {"highway": "service", "oneway": "yes"}), 5.6)
        # 實測 width 是路面實寬，oneway 不影響
        self.assertEqual(width_estimate(
            {"highway": "primary", "oneway": "yes",
             "width": "15"}), 15)
    def test_divided_or_lanes_evidence_halves(self):
        # 分隔標籤/圓環：雙向預設取半，下限 4.5 保排序
        for highway, expected in (("trunk", 6.5), ("primary", 6),
                                  ("secondary", 5),
                                  ("tertiary", 4.5)):
            with self.subTest(highway=highway):
                self.assertEqual(width_estimate(
                    {"highway": highway,
                     "dual_carriageway": "yes"}), expected)
                self.assertEqual(width_estimate(
                    {"highway": highway,
                     "divided": "yes"}), expected)
        self.assertEqual(width_estimate(
            {"highway": "primary", "junction": "roundabout"}), 6)
        self.assertEqual(width_estimate(
            {"highway": "tertiary", "junction": "roundabout"}),
            4.5)
        # oneway＋車道數證據才減半：單向3車道 primary=9
        # 不被雙向預設12蓋過；2車道 trunk 取半預設6.5
        self.assertAlmostEqual(width_estimate(
            {"highway": "primary", "oneway": "yes",
             "lanes": "3"}), 9)
        self.assertAlmostEqual(width_estimate(
            {"highway": "primary", "oneway": "-1",
             "lanes": "2"}), 6)
        self.assertAlmostEqual(width_estimate(
            {"highway": "trunk", "oneway": "yes",
             "lanes": "2"}), 6.5)
        self.assertAlmostEqual(width_estimate(
            {"highway": "tertiary", "oneway": "yes",
             "lanes": "1"}), 4.5)
        # 車道數超等級上限不是證據：tertiary lanes=16
        # 整組拒絕、oneway 不減半
        self.assertEqual(width_estimate(
            {"highway": "tertiary", "oneway": "yes",
             "lanes": "16"}), 7)
        # 無 oneway 的 lanes 不觸發減半（雙向預設取大）
        self.assertEqual(width_estimate(
            {"highway": "primary", "lanes": "2"}), 12)
    def test_est_width_validation(self):
        # 參考寬 0.5–2 倍內推估接受（邊界含）
        self.assertEqual(width_estimate_with_source(
            {"highway": "residential", "est_width": "6"}),
            (6, "est_width"))
        self.assertEqual(width_estimate(
            {"highway": "trunk", "est_width": "26"}), 26)
        self.assertEqual(width_estimate(
            {"highway": "primary", "est_width": "6"}), 6)
        # 收緊後離譜/矛盾窄值拒絕：trunk est30（>2倍）、
        # 住宅巷 est25、primary est5.9（<0.5倍）/est2；
        # 舊 0.25 倍放行的 primary est3 同樣拒絕
        self.assertEqual(width_estimate_with_source(
            {"highway": "trunk", "est_width": "30"}),
            (13, "default"))
        self.assertEqual(width_estimate_with_source(
            {"highway": "residential", "est_width": "25"}),
            (4.5, "default"))
        for narrow in ("5.9", "3", "2"):
            with self.subTest(est_width=narrow):
                self.assertEqual(width_estimate(
                    {"highway": "primary",
                     "est_width": narrow}), 12)
        # lanes 優先：est 不得窄於 lanes/預設候選，
        # 即使在 0.5–2 倍內（primary 4車道 est6/9
        # 都用 lanes 12）；est 加寬（含路肩）才採用
        for narrow in ("6", "9"):
            with self.subTest(est_width=narrow):
                self.assertEqual(width_estimate_with_source(
                    {"highway": "primary", "lanes": "4",
                     "est_width": narrow}), (12, "lanes"))
        self.assertEqual(width_estimate_with_source(
            {"highway": "primary", "lanes": "4",
             "est_width": "15"}), (15, "est_width"))
        self.assertEqual(width_estimate_with_source(
            {"highway": "residential", "lanes": "2",
             "est_width": "5"}), (5.6, "lanes"))
        # est 與 lanes 矛盾時拒絕，用 lanes
        self.assertEqual(width_estimate_with_source(
            {"highway": "primary", "lanes": "4",
             "est_width": "50"}), (12, "lanes"))
        # width 實測優先於 est_width
        self.assertEqual(width_estimate_with_source(
            {"highway": "primary", "width": "9",
             "est_width": "20"}), (9, "width"))
    def test_measured_width_relative_check(self):
        # 實測寬鬆相對檢查 0.25–5 倍參考寬：等級矛盾
        # 值拒絕往下 fallback，不冒充實測
        self.assertEqual(width_estimate_with_source(
            {"highway": "residential", "width": "60"}),
            (4.5, "default"))
        self.assertEqual(width_estimate_with_source(
            {"highway": "primary", "width": "2"}),
            (12, "default"))
        # 邊界含：primary 3=0.25倍、residential
        # 22.5=5倍、trunk 60 在5倍內接受；超界拒絕
        self.assertEqual(width_estimate(
            {"highway": "primary", "width": "3"}), 3)
        self.assertEqual(width_estimate(
            {"highway": "residential", "width": "22.5"}), 22.5)
        self.assertEqual(width_estimate(
            {"highway": "residential", "width": "22.6"}), 4.5)
        self.assertEqual(width_estimate(
            {"highway": "trunk", "width": "60"}), 60)
        self.assertEqual(width_estimate(
            {"highway": "trunk", "width": "3"}), 13)
        # 參考寬含 lanes：primary 6車道 width4 與
        # lanes 推估18矛盾（<0.25倍）拒絕用 lanes
        self.assertEqual(width_estimate_with_source(
            {"highway": "primary", "lanes": "6",
             "width": "4"}), (18, "lanes"))
        # width:carriageway 矛盾拒絕後改看 width，
        # 都矛盾再往 est/lanes/default fallback
        self.assertEqual(width_estimate_with_source(
            {"highway": "residential",
             "width:carriageway": "60", "width": "6"}),
            (6, "width"))
        self.assertEqual(width_estimate_with_source(
            {"highway": "residential", "width": "60",
             "lanes": "2"}), (5.6, "lanes"))
    def test_lanes_grade_caps(self):
        # 等級上限內接受（邊界含）、超限整組拒絕
        # fallback 不 clamp：residential 16≠44.8
        caps = {"trunk": (16, 52), "primary": (12, 36),
                "secondary": (10, 30), "tertiary": (8, 24),
                "unclassified": (6, 16.8),
                "residential": (6, 16.8),
                "service": (4, 11.2), "living_street": (3, 8.4),
                "trunk_link": (8, 26), "primary_link": (6, 18),
                "secondary_link": (6, 18),
                "tertiary_link": (4, 12)}
        for highway, (cap, width) in caps.items():
            with self.subTest(highway=highway, lanes=cap):
                self.assertAlmostEqual(width_estimate(
                    {"highway": highway, "lanes": str(cap)}),
                    width)
            with self.subTest(highway=highway, lanes=cap + 1):
                self.assertEqual(width_estimate(
                    {"highway": highway,
                     "lanes": str(cap + 1)}),
                    DEFAULT_WIDTH[highway])
        self.assertEqual(width_estimate_with_source(
            {"highway": "residential", "lanes": "16"}),
            (4.5, "default"))
        # 方向分項合計同受上限；總數超限時分項救援
        self.assertAlmostEqual(width_estimate(
            {"highway": "residential", "lanes:forward": "3",
             "lanes:backward": "3"}), 16.8)
        self.assertEqual(width_estimate(
            {"highway": "residential", "lanes:forward": "4",
             "lanes:backward": "4"}), 4.5)
        self.assertAlmostEqual(width_estimate(
            {"highway": "residential", "lanes": "16",
             "lanes:forward": "2", "lanes:backward": "2"}), 11.2)
        # 全形車道數同義
        self.assertAlmostEqual(width_estimate(
            {"highway": "residential", "lanes": "２"}), 5.6)
    def test_width_source_labels(self):
        self.assertEqual(width_estimate_with_source(
            {"width:carriageway": "7"}), (7, "width:carriageway"))
        self.assertEqual(width_estimate_with_source(
            {"highway": "residential", "lanes": "2"}),
            (5.6, "lanes"))
        # lanes 推估低於預設、實際採預設時來源標 default
        self.assertEqual(width_estimate_with_source(
            {"highway": "primary", "lanes": "2"}), (12, "default"))
        self.assertEqual(width_estimate_with_source(
            {"highway": "primary"}), (12, "default"))
    def test_highway_defaults(self):
        # 原預設與法規下限推估取最大值（Howard定案）
        expected = {"trunk": 13, "primary": 12,
                    "secondary": 10, "tertiary": 7, "residential": 4.5,
                    "unclassified": 5.6, "service": 5.6,
                    "living_street": 4.0,
                    "trunk_link": 6.5, "primary_link": 6,
                    "secondary_link": 5, "tertiary_link": 4.5}
        for highway, width in expected.items():
            with self.subTest(highway=highway):
                self.assertEqual(
                    width_estimate({"highway": highway}), width)
    def test_area_highway_default(self):
        self.assertEqual(width_estimate(
            {"area:highway": "primary"}), 12)
    def test_service_default_near_edge(self):
        # 中心線在前方6m：service預設5.6m近緣3.2m
        _, near, _on = evaluate([([(-10, 6), (10, 6)],
                             width_estimate({"highway": "service"}))])
        self.assertAlmostEqual(near, 3.2, places=6)
        _, near, _on = evaluate([([(-10, 6), (10, 6)],
                             width_estimate({"highway": "residential",
                                             "width": "3"}))])
        self.assertAlmostEqual(near, 4.5, places=6)


class Accept(unittest.TestCase):
    def test_car_highways_included(self):
        for highway in sorted(CAR_HIGHWAYS):
            with self.subTest(highway=highway):
                self.assertTrue(accept({"highway": highway}))
    def test_service_included(self):
        self.assertTrue(accept({"highway": "service"}))
        self.assertTrue(accept(
            {"highway": "service", "service": "alley"}))
        self.assertFalse(accept(
            {"highway": "service", "service": "driveway"}))
        self.assertTrue(accept({"highway": "living_street"}))
    def test_parking_excluded(self):
        self.assertFalse(accept(
            {"highway": "service", "service": "parking_aisle"}))
        self.assertFalse(accept(
            {"highway": "service", "amenity": "parking"}))
        self.assertFalse(accept({"amenity": "parking"}))
        # 即使標了寬度/車道，停車場通道仍排除
        self.assertFalse(accept(
            {"highway": "service", "service": "parking_aisle",
             "width": "6", "lanes": "2"}))
    def test_non_car_highways_excluded(self):
        for highway in ("footway", "path", "pedestrian", "cycleway",
                        "steps", "track", "construction", "proposed",
                        "motorway", "motorway_link", "busway"):
            with self.subTest(highway=highway):
                self.assertFalse(accept({"highway": highway}))
        self.assertFalse(accept({}))
    def test_existing_exclusions_apply_to_service(self):
        base = {"highway": "service"}
        for extra in ({"access": "private"}, {"access": "no"},
                      {"motor_vehicle": "no"}, {"tunnel": "yes"},
                      {"covered": "yes"}, {"bridge": "yes"},
                      # 強證據與 layer 並存仍排除
                      {"bridge": "yes", "layer": "1"},
                      {"tunnel": "yes", "layer": "-1"}):
            with self.subTest(extra=extra):
                self.assertFalse(accept({**base, **extra}))
        # 單 layer -1/0/1 不排除（橋下地面/短橋）
        for layer in ("-1", "0", "1"):
            with self.subTest(layer=layer):
                self.assertTrue(accept({**base, "layer": layer}))
        # access=destination 有效機車權限即 destination，排除
        self.assertFalse(accept({**base, "access": "destination"}))


    def test_motorcycle_and_pedestrian_filter(self):
        # 保留：一般 trunk/primary、bus=yes 單獨出現
        for tags in ({"highway": "trunk"}, {"highway": "trunk_link"},
                     {"highway": "trunk", "motorroad": "no"},
                     {"highway": "primary", "bus": "yes"},
                     {"highway": "residential", "motorcycle": "yes"},
                     {"area:highway": "residential"}):
            with self.subTest(tags=tags):
                self.assertTrue(accept(tags))
        # 排除：機車禁行、motorroad、vehicle/motor_vehicle=no、
        # 公車專用組合不開例外、行人專用 area
        for tags in ({"highway": "trunk", "motorroad": "yes"},
                     {"highway": "trunk_link", "motorroad": "yes"},
                     {"highway": "primary", "motorroad": "yes"},
                     {"highway": "trunk", "motorcycle": "no"},
                     {"highway": "residential", "motorcycle": "no"},
                     {"highway": "primary", "vehicle": "no"},
                     {"highway": "primary", "access": "no", "bus": "yes"},
                     {"highway": "service", "motor_vehicle": "no",
                      "bus": "designated"},
                     {"highway": "primary", "vehicle": "no",
                      "bus": "yes"},
                     {"area:highway": "trunk", "motorroad": "yes"},
                     {"area:highway": "pedestrian"},
                     {"area:highway": "motorway"},
                     {"highway": "residential",
                      "area:highway": "pedestrian"},
                     {"highway": "primary", "motor_vehicle": "no",
                      "bus": "yes"},
                     {"highway": "primary", "motorcycle": "no",
                      "bus": "yes"},
                     {"highway": "residential",
                      "motorcycle": "private"},
                     {"highway": "trunk", "expressway": "yes"},
                     {"highway": "primary", "motorcycle": "No "},
                     {"area:highway": "service",
                      "service": "parking_aisle"}):
            with self.subTest(tags=tags):
                self.assertFalse(accept(tags))

    # --- 第19項：access 階層 / 條件 / 橋隧變體 / 正規化 / layer ---
    def test_access_hierarchy_specific_wins(self):
        keep = [
            {"highway": "residential", "access": "private",
             "motorcycle": "yes"},
            {"highway": "residential", "access": "no",
             "vehicle": "yes"},
            {"highway": "residential", "vehicle": "private",
             "motor_vehicle": "permissive"},
            {"highway": "residential", "motor_vehicle": "no",
             "motorcycle": "designated"},
            {"highway": "residential", "access": "destination",
             "motorcycle": "yes"},
            {"highway": "residential", "access": "permissive"},
            {"highway": "residential", "motorcar": "no"},
            {"highway": "residential", "access": "no",
             "motorcycle": "yes", "bus": "yes"},
        ]
        drop = [
            {"highway": "residential", "access": "yes",
             "vehicle": "private"},
            {"highway": "residential", "vehicle": "destination"},
            {"highway": "residential", "motor_vehicle": "delivery"},
            {"highway": "residential", "access": "customers"},
            {"highway": "residential", "access": "permit"},
            {"highway": "residential", "motorcycle": "delivery"},
            {"highway": "residential", "motorcycle": "use_sidepath"},
            {"highway": "residential", "access": "emergency"},
            {"highway": "residential", "access": "agricultural"},
            {"highway": "residential", "vehicle": "no",
             "bus": "designated"},
            {"highway": "residential", "access": "private",
             "motorcycle": "destination"},
        ]
        for tags in keep:
            with self.subTest(tags=tags):
                self.assertTrue(accept(tags))
        for tags in drop:
            with self.subTest(tags=tags):
                self.assertFalse(accept(tags))

    def test_access_directional(self):
        # 一向禁、另一向一般可走：仍有一般機車車流，收
        self.assertTrue(accept({"highway": "residential",
                                "motorcycle:forward": "no"}))
        self.assertTrue(accept({"highway": "residential",
                                "motorcycle": "no",
                                "motorcycle:backward": "yes"}))
        # 雙向皆禁：排除
        self.assertFalse(accept({"highway": "residential",
                                 "motorcycle:forward": "no",
                                 "motorcycle:backward": "private"}))
        self.assertFalse(accept({"highway": "residential",
                                 "vehicle:forward": "no",
                                 "vehicle:backward": "no"}))

    def test_conditional_tags(self):
        # 基本時段評估（本機時間）：2026-12-21 週一、
        # 2026-12-26 週六。限制時段內排除、時段外不全天殺。
        mon8 = datetime(2026, 12, 21, 8, 0)
        mon12 = datetime(2026, 12, 21, 12, 0)
        mon23 = datetime(2026, 12, 21, 23, 0)
        tue3 = datetime(2026, 12, 22, 3, 0)
        sat8 = datetime(2026, 12, 26, 8, 0)
        cases = [
            ({"highway": "residential",
              "motorcycle:conditional": "no @ (Mo-Fr 07:00-09:00)"},
             mon8, False),
            ({"highway": "residential",
              "motorcycle:conditional": "no @ (Mo-Fr 07:00-09:00)"},
             mon12, True),
            ({"highway": "residential",
              "motorcycle:conditional": "no @ (Mo-Fr 07:00-09:00)"},
             sat8, True),
            ({"highway": "residential",
              "access:conditional": "destination @ (08:00-17:00)"},
             mon12, False),
            ({"highway": "residential",
              "access:conditional": "destination @ (08:00-17:00)"},
             mon23, True),
            # 跨夜時段：23:00 與隔日 03:00 皆生效、12:00 不
            ({"highway": "residential", "access": "yes",
              "vehicle:conditional": "private @ (22:00-06:00)"},
             mon23, False),
            ({"highway": "residential", "access": "yes",
              "vehicle:conditional": "private @ (22:00-06:00)"},
             tue3, False),
            ({"highway": "residential", "access": "yes",
              "vehicle:conditional": "private @ (22:00-06:00)"},
             mon12, True),
            # 同階層 conditional 生效（condRank>=）：access=yes
            # 不得蓋掉 access:conditional 限制時段
            ({"highway": "residential", "access": "yes",
              "access:conditional": "no @ (Mo-Fr 07:00-09:00)"},
             mon8, False),
            ({"highway": "residential", "access": "yes",
              "access:conditional": "no @ (Mo-Fr 07:00-09:00)"},
             mon12, True),
            ({"highway": "residential", "motorcycle": "yes",
              "motorcycle:conditional": "no @ (07:00-09:00)"},
             mon8, False),
            # 更特定的無條件標籤覆蓋一般條件
            ({"highway": "residential", "motorcycle": "yes",
              "access:conditional": "no @ (22:00-06:00)"},
             mon23, True),
            # 多條目：週末許可、平日尖峰限制、其餘預設可走
            ({"highway": "residential",
              "motorcycle:conditional":
                  "yes @ (Sa-Su); no @ (Mo-Fr 07:00-09:00; "
                  "Mo-Fr 17:00-19:00)"},
             sat8, True),
            ({"highway": "residential",
              "motorcycle:conditional":
                  "yes @ (Sa-Su); no @ (Mo-Fr 07:00-09:00; "
                  "Mo-Fr 17:00-19:00)"},
             mon8, False),
            ({"highway": "residential",
              "motorcycle:conditional":
                  "yes @ (Sa-Su); no @ (Mo-Fr 07:00-09:00; "
                  "Mo-Fr 17:00-19:00)"},
             mon12, True),
            # 許可型條件在生效時段救援無條件限制、時段外不
            ({"highway": "residential", "motorcycle": "no",
              "motorcycle:conditional": "yes @ (Sa-Su)"},
             sat8, True),
            ({"highway": "residential", "motorcycle": "no",
              "motorcycle:conditional": "yes @ (Sa-Su)"},
             mon12, False),
            ({"highway": "residential",
              "motorcycle:conditional": "yes @ (Sa-Su)"},
             mon12, True),
            # 無法解析條件降級：限制型不殺、許可型不救援；
            # 舊式 hour_on 同降級
            ({"highway": "residential",
              "motorcycle:conditional": "no @ (sunrise-sunset)"},
             mon8, True),
            ({"highway": "residential", "motorcycle": "no",
              "motorcycle:conditional": "yes @ (sunrise-sunset)"},
             mon8, False),
            ({"highway": "residential", "hour_on": "07:00"},
             mon8, True),
            ({"highway": "residential", "motorcycle": "yes",
              "hour_on": "07:00"}, mon8, True),
        ]
        for tags, now, expected in cases:
            with self.subTest(tags=tags, now=now):
                self.assertEqual(accept(tags, now=now), expected)

    def test_conditional_directional_and_unrelated(self):
        mon8 = datetime(2026, 12, 21, 8, 0)   # 週一
        mon12 = datetime(2026, 12, 21, 12, 0)
        # 方向分開：單向條件限制、另一向可走仍收；雙向皆限才拒
        self.assertTrue(accept(
            {"highway": "residential",
             "motorcycle:forward:conditional":
                 "no @ (Mo-Fr 07:00-09:00)"}, now=mon8))
        both = {"highway": "residential",
                "motorcycle:forward:conditional":
                    "no @ (Mo-Fr 07:00-09:00)",
                "motorcycle:backward:conditional":
                    "no @ (Mo-Fr 07:00-09:00)"}
        self.assertFalse(accept(both, now=mon8))
        self.assertTrue(accept(both, now=mon12))
        # 方向無條件許可覆蓋一般條件（該向）；另一向受限不影響
        self.assertTrue(accept(
            {"highway": "residential",
             "motorcycle:forward": "yes",
             "motorcycle:conditional": "no @ (07:00-09:00)"},
            now=mon8))
        # 與機車無關條件不排除：尺寸/重量門檻、階層外
        # conditional（hgv/bus/maxweight/bicycle）
        for extra in (
                {"access:conditional": "no @ (weight>3.5)"},
                {"motorcycle:conditional": "no @ (maxweight>3.5)"},
                {"access:conditional": "no @ (height>2.5)"},
                {"access:conditional":
                    "no @ (Mo-Fr 07:00-09:00 and weight>3.5)"},
                {"hgv:conditional": "no @ (Mo-Fr 07:00-09:00)"},
                {"bus:conditional": "no @ (Mo-Fr 07:00-09:00)"},
                {"maxweight:conditional": "3.5 @ (Mo-Fr)"},
                {"bicycle:conditional": "no @ (Mo-Fr 07:00-09:00)"}):
            with self.subTest(extra=extra):
                self.assertTrue(accept(
                    {"highway": "residential", **extra}, now=mon8))
        # or 混合：時間分支仍生效
        mixed = {"highway": "residential",
                 "access:conditional":
                     "no @ (weight>3.5 or Mo-Fr 07:00-09:00)"}
        self.assertFalse(accept(mixed, now=mon8))
        self.assertTrue(accept(mixed, now=mon12))

    def test_unknown_does_not_override(self):
        # motorcycle=unknown 不覆蓋 access=yes；unknown 本身
        # 無資訊，residential 預設可走
        for tags in (
                {"highway": "residential", "access": "yes",
                 "motorcycle": "unknown"},
                {"highway": "residential",
                 "motorcycle": "unknown"},
                {"highway": "residential", "access": "unknown",
                 "motorcycle": "yes"},
                {"highway": "residential", "vehicle": "unknown",
                 "access": "yes"},
                {"highway": "residential",
                 "motorcycle": "unknown;yes"}):
            with self.subTest(tags=tags):
                self.assertTrue(accept(tags))
        for tags in (
                {"highway": "residential", "access": "unknown",
                 "motorcycle": "no"},
                {"highway": "residential",
                 "motorcycle": "unknown;no"}):
            with self.subTest(tags=tags):
                self.assertFalse(accept(tags))

    def test_taiwan_conditional_highways(self):
        # 機慢車道 cycleway/path+motorcycle=designated、
        # track/pedestrian+motor_vehicle=yes、road 納入
        for tags in (
                {"highway": "cycleway",
                 "motorcycle": "designated",
                 "bicycle": "designated"},
                {"highway": "path", "motorcycle": "designated"},
                {"highway": "cycleway",
                 "motorcycle:forward": "designated"},
                {"highway": "cycleway;path",
                 "motorcycle": "designated"},
                {"area:highway": "cycleway",
                 "motorcycle": "designated"},
                {"highway": "track", "motor_vehicle": "yes"},
                {"highway": "pedestrian", "motor_vehicle": "yes"},
                {"highway": "pedestrian",
                 "motor_vehicle:backward": "yes"},
                {"highway": "road"},
                {"highway": "road", "access": "yes"}):
            with self.subTest(tags=tags):
                self.assertTrue(accept(tags))
        # 無明確證據/證據不足/其他限制仍排除
        for tags in (
                {"highway": "cycleway"},
                {"highway": "cycleway", "bicycle": "designated"},
                {"highway": "path", "motorcycle": "yes"},
                {"highway": "track"},
                {"highway": "track", "motor_vehicle": "permissive"},
                {"highway": "pedestrian"},
                {"highway": "pedestrian", "motor_vehicle": "no"},
                {"highway": "cycleway",
                 "motorcycle": "designated",
                 "motorcycle:forward": "no",
                 "motorcycle:backward": "no"},
                {"highway": "road", "access": "private"},
                {"highway": "road", "motorcycle": "no"},
                {"highway": "residential;cycleway"},
                {"highway": "residential",
                 "area:highway": "pedestrian"}):
            with self.subTest(tags=tags):
                self.assertFalse(accept(tags))
        # 預設寬：機慢車道 3m、track 3.5m
        self.assertEqual(width_estimate(
            {"highway": "cycleway",
             "motorcycle": "designated"}), 3.0)
        self.assertEqual(width_estimate(
            {"highway": "track", "motor_vehicle": "yes"}), 3.5)

    def test_ql_regex_normalization(self):
        # QL regex：多 token/連字號/空白變體命中，accept 把關
        road = re.compile(QL_ROAD_RE, re.I)
        for value in ("residential", " Residential ",
                      "residential;service", "service;residential",
                      "residential;footway", "trunk-link",
                      "trunk link", "primary_link", "living-street",
                      "living street", "road", "TERTIARY-LINK"):
            with self.subTest(value=value):
                self.assertTrue(road.search(value), value)
        for value in ("footway", "cycleway", "path", "pedestrian",
                      "track", "residentialx", "xresidential",
                      "trunklink", "livingstreet"):
            with self.subTest(value=value):
                self.assertFalse(road.search(value), value)
        slow = re.compile(QL_SLOW_RE, re.I)
        self.assertTrue(slow.search("cycleway"))
        self.assertTrue(slow.search("path;cycleway"))
        self.assertFalse(slow.search("footway"))
        track_ped = re.compile(QL_TRACK_PED_RE, re.I)
        self.assertTrue(track_ped.search("track"))
        self.assertTrue(track_ped.search("pedestrian"))
        designated = re.compile(QL_DESIGNATED_RE, re.I)
        self.assertTrue(designated.search("designated"))
        self.assertTrue(designated.search("yes; designated"))
        self.assertFalse(designated.search("designatedx"))
        yes = re.compile(QL_YES_RE, re.I)
        self.assertTrue(yes.search("yes"))
        self.assertTrue(yes.search("permissive;yes"))
        self.assertFalse(yes.search("yesx"))
        # Swift QL 同步：regex 片段與條件型查詢不得漂移
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        for needle in ("trunk[ _-]+link", "living[ _-]+street",
                       "(^|;) *(cycleway|path) *(;|$)",
                       "(^|;) *(track|pedestrian) *(;|$)",
                       "(^|;) *designated *(;|$)",
                       "(^|;) *yes *(;|$)",
                       "motor[-_ ]?cycle",
                       "motor[ _-]vehicle",
                       "area[:_-]highway"):
            with self.subTest(needle=needle):
                self.assertIn(needle, swift)

    def test_bridge_tunnel_layer_variants(self):
        base = {"highway": "residential"}
        for extra in ({"bridge": "viaduct"}, {"bridge": "aqueduct"},
                      {"bridge": "movable"}, {"bridge": "boardwalk"},
                      {"bridge": "yes", "layer": "1"},
                      {"tunnel": "building_passage"},
                      {"tunnel": "culvert"},
                      {"tunnel": "yes", "layer": "-1"},
                      {"covered": "yes"},
                      {"covered": "building_passage"},
                      {"covered": "arcade;yes"},
                      {"indoor": "yes"}, {"indoor": "room"},
                      {"location": "underground"},
                      {"location": "overground"},
                      {"location": "rooftop"},
                      {"man_made": "bridge"}, {"man_made": "tunnel"},
                      {"layer": " 2 "}, {"layer": "-2"},
                      {"layer": "1;2"}, {"layer": "above"},
                      {"level": "-1"}, {"level": "2"},
                      {"level": "0;2"}, {"level": "1;2"},
                      {"motorroad": "designated"},
                      {"expressway": "true"}, {"disused": "yes"},
                      {"abandoned": "yes"}):
            with self.subTest(extra=extra):
                self.assertFalse(accept({**base, **extra}))
        # 台灣放寬：橋下地面 layer=-1、短橋 layer=1、
        # 騎樓 covered=arcade、地面層 level=1
        for extra in ({"bridge": "no"}, {"tunnel": "no"},
                      {"covered": "no"}, {"covered": "arcade"},
                      {"covered": "arcade", "layer": "1"},
                      {"indoor": "no"},
                      {"location": "surface"}, {"layer": "0"},
                      {"layer": "+0"}, {"layer": "-0.0"},
                      {"layer": "-1"}, {"layer": "+1"},
                      {"layer": "0;1"}, {"layer": "-1;0"},
                      {"level": "0"}, {"level": "1"},
                      {"level": "0;1"}, {"motorroad": "no"},
                      {"embankment": "yes"}, {"ford": "yes"}):
            with self.subTest(extra=extra):
                self.assertTrue(accept({**base, **extra}))

    def test_lifecycle_tags(self):
        # 第32項後半 lifecycle 核對補齊。
        base = {"highway": "residential"}
        now = datetime(2026, 12, 21)
        # standalone 未通車/已不存在全組拒；no 值放行
        for key in ("construction", "proposed", "planned",
                    "nonexistent", "ruined", "erased",
                    "destroyed", "removed", "razed",
                    "demolished"):
            with self.subTest(key=key):
                self.assertFalse(
                    accept({**base, key: "yes"}, now=now))
                self.assertTrue(
                    accept({**base, key: "no"}, now=now))
        # highway 本身未通車分類拒（雙 token 亦拒）
        for hw in ("construction", "proposed",
                   "residential;construction"):
            with self.subTest(hw=hw):
                self.assertFalse(
                    accept({"highway": hw}, now=now))
        # 前綴形已不存在組拒；未來/過去分類不拒真路
        for key in ("disused:highway", "destroyed:highway",
                    "removed:area:highway",
                    "nonexistent:highway"):
            with self.subTest(key=key):
                self.assertFalse(accept(
                    {**base, key: "residential"}, now=now))
        for key in ("proposed:highway",
                    "construction:highway", "was:highway",
                    "former:highway", "historic:highway"):
            with self.subTest(key=key):
                self.assertTrue(accept(
                    {**base, key: "primary"}, now=now))
        # 日期形：未來通車/已結束拒；過去通車/未來
        # 結束/爛日期不殺；只到年以年初判不誤殺整年
        self.assertFalse(accept(
            {**base, "opening_date": "2027-06-01"}, now=now))
        self.assertFalse(accept(
            {**base, "start_date": "2027"}, now=now))
        self.assertTrue(accept(
            {**base, "opening_date": "2026"}, now=now))
        self.assertTrue(accept(
            {**base, "opening_date": "2020-01-01"}, now=now))
        self.assertFalse(accept(
            {**base, "end_date": "2025-12-31"}, now=now))
        self.assertTrue(accept(
            {**base, "end_date": "2030-01-01"}, now=now))
        self.assertTrue(accept(
            {**base, "opening_date": "soon"}, now=now))
        self.assertTrue(accept(
            {**base, "opening_date": "2027-02-31"}, now=now))
        # relation 前綴形/日期限制繼承成員 way
        merged = merge_filter_tags(
            base, {"disused:highway": "residential",
                   "opening_date": "2027-06-01",
                   "name": "x"})
        self.assertIn("disused:highway", merged)
        self.assertIn("opening_date", merged)
        self.assertNotIn("name", merged)
        self.assertFalse(accept(merged, now=now))

    def test_normalization(self):
        self.assertTrue(accept({" Highway ": " Residential "}))
        self.assertTrue(accept({"highway": "living street"}))
        self.assertTrue(accept({"highway": "living-street"}))
        self.assertFalse(accept({"highway": "residential",
                                 " MOTORCYCLE ": " No "}))
        self.assertFalse(accept({"highway": "service",
                                 "service": "Parking Aisle"}))
        self.assertFalse(accept({"highway": "service",
                                 "service": "drive_through"}))
        self.assertFalse(accept({"highway": "trunk",
                                 "motorroad": "YES"}))
        self.assertFalse(accept({"highway": "residential",
                                 "bridge": " Viaduct "}))
        self.assertTrue(accept({"highway": "residential;service"}))
        self.assertFalse(accept({"highway": "residential;footway"}))
        # 連字號/空白值變體與 key 別名
        self.assertTrue(accept({"highway": "trunk-link"}))
        self.assertTrue(accept({"highway": "primary link"}))
        self.assertTrue(accept({"area-highway": "residential"}))
        self.assertFalse(accept({"highway": "residential",
                                 "motor-cycle": "no"}))
        self.assertFalse(accept({"highway": "residential",
                                 "motor-vehicle": "no"}))
        # 正規化後重複 key：限制優先，不靠順序
        self.assertFalse(accept({"highway": "residential",
                                 "motorcycle": "yes",
                                 "Motorcycle": "no"}))
        # 路寬預設也吃正規化 highway
        self.assertEqual(width_estimate({"highway": " Trunk "}), 13)

    def test_relation_filter_merge(self):
        way = {"highway": "residential", "motorcycle": "yes"}
        # multipolygon outer 父 relation 限制併入：不得
        # 被成員 yes 繞過
        merged = apply_parent_restrictions(
            7, way, [({"type": "multipolygon",
                       "motorcycle": "no"}, [("outer", 7)])])
        self.assertFalse(accept(merged))
        merged = apply_parent_restrictions(
            7, {"highway": "residential"},
            [({"type": "multipolygon", "access": "private"},
              [("", 7)])])
        self.assertFalse(accept(merged))
        # route/bridge/restriction 不繼承：成員以自身
        # 標籤判定，路線/結構集合的限制不刪路
        for rel_tags in ({"type": "route", "motorcycle": "no"},
                         {"type": "route", "access": "private"},
                         {"type": "bridge", "bridge": "yes",
                          "layer": "1"},
                         {"type": "restriction",
                          "restriction": "no_entry",
                          "motorcycle": "no"},
                         {"type": "boundary", "access": "private"},
                         {"access": "private"}):
            with self.subTest(rel_tags=rel_tags):
                merged = apply_parent_restrictions(
                    7, way, [(rel_tags, [("outer", 7)])])
                self.assertTrue(accept(merged))
        # multipolygon inner 洞邊界不繼承；非成員不併入
        merged = apply_parent_restrictions(
            7, way, [({"type": "multipolygon",
                       "motorcycle": "no"}, [("inner", 7)])])
        self.assertTrue(accept(merged))
        merged = apply_parent_restrictions(
            7, way, [({"type": "multipolygon",
                       "motorcycle": "no"}, [("outer", 8)])])
        self.assertTrue(accept(merged))
        # relation 的 name/ref/highway 不併入，不覆寫成員分類
        merged = merge_filter_tags(
            way, {"type": "multipolygon", "highway": "footway",
                  "name": "x"})
        self.assertTrue(accept(merged))

    def test_relation_multipolygon_rings(self):
        rel = {"type": "multipolygon", "area:highway": "residential"}
        outer_a = [(0, 0), (10, 0), (10, 5)]
        outer_b = [(10, 5), (0, 5), (0, 0)]
        inner = [(2, 1), (4, 1), (4, 2), (2, 1)]
        rings = relation_road_rings(rel, [("outer", {}, outer_a),
                                          ("outer", {}, outer_b),
                                          ("inner", {}, inner)])
        self.assertEqual(len(rings), 1)
        outer, holes = rings[0]
        self.assertEqual(outer[0], outer[-1])
        # inner 洞保留並歸屬 outer（舊法丟棄，交通島
        # 誤判 on_road）；inner 帶非車路標籤也不擋保留
        self.assertEqual(holes, [inner])
        rings = relation_road_rings(
            rel, [("outer", {}, outer_a + outer_b[1:]),
                  ("inner", {"landuse": "grass"}, inner),
                  ("inner", {}, [(20, 20), (22, 20),
                                 (22, 22), (20, 20)])])
        self.assertEqual(rings[0][1], [inner])
        # relation 限制標籤生效；route/restriction 不當路面
        self.assertEqual(relation_road_rings(
            {**rel, "motorcycle": "no"},
            [("outer", {}, outer_a + outer_b[1:])]), [])
        self.assertEqual(relation_road_rings(
            {"type": "route", "area:highway": "residential"},
            [("outer", {}, outer_a + outer_b[1:])]), [])
        self.assertEqual(relation_road_rings(
            {"type": "restriction", "restriction": "no_entry"},
            [("to", {"highway": "residential"},
              [(0, 0), (10, 0)])]), [])
        # 成員自身橋面標籤併入逐環判定
        self.assertEqual(relation_road_rings(
            rel, [("outer", {"bridge": "viaduct"},
                   outer_a + outer_b[1:])]), [])


class Expiry(unittest.TestCase):
    def test_fresh_boundary(self):
        self.assertTrue(is_fresh(now=400.0, last_success_at=100.0))
        self.assertFalse(is_fresh(now=400.1, last_success_at=100.0))
        self.assertFalse(is_fresh(now=100.0, last_success_at=None))
    def test_expired_shrinks_display_range(self):
        self.assertEqual(display_range_m(True, 150.0, 100.0), 10.0)
        self.assertEqual(display_range_m(True, 401.0, 100.0), 6.0)
        self.assertEqual(display_range_m(False, 150.0, 100.0), 6.0)
        self.assertEqual(display_range_m(True, 150.0, None), 6.0)
    def test_stationary_no_requery_while_fresh(self):
        self.assertFalse(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=0))
        self.assertFalse(should_query(
            now=160.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=14.9))
    def test_stationary_requery_once_stale_no_dead_zone(self):
        # 舊邏輯：60s已過期但120s cache擋重查，靜止時死區60秒。
        for now in (400.1, 500.0, 699.9):
            with self.subTest(now=now):
                self.assertTrue(should_query(
                    now=now, last_attempt_at=100.0,
                    last_success_at=100.0, moved_m=0))
    def test_move_triggers_even_while_fresh(self):
        # 移動確認（步速1.4）達15m觸發即查，不等跳點確認
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=15.0, speed_mps=1.4, speed_accuracy_mps=0.2))
        self.assertFalse(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=14.9))
    def test_min_interval_throttles(self):
        # 達移動觸發/空間失效間隔封頂 floor 8s：
        # 7.9s 擋、8s 放行（速度不可信盲區同此）。
        self.assertFalse(should_query(
            now=107.9, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50, speed_mps=1.4, speed_accuracy_mps=0.2))
        self.assertTrue(should_query(
            now=108.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50, speed_mps=1.4, speed_accuracy_mps=0.2))
        self.assertFalse(should_query(
            now=107.9, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=15, speed_mps=1.0, speed_accuracy_mps=0.2))
        self.assertTrue(should_query(
            now=108.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=15, speed_mps=1.0, speed_accuracy_mps=0.2))
        # 未達觸發的到期查詢（無快取）仍守常態12s
        self.assertFalse(should_query(
            now=111.9, last_attempt_at=100.0,
            last_success_at=None, moved_m=0, accuracy_m=0.0,
            speed_mps=1.0, speed_accuracy_mps=0.2))
        self.assertTrue(should_query(
            now=112.0, last_attempt_at=100.0,
            last_success_at=None, moved_m=0, accuracy_m=0.0,
            speed_mps=1.0, speed_accuracy_mps=0.2))

    def test_backoff_and_inflight_block(self):
        self.assertFalse(should_query(
            now=500.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50, backoff_until=500.1))
        self.assertTrue(should_query(
            now=500.1, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50, backoff_until=500.1))
        self.assertFalse(should_query(
            now=500.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50, task_running=True))
    def test_never_succeeded_retries_after_backoff(self):
        self.assertFalse(should_query(
            now=110.0, last_attempt_at=100.0, last_success_at=None,
            moved_m=0, backoff_until=130.0))
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=None,
            moved_m=0, backoff_until=130.0))
    def test_accuracy_gate(self):
        self.assertTrue(should_query(
            now=500.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50, accuracy_m=20.0))
        for acc in (-1, 20.1):
            with self.subTest(accuracy_m=acc):
                self.assertFalse(should_query(
                    now=500.0, last_attempt_at=100.0,
                    last_success_at=100.0, moved_m=50, accuracy_m=acc))
    def test_gps_fix_expiry(self):
        self.assertTrue(location_usable(age_s=5.0, accuracy_m=5))
        self.assertFalse(location_usable(age_s=5.1, accuracy_m=5))
        self.assertFalse(location_usable(age_s=1.0, accuracy_m=-1))
    def test_failure_does_not_write_cache(self):
        cache = {"success_at": 100.0, "center": (25.0, 121.0),
                 "ways": ["old"]}
        failed = apply_query_result(cache, False, 200.0,
                                    (25.1, 121.1), [])
        self.assertIs(failed, cache)
        self.assertEqual(failed["success_at"], 100.0)
        ok = apply_query_result(cache, True, 200.0,
                                (25.1, 121.1), ["new"])
        self.assertEqual(ok, {"success_at": 200.0,
                              "center": (25.1, 121.1),
                              "ways": ["new"]})
        # 從未成功又失敗：無快取，退避一結束就重試，
        # 不被失敗寫入的假快取擋到 120s。
        self.assertIsNone(apply_query_result(None, False, 100.0,
                                             (25.0, 121.0), []))
        self.assertTrue(should_query(
            now=115.0, last_attempt_at=100.0, last_success_at=None,
            moved_m=0, backoff_until=115.0))
    def test_failed_refresh_keeps_old_cache_until_expiry(self):
        # 移動15m觸發刷新但失敗：舊快取沿用至 TTL/空間到期，
        # 之後判 waiting 重試，不判假 noRoad。
        self.assertEqual(no_road_status(130.0, 100.0, 15.0), "noRoad")
        self.assertEqual(no_road_status(401.0, 100.0, 15.0), "waiting")
        self.assertTrue(should_query(
            now=401.0, last_attempt_at=130.0, last_success_at=100.0,
            moved_m=15.0, backoff_until=145.0))
    def test_spatial_expiry_no_false_no_road(self):
        # 基礎半徑20，判定扣 corner excess≈0.54
        # （roadExit/display corner 保守修正）≈19.46。
        self.assertEqual(CACHE_VALID_RADIUS_M, 20.0)
        self.assertAlmostEqual(
            CACHE_VALID_RADIUS_M - spatial_gps_term_m(0.0),
            19.4615, places=3)
        self.assertEqual(no_road_status(130.0, 100.0, 19.4), "noRoad")
        self.assertEqual(no_road_status(130.0, 100.0, 19.5), "waiting")
        # GPS 誤差5m：半徑再扣5，15m 已空間失效
        self.assertEqual(no_road_status(
            130.0, 100.0, 15.0, accuracy_m=5.0), "waiting")
        self.assertEqual(no_road_status(
            130.0, 100.0, 14.4, accuracy_m=5.0), "noRoad")
        self.assertEqual(no_road_status(130.0, 100.0, 50.0), "waiting")
        self.assertEqual(no_road_status(130.0, None, 0.0), "waiting")
        # 空間過期同時觸發重查（移動已達15m門檻）
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=20.1, speed_mps=1.4, speed_accuracy_mps=0.2))
    def test_timer_proactive_retry_without_location_callback(self):
        # 計時器 tick：TTL 到期且定位年齡≤15s 就重查；
        # 年齡>15s 不拿舊座標查（不吃最小間隔預算擋新定位，
        # 舊版容忍60s：計時器查掉預算、新 fix 被擋12-18s）。
        self.assertFalse(should_query(
            now=400.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=0, loc_age_s=10.0))
        self.assertTrue(should_query(
            now=401.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=0, loc_age_s=15.0))
        for age in (15.1, 30.0, 60.0):
            with self.subTest(loc_age_s=age):
                self.assertFalse(should_query(
                    now=401.0, last_attempt_at=100.0,
                    last_success_at=100.0, moved_m=0,
                    loc_age_s=age))
        # 舊座標沒吃預算：新 fix 一進來（年齡0）立即查，
        # 不必等最小間隔（last_attempt 未被計時器改寫）。
        self.assertTrue(should_query(
            now=402.0, last_attempt_at=100.0,
            last_success_at=100.0, moved_m=0, loc_age_s=0.0))
        # 失敗退避結束，計時器 tick 即重試
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=None,
            moved_m=0, backoff_until=130.0, loc_age_s=10.0))
    def test_swift_unified_ttl_contract(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        # 統一 TTL：舊雙期限與失敗預寫錨點不得回來
        self.assertNotIn("cacheTTLNoRoadS", swift)
        self.assertNotIn("staleLimitS", swift)
        self.assertNotIn("lastQueryCoord", swift)
        self.assertEqual(swift.count("static let cacheTTLS"), 1)
        # 空間有效半徑已改 hot 衍生（Parameters 同名常數
        # 無 runtime 引用，鎖它假綠）：鎖衍生公式本體＋
        # queryRadius bounds（24...36 保證衍生半徑
        # 14...26m，顯示 10m 仍在覆蓋內）。
        self.assertIn(
            "var cacheValidRadiusM: Double {\n"
            "            queryRadiusM - Parameters.displayRoadM\n"
            "        }", swift)
        self.assertIn("spatialGPSTermM(", swift)
        # (?<!\w) 排除 hotParameters. 的合法 hot 引用
        self.assertIsNone(re.search(
            r"(?<!\w)Parameters\.cacheValidRadiusM", swift))
        hot_swift = (pathlib.Path(__file__).resolve().parent.parent
                     / "Sources" / "HotUpdate.swift").read_text()
        self.assertIn('"roadQueryRadiusM": 24...36,', hot_swift)
        # 顯示與重查共用同一 TTL 判定（連續時鐘：
        # t/contNow - lastSuccessAt，睡眠也到期）
        import re as _re
        self.assertGreaterEqual(len(_re.findall(
            r"- lastSuccessAt\s*\n?\s*<= "
            r"(?:RoadAhead\.)?Parameters\.cacheTTLS",
            swift)), 2)
        # 到期計時器主動重試、空間過期判 waiting；空間閂
        # 與新中心入閂都須吃 hot 衍生半徑，不得退回
        # Parameters 死常數或預設值。
        self.assertIn("locAgeS: self.now - self.lastLocAt", swift)
        self.assertIn("distFromCenterM <= hot.cacheValidRadiusM",
                      swift)
        self.assertIn("<= self.hotParameters.cacheValidRadiusM",
                      swift)
        # 失敗分支不寫快取（handleQueryFailure 全文）
        fail = swift.split(
            "private func handleQueryFailure", 1)[1] \
            .split("private func recompute", 1)[0]
        for write in ("lastSuccessAt =", "queryCenter =",
                      "ways = parsed", "self.ways ="):
            self.assertNotIn(write, fail)


class QueryScheduleCoverage(unittest.TestCase):
    """查詢排程組：覆蓋缺口封頂/prefetch、waiting 分流、
    定位年齡、空間遲滯＋precise 閂、靜止跳點；含時間軸
    覆蓋模擬（直線步行、查詢延遲、盲區秒數）。"""

    def test_speed_caps_load_interval_floor_8(self):
        # fair 18s 步速1.4、中心前移8.4：封頂
        # (8.4+19.46)/1.4−3≈16.9s。
        fair = effective_query_interval_s(
            18.0, 8.0, 1.4, 0.2, prefetch_shift_m(1.4, 0.2))
        self.assertAlmostEqual(fair, 16.9011, places=3)
        self.assertLess(fair, 18.0)
        # 無前移（方向不明）fair 步速1.25 封頂約12.6s。
        self.assertAlmostEqual(effective_query_interval_s(
            18.0, 8.0, 1.25, 0.2, 0.0), 12.5692, places=3)
        # GPS 誤差項：acc5 半徑扣5，封頂再收緊
        self.assertAlmostEqual(effective_query_interval_s(
            18.0, 8.0, 1.25, 0.2, 0.0, accuracy_m=5.0),
            8.5692, places=3)
        # 高速封頂不破下限8s（防429）；serious 下限12s。
        self.assertEqual(effective_query_interval_s(
            18.0, 8.0, 3.0, 0.2, 10.0), 8.0)
        self.assertEqual(effective_query_interval_s(
            36.0, 12.0, 3.0, 0.2, 10.0), 12.0)
        # 慢行/靜止/速度不可信不封頂，降載照舊。
        self.assertEqual(effective_query_interval_s(
            18.0, 8.0, 0.9, 0.2, 0.0), 18.0)
        self.assertEqual(effective_query_interval_s(
            18.0, 8.0, None, None, 0.0), 18.0)
        self.assertEqual(effective_query_interval_s(
            math.inf, math.inf, 1.4, 0.2, 8.4), math.inf)

    def test_prefetch_shift(self):
        self.assertEqual(prefetch_shift_m(0.9, 0.2), 0.0)
        self.assertAlmostEqual(prefetch_shift_m(1.25, 0.2), 7.5)
        self.assertAlmostEqual(prefetch_shift_m(1.4, 0.2), 8.4)
        self.assertEqual(prefetch_shift_m(2.5, 0.2), 10.0)
        self.assertEqual(prefetch_shift_m(1.4, 0.9), 0.0)
        self.assertEqual(prefetch_shift_m(None, None), 0.0)

    def test_predicted_spatial_expiry_triggers_early(self):
        # 離中心14m、徑向2m/s：3s 預算內跨有效半徑
        # 19.46m，提前查（未達15m觸發）；朝中心走
        # （徑向負）不誤觸發；13.4+6<19.46 不提前。
        base = dict(now=130.0, last_attempt_at=100.0,
                    last_success_at=100.0, moved_m=14.0,
                    accuracy_m=0.0,
                    speed_mps=2.0, speed_accuracy_mps=0.2)
        self.assertTrue(should_query(radial_speed_mps=2.0, **base))
        self.assertFalse(should_query(radial_speed_mps=-2.0, **base))
        self.assertFalse(should_query(
            radial_speed_mps=2.0, **{**base, "moved_m": 13.4}))

    def test_stationary_jump_thresholds(self):
        # 靜止（速度上界<0.5）：觸發有效+5≈24.5m，
        # 18m跳點不查；
        # 30m跳點須新 fix 持續3s 確認＋30s冷卻。
        self.assertTrue(is_stationary(0.1, 0.2))
        self.assertFalse(is_stationary(0.4, 0.2))
        self.assertFalse(is_stationary(None, None))
        self.assertAlmostEqual(
            effective_move_trigger_m(5.0, True),
            STATIONARY_MOVE_TRIGGER_M)
        base = dict(last_success_at=100.0,
                    speed_mps=0.1, speed_accuracy_mps=0.2)
        self.assertFalse(should_query(
            now=130.0, last_attempt_at=100.0, moved_m=18.0, **base))
        # 未確認（同 fix/持續不足）不查
        self.assertFalse(should_query(
            now=130.0, last_attempt_at=100.0, moved_m=30.0,
            move_candidate_age_s=5.0,
            move_candidate_new_fix=False, **base))
        self.assertFalse(should_query(
            now=130.0, last_attempt_at=100.0, moved_m=30.0,
            move_candidate_age_s=2.9,
            move_candidate_new_fix=True, **base))
        # 已確認但冷卻30s 未滿不查，滿了才查（≤2次/分）
        self.assertFalse(should_query(
            now=129.9, last_attempt_at=100.0, moved_m=30.0,
            move_candidate_age_s=3.0,
            move_candidate_new_fix=True, **base))
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0, moved_m=30.0,
            move_candidate_age_s=3.0,
            move_candidate_new_fix=True, **base))
        # 移動確認者不等確認：步速1.4 達觸發立即查
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0,
            last_success_at=100.0, moved_m=15.0,
            speed_mps=1.4, speed_accuracy_mps=0.2))
        # 速度不可信者達觸發也要確認（跳點常見速度無效）
        self.assertFalse(should_query(
            now=130.0, last_attempt_at=100.0,
            last_success_at=100.0, moved_m=15.0))
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0,
            last_success_at=100.0, moved_m=15.0,
            move_candidate_age_s=3.0,
            move_candidate_new_fix=True))

    def test_waiting_classification_and_text(self):
        cases = [
            # (kwargs, reason, retry)
            (dict(task_running=True), "querying", None),
            (dict(backoff_in_s=42.2), "backoff", 43),
            (dict(accuracy_m=25.0), "poorAccuracy", None),
            (dict(accuracy_m=25.0, backoff_in_s=42.0),
             "poorAccuracy", None),
            (dict(suspended=True), "loadShed", None),
            (dict(load_shed_blocked=True, next_query_in_s=9.1),
             "loadShed", 10),
            (dict(next_query_in_s=5.0), "querying", 5),
            (dict(), "querying", None),
        ]
        for kwargs, reason, retry in cases:
            with self.subTest(kwargs=kwargs):
                got = waiting_classification(
                    task_running=kwargs.get("task_running", False),
                    backoff_in_s=kwargs.get("backoff_in_s", 0.0),
                    accuracy_m=kwargs.get("accuracy_m", 5.0),
                    query_max_accuracy_m=20.0,
                    suspended=kwargs.get("suspended", False),
                    load_shed_blocked=kwargs.get(
                        "load_shed_blocked", False),
                    next_query_in_s=kwargs.get(
                        "next_query_in_s", 0.0))
                self.assertEqual(got, (reason, retry))
        self.assertIn("退避中，約 43 秒後重試", waiting_text(
            "前方車路：地圖資料過期", "backoff", 43, 5.0))
        self.assertIn("定位精度不足（誤差約 25 公尺）",
                      waiting_text("前方車路：已離開查詢範圍",
                                   "poorAccuracy", None, 25.4))
        self.assertIn("裝置降載", waiting_text(
            "前方車路：地圖資料過期", "loadShed", 10, 5.0))
        self.assertIn("地圖查詢中", waiting_text(
            "前方車路：地圖資料過期", "querying", None, 5.0))

    def test_authorization_issue_and_text(self):
        # 第21項前半：拒絕/受限/未決定/精確關閉分流，
        # 不一律定位中、精確關閉不靜默死亡。
        cases = [
            (("denied", "fullAccuracy"), "denied"),
            (("denied", "reducedAccuracy"), "denied"),
            (("restricted", "fullAccuracy"), "restricted"),
            (("notDetermined", "fullAccuracy"),
             "notDetermined"),
            (("authorizedWhenInUse", "reducedAccuracy"),
             "reducedAccuracy"),
            (("authorizedAlways", "reducedAccuracy"),
             "reducedAccuracy"),
            (("authorizedWhenInUse", "fullAccuracy"), None),
            (("authorizedAlways", "fullAccuracy"), None),
            (("unknownFuture", "fullAccuracy"), "restricted"),
        ]
        for (status, accuracy), want in cases:
            with self.subTest(status=status,
                              accuracy=accuracy):
                self.assertEqual(
                    authorization_issue(status, accuracy), want)
        for issue in ("denied", "restricted",
                      "reducedAccuracy", "notDetermined"):
            text = authorization_text(issue)
            self.assertNotIn("定位中", text)
            self.assertIn("6 公尺", text)
            # WebBridge trunc 100：引導尾端不可被截掉
            self.assertLessEqual(len(text), 100)
        self.assertIn("系統設定開啟定位授權",
                      authorization_text("denied"))
        self.assertIn("精確定位已關閉",
                      authorization_text("reducedAccuracy"))
        self.assertIn("系統設定開啟精確位置",
                      authorization_text("reducedAccuracy"))
        # 接線：Swift 純函式/回呼帶 accuracy/授權閘門/
        # ContentView 設定按鈕/DTO+JS 合成同源。
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        for needle in (
                "enum AuthorizationIssue",
                "static func authorizationIssue(",
                "static func authorizationText(",
                "var authorizationIssue: String? = nil",
                "accuracy: m.accuracyAuthorization",
                "currentAuthorizationIssue()",
                "wantsAuthorizationGuidance"):
            with self.subTest(needle=needle):
                self.assertIn(needle, swift)
        # start 首發不得在授權問題時發定位中
        start = swift.split("func start() {", 1)[1].split(
            "func stop() {", 1)[0]
        self.assertIn("authorizationIssue = "
                      "currentAuthorizationIssue()", start)
        self.assertIn("RoadAhead.authorizationText(", start)
        # I4/I10 後 guidance 單一真相：Engine 以
        # AuthorizationPlan.guidance 純推導文案/旗標，
        # ContentView 只呈現推導結果＋依旗標顯示按鈕，
        # 不再自持 roadAheadSettingsButton/逐 issue
        # 硬編文案/直接開設定。以下綁呼叫關係與條件，
        # 不是舊 needle 換名：推導輸入、分支旗標、
        # 按鈕閘門、設定開啟點逐段核實。
        engine = (root / "Sources/WarningEngine.swift") \
            .read_text()
        shared = (root / "Sources/SharedLocation.swift") \
            .read_text()
        # 推導輸入 context：偵測/前景/兩開關/共用中心
        # location issue/motion 狀態全進同一 context，
        # guidance 不讀保留 snapshot。
        context = engine.split(
            "private var authorizationContext:", 1)[1]
        context = context.split(
            "private func refreshAuthorizationGuidance()",
            1)[0]
        for needle in (
                "isDetecting: isRunning",
                ".applicationState == .active",
                "roadEnabled: roadAheadEnabled",
                "autoSpeedEnabled: autoSpeedEnabled",
                "locationIssue: SharedLocationAuthorization",
                ".shared.state.issue",
                "motionState: speedFusion"
                ".motionAuthorizationState",
                "motionIssue: speedFusion.motionIssue"):
            with self.subTest(needle=needle):
                self.assertIn(needle, context)
        # refresh：先 prune 協調者 pending/awaiting，
        # 再以 coordinator 現值推導，三個 Published
        # 欄位全由 guidance 結果賦值（非寫死文案/旗標）。
        refresh = engine.split(
            "private func refreshAuthorizationGuidance()",
            1)[1].split(
                "private func redeemAuthorizationIfIdle()",
                1)[0]
        self.assertLess(
            refresh.index(
                "authorizationCoordinator.prune("),
            refresh.index("AuthorizationPlan.guidance("))
        self.assertIn(
            "pending: authorizationCoordinator.pending",
            refresh)
        self.assertIn(
            "awaiting: authorizationCoordinator.awaiting",
            refresh)
        self.assertIn(
            "authorizationGuidanceText = guidance.text",
            refresh)
        self.assertIn(
            "authorizationNeedsSettings =\n"
            "                guidance.needsSettings",
            refresh)
        self.assertIn(
            "authorizationNeedsMotionRequest =\n"
            "                guidance.needsMotionRequest",
            refresh)
        self.assertNotIn("請至系統設定", refresh)
        # VoiceOver 與 guidance 同一推導（五元組末欄
        # voiceOverText），輸入同為 coordinator 現值，
        # 不是另一份保留文案。
        voice_over = engine.split(
            "var authorizationVoiceOverText", 1)[1].split(
                "private var authorizationContext:", 1)[0]
        self.assertIn("AuthorizationPlan.guidance(",
                      voice_over)
        self.assertIn(
            "pending: authorizationCoordinator.pending",
            voice_over)
        self.assertIn(
            "awaiting: authorizationCoordinator.awaiting)",
            voice_over)
        self.assertIn(".voiceOverText", voice_over)
        # guidance 純推導本體（Q7 五元組形狀完整錨定：
        # text/needsSettings/needsMotionRequest/
        # needsLocationRequest/voiceOverText 順序不可
        # 換位，decide 以位置對應 Decision 欄位）：
        # 兩開關皆關與無 parts 皆回全 nil/false 五元組。
        guidance = shared.split(
            "static func guidance(", 1)[1].split(
                "/// 授權健康快照", 1)[0]
        for needle in (
                "context: Context,",
                "pending: Set<AuthorizationKind>,",
                "awaiting: Set<AuthorizationKind>)",
                "-> (text: String?, needsSettings: Bool,",
                "needsMotionRequest: Bool,",
                "needsLocationRequest: Bool,",
                "voiceOverText: String?) {"):
            with self.subTest(needle=needle):
                self.assertIn(needle, guidance)
        self.assertLess(
            guidance.index("needsSettings: Bool,"),
            guidance.index("needsMotionRequest: Bool,"))
        self.assertLess(
            guidance.index("needsMotionRequest: Bool,"),
            guidance.index("needsLocationRequest: Bool,"))
        self.assertLess(
            guidance.index("needsLocationRequest: Bool,"),
            guidance.index("voiceOverText: String?) {"))
        self.assertLess(
            guidance.index("guard context.roadEnabled"),
            guidance.index("var parts"))
        self.assertEqual(
            guidance.count(
                "return (nil, false, false, false, nil)"), 2)
        self.assertNotIn("return (nil, false, false, nil)",
                         guidance)
        # 尾端回傳位置對應：needsLocationRequest 在
        # voiceOver 之前，VO 為同一 text 加前綴。
        self.assertIn(
            "return (text, needsSettings, "
            "needsMotionRequest,\n"
            "                needsLocationRequest,\n"
            "                \"授權提示：\" + text)",
            guidance)
        # scope 四象限（road×autoSpeed）：road 只講
        # 6 公尺、auto 只講步速後果且步態已授權時
        # 不得宣稱設定值；不查詢車路子句只在 road
        # 開啟時存在（queryClause 條件形狀鎖死）。
        road_scope = guidance.split(
            "if context.roadEnabled {", 1)[1].split(
                "if context.autoSpeedEnabled {", 1)[0]
        self.assertIn("道路層維持 6 公尺", road_scope)
        self.assertNotIn("步速使用設定值", road_scope)
        auto_scope = guidance.split(
            "if context.autoSpeedEnabled {", 1)[1].split(
                "let scopeText", 1)[0]
        self.assertIn("context.motionState == .authorized",
                      auto_scope)
        self.assertIn("GPS 步速不可用、步態量測仍可用",
                      auto_scope)
        self.assertIn("步速使用設定值", auto_scope)
        self.assertNotIn("道路層維持 6 公尺", auto_scope)
        self.assertIn(
            "let queryClause = context.roadEnabled\n"
            "            ? \"，不查詢車路\" : \"\"",
            guidance)
        # 系統定位服務全域關閉先於 locationIssue
        # 分流：只引導開服務本身，不給授權按鈕
        # （請求不跳框），不誤稱等授權。
        self.assertLess(
            guidance.index(
                "if !context.locationServicesEnabled {"),
            guidance.index(
                "switch context.locationIssue {"))
        services_off = guidance.split(
            "if !context.locationServicesEnabled {",
            1)[1].split(
                "switch context.locationIssue {", 1)[0]
        self.assertIn("needsSettings = true", services_off)
        self.assertIn("系統定位服務已關閉", services_off)
        self.assertIn("請至系統設定開啟定位服務",
                      services_off)
        self.assertIn("scopeText", services_off)
        self.assertNotIn("needsLocationRequest = true",
                         services_off)
        # 拒絕/受限/精確關閉：各分支同段內同時立
        # needsSettings 且文案指明去系統設定改哪一項
        # （精確定位/定位授權文案在此推導，不在 View）。
        denied = guidance.split("case .denied:", 1)[1] \
            .split("case .restricted:", 1)[0]
        self.assertIn("needsSettings = true", denied)
        self.assertIn("定位未授權", denied)
        self.assertIn("請至系統設定開啟定位授權", denied)
        self.assertIn("scopeText", denied)
        self.assertNotIn("needsLocationRequest = true",
                         denied)
        restricted = guidance.split(
            "case .restricted:", 1)[1].split(
                "case .reducedAccuracy:", 1)[0]
        self.assertIn("needsSettings = true", restricted)
        self.assertIn("請至系統設定檢查定位限制",
                      restricted)
        self.assertNotIn("needsLocationRequest = true",
                         restricted)
        reduced = guidance.split(
            "case .reducedAccuracy:", 1)[1].split(
                "case .notDetermined:", 1)[0]
        self.assertIn("needsSettings = true", reduced)
        self.assertIn("精確定位已關閉", reduced)
        self.assertIn("請至系統設定開啟精確位置", reduced)
        self.assertIn("scopeText", reduced)
        # precise-off 只有設定路徑：明示 App 內無法
        # 開啟，不立授權按鈕旗標假裝可就地開啟。
        self.assertIn("（App 內無法開啟）", reduced)
        self.assertNotIn("needsLocationRequest = true",
                         reduced)
        # 未決定不引導設定（系統框還沒跳）：awaiting
        # （等待回應）→pending/偵測中（待停止後請求）
        # →冷啟動（明確「授權定位」按鈕欄位）三變體
        # 順序鎖死，皆經 queryClause 明示授權前不查
        # 詢車路（road 關閉時子句為空），絕不宣稱
        # 立即查詢/定位中。needsLocationRequest 全
        # guidance 僅冷啟動此一處立旗標。
        not_determined = guidance.split(
            "case .notDetermined:", 1)[1].split(
                "case nil:", 1)[0]
        self.assertNotIn("needsSettings = true",
                         not_determined)
        self.assertNotIn("needsMotionRequest = true",
                         not_determined)
        self.assertLess(
            not_determined.index(
                "awaiting.contains(.location)"),
            not_determined.index(
                "pending.contains(.location)"))
        self.assertLess(
            not_determined.index(
                "pending.contains(.location)"),
            not_determined.index(
                "needsLocationRequest = true"))
        self.assertIn("context.isDetecting",
                      not_determined)
        self.assertIn("等待定位授權回應", not_determined)
        self.assertIn("定位授權待停止偵測後請求",
                      not_determined)
        self.assertIn("定位授權尚未決定：請按",
                      not_determined)
        self.assertIn("「授權定位」", not_determined)
        self.assertEqual(not_determined.count("queryClause"),
                         3)
        self.assertEqual(
            guidance.count("needsLocationRequest = true"), 1)
        self.assertNotIn("立即查詢", guidance)
        self.assertNotIn("定位中", guidance)
        # motion：拒絕/受限立 needsSettings；未決定
        # 四變體順序鎖死：awaiting（等待回應）→
        # probe 失敗且未偵測（恢復「授權步態」重試
        # 按鈕、不自動重試）→pending/偵測中（待停止
        # 後請求）→冷啟動 idle（「授權步態」按鈕）。
        # needsMotionRequest 全 guidance 恰兩處，
        # 皆在未決定分支的 idle 變體。
        motion = guidance.split(
            "switch context.motionState {", 1)[1]
        motion_denied = motion.split(
            "case .denied, .restricted:", 1)[1].split(
                "case .unavailable:", 1)[0]
        self.assertIn("needsSettings = true",
                      motion_denied)
        self.assertIn("「健身與運動」", motion_denied)
        self.assertNotIn("needsMotionRequest = true",
                         motion_denied)
        motion_nd = motion.split(
            "case .notDetermined:", 1)[1].split(
                "case .authorized:", 1)[0]
        self.assertLess(
            motion_nd.index("awaiting.contains(.motion)"),
            motion_nd.index("context.motionProbeFailed"))
        self.assertLess(
            motion_nd.index("context.motionProbeFailed"),
            motion_nd.index("pending.contains(.motion)"))
        self.assertLess(
            motion_nd.index("pending.contains(.motion)"),
            motion_nd.rindex("needsMotionRequest = true"))
        self.assertIn("等待步態授權回應", motion_nd)
        probe_failed = motion_nd.split(
            "context.motionProbeFailed", 1)[1].split(
                "pending.contains(.motion)", 1)[0]
        self.assertIn("!context.isDetecting", probe_failed)
        self.assertIn("needsMotionRequest = true",
                      probe_failed)
        self.assertIn("步態授權未完成：請按", probe_failed)
        self.assertIn("「授權步態」重試", probe_failed)
        self.assertIn("步態授權待停止偵測後", motion_nd)
        self.assertIn("請按「授權步態」", motion_nd)
        self.assertEqual(
            motion_nd.count("needsMotionRequest = true"), 2)
        self.assertEqual(
            guidance.count("needsMotionRequest = true"), 2)
        # 設定按鈕真的開系統設定：Engine 唯一開啟點，
        # guard openSettingsURLString 成功才 open(url)。
        open_settings = engine.split(
            "func openAuthorizationSettings() {", 1)[1] \
            .split("private func refreshAutoSpeedIdle"
                   "StatusText()", 1)[0]
        self.assertLess(
            open_settings.index(
                "UIApplication.openSettingsURLString"),
            open_settings.index(
                "UIApplication.shared.open(url)"))
        self.assertIn("else { return }", open_settings)
        self.assertEqual(
            engine.count(
                "UIApplication.openSettingsURLString"), 1)
        # 「授權步態」入口只送 explicitMotionRequest
        # 給協調者，不直接 probe/跳框。
        motion_entry = engine.split(
            "func requestMotionAuthorizationFromUser() {",
            1)[1].split("func openAuthorizationSettings()",
                        1)[0]
        self.assertIn(".explicitMotionRequest", motion_entry)
        self.assertIn("context: authorizationContext",
                      motion_entry)
        self.assertNotIn("probeMotionAuthorization",
                         motion_entry)
        # ContentView：guidance 存在才顯示推導文；
        # 設定/步態按鈕各由對應旗標閘門包住且只呼叫
        # Engine 入口，View 不自開設定、不自請求授權。
        content = (root / "App/ContentView.swift").read_text()
        self.assertNotIn("roadAheadSettingsButton", content)
        view = content.split(
            "private var authorizationGuidanceView"
            ": some View {", 1)[1].split(
                "// MARK: - PiP", 1)[0]
        self.assertIn(
            "if let guidance = "
            "engine.authorizationGuidanceText {", view)
        self.assertIn("Text(guidance)", view)
        settings_btn = view.split(
            "if engine.authorizationNeedsSettings {",
            1)[1].split(
                "if engine.authorizationNeedsMotionRequest {",
                1)[0]
        self.assertIn("engine.openAuthorizationSettings()",
                      settings_btn)
        self.assertIn('Text("前往系統設定")', settings_btn)
        motion_btn = view.split(
            "if engine.authorizationNeedsMotionRequest {",
            1)[1]
        self.assertIn(
            "engine.requestMotionAuthorizationFromUser()",
            motion_btn)
        self.assertIn('Text("授權步態")', motion_btn)
        # 殘留（F3 回報）：guidance 的
        # needsLocationRequest／「授權定位」文案已在
        # plan/coordinator 層錨定（見上與 timing
        # 測試），但 Engine 尚未發布對應旗標/入口、
        # ContentView 尚無該按鈕。此處不以缺席斷言
        # 鎖死待接線狀態，只鎖已接線的設定/步態鈕。
        for banned in ("openSettingsURLString",
                       "requestWhenInUseAuthorization",
                       "前往系統設定開啟精確位置",
                       "前往系統設定開啟定位授權"):
            with self.subTest(banned=banned):
                self.assertNotIn(banned, view)
        # 呈現點可達：統一控制 sheet 嵌入
        # nativeToggleSection，車路列後緊跟同一
        # guidance view（idle/偵測中同一呈現點）。
        toggle_section = content.split(
            "private func nativeToggleSection("
            "foldDisclosure: Bool = false) -> some View {",
            1)[1].split(
                "private var authorizationGuidanceView",
                1)[0]
        self.assertLess(
            toggle_section.index("roadAheadToggleRow"),
            toggle_section.index(
                "authorizationGuidanceView"))
        control_sheet = content.split(
            "private var controlSheet: some View {",
            1)[1].split("private var degradedSummarySection",
                        1)[0]
        self.assertIn(
            "nativeToggleSection(foldDisclosure: true)",
            control_sheet)
        self.assertLess(
            control_sheet.index("degradedSummarySection"),
            control_sheet.index("nativeToggleSection"))
        bridge_swift = (root / "Sources/WebBridge.swift") \
            .read_text()
        self.assertIn("var authorizationIssue: String? = nil",
                      bridge_swift)
        self.assertIn("? roadAheadState.authorizationIssue "
                      ": nil", bridge_swift)
        js = (root / "WebUI/bridge.js").read_text()
        self.assertIn("ROAD_AUTHORIZATION_ISSUES", js)
        self.assertIn("ra.authorizationIssue", js)
        self.assertIn("精確定位已關閉", js)

    def test_spatial_hysteresis_and_precise_latch_kept(self):
        # 空間閂：19.4 有效、19.5 失效、回18.9 仍失效
        # （遲滯帶）、17.4 恢復；邊界抖動不閃爍。
        latch = True
        seq = [(19.4, True), (19.5, False), (18.9, False),
               (17.5, False), (17.4, True), (18.9, True)]
        for dist, want in seq:
            latch = update_spatial_latch(latch, dist)
            self.assertEqual(latch, want, dist)
        self.assertEqual(no_road_status(
            130.0, 100.0, 18.9, spatial_latched=False), "waiting")
        # waiting 不清 precise 閂：資料回來誤差6.0/18°
        # 在退出門檻內續精確；若被清掉須重進5/15 而降級。
        self.assertTrue(update_precise_latch(True, 6.0, 18.0))
        self.assertFalse(update_precise_latch(False, 6.0, 18.0))

    @staticmethod
    def simulate_walk(speed, load_interval, load_floor=8.0,
                      latency=2.0, duration=180.0, legacy=False):
        """時間軸模擬：直線步行、0.5s tick、查詢中心
        prefetch 前移、響應延遲 latency、空間閂判盲區。
        legacy=舊排程（固定間隔、無前移、觸發15m）。
        回傳 (盲區秒數, 查詢次數)；首次成功前不計盲區。"""
        step = 0.5
        center = None
        shift = 0.0
        last_attempt = -1e9
        last_success = None
        pending = None  # (完成時刻, 中心, shift)
        spatial = False
        blind = 0.0
        queries = 0
        t = 0.0
        while t <= duration:
            pos = speed * t
            if pending and t >= pending[0]:
                _, center, shift = pending
                pending = None
                last_success = t
                spatial = abs(pos - center) <= CACHE_VALID_RADIUS_M
            if center is not None:
                dist = abs(pos - center)
                spatial = update_spatial_latch(spatial, dist)
                if not (is_fresh(t, last_success) and spatial):
                    blind += step
            else:
                dist = None
            if pending is None:
                radial = (speed if center is None or pos >= center
                          else -speed)
                if legacy:
                    due = (center is None
                           or not is_fresh(t, last_success)
                           or dist >= QUERY_MOVE_TRIGGER_M)
                    go = (due and t - last_attempt
                          >= load_interval)
                    new_shift = 0.0
                else:
                    go = should_query(
                        now=t, last_attempt_at=last_attempt,
                        last_success_at=(last_success
                                         if last_success is not None
                                         else -1e9),
                        moved_m=dist, speed_mps=speed,
                        speed_accuracy_mps=0.2,
                        radial_speed_mps=radial,
                        center_shift_m=shift,
                        load_interval_s=load_interval,
                        load_floor_s=load_floor)
                    new_shift = prefetch_shift_m(speed, 0.2)
                if go:
                    queries += 1
                    last_attempt = t
                    pending = (t + latency, pos + new_shift,
                               new_shift)
            t += step
        return blind, queries

    def test_timeline_coverage_no_blind_gap(self):
        # 舊排程 fair 18s 步速1.4 必盲（對照組證明缺口）
        legacy_blind, _ = self.simulate_walk(
            1.4, 18.0, legacy=True)
        self.assertGreater(legacy_blind, 0)
        # 新排程：nominal12/fair18/lowpower24/serious36
        # （下限12）× 步速1.25–2.2，延遲2s 零盲區，
        # 查詢率不破下限（≤7.5次/分，serious≤5次/分）。
        for load, floor in ((12.0, 8.0), (18.0, 8.0),
                            (24.0, 8.0), (36.0, 12.0)):
            for speed in (1.25, 1.4, 1.8, 2.2):
                with self.subTest(load=load, speed=speed):
                    blind, queries = self.simulate_walk(
                        speed, load, load_floor=floor)
                    if load == 36.0 and speed == 2.2:
                        # serious floor12＋延遲2s＋前移10m
                        # 在2.2m/s 物理上蓋不滿有效半徑
                        # 19.46（需間隔≤11.4s）：盲區有界
                        # ≤0.5s/週期，降載殘留明示。
                        self.assertLessEqual(blind, 8.0)
                    else:
                        self.assertEqual(blind, 0.0)
                    self.assertLessEqual(
                        queries, 180.0 / floor + 1)

    def test_timeline_stationary_jumps_not_5_per_min(self):
        # 靜止跳點：位置在0/18m 間每6s 跳一次、速度0，
        # 60s 內只靠 TTL 查1次（舊邏輯15m觸發+12s間隔
        # 每12s 查一次=5次/分）。
        center, last_attempt, last_success = 0.0, 0.0, 0.0
        queries = 0
        for tick in range(1, 121):
            t = tick * 0.5
            pos = 18.0 if int(t // 6) % 2 else 0.0
            if should_query(
                    now=t, last_attempt_at=last_attempt,
                    last_success_at=last_success,
                    moved_m=abs(pos - center),
                    speed_mps=0.0, speed_accuracy_mps=0.2):
                queries += 1
                last_attempt = last_success = t
                center = pos
        self.assertLessEqual(queries, 1)

    def test_swift_schedule_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        # stationaryMoveTriggerM/cacheValidEnterRadiusM
        # 的 Parameters 常數已無 runtime 引用（鎖值假
        # 綠）：改鎖 hot 衍生公式本體＋實際消費端。
        for needle in (
                "static let queryMinIntervalFloorS = 8.0",
                "static let queryLocMaxAgeS = 15.0",
                "var stationaryMoveTriggerM: Double {\n"
                "            cacheValidRadiusM + 5\n"
                "        }",
                "var cacheValidEnterRadiusM: Double {\n"
                "            cacheValidRadiusM - 2\n"
                "        }",
                "max(base, hot.stationaryMoveTriggerM)",
                "distFromCenterM <= hot.cacheValidEnterRadiusM",
                # 排程呼叫端完整形狀：漏傳 hot 退回
                # .defaults，熱半徑即不進排程。
                "spatialInvalidAgeS: spatialInvalidAgeS,\n"
                "            hot: hotParameters)",
                "queryIntervalFloorS: 12.0",
                "static func queryScheduleDecision(",
                "static func prefetchShiftM(",
                "static func effectiveQueryIntervalS(",
                "static func updateSpatialLatch(",
                "enum WaitingReason",
                "static func waitingClassification(",
                "var waitingReason: String? = nil",
                "var retryInS: Int? = nil",
                "waitingReason: .loadShed",
                "waitingReason: .locating",
                "spatialValidLatched = RoadAhead.updateSpatialLatch(",
                "queryCenterShiftM = shiftM"):
            with self.subTest(needle=needle):
                self.assertIn(needle, swift)
        # (?<!\w) 排除 hotParameters. 的合法 hot 引用
        self.assertIsNone(re.search(
            r"(?<!\w)Parameters\.stationaryMoveTriggerM", swift))
        self.assertIsNone(re.search(
            r"(?<!\w)Parameters\.cacheValidEnterRadiusM", swift))
        # hot 衍生鏈接線下限（現行 6 處呼叫端傳 hot）。
        self.assertGreaterEqual(
            swift.count("hot: hotParameters"), 6)
        # waiting 分支不清 precise 閂（只清車路/延伸）
        waiting = swift.split(
            "guard let center = queryCenter,", 1)[1].split(
            "let cosLat = cos(center.latitude", 1)[0]
        self.assertNotIn("isPreciseLatched = false", waiting)
        self.assertIn("resetRoadLatch()", waiting)
        # DTO 帶原因 + JS 驗證/合成文案
        bridge_swift = (root / "Sources/WebBridge.swift").read_text()
        self.assertIn("var waitingReason: String? = nil",
                      bridge_swift)
        self.assertIn("? roadAheadState.waitingReason : nil",
                      bridge_swift)
        js = (root / "WebUI/bridge.js").read_text()
        self.assertIn("ra.waitingReason", js)
        # 完整子句（帶型別/範圍驗證本體）：waitingReason
        # 白名單成員＋清單本身；retryInS 整數且 0...300。
        # 只驗欄位存在會讓畸形值假綠進膠囊文案。
        self.assertIn(
            'var ROAD_WAITING_REASONS = ["locating", "querying",\n'
            '    "backoff", "poorAccuracy", "loadShed"];', js)
        self.assertIn(
            'if (ra.waitingReason != null &&\n'
            '        ROAD_WAITING_REASONS'
            '.indexOf(ra.waitingReason) < 0)', js)
        self.assertIn(
            '("retryInS" in ra && ra.retryInS != null &&\n'
            '         (!isNum(ra.retryInS) ||\n'
            '          Math.floor(ra.retryInS) !== ra.retryInS ||\n'
            '          ra.retryInS < 0 || ra.retryInS > 300))', js)

class PrecisionHysteresisAndText(unittest.TestCase):
    def test_precise_enter_thresholds(self):
        self.assertTrue(update_precise_latch(False, 5.0, 15.0))
        self.assertFalse(update_precise_latch(False, 5.1, 15.0))
        self.assertFalse(update_precise_latch(False, 5.0, 15.1))
        self.assertFalse(update_precise_latch(False, 3.0, None))
    def test_precise_exit_hysteresis_no_flicker(self):
        # 已精確：誤差漲到進入門檻外、退出門檻內維持精確
        self.assertTrue(update_precise_latch(True, 6.5, 20.0))
        self.assertTrue(update_precise_latch(True, 5.4, 17.0))
        self.assertFalse(update_precise_latch(True, 6.6, 10.0))
        self.assertFalse(update_precise_latch(True, 3.0, 20.1))
        self.assertFalse(update_precise_latch(True, 3.0, None))
        # 降級後須回到進入門檻才再精確（遲滯帶內不回升）
        self.assertFalse(update_precise_latch(False, 6.0, 18.0))
    def test_road_latch_hysteresis(self):
        # 冷啟動進入須 ≤9.5m：9.51/10.0/10.3 都不進入
        self.assertTrue(update_road_latch(False, 9.5))
        self.assertFalse(update_road_latch(False, 9.51))
        self.assertFalse(update_road_latch(False, 10.0))
        self.assertFalse(update_road_latch(False, 10.3))
        # 已進入：10m 邊界抖動不退出，>10.5m/消失才退出
        self.assertTrue(update_road_latch(True, 10.0))
        self.assertTrue(update_road_latch(True, 10.5))
        self.assertFalse(update_road_latch(True, 10.6))
        self.assertFalse(update_road_latch(True, None))
        self.assertFalse(update_road_latch(True, float("nan")))
    def test_evaluate_reports_beyond_display_10m(self):
        # evaluate 不在顯示上限10m截斷：中心線與 area
        # 近緣10.3m 都回報 nearest（遲滯帶看得到）
        _, near, _on = evaluate([([(-20, 13.3), (20, 13.3)], 6)])
        self.assertAlmostEqual(near, 10.3, places=6)
        _, near, _on = evaluate(
            [([(-5, 10.3), (5, 10.3), (5, 13), (-5, 13)], 6, True)])
        self.assertAlmostEqual(near, 10.3, places=6)
    def test_display_enter_exit_no_boundary_flicker(self):
        state = (False, None, None, None)
        # 冷啟動 10.3→9.8 都不延伸，9.5 才進入
        for near in (10.3, 9.8):
            state = road_display_step(state, near, True, 100.0)
            self.assertEqual(state, (False, None, None, None))
        state = road_display_step(state, 9.5, True, 101.0)
        self.assertEqual(state, (True, 101.0, None, None))
        # 邊界抖動 10.3↔9.8↔10.5 維持延伸不縮放
        for i, near in enumerate((10.3, 9.8, 10.5, 10.1)):
            state = road_display_step(state, near, True, 102.0 + i)
            self.assertTrue(state[0])
            self.assertEqual(state[1], 101.0)
            self.assertIsNone(state[2])
    def test_display_hold_then_recover_within_hold(self):
        state = road_display_step((False, None, None, None), 9.0, True, 0.0)
        # 消失：提示關閉但延伸 hold，縮放不立刻縮回
        state = road_display_step(state, None, True, 10.0)
        self.assertEqual(state, (False, 0.0, 10.0, None))
        state = road_display_step(state, None, True, 12.9)
        self.assertEqual(state, (False, 0.0, 10.0, None))
        # hold 內回到 10.3m 直接恢復，不必重進 9.5m
        state = road_display_step(state, 10.3, True, 12.95)
        self.assertEqual(state, (True, 0.0, None, None))
    def test_display_hold_expires_then_reenter_needs_9_5(self):
        state = road_display_step((False, None, None, None), 9.0, True, 0.0)
        state = road_display_step(state, None, True, 10.0)
        # hold 滿 3s 縮回
        state = road_display_step(state, None, True, 13.0)
        self.assertEqual(state, (False, None, None, None))
        # 之後 10.0m 不重進，9.5m 才重進
        state = road_display_step(state, 10.0, True, 14.0)
        self.assertEqual(state, (False, None, None, None))
        state = road_display_step(state, 9.5, True, 15.0)
        self.assertEqual(state, (True, 15.0, None, None))
        # 無中間 recompute、hold 後才回 10.3m 也不得復活
        state = road_display_step(state, None, True, 20.0)
        state = road_display_step(state, 10.3, True, 23.5)
        self.assertEqual(state, (False, None, None, None))
    def test_display_imprecise_shrinks_immediately_no_hold(self):
        state = road_display_step((False, None, None, None), 9.0, True, 0.0)
        state = road_display_step(state, 10.3, False, 1.0)
        # 提示閂維持（不精確膠囊），延伸立即縮回不 hold
        self.assertEqual(state, (True, None, None, None))
        # 精度恢復且路仍在遲滯帶內，延伸恢復
        state = road_display_step(state, 10.3, True, 2.0)
        self.assertEqual(state, (True, 2.0, None, None))
        # 冷啟動不精確 9.8m 不進提示，9.5m 進提示不延伸
        state = road_display_step((False, None, None, None), 9.8, False, 0.0)
        self.assertEqual(state, (False, None, None, None))
        state = road_display_step(state, 9.5, False, 1.0)
        self.assertEqual(state, (True, None, None, None))
    def test_distance_integer_only_when_uncertainty_small(self):
        self.assertEqual(
            distance_text(5.4, 1.0, 5.0, True),
            "前方入路約 5 公尺，請留意")
        self.assertEqual(
            distance_text(0.4, 1.0, 5.0, True),
            "車路邊已在腳邊或身旁（未判定在車道上）")
    def test_distance_interval_by_uncertainty(self):
        # GPS誤差4m：5.4m 只能報 1–10 區間，不可報 5.4；
        # precise 但不確定度大，降級標籤放最前（膠囊
        # 截斷先砍尾端也不丟、bridge 以標籤判降級色）
        text = distance_text(5.4, 4.0, 10.0, True)
        self.assertEqual(text, "誤差大·前方入路約 1–10 公尺")
        self.assertNotIn(".", text)
        # 不精確同樣給區間並前置原因標籤
        self.assertEqual(
            distance_text(5.0, 3.0, 25.0, False),
            "朝向誤差大·附近可能有車路，前方入路約 1–9 公尺")
    def test_distance_no_number_when_uncertainty_huge(self):
        for args in ((8.0, 15.0, 30.0, False),
                     (8.0, 3.0, None, False),
                     # 舊門檻10m 會給 1–15 假區間，現 >6 無法定距
                     (8.0, 6.0, 25.0, False)):
            text = distance_text(*args)
            self.assertIn("無法定距", text)
            self.assertNotRegex(text, r"\d")
    def test_precise_hysteresis_band_degradation_visible(self):
        # 遲滯帶內 precise（GPS 5.5>進5、≤退6.5）：
        # 文案前置定位標籤，不再白底假精確
        self.assertTrue(update_precise_latch(True, 5.5, 10.0))
        self.assertEqual(
            distance_text(3.0, 5.5, 10.0, True),
            "定位誤差大·前方入路可能在腳邊至 9 公尺")
        # 朝向遲滯帶（18°）即使不確定度小報整數也標籤
        self.assertEqual(
            distance_text(2.0, 1.0, 18.0, True),
            "朝向誤差大·前方入路約 2 公尺，請留意")
        # 帶外精確且不確定度小：無標籤
        self.assertNotIn("誤差", distance_text(5.4, 1.0, 5.0, True))
    def test_uncertainty_angle_and_width_terms(self):
        # 路角放大 1/sinθ：30° 不確定度約 90° 兩倍，
        # 區間隨之放寬到 lo=0（可能在腳邊）
        u90 = distance_uncertainty_m(5.0, 2.0, 10.0, 90.0)
        u30 = distance_uncertainty_m(5.0, 2.0, 10.0, 30.0)
        self.assertAlmostEqual(u30, u90 * 2, places=9)
        self.assertEqual(
            distance_text(5.0, 2.0, 10.0, True, angle_deg=30.0),
            "誤差大·前方入路可能在腳邊至 10 公尺")
        # 近平行夾角下限10°封頂，不除以近零爆值
        self.assertAlmostEqual(
            distance_uncertainty_m(5.0, 2.0, 10.0, 0.0),
            distance_uncertainty_m(5.0, 2.0, 10.0, 10.0))
        # 路寬推估誤差：等級預設係數0.35 使整數降區間，
        # 地圖標示係數0.05 維持整數
        self.assertEqual(
            distance_text(5.0, 1.0, 5.0, True, width_m=6.0,
                          width_error_coeff=WIDTH_ERROR_COEFF["default"]),
            "誤差大·前方入路約 3–7 公尺")
        self.assertEqual(
            distance_text(5.0, 1.0, 5.0, True, width_m=6.0,
                          width_error_coeff=WIDTH_ERROR_COEFF["width"]),
            "前方入路約 5 公尺，請留意")
        # 係數/註記表：推估來源係數較大、註記縮短仍標推估
        self.assertGreater(WIDTH_ERROR_COEFF["default"],
                           WIDTH_ERROR_COEFF["lanes"])
        self.assertGreater(WIDTH_ERROR_COEFF["lanes"],
                           WIDTH_ERROR_COEFF["est_width"])
        self.assertGreater(WIDTH_ERROR_COEFF["est_width"],
                           WIDTH_ERROR_COEFF["width"])
        self.assertEqual(WIDTH_ERROR_COEFF["area"], 0.0)
        for src in ("est_width", "lanes", "default"):
            self.assertIn("推估", WIDTH_SOURCE_NOTE[src])
            self.assertLessEqual(len(WIDTH_SOURCE_NOTE[src]), 8)
    def test_evaluate_returns_angle_and_width_coeff(self):
        # 橫切路：入路邊夾角90°、地圖標示寬係數0.05
        _segs, near, _on, info, _on_info = evaluate_full(
            [([(-20, 8), (20, 8)], 6, False, "width")])
        self.assertAlmostEqual(near, 5.0, places=6)
        self.assertAlmostEqual(info["angle_deg"], 90.0, places=6)
        self.assertEqual(info["width_source"], "width")
        self.assertEqual(info["width_error_coeff"], 0.05)
        self.assertEqual(info["width_m"], 6)
        # 斜交路：夾角=路段夾角 atan2(20,10)=63.43°，
        # 缺省來源 default 係數0.35
        _segs, _near, _on, info, _on_info = evaluate_full(
            [([(-10, 2), (10, 12)], 6)])
        self.assertAlmostEqual(info["angle_deg"], 63.4349,
                               places=3)
        self.assertEqual(info["width_error_coeff"], 0.35)
        # 同向車道前方起點入路：入路邊是端蓋，夾角90°
        # 不以路段夾角0°誤放大
        _segs, near, _on, info, _on_info = evaluate_full(
            [([(0, 5), (0, 20)], 4.5)])
        self.assertAlmostEqual(near, 5.0, places=6)
        self.assertAlmostEqual(info["angle_deg"], 90.0, places=6)
        # area 真多邊形：來源 area、係數0、無單一寬度
        _segs, _near, _on, info, _on_info = evaluate_full(
            [([(-5, 5), (5, 5), (5, 11), (-5, 11)], 6, True)])
        self.assertEqual(info["width_source"], "area")
        self.assertEqual(info["width_error_coeff"], 0.0)
        self.assertIsNone(info["width_m"])
        # 已在車道：info 距離歸零、來源與所在路面同源
        _segs, near, on, info, _on_info = evaluate_full(
            [([(2, -5), (2, 20)], 6, False, "lanes")])
        self.assertTrue(on)
        self.assertEqual(near, 0.0)
        self.assertEqual(info["distance_m"], 0.0)
        self.assertEqual(info["width_source"], "lanes")
        self.assertEqual(info["width_error_coeff"], 0.25)
        # 無路：info 為 None
        self.assertIsNone(evaluate_full([])[3])
    def test_interval_hi_clamped_and_lo_zero_foot(self):
        # hi 夾10.5：舊法 8m±5.4 報 2–14，現 2–10.5
        self.assertEqual(
            distance_text(8.0, 5.0, 15.0, True),
            "誤差大·前方入路約 2–10.5 公尺")
        # lo=0 明示可能在腳邊（不報 0–hi 假區間）
        self.assertEqual(
            distance_text(4.0, 5.0, 10.0, True),
            "誤差大·前方入路可能在腳邊至 10 公尺")
        self.assertEqual(
            distance_text(0.0, 6.0, 25.0, False),
            "定位誤差大＋朝向誤差大·前方入路可能在腳邊至 6 公尺")
    def test_poor_gps_reason_split(self):
        # 定位/朝向/磁北分流，標籤一律在最前
        self.assertEqual(degraded_reason_label(6.0, 10.0),
                         "定位誤差大")
        self.assertEqual(degraded_reason_label(3.0, 25.0),
                         "朝向誤差大")
        self.assertEqual(
            degraded_reason_label(3.0, 30.0, True), "磁北未校正")
        self.assertEqual(
            degraded_reason_label(6.0, 30.0, True),
            "定位誤差大＋磁北未校正")
        self.assertEqual(degraded_reason_label(3.0, None),
                         "朝向誤差未知")
        self.assertEqual(
            distance_text(5.0, 3.0, 30.0, False,
                          heading_magnetic=True),
            "磁北未校正·附近可能有車路，前方入路約 1–9 公尺")
        self.assertTrue(distance_text(
            5.0, 6.0, 10.0, False).startswith("定位誤差大·"))
    def test_swift_and_bridge_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        self.assertNotIn("%.1f 公尺", swift)
        self.assertIn("updatePreciseLatch", swift)
        self.assertIn("updateRoadLatch", swift)
        # 10m 遲滯：enter9.5/exit10.5+hold，evaluate 不截斷
        self.assertIn("roadEnterM = 9.5", swift)
        self.assertIn("roadExitM = 10.5", swift)
        self.assertIn("roadHoldS = 3.0", swift)
        self.assertIn("roadDisplayStep(", swift)
        self.assertNotIn("near <= Parameters.displayRoadM", swift)
        self.assertIn("distanceText(", swift)
        # 距離文案組：evaluate 回傳夾角/寬度係數、
        # 不確定度 1/sinθ＋路寬項、門檻6m、hi 夾10.5、
        # 原因分流含磁北、路寬註記縮短
        for token in ("nearestInfo", "entryAngleDeg",
                      "widthErrorCoeff", "distanceUncertaintyM",
                      "degradedReasonLabel", "headingMagnetic",
                      "distanceMaxUncertaintyM = 6.0",
                      "磁北未校正", "可能在腳邊至",
                      "（寬依等級推估）"):
            self.assertIn(token, swift)
        self.assertNotIn("（路寬依道路等級推估）", swift)
        self.assertNotIn("定位/朝向誤差大，未提示", swift)
        bridge = (root / "WebUI/bridge.js").read_text()
        # 不精確膠囊不被 rangeM>6 擋住；fallback 距離整數
        self.assertIn("roadStatusVisible", bridge)
        self.assertIn('ra.status === "poorGPS"', bridge)
        self.assertNotIn("nearest.toFixed(1)", bridge)
        # precise 遲滯帶降級色靠前置標籤判；bridge 不補
        # nearest<1.5/腳邊/無法定距的最近邊距離
        self.assertIn("roadStatusDegraded", bridge)
        # noRoad 可見只認降級標籤，不認 status 非 ok
        # （否則精確無路膠囊常駐噪音）
        self.assertIn("roadStatusHasDegradedTag(ra.statusText)",
                      bridge)
        self.assertIn("nearest >= 1.5", bridge)
        self.assertIn('text.indexOf("無法定距") < 0', bridge)
        self.assertIn('text.indexOf("腳邊") < 0', bridge)

class CourseHeadingWatermarkCoalesce(unittest.TestCase):
    """course 組：門檻/退出容忍/水位/合併/磁北分流。"""
    def _enter(self, compass=20.0, course_acc=20.0,
               speed=1.4, speed_acc=0.3):
        state = (False, None, 0, None, None)
        for t in (100.0, 101.0):
            state = course_step(
                state, (t, speed, speed_acc, 90.0,
                        course_acc, compass), t)
        return state
    def test_enter_normal_walking_lower_bound_1_0(self):
        # 步行1.4、speedAcc0.3：下界1.1≥1.0 進（舊1.2進不去）
        self.assertTrue(self._enter()[0])
        # 下界恰1.0 進、0.99 不進；單筆不進須持續1s
        self.assertTrue(self._enter(speed=1.3)[0])
        self.assertFalse(self._enter(speed=1.29)[0])
        state = course_step(
            (False, None, 0, None, None),
            (100.0, 1.4, 0.3, 90.0, 20.0, 20.0), 100.0)
        self.assertFalse(state[0])
        # 同筆重算不算持續（計時器重算不續命進場）
        state = course_step(
            state, (100.0, 1.4, 0.3, 90.0, 20.0, 20.0), 102.0)
        self.assertFalse(state[0])
    def test_enter_course_accuracy_25_or_better_than_compass(self):
        # 相對品質：courseAcc≤25 且 ≤羅盤+5 才進，
        # 絕對門檻不降低。
        self.assertFalse(self._enter(course_acc=45.0)[0])
        self.assertFalse(self._enter(course_acc=25.1)[0])
        # 25° 但羅盤精確（10°）：不拿粗 course 拖垮
        self.assertFalse(self._enter(
            compass=10.0, course_acc=25.0)[0])
        self.assertFalse(self._enter(
            compass=10.0, course_acc=20.0)[0])
        # 羅盤相近（20°）25° 進（≤20+5）；磁北羅盤
        # 誤差含 +25（35°）course 24° 仍可進
        self.assertTrue(self._enter(
            compass=20.0, course_acc=25.0)[0])
        self.assertTrue(self._enter(
            compass=35.0, course_acc=24.0)[0])
        # 30° 即使優於磁北羅盤也不進（絕對門檻）
        self.assertFalse(self._enter(
            compass=35.0, course_acc=30.0)[0])
        # 羅盤缺失只認 ≤25
        self.assertFalse(self._enter(
            compass=None, course_acc=30.0)[0])
        self.assertTrue(self._enter(
            compass=None, course_acc=25.0)[0])

    def test_exit_upper_bound_0_8_not_stuck(self):
        state = self._enter()
        # 上界0.79<0.8 為異常，容忍後退出（舊<0.7卡死）
        for t in (102.0, 103.0):
            state = course_step(
                state, (t, 0.6, 0.19, 90.0, 20.0, 10.0), t)
        self.assertFalse(state[0])
        # 上界恰0.8 不退
        state = self._enter()
        for t in (102.0, 103.0, 104.0):
            state = course_step(
                state, (t, 0.6, 0.2, 90.0, 20.0, 10.0), t)
        self.assertTrue(state[0])
    def test_single_anomaly_tolerated_two_samples_exit(self):
        state = self._enter()
        # 單筆掉速/無效不瞬退，下一筆正常清 streak
        state = course_step(
            state, (102.0, 0.0, 0.1, 90.0, 20.0, 10.0), 102.0)
        self.assertTrue(state[0])
        self.assertEqual(state[2], 1)
        state = course_step(
            state, (103.0, 1.4, 0.3, 90.0, 20.0, 10.0), 103.0)
        self.assertEqual(state[2], 0)
        # 連續2筆異常退出；course 無效同理容忍1筆
        for t, sample in (
                (104.0, (104.0, -1.0, -1.0, -1.0, -1.0, 10.0)),
                (105.0, (105.0, 0.0, 0.1, 90.0, 20.0, 10.0))):
            state = course_step(state, sample, t)
        self.assertFalse(state[0])
    def test_exit_tolerance_time_and_same_sample(self):
        state = self._enter()
        state = course_step(
            state, (102.0, 0.0, 0.1, 90.0, 20.0, 10.0), 102.0)
        # 同筆重算不重複計筆，異常持續<2s 不退、≥2s 退
        state = course_step(
            state, (102.0, 0.0, 0.1, 90.0, 20.0, 10.0), 103.9)
        self.assertTrue(state[0])
        self.assertEqual(state[2], 1)
        state = course_step(
            state, (102.0, 0.0, 0.1, 90.0, 20.0, 10.0), 104.0)
        self.assertFalse(state[0])
        # 稀疏異常樣本間隔≥2s 第二筆即退（不靠筆數卡死）
        state = self._enter()
        state = course_step(
            state, (102.0, 0.0, 0.1, 90.0, 20.0, 10.0), 102.0)
        state = course_step(
            state, (104.5, 0.0, 0.1, 90.0, 20.0, 10.0), 104.5)
        self.assertFalse(state[0])
    def test_exit_worse_than_compass_only_above_25(self):
        # 羅盤改善退出：courseAcc>羅盤+10 且 >15，
        # 連續2筆容忍後退。
        state = self._enter(compass=35.0, course_acc=24.0)
        self.assertTrue(state[0])
        for t in (102.0, 103.0):
            state = course_step(
                state, (t, 1.4, 0.3, 90.0, 24.0, 10.0), t)
        self.assertFalse(state[0])
        # course 20、羅盤10：20 不 >10+10，不退
        state = self._enter(compass=20.0, course_acc=20.0)
        for t in (102.0, 103.0, 104.0):
            state = course_step(
                state, (t, 1.4, 0.3, 90.0, 20.0, 10.0), t)
        self.assertTrue(state[0])
        # course 16、羅盤5：16>15 且 >15，容忍後退
        state = self._enter(compass=20.0, course_acc=16.0)
        for t in (102.0, 103.0):
            state = course_step(
                state, (t, 1.4, 0.3, 90.0, 16.0, 5.0), t)
        self.assertFalse(state[0])

    def test_gap_resets_stale_course(self):
        state = self._enter()
        # 間隔>5s 新串流：舊 course 不復活，須重走持續
        state = course_step(
            state, (107.0, 1.4, 0.3, 90.0, 20.0, 20.0), 107.0)
        self.assertFalse(state[0])
        state = course_step(
            state, (108.0, 1.4, 0.3, 90.0, 20.0, 20.0), 108.0)
        self.assertTrue(state[0])
    def test_watermark_invalid_keeps_watermark(self):
        # 有效100 -> 無效101（清值留水位）-> 舊有效100.5 擋
        decision, wm = watermark_step(
            None, 100.0, 5.0, 1000.0, 100.0, LOC_EXPIRY_S)
        self.assertEqual(decision, "process")
        decision, wm = watermark_step(
            wm, 101.0, math.inf, 1001.0, 101.0, LOC_EXPIRY_S)
        self.assertEqual(decision, "process")
        decision, wm2 = watermark_step(
            wm, 100.5, 3.0, 1001.5, 101.5, LOC_EXPIRY_S)
        self.assertEqual(decision, "ignoreStale")
        self.assertEqual(wm2, wm)  # 不刷新老化時刻
        # 新有效102 放行
        decision, _wm = watermark_step(
            wm, 102.0, 5.0, 1002.0, 102.0, LOC_EXPIRY_S)
        self.assertEqual(decision, "process")
    def test_watermark_equal_timestamp_accuracy_wins(self):
        _d, wm = watermark_step(
            None, 100.0, math.inf, 1000.0, 100.0, LOC_EXPIRY_S)
        # 同刻有效取代無效
        decision, wm = watermark_step(
            wm, 100.0, 5.0, 1000.1, 100.1, LOC_EXPIRY_S)
        self.assertEqual(decision, "process")
        # 同刻無效/較差不清有效；較精確勝
        for acc in (math.inf, 5.0, 6.0):
            decision, _ = watermark_step(
                wm, 100.0, acc, 1000.2, 100.2, LOC_EXPIRY_S)
            self.assertEqual(decision, "ignoreStale")
        decision, _ = watermark_step(
            wm, 100.0, 4.0, 1000.2, 100.2, LOC_EXPIRY_S)
        self.assertEqual(decision, "process")
    def test_watermark_future_ignored_self_heals(self):
        _d, wm = watermark_step(
            None, 100.0, 5.0, 1000.0, 100.0, LOC_EXPIRY_S)
        # 未來1h 樣本忽略且不推水位，下一筆正常立即放行
        decision, wm2 = watermark_step(
            wm, 3700.0, 1.0, 1001.0, 101.0, LOC_EXPIRY_S)
        self.assertEqual(decision, "ignoreFuture")
        self.assertEqual(wm2, wm)
        decision, _ = watermark_step(
            wm, 101.0, 5.0, 1001.0, 101.0, LOC_EXPIRY_S)
        self.assertEqual(decision, "process")
        # 容忍內超前1s 處理（時鐘小誤差）
        decision, _ = watermark_step(
            wm, 102.0, 5.0, 1001.0, 101.0, LOC_EXPIRY_S)
        self.assertEqual(decision, "process")
    def test_watermark_aging_clock_rollback_heals(self):
        _d, wm = watermark_step(
            None, 10000.0, 5.0, 1000.0, 10000.0, LOC_EXPIRY_S)
        # 時鐘回跳：新樣本9000 在保護窗內被擋
        decision, _ = watermark_step(
            wm, 9000.0, 5.0, 1003.0, 9000.0, LOC_EXPIRY_S)
        self.assertEqual(decision, "ignoreStale")
        # 水位老化（>5+1s）後放行並重設，不永久卡死
        decision, wm2 = watermark_step(
            wm, 9004.0, 5.0, 1006.1, 9004.0, LOC_EXPIRY_S)
        self.assertEqual(decision, "process")
        self.assertEqual(wm2[0], 9004.0)
    def test_mailbox_coalesce_latest_and_order(self):
        box = CallbackMailboxMirror()
        # 羅盤高頻：只排程一次、只留最新
        self.assertTrue(box.offer("heading", "h1"))
        self.assertFalse(box.offer("heading", "h2"))
        self.assertFalse(box.offer("heading", "h3"))
        self.assertEqual(box.take(), [("heading", "h3")])
        # 跨類依到達序：失敗後定位不被插隊、定位後
        # 失敗不被合併定位蓋掉
        self.assertTrue(box.offer("failure", "f"))
        self.assertFalse(box.offer("location", "loc-after"))
        self.assertEqual(
            box.take(),
            [("failure", "f"), ("location", "loc-after")])
        self.assertTrue(box.offer("location", "loc1"))
        self.assertFalse(box.offer("failure", "f2"))
        self.assertFalse(box.offer("location", "loc2"))
        # loc2 到達序在 failure 後，排空序隨之更新
        self.assertEqual(
            box.take(),
            [("failure", "f2"), ("location", "loc2")])
        # clear 丟棄未排空（stop/start 舊世代不進）
        self.assertTrue(box.offer("heading", "hx"))
        box.clear()
        self.assertEqual(box.take(), [])
        self.assertTrue(box.offer("heading", "hy"))
    def test_magnetic_text_not_mislabeled_poor_gps(self):
        # GPS精確3m、僅磁北30°：標磁北未校正，不標定位
        label = degraded_reason_label(3.0, 30.0, True)
        self.assertEqual(label, "磁北未校正")
        self.assertNotIn("定位", label)
        text = distance_text(5.0, 3.0, 30.0, False,
                             heading_magnetic=True)
        self.assertTrue(text.startswith("磁北未校正·"))
        # 切 course/真北後不標磁北
        self.assertEqual(
            degraded_reason_label(3.0, 30.0, False), "朝向誤差大")
    def test_swift_course_group_wiring(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        for token in (
                "courseEnterSpeedMps = 1.0",
                "courseExitSpeedMps = 0.8",
                "courseEnterMaxAccuracyDeg = 25.0",
                "courseExitToleranceSamples = 2",
                "courseExitToleranceS = 2.0",
                "sampleFutureSkewS = 1.0",
                "static func courseStep(",
                "static func watermarkStep(",
                "static func callbackDrainOrder(",
                "RoadAheadCallbackMailbox",
                "offerLocation", "offerHeading",
                "scheduleCallbackDrain", "drainCallbacks",
                "applyLocation", "applyHeading",
                "locWatermark", "headingWatermark",
                "payload.callbackUptime",
                "payload.callbackCont",
                "headingMagneticUsed = headingMagnetic",
                "headingMagnetic: ctx.headingMagneticUsed"):
            self.assertIn(token, swift)
        # 舊門檻/舊亂序比對/執行時刻續命不得回來
        for bad in ("courseEnterSpeedMps = 1.2",
                    "courseExitSpeedMps = 0.7",
                    "headingTimestamp",
                    "courseCandidateSince",
                    "loc.timestamp < prev.timestamp",
                    "stamp < prev",
                    "self.now - max(age",
                    "self.netNow - max(age"):
            self.assertNotIn(bad, swift)


def _poly_area(poly):
    return abs(sum(poly[i][0] * poly[(i + 1) % len(poly)][1]
                   - poly[(i + 1) % len(poly)][0] * poly[i][1]
                   for i in range(len(poly)))) / 2

def _point_in_poly(x, y, poly):
    inside = False
    for i in range(len(poly)):
        x1, y1 = poly[i]
        x2, y2 = poly[(i + 1) % len(poly)]
        if (y1 > y) != (y2 > y) and \
                x < (x2 - x1) * (y - y1) / (y2 - y1) + x1:
            inside = not inside
    return inside

class DisplayPolygonClip(unittest.TestCase):
    """顯示多邊形真裁剪合成案例（第1項）：逐點 clamp 回歸。"""
    def test_long_diagonal_not_clamped_to_feet(self):
        # 長斜段中心線 (-32,3)->(6,10)、寬7：中心線入路
        # ≈5.34m（走廊側緣5.17m 低報），
        # 路面在前方。舊逐點 clamp 把左下遠角 (-31.4,-0.44)
        # 拉到上游 (-10,-0.44)、2D (-3.8,-0.44) 貼腳邊，
        # 多邊形蓋到 (-3,2.5)；真裁剪左緣交點 fwd 由原邊
        # 內插：上游 lat=-10 處 ≈3.49、2D lat=-3.8 處 ≈4.64。
        segs, near, _on = evaluate([([(-32, 3), (6, 10)], 7)])
        self.assertAlmostEqual(near, 5.34, places=2)
        self.assertEqual(len(segs), 1)
        seg = segs[0]
        self.assertLessEqual(len(seg), 8)  # JS 契約每段 ≤8 點
        for lat, fwd in seg:
            self.assertGreaterEqual(lat, -DISPLAY_LAT_M)
            self.assertLessEqual(lat, DISPLAY_LAT_M)
            self.assertGreaterEqual(fwd, DISPLAY_FWD_MIN_M)
            self.assertLessEqual(fwd, DISPLAY_ROAD_M)
        left_fwds = sorted(f for lat, f in seg
                           if abs(lat + DISPLAY_LAT_M) < 1e-9)
        self.assertEqual(len(left_fwds), 2)
        self.assertAlmostEqual(left_fwds[0], 3.49, places=2)
        self.assertAlmostEqual(left_fwds[1], 10.0, places=6)
        # 2D/PiP 範圍再裁剪：腳邊點不在路面內
        view = clip_road_poly(seg)
        self.assertGreaterEqual(len(view), 3)
        view_left = sorted(f for lat, f in view
                           if abs(lat + VIEW_LAT_M) < 1e-9)
        self.assertAlmostEqual(view_left[0], 4.64, places=2)
        self.assertFalse(_point_in_poly(-3, 2.5, view))
        self.assertFalse(_point_in_poly(0, 0, view))
        # 對照舊 clamp 形狀確實蓋到腳邊（回歸案例有效性）
        old = [(min(max(lat, -VIEW_LAT_M), VIEW_LAT_M), fwd)
               for lat, fwd in
               [(min(max(-32.63, -10), 10), 6.44),
                (5.37, 10), (6.63, 6.56),
                (min(max(-31.37, -10), 10), -0.44)]]
        self.assertTrue(_point_in_poly(-3, 2.5, old))
    def test_clip_fully_outside_empty(self):
        self.assertEqual(
            clip_display([(20, 20), (30, 20), (30, 30)]), [])
        self.assertEqual(
            clip_road_poly([(-10, 2), (-5, 2), (-5, 6), (-10, 6)]),
            [])
    def test_clip_fully_inside_unchanged(self):
        poly = [(-1, 1), (1, 1), (1, 3), (-1, 3)]
        self.assertEqual(clip_display(poly), poly)
        self.assertEqual(clip_road_poly(poly), poly)
    def test_clip_big_rect_is_display_rect(self):
        # 四邊形包住整個顯示範圍：裁剪結果 = 顯示矩形本身，
        # 面積 20×10.5；逐點 clamp 也給同形狀，此例驗四邊全裁
        clipped = clip_display(
            [(-20, -10), (20, -10), (20, 20), (-20, 20)])
        self.assertEqual(len(clipped), 4)
        self.assertAlmostEqual(_poly_area(clipped), 20 * 10.5)
    def test_clip_vertex_on_boundary_no_duplicates(self):
        clipped = clip_display([(-10, 0), (10, 0), (0, 10)])
        self.assertEqual(len(clipped), 3)
        self.assertEqual(len(set(clipped)), 3)
    def test_clip_fwd_top_and_bottom(self):
        # 直立長條跨 fwd 上下界：裁後 fwd 恰 [-0.5, 10]
        clipped = clip_road_poly(
            [(-1, -5), (1, -5), (1, 15), (-1, 15)])
        self.assertEqual(sorted(set(f for _, f in clipped)),
                         [-0.5, 10.0])
        self.assertAlmostEqual(_poly_area(clipped), 2 * 10.5)
    def test_area_polygon_clipped_before_sampling(self):
        # area 大多邊形（20 點圓，半徑 15、圓心 (0,6)）：
        # 先裁剪再抽稀，結果 ≤8 點且全在顯示範圍內，
        # 不得出現 clamp 拉角的 (±10,-0.5) 假角點群
        ring = [(15 * math.cos(2 * math.pi * i / 20),
                 6 + 15 * math.sin(2 * math.pi * i / 20))
                for i in range(20)]
        segs, near, _on = evaluate([(ring, 0, True)])
        self.assertTrue(segs)
        self.assertLessEqual(len(segs[0]), 8)
        for lat, fwd in segs[0]:
            self.assertLessEqual(abs(lat), DISPLAY_LAT_M + 1e-9)
            self.assertGreaterEqual(fwd, DISPLAY_FWD_MIN_M - 1e-9)
            self.assertLessEqual(fwd, DISPLAY_ROAD_M + 1e-9)
    def test_swift_js_pip_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        self.assertIn("clipDisplay", swift)
        # 顯示多邊形不得再逐點 clamp 到顯示範圍
        self.assertNotIn("min(max($0.lat, -10), 10)", swift)
        bridge = (root / "WebUI/bridge.js").read_text()
        self.assertIn("function clipRoadPoly", bridge)
        self.assertNotIn("clamp(q[0], -3.8, 3.8)", bridge)
        pip = (root / "Sources/PiPController.swift").read_text()
        self.assertIn("clipRoadPoly", pip)
        self.assertNotIn("min(max(q[0], -3.8), 3.8)", pip)

    def test_pip_road_label_and_stale_sync_wiring(self):
        # 第25項前半：PiP 須有車路短文案（onRoad 不安全
        # 標示/side/前方入路距離/waiting 原因）且 stale
        # 同步——引擎同 WebBridge 新鮮度閘組文案、road
        # 狀態變化當下同步 PiP、PiP 計時器含車路期限
        # 自行打回過期句（不只橫幅/雷達 1.2 秒計時器，
        # 不默默清段像無路）。
        root = pathlib.Path(__file__).resolve().parent.parent
        engine = (root / "Sources/WarningEngine.swift").read_text()
        self.assertIn("func pipRoadLabel()", engine)
        for needle in ("可能在車道上", "入路約",
                       "車路等待·定位中", "車路等待·退避",
                       "定位精度不足", "降載",
                       "roadLabel: pipRoad.label",
                       "roadExpiresAtUptime: pipRoad.expiresAtUptime"):
            self.assertIn(needle, engine)
        # onState 當下同步 PiP（不等偵測下一幀）
        on_state = engine[engine.index(
            "roadAheadService.onState"):]
        self.assertIn("self.updatePiPWarningBanner()",
                      on_state[:3000])
        pip = (root / "Sources/PiPController.swift").read_text()
        for needle in ("var roadLabel: String?",
                       "var roadExpiresAtUptime: TimeInterval?",
                       "roadStaleLabel",
                       "func expireRoad()",
                       "func markRoadStale()",
                       "roadRemaining"):
            self.assertIn(needle, pip)
        # 過期結算清段縮回 6m 且亮過期句
        stale = pip[pip.index("func markRoadStale()"):]
        self.assertIn("roadSegments = []", stale[:800])
        self.assertIn("roadRangeM = 6", stale[:800])


class AreaPolygonItem20(unittest.TestCase):
    """第20項：area 抽稀保最近邊/凹多邊形/平行身後/退化隔離。"""
    def _area(self, poly):
        return evaluate([(poly, 0, True)])

    def test_simplify_preserves_protruding_nearest_edge(self):
        # 密集描邊（>40 點）＋中央凸出最近邊 fwd=4：
        # 均勻 stride 會切掉凸出部，顯示近緣退到 fwd=6
        # 與 nearest=4 矛盾；保邊抽稀須留 (-0.5,4)-(0.5,4)。
        poly = [(-10, 6), (-0.5, 6), (-0.5, 4), (0.5, 4),
                (0.5, 6), (10, 6)]
        poly += [(10, 6 + 0.3 * i) for i in range(1, 21)]
        poly += [(10 - i, 12) for i in range(1, 21)]
        poly += [(-10, 12 - 0.3 * i) for i in range(1, 20)]
        segs, near, on = self._area(poly)
        self.assertAlmostEqual(near, 4.0, places=6)
        self.assertFalse(on)
        self.assertEqual(len(segs), 1)
        self.assertLessEqual(len(segs[0]), 8)
        self.assertIn((-0.5, 4.0), segs[0])
        self.assertIn((0.5, 4.0), segs[0])
        # 顯示多邊形中心線入點仍是 4m（沒被弦切遠）
        ivs = centerline_intervals(segs[0])
        self.assertTrue(any(abs(lo - 4.0) <= 0.01
                            for lo, _hi in ivs))

    def test_concave_notch_not_filled_by_simplify(self):
        # 凹口 lat[-2,2] fwd[8,10]（裁剪後）：抽稀不得
        # 用弦填凹口，顯示面積 = 裁剪真面積 92。
        poly = [(-10, 5), (10, 5), (10, 11), (2, 11),
                (2, 8), (-2, 8), (-2, 11), (-10, 11)]
        segs, near, _on = self._area(poly)
        self.assertAlmostEqual(near, 5.0, places=6)
        self.assertEqual(len(segs), 1)
        self.assertLessEqual(len(segs[0]), 8)
        self.assertAlmostEqual(_poly_area(segs[0]), 92.0,
                               places=6)
        self.assertFalse(_point_in_poly(0, 9, segs[0]))

    def test_parallel_side_and_behind_no_trigger(self):
        # 平行側路（旁側延伸身後到前方）與前方旁側路段：
        # 不嚴格跨中心線，不觸發（無平行過濾舊誤報）
        for poly in ([(0.5, -20), (6, -20), (6, 20), (0.5, 20)],
                     [(0.5, 2), (6, 2), (6, 20), (0.5, 20)],
                     [(-6, -20), (-0.5, -20), (-0.5, 20),
                      (-6, 20)]):
            segs, near, on = self._area(poly)
            self.assertEqual(segs, [])
            self.assertIsNone(near)
            self.assertFalse(on)
        # 身後路面與恰止於腳邊的後方路面（hi=0）不觸發；
        # 前方路緣恰在腳邊（lo=0、hi>0）保留 near=0
        segs, near, _on = self._area(
            [(-10, -11), (10, -11), (10, -5), (-10, -5)])
        self.assertEqual((segs, near), ([], None))
        segs, near, on = self._area(
            [(-10, -6), (10, -6), (10, 0), (-10, 0)])
        self.assertEqual((segs, near, on), ([], None, False))
        segs, near, on = self._area(
            [(-10, 0), (10, 0), (10, 6), (-10, 6)])
        self.assertTrue(segs)
        self.assertEqual((near, on), (0.0, False))

    def test_shallow_lane_ahead_and_on_road_still_trigger(self):
        # 第7項定案不被平行過濾推翻：前方同向車道、
        # 平行沿路走（on_road）照常提示
        segs, near, on = self._area(
            [(-3, 2), (3, 2), (3, 20), (-3, 20)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 2.0, places=6)
        self.assertFalse(on)
        segs, near, on = self._area(
            [(-3, -20), (3, -20), (3, 20), (-3, 20)])
        self.assertTrue(segs)
        self.assertEqual((near, on), (0.0, True))

    def test_degenerate_area_isolated(self):
        # 自交/共線/NaN/兩點環：只隔離該 way，中心線
        # 與其他 area 照常（退化段不殺層）
        alley = ([(-10, 4), (10, 4)], 4.5)
        good = ([(-10, 2), (10, 2), (10, 8), (-10, 8)], 0, True)
        for bad in ([(-5, 5), (5, 11), (5, 5), (-5, 11)],
                    [(-5, 5), (0, 5), (5, 5)],
                    [(-5, 5), (float("nan"), 5), (5, 11),
                     (-5, 11)],
                    [(-5, 5), (5, 5)],
                    [(-5, 5), (-5, 5), (-5, 5)]):
            segs, near, on = evaluate([(bad, 0, True), alley])
            self.assertEqual(len(segs), 1)
            self.assertAlmostEqual(near, 1.75, places=6)
            self.assertFalse(on)
            segs, near, _on = evaluate([(bad, 0, True), good])
            self.assertEqual(len(segs), 1)
            self.assertAlmostEqual(near, 2.0, places=6)
        # 閉合重複點（OSM 環首尾同點）不是退化，照常
        ring = [(-10, 5), (10, 5), (10, 11), (-10, 11),
                (-10, 5)]
        segs, near, _on = self._area(ring)
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 5.0, places=6)

    def test_diagonal_elongated_grazing_filtered(self):
        # 斜交細長路面主軸 45°、走廊重疊 <0.9m：擦邊
        # 不觸發（與中心線斜交同一入廊門檻）
        def rotrect(cx, cy, length, width, deg):
            u = (math.sin(math.radians(deg)),
                 math.cos(math.radians(deg)))
            v = (u[1], -u[0])
            return [(cx + s * length / 2 * u[0]
                     + t * width / 2 * v[0],
                     cy + s * length / 2 * u[1]
                     + t * width / 2 * v[1])
                    for s, t in ((-1, -1), (1, -1),
                                 (1, 1), (-1, 1))]
        poly = rotrect(0.9, 6, 1.6, 0.5, 45)
        self.assertFalse(area_angle_allows(poly, False))
        # 重疊 ≥0.9m 的斜交路面與已在路面內則放行
        wide = rotrect(0, 8, 30, 6, 45)
        self.assertTrue(area_angle_allows(wide, False))
        self.assertTrue(area_angle_allows(poly, True))

    def test_swift_js_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        for name in ("cleanAreaPolygon", "areaAngleAllows",
                     "simplifyAreaDisplay"):
            self.assertIn(name, swift)
        # 均勻 stride 抽稀不得回來
        self.assertNotIn("stride(from: 0, to: clipped.count",
                         swift)
        bridge = (root / "WebUI/bridge.js").read_text()
        # 3D 路面耳切三角化，不再 fan；退化段逐段隔離
        self.assertIn("triangulatePolygon(poly)", bridge)
        self.assertNotIn("[poly[0], poly[i], poly[i + 1]]",
                         bridge)
        self.assertIn("function sanitizeRoadSegments", bridge)
        # 成對錨：sanitize 結果須先存區域變數供語意檢查，
        # 再寫回 ra.segments 才 return——只呼叫不寫回
        # （或寫回未 sanitize 的原段）都不得假綠。
        sanitize_fn = bridge.split(
            "function sanitizeRoadAhead", 1)[1].split(
            "function clipRoadPoly", 1)[0]
        pair = ("var segments = "
                "sanitizeRoadSegments(ra.segments);",
                "ra.segments = segments;")
        for needle in pair:
            self.assertIn(needle, sanitize_fn)
        self.assertLess(sanitize_fn.index(pair[0]),
                        sanitize_fn.index(pair[1]))
        self.assertLess(sanitize_fn.index(pair[1]),
                        sanitize_fn.index("return ra;"))


class StateResetAndLatchBinding(unittest.TestCase):
    """狀態重置組：降級路徑一致重置遲滯閂、hold 錨點
    基準、無效輸入 force recompute、閂綁路段/換幾何
    重置。純函式鏡像驗行為，service 接線以靜態斷言鎖。"""

    def test_latch_bound_to_segment_switch_resets(self):
        a, b = (11, False), (22, False)
        state = road_display_step(
            (False, None, None, None), 9.0, True, 0.0, a)
        self.assertEqual(state, (True, 0.0, None, a))
        # 同路段退出帶維持；換路段 10.3m 不得借舊閂延伸
        state = road_display_step(state, 10.3, True, 1.0, a)
        self.assertEqual(state, (True, 0.0, None, a))
        state = road_display_step(state, 10.3, True, 2.0, b)
        self.assertEqual(state, (False, None, None, None))
        # 新路段重進 9.5m 才延伸，身分換綁
        state = road_display_step(state, 9.5, True, 3.0, b)
        self.assertEqual(state, (True, 3.0, None, b))
        # area/中心線同號不同身分不混用
        state = road_display_step(
            state, 10.3, True, 4.0, (22, True))
        self.assertEqual(state, (False, None, None, None))

    def test_hold_identity_retained_only_for_same_road(self):
        a, b = (11, False), (22, False)
        state = road_display_step(
            (False, None, None, None), 9.0, True, 0.0, a)
        # 消失 hold：身分保留，同路段 10.3m 借 hold 恢復
        state = road_display_step(state, None, True, 10.0)
        self.assertEqual(state, (False, 0.0, 10.0, a))
        state = road_display_step(state, 10.3, True, 12.0, a)
        self.assertEqual(state, (True, 0.0, None, a))
        # 再消失，hold 內換另一條路 10.3m 不得借 hold
        state = road_display_step(state, None, True, 20.0)
        state = road_display_step(state, 10.3, True, 21.0, b)
        self.assertEqual(state, (False, None, None, None))
        # hold 到期身分清除，回來須重進 9.5m
        state = road_display_step(
            (True, 0.0, None, a), None, True, 30.0)
        state = road_display_step(state, 10.3, True, 33.0, a)
        self.assertEqual(state, (False, None, None, None))

    def test_imprecise_keeps_identity_for_same_road(self):
        a, b = (11, False), (22, False)
        state = road_display_step(
            (False, None, None, None), 9.0, True, 0.0, a)
        state = road_display_step(state, 10.3, False, 1.0, a)
        self.assertEqual(state, (True, None, None, a))
        # 不精確期間換路段：膠囊閂不轉移
        state = road_display_step(state, 10.3, False, 2.0, b)
        self.assertEqual(state, (False, None, None, None))

    def test_hold_anchor_basis_no_shrink_then_extend(self):
        # 消失在錨點 100 被觀察（recompute 牆鐘已 104，
        # 輸入年齡 4s）：hold 以錨點計，103 到期判定，
        # 早於下游新鮮度窗 100+6=106，不先縮後伸。
        a = (11, False)
        state = road_display_step(
            (False, None, None, None), 9.0, True, 96.0, a)
        state = road_display_step(state, None, True, 100.0)
        self.assertEqual(state, (False, 96.0, 100.0, a))
        self.assertLess(100.0 + ROAD_HOLD_S, 100.0 + 6.0)
        state = road_display_step(state, None, True, 102.9)
        self.assertEqual(state[1], 96.0)  # hold 內維持延伸
        state = road_display_step(state, None, True, 103.0)
        self.assertEqual(state, (False, None, None, None))
        # 之後新輸入錨點 104 路仍缺席/10.3m 不再延伸
        state = road_display_step(state, 10.3, True, 104.0, a)
        self.assertEqual(state, (False, None, None, None))

    def test_display_basis_monotonic_floor(self):
        # course 錨點 100 消失，羅盤錨點倒退 97：
        # 基準不倒退，hold 不被拉長，103 到期。
        floor = display_basis(100.0, -1e9)
        self.assertEqual(display_basis(97.0, floor), 100.0)
        self.assertEqual(display_basis(103.0, floor), 103.0)

    def test_geometry_change_detection(self):
        ways = {(11, False, 6.0), (22, True, 0.0)}
        self.assertFalse(geometry_changed(
            (25.0, 121.0), ways, (25.0, 121.0), set(ways)))
        self.assertTrue(geometry_changed(
            (25.0, 121.0), ways, (25.0001, 121.0), set(ways)))
        self.assertTrue(geometry_changed(
            (25.0, 121.0), ways, (25.0, 121.0),
            {(11, False, 7.0), (22, True, 0.0)}))
        self.assertTrue(geometry_changed(
            None, set(), (25.0, 121.0), ways))

    def test_evaluate_info_carries_identity(self):
        # 最近路段身分與 nearest 同源：中心線 way 索引、
        # area is_area 標記，供閂綁路段合成 RoadIdentity
        _segs, near, _on, info, _on_info = evaluate_full(
            [([(-20, 20), (20, 20)], 6),
             ([(-20, 8), (20, 8)], 6)])
        self.assertAlmostEqual(near, 5.0, places=6)
        self.assertEqual(
            (info["way_id"], info["is_area"]), (1, False))
        _segs, near, _on, info, _on_info = evaluate_full(
            [([(-5, 10.3), (5, 10.3), (5, 13), (-5, 13)],
              6, True)])
        self.assertEqual(
            (info["way_id"], info["is_area"]), (0, True))

    def test_reset_state_reenters_at_enter_thresholds(self):
        # 一致重置後：車路 10.3m 不進、精度退出帶不回升、
        # 角度退出帶不保留（prev=None 38° 不入廊）
        state = road_display_step(
            (False, None, None, None), 10.3, True, 0.0,
            (11, False))
        self.assertEqual(state, (False, None, None, None))
        self.assertFalse(update_precise_latch(False, 6.0, 18.0))
        self.assertIsNone(next_angle_mode(None, 38.0, 0.0))
        self.assertEqual(
            next_angle_mode("shallow", 38.0, 0.0), "shallow")

    def test_swift_reset_wiring(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources/RoadAhead.swift").read_text()
        # 一致重置函式清全部五項（courseState 整體即
        # useCourse/candidateSince）＋hold/身分/錨點下限
        body = swift.split(
            "private func resetHysteresisState()", 1)[1] \
            .split("private func latchFailure", 1)[0]
        for needle in ("resetRoadLatch(clearAngleModes: true)",
                       "latch.precise = false",
                       "courseState = RoadAhead.CourseState()"):
            self.assertIn(needle, body)
        road_body = swift.split(
            "private func resetRoadLatch(", 1)[1] \
            .split("private func resetHysteresisState", 1)[0]
        for needle in ("latch.hasRoad = false",
                       "latch.extendedSince = nil",
                       "latch.latchedRoadID = nil",
                       "latch.triggerState.resetTriggerLatches()",
                       "latch.triggerState.angleModes = [:]",
                       "latch.displayAnchorFloor = -1e9"):
            self.assertIn(needle, road_body)
        # 降級路徑一律呼叫一致重置，不得只清幾項：
        # thermal 暫停/恢復、start/stop、無效定位、
        # recompute suspended、失敗/無定位/定位過期/
        # 朝向過期早退、latchFailure（授權失敗）
        self.assertGreaterEqual(
            swift.count("resetHysteresisState()"), 10)
        # service 內手動清閂只剩重置函式本體
        service = swift.split("@MainActor", 1)[1]
        self.assertEqual(
            service.count("\n        latch.precise = false"), 1)
        self.assertEqual(
            service.count("\n        latch.hasRoad = false"), 1)
        # 無效輸入 force recompute（drain 整批）
        self.assertIn("recompute(force: needsForce)", swift)
        self.assertGreaterEqual(swift.count("needsForce = true"), 3)
        # hold 錨點基準＋閂綁路段＋換幾何重置
        for needle in ("anchor: displayAnchor",
                       "displayAnchorBasis(",
                       "previousRoadID: previous.latchedRoadID",
                       "latch.latchedRoadID = display.roadID",
                       "struct RoadIdentity",
                       "struct LatchState",
                       "static func advanceLatches(",
                       "Set($0.ways) != Set(previousWays)",
                       "resetRoadLatch(clearAngleModes: true)"):
            self.assertIn(needle, swift)
        self.assertNotIn("precise: precise, now: now", swift)


class AreaPolygonRepair(unittest.TestCase):
    """area 組修復：大環自交全檢/洞扣除/拆葉/預算/
    epsilon/座標精度/抽稀偏差上限。"""
    def _subdivide(self, verts, per):
        out = []
        for a, b in zip(verts, verts[1:] + verts[:1]):
            for k in range(per):
                out.append((a[0] + (b[0] - a[0]) * k / per,
                            a[1] + (b[1] - a[1]) * k / per))
        return out

    def test_large_bowtie_rejected_all_sizes(self):
        # 161–256 點 bowtie 舊法跳過自交檢查偽造
        # nearest；奇數細分使交點落在邊內部（proper
        # 自交）全尺寸一律隔離，合法大環照常。
        for per in (41, 51, 63):  # 164/204/252 點
            bow = self._subdivide(
                [(-5, 5), (5, 11), (5, 5), (-5, 11)], per)
            self.assertGreater(len(bow), 160)
            self.assertEqual(clean_area_polygons(bow), [])
            segs, near, on = evaluate([(bow, 0, True)])
            self.assertEqual((segs, near, on), ([], None, False))
        rect = self._subdivide(
            [(-5, 5), (5, 5), (5, 11), (-5, 11)], 51)
        self.assertEqual(len(clean_area_polygons(rect)), 1)
        _segs, near, _on = evaluate([(rect, 0, True)])
        self.assertAlmostEqual(near, 5.0, places=6)
        # 預算超支 fail-closed 隔離，不跳過檢查放行
        self.assertEqual(
            clean_area_polygons(rect, budget=[10]), [])

    def test_inner_hole_island_not_on_road(self):
        # 站交通島（inner 洞）上：on_road=False，
        # nearest 取島前緣外路面入點 3m；洞在顯示內
        # 不畫段（單環塗島為路面是假覆蓋），膠囊照常。
        outer = [(-10, -5), (10, -5), (10, 10), (-10, 10)]
        hole = [(-2, -2), (2, -2), (2, 3), (-2, 3)]
        way = (outer, 0, True, "area", "residential", [hole])
        segs, near, on = evaluate([way])
        self.assertFalse(on)
        self.assertAlmostEqual(near, 3.0, places=6)
        self.assertEqual(segs, [])
        # 對照無洞：原點在路面內 on_road/near=0
        _segs, near, on = evaluate([(outer, 0, True)])
        self.assertEqual((near, on), (0.0, True))
        # 洞覆蓋入路口：交集扣洞，nearest 退到島後 5m
        outer2 = [(-10, 2), (10, 2), (10, 12), (-10, 12)]
        hole2 = [(-2, 1), (2, 1), (2, 5), (-2, 5)]
        self.assertEqual(
            centerline_intervals(outer2, [hole2]), [(5.0, 12.0)])
        _segs, near, on = evaluate(
            [(outer2, 0, True, "area", "residential", [hole2])])
        self.assertAlmostEqual(near, 5.0, places=6)
        self.assertFalse(on)
        self.assertFalse(contains_origin(outer, [hole]))
        # 洞自交（有面積）整 way 隔離，不丟洞
        bad_hole = [(-2, -2), (2, 3), (2, -2), (-2, 3)]
        segs, near, on = evaluate(
            [(outer, 0, True, "area", "residential",
              [bad_hole])])
        self.assertEqual((segs, near, on), ([], None, False))
        # 洞超限整 way 隔離
        many = [[(i, 0), (i + 0.5, 0), (i + 0.5, 0.5)]
                for i in range(MAX_HOLES_PER_WAY + 1)]
        segs, near, _on = evaluate(
            [(outer, 0, True, "area", "residential", many)])
        self.assertEqual((segs, near), ([], None))

    def test_self_touch_lobes_isolated_per_lobe(self):
        # 自觸雙葉瓣：一葉好矩形、一葉 bowtie，只隔離
        # 壞葉，好葉 nearest=2 照常（舊法整 way 陪葬）
        ring = [(0, 6), (-4, 6), (-4, 2), (4, 2), (4, 6),
                (0, 6), (6, 11), (6, 7), (2, 11)]
        lobes = clean_area_polygons(ring)
        self.assertEqual(len(lobes), 1)
        segs, near, on = evaluate([(ring, 0, True)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 2.0, places=6)
        self.assertFalse(on)
        # 頂點落在非相鄰邊（T 自觸）拆兩葉皆保留
        ring2 = [(-4, 2), (4, 2), (4, 10), (-4, 10),
                 (-4, 6), (4, 6)]
        self.assertEqual(len(clean_area_polygons(ring2)), 2)
        _segs, near, _on = evaluate([(ring2, 0, True)])
        self.assertAlmostEqual(near, 2.0, places=6)
        # 回折尖刺只去尖點：尖端 fwd=1 不偽造 nearest
        ring3 = [(-4, 2), (4, 2), (4, 6), (0, 6), (0, 1),
                 (0, 6), (-4, 6)]
        _segs, near, _on = evaluate([(ring3, 0, True)])
        self.assertAlmostEqual(near, 2.0, places=6)

    def test_simplify_budget_and_deviation_cap(self):
        # 凹口＋0.6m 凸起：弦填凹口/切凸起偏差皆
        # >0.3m 上限，減不到 8 點回 [] 不假覆蓋；
        # 淺凹口/淺凸起（0.2m）偏差內照常抽稀。
        notch = [(-10, 5), (-7, 5.6), (-4, 5), (-1, 5.6),
                 (2, 5), (5, 5.6), (8, 5), (10, 5), (10, 10),
                 (2, 10), (2, 8), (-2, 8), (-2, 10), (-10, 10)]
        self.assertEqual(
            simplify_area_display(notch, 11, False), [])
        shallow = [(-10, 5), (-7, 5.2), (-4, 5), (-1, 5.2),
                   (2, 5), (5, 5.2), (8, 5), (10, 5), (10, 10),
                   (2, 10), (2, 9.8), (-2, 9.8), (-2, 10),
                   (-10, 10)]
        result = simplify_area_display(shallow, 11, False)
        self.assertTrue(3 <= len(result) <= 8)
        # 工作量預算超支只不畫段（nearest 不受影響，
        # 見 evaluate 路徑）；單段子上限封頂扣量
        self.assertEqual(simplify_area_display(
            notch, 11, False, budget=[5]), [])
        budget = [AREA_SIMPLIFY_WORK_BUDGET]
        simplify_area_display(notch, 11, False, budget=budget)
        self.assertGreaterEqual(
            budget[0],
            AREA_SIMPLIFY_WORK_BUDGET
            - AREA_SIMPLIFY_WORK_PER_SEGMENT - 8 * 14)

    def test_clip_snap_and_sanitize_epsilon(self):
        # clip 交點 axis 座標恰 snap 到界上，不越界
        clipped = clip_display(
            [(-20, 1), (20, 3), (20, 9), (-20, 9)])
        self.assertTrue(all(abs(lat) <= 10 for lat, _ in clipped))
        self.assertIn(10.0, [lat for lat, _ in clipped])
        self.assertIn(-10.0, [lat for lat, _ in clipped])
        root = pathlib.Path(__file__).resolve().parent.parent
        bridge = (root / "WebUI/bridge.js").read_text()
        # JS sanitize 容忍 1e-9 並 snap/去重，clip snap
        self.assertIn("q[0] < -10 - EPS", bridge)
        self.assertIn("clamp(q[0], -10, 10)", bridge)
        self.assertIn("crossPt[axis] = bound", bridge)
        swift = (root / "Sources/RoadAhead.swift").read_text()
        self.assertIn("pt.fwd = bound", swift)
        self.assertIn("pt.lat = bound", swift)
        pip = (root / "Sources/PiPController.swift").read_text()
        self.assertIn("pt[axis] = bound", pip)

    def test_sanitize_js_behavior(self):
        # node 抽 sanitizeRoadSegments 實跑：界外 5e-10
        # 容忍並 snap、連續重複去重、真越界整段丟、
        # 好段不陪葬
        import json, shutil, subprocess
        node = shutil.which("node")
        if not node:
            # REQUIRE_NODE=1（CI/discovery）缺 node 是 fail，
            # 不得 skip 假綠；本地無旗標才 skip。
            import os
            if os.environ.get("REQUIRE_NODE") == "1":
                self.fail("REQUIRE_NODE=1 but node not in PATH")
            self.skipTest("node unavailable")
        root = pathlib.Path(__file__).resolve().parent.parent
        bridge = (root / "WebUI/bridge.js").read_text()
        start = bridge.index("function sanitizeRoadSegments")
        depth, end = 0, start
        for i in range(bridge.index("{", start), len(bridge)):
            if bridge[i] == "{":
                depth += 1
            elif bridge[i] == "}":
                depth -= 1
                if depth == 0:
                    end = i + 1
                    break
        script = (
            "function isNum(v){return typeof v==='number'"
            "&&isFinite(v);}"
            "function clamp(v,lo,hi){return Math.min(hi,"
            "Math.max(lo,v));}"
            + bridge[start:end]
            + "console.log(JSON.stringify(sanitizeRoadSegments(["
              "[[-10.0000000005,2],[10,2],[10,8],[-10,8]],"
              "[[-5,2],[-5,2],[5,2],[5,8],[-5,8]],"
              "[[-11,2],[5,2],[5,8]],"
              "[[0,2],[1,2]]])));")
        out = subprocess.run([node, "-e", script],
                             capture_output=True, text=True,
                             timeout=10)
        self.assertEqual(out.returncode, 0, out.stderr)
        segs = json.loads(out.stdout)
        self.assertEqual(len(segs), 2)
        self.assertEqual(segs[0][0], [-10, 2])  # snap 回界上
        self.assertEqual(len(segs[1]), 4)  # 重複點去重

    def test_pip_layout_beyond_cap_and_segment_validation(self):
        # 第25項後半：PiP 佈局利用空間、>6m 邊緣標記、
        # segments 逐段驗證（鏡像 sanitizeRoadSegments）。
        # Swift 無法在此執行，以靜態接線鎖常數/呼叫，
        # 佈局比例以同式鏡像驗利用率。
        root = pathlib.Path(__file__).resolve().parent.parent
        pip = (root / "Sources/PiPController.swift").read_text()
        # segments 驗證：點數/座標界/面積/上限與實際呼叫，
        # 舊 prefix(24) 先截斷不得回來
        for needle in ("func sanitizedRoadSegments",
                       "poly.count >= 3, poly.count <= 8",
                       "q[0] >= -10 - eps, q[0] <= 10 + eps",
                       "q[1] >= -0.5 - eps, q[1] <= 10 + eps",
                       "abs(area2) > 1e-9",
                       "segments.prefix(256)",
                       "Self.sanitizedRoadSegments("):
            self.assertIn(needle, pip)
        self.assertNotIn("state.roadSegments.prefix(24)", pip)
        # >6m 邊緣標記：虛線圈＋pill 文案＋6m 投影，
        # 釘住無標記不得回來
        for needle in ("drawBeyondCapMarker",
                       'let text = ">6m ↑"',
                       "dist > detectedRangeM",
                       "min(dist, detectedRangeM)"):
            self.assertIn(needle, pip)
        # 佈局：0.75m 盒頭取代固定 82pt headroom、
        # 寬度上限 8.4m 取代 10.5m
        self.assertIn("let headroomM = 0.75", pip)
        self.assertIn("w / 8.4", pip)
        self.assertNotIn("h * 0.23", pip)
        self.assertNotIn("w / 10.5", pip)

        def scale_new(w, h, range_m):
            banner = min(40, max(22, h * 0.16))
            ego_y = h - min(20, max(8, h * 0.055))
            top_pad = min(10, max(4, h * 0.025))
            return min(w / 8.4,
                       (ego_y - banner - top_pad)
                       / (range_m + 0.75))

        def scale_old(w, h, range_m):
            banner = min(40, max(22, h * 0.16))
            ego_y = h - min(28, max(10, h * 0.12))
            top_y = banner + min(82, max(6, h * 0.23))
            return min(w / 10.5, (ego_y - top_y) / range_m)

        # 640x360 range6：地面佔高 58% -> >70%，scale +20%+
        s_new, s_old = scale_new(640, 360, 6), scale_old(640, 360, 6)
        self.assertGreater(6 * s_old / 360, 0.55)
        self.assertLess(6 * s_old / 360, 0.62)
        self.assertGreater(6 * s_new / 360, 0.70)
        self.assertGreater(s_new / s_old, 1.20)
        # range10 與縮小窗（256x144）同樣放大
        self.assertGreater(scale_new(640, 360, 10)
                           / scale_old(640, 360, 10), 1.20)
        self.assertGreater(scale_new(256, 144, 6)
                           / scale_old(256, 144, 6), 1.30)
        # 遠端地面線不侵入橫幅：topY >= banner+topPad
        for w, h, range_m in ((640, 360, 6), (640, 360, 10),
                              (256, 144, 6), (178, 100, 6)):
            banner = min(40, max(22, h * 0.16))
            ego_y = h - min(20, max(8, h * 0.055))
            top_y = ego_y - range_m * scale_new(w, h, range_m)
            self.assertGreaterEqual(
                top_y, banner + min(10, max(4, h * 0.025)) - 1e-9)

    def test_swift_js_wiring_repair(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        for name in ("cleanAreaPolygons", "areaCleanWorkBudget",
                     "areaSimplifyWorkBudget",
                     "simplifyMaxDeviationM", "maxHolesPerWay",
                     "holes: [[ENU]]",
                     "containsOrigin(poly,",
                     "holes: lobeHoles"):
            self.assertIn(name, swift)
        # n>160 跳過自交檢查不得回來
        self.assertNotIn("if n <= 160", swift)
        self.assertNotIn("inner 洞不畫", swift)
        # WebBridge 座標 3 位小數（0.1m 壓耳少畫已除）：
        # I3 抽 RoadSegmentPolygons 共用 helper 後，量化
        # 在 helper 內 fin(_:) 以 *1000/1000 做（1mm），
        # lat/fwd 兩軸同走該 fin；不得退回 1 位小數。
        web_bridge = (root / "Sources/WebBridge.swift").read_text()
        self.assertIn("enum RoadSegmentPolygons", web_bridge)
        self.assertIn("(x * 1000).rounded() / 1000", web_bridge)
        self.assertIn("let q = [fin(pt.lat), fin(pt.fwd)]",
                      web_bridge)
        self.assertNotIn("fin($0.lat, 1)", web_bridge)
        self.assertNotIn("fin(pt.lat, 1)", web_bridge)
        self.assertNotIn("fin(pt.fwd, 1)", web_bridge)


class FreshnessAnchor(unittest.TestCase):
    """第15項：統一新鮮度窗、pending 不蓋新章、失敗不復活。

    鏡像：updatedUptime = 最舊輸入錨點（定位/朝向取小者），
    下游自錨點起算 freshnessWindowS=6s；輸入過期 5s 在同一
    窗內，總壽命 <=6s（舊：5s 輸入窗 + 發布後 6s = 11s）。
    """
    FRESHNESS_WINDOW_S = 6.0

    def downstream_fresh(self, now, anchor):
        return now - anchor <= self.FRESHNESS_WINDOW_S

    def test_no_stacked_11s_window(self):
        a = min(100.0, 103.0)
        self.assertEqual(a, 100.0)
        self.assertTrue(self.downstream_fresh(106.0, a))
        self.assertFalse(self.downstream_fresh(106.1, a))
        self.assertFalse(self.downstream_fresh(111.0, a))

    def test_pending_keeps_original_anchor(self):
        pending_anchor = 100.0
        flushed_anchor = pending_anchor  # 補送保留原時間戳
        self.assertTrue(self.downstream_fresh(106.0, flushed_anchor))
        self.assertFalse(self.downstream_fresh(106.1, flushed_anchor))
        self.assertFalse(self.downstream_fresh(107.0, pending_anchor))

    def test_failure_latch_not_revived_by_timer(self):
        failure_at = 200.0
        def latched(last_loc_at):
            return last_loc_at <= failure_at
        self.assertTrue(latched(198.0))
        self.assertTrue(latched(200.0))
        self.assertFalse(latched(200.1))

    def test_swift_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        self.assertIn("freshnessWindowS = 6.0", swift)
        self.assertIn("s.updatedUptime = anchor", swift)
        self.assertIn("latchFailure", swift)
        self.assertIn("lastLocAt > failureAt", swift)
        self.assertNotIn("updatedUptime = now", swift)
        for name in ("WebBridge.swift", "WarningEngine.swift"):
            src = (root / "Sources" / name).read_text()
            self.assertNotIn("roadAheadState.updatedUptime <= 6", src)
            self.assertIn("RoadAhead.Parameters.freshnessWindowS", src)

class OverpassRateLimit(unittest.TestCase):
    def test_rate_caps(self):
        self.assertEqual(QUERY_MIN_INTERVAL_S, 12.0)
        self.assertLessEqual(60.0 / QUERY_MIN_INTERVAL_S, 5.0)
        self.assertGreaterEqual(
            QUERY_RADIUS_M - QUERY_MOVE_TRIGGER_M, DISPLAY_ROAD_M)
        self.assertLess(QUERY_MOVE_TRIGGER_MAX_M,
                        CACHE_VALID_RADIUS_M)
    def test_jitter_threshold_scales_with_accuracy(self):
        self.assertEqual(effective_move_trigger_m(3.0), 15.0)
        self.assertEqual(effective_move_trigger_m(16.0), 16.0)
        self.assertAlmostEqual(
            effective_move_trigger_m(20.0),
            CACHE_VALID_RADIUS_M - 2.0)
        self.assertEqual(effective_move_trigger_m(-1), 15.0)
        self.assertEqual(effective_move_trigger_m(float("nan")), 15.0)
        self.assertFalse(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=17.0, accuracy_m=20.0))
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=18.0, accuracy_m=20.0,
            speed_mps=1.4, speed_accuracy_mps=0.2))
    def test_retry_after_delta_seconds_capped(self):
        # per-endpoint 原值保留（不夾300打回原站），
        # 只夾30天防天文數字
        self.assertEqual(parse_retry_after_s("60"), 60.0)
        self.assertEqual(parse_retry_after_s(" 120 "), 120.0)
        self.assertEqual(parse_retry_after_s("86400"), 86400.0)
        self.assertEqual(parse_retry_after_s("1e9"),
                         RETRY_AFTER_ENDPOINT_MAX_S)
        self.assertEqual(parse_retry_after_s("0"), 0.0)
        for bad in (None, "", "-5", "nan", "inf", "60abc", "soon"):
            with self.subTest(value=bad):
                self.assertIsNone(parse_retry_after_s(bad))
    def test_retry_after_http_date(self):
        now = datetime(2026, 12, 21, 0, 0, 0,
                       tzinfo=timezone.utc)
        self.assertEqual(parse_retry_after_s(
            "Mon, 21 Dec 2026 00:02:00 GMT", now), 120.0)
        self.assertEqual(parse_retry_after_s(
            "Sun, 20 Dec 2026 23:00:00 GMT", now), 0.0)
        self.assertEqual(parse_retry_after_s(
            "Fri, 01 Jan 2027 00:00:00 GMT", now),
            11 * 86400.0)
    def test_exponential_backoff_and_circuit_breaker(self):
        waits = [failure_wait_s(503, None, streak, 0.0)
                 for streak in range(1, 9)]
        self.assertEqual(waits[:2], [10.0, 20.0])
        self.assertTrue(all(w >= 60.0 for w in waits[2:]))
        self.assertEqual(waits[-1], 300.0)
        self.assertEqual(waits, sorted(waits))
        self.assertEqual(failure_wait_s(503, None, 1, 1.0), 12.5)
        self.assertEqual(failure_wait_s(503, None, 8, 1.0), 300.0)
        self.assertEqual(
            failure_wait_s(0, None, 1, float("nan")), 10.0)
    def test_429_floor_and_cap(self):
        self.assertEqual(failure_wait_s(429, None, 1, 0.0), 60.0)
        self.assertEqual(failure_wait_s(429, 5.0, 1, 0.0), 60.0)
        self.assertEqual(failure_wait_s(429, 120.0, 1, 0.0), 120.0)
        self.assertEqual(failure_wait_s(429, 86400.0, 1, 0.0), 300.0)
        self.assertEqual(failure_wait_s(503, 90.0, 1, 0.0), 90.0)
        self.assertEqual(failure_wait_s(503, 1.0, 4, 0.0), 80.0)
    def test_endpoint_rotation_policy(self):
        self.assertEqual(len(ENDPOINTS), 5)
        # 站別4xx/3xx/5xx/200內容不可用/非離線傳輸
        # 一律輪替（全域退避封頂總頻率）
        for code in (0, 200, 301, 400, 401, 403, 404, 405,
                     408, 410, 413, 429, 451, 500, 502,
                     503, 504):
            with self.subTest(code=code):
                kind = failure_kind(code)
                self.assertTrue(should_rotate_endpoint(kind))
                self.assertTrue(counts_toward_circuit(kind))
        self.assertEqual(failure_kind(200), "content")
        self.assertEqual(failure_kind(403), "endpoint")
        # 離線不輪替、不累積熔斷
        for err in OFFLINE_URL_ERROR_CODES:
            with self.subTest(url_error=err):
                kind = failure_kind(0, err)
                self.assertEqual(kind, "offline")
                self.assertFalse(should_rotate_endpoint(kind))
                self.assertFalse(counts_toward_circuit(kind))
        # 非離線傳輸（逾時/DNS/TLS）照常輪替計熔斷
        for err in (-1001, -1003, -1004, -1200):
            with self.subTest(url_error=err):
                self.assertEqual(failure_kind(0, err),
                                 "endpoint")
    def test_swift_wiring(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        # queryMoveTriggerM 的 Parameters 常數只剩 hot
        # 衍生的 cap（鎖常數值假綠）：鎖 cap 公式本體＋
        # 呼叫端完整形狀（須傳 hot: hotParameters，
        # 漏傳退回 .defaults 即熱參數失效）。
        for needle in ("static let queryMinIntervalS = 12.0",
                       "var queryMoveTriggerM: Double {\n"
                       "            min(Parameters.queryMoveTriggerM,\n"
                       "                cacheValidRadiusM - 5)\n"
                       "        }",
                       "ovp.dresel.systems",
                       "parseRetryAfterS", "failureWaitS",
                       "shouldRotateEndpoint",
                       "RoadAhead.effectiveMoveTriggerM(\n"
                       "            accuracyM: acc, "
                       "stationary: stationary,\n"
                       "            hot: hotParameters)",
                       "circuitOpen"):
            self.assertIn(needle, swift)
        # hot 衍生鏈接線下限：任一呼叫端漏傳 hot 退回
        # 預設，次數即跌破現行 6 處。
        self.assertGreaterEqual(
            swift.count("hot: hotParameters"), 6)
        # 熱更新查詢間隔 bounds 下限 8s 防 429，
        # 不得被熱包調到突破 rate limit。
        hot_swift = (pathlib.Path(__file__).resolve().parent.parent
                     / "Sources" / "HotUpdate.swift").read_text()
        self.assertIn('"roadQueryMinIntervalS": 8...30,',
                      hot_swift)
        self.assertNotIn("max(retry ?? 60, 60)", swift)
        self.assertNotIn("[5.0, 15, 30]", swift)
        self.assertNotIn("backoffUntil = 0", swift)



class OverpassNetworkGroup(unittest.TestCase):
    """Overpass 網路組：自建 session/delegate 上限、
    per-endpoint Retry-After、資料新鮮度/回主站探測、
    懲罰衰減（連續時鐘）、離線分類、UA 隨殼版、
    隱私揭露同步。純函式鏡像＋Swift 靜態契約。"""

    def test_per_endpoint_retry_after_not_clamped(self):
        # 主站 429 Retry-After=3600：全域退避夾300，
        # 但主站封到 +3600，300s 後選備援不打回主站
        t0 = 10_000.0
        ra = parse_retry_after_s("3600")
        self.assertEqual(ra, 3600.0)
        self.assertEqual(failure_wait_s(429, ra, 1, 0.0), 300.0)
        blocked = [t0 + ra, 0.0, 0.0, 0.0, 0.0]
        self.assertEqual(choose_endpoint(
            1, blocked, t0 + 300, t0 + 900), 1)
        # 偏好被切回主站也跳過被封站
        self.assertEqual(choose_endpoint(
            0, blocked, t0 + 301, t0 + 900), 1)
        self.assertEqual(choose_endpoint(
            0, blocked, t0 + 3599, t0 + 900), 1)
        # deadline 到期才可回主站
        self.assertEqual(choose_endpoint(
            0, blocked, t0 + 3600, t0 + 900), 0)
        # 兩站皆封：等待，不打回任一被封站
        self.assertIsNone(choose_endpoint(
            0, [t0 + 3600, t0 + 7200, t0 + 7200, t0 + 7200, t0 + 7200], t0 + 300, t0 + 900))
        self.assertEqual(choose_endpoint(
            0, [t0 + 3600, t0 + 7200, t0 + 7200, t0 + 7200, t0 + 7200], t0 + 3600,
            t0 + 900), 0)

    def test_primary_probe_from_backup(self):
        # 黏備援但每15分鐘回主站探測；探測時主站被封
        # 則續用備援
        t0 = 50_000.0
        probe_at = t0 + PRIMARY_PROBE_INTERVAL_S
        self.assertEqual(choose_endpoint(
            1, [0, 0], probe_at - 1, probe_at), 1)
        self.assertEqual(choose_endpoint(
            1, [0, 0], probe_at, probe_at), 0)
        self.assertEqual(choose_endpoint(
            1, [probe_at + 3600, 0], probe_at, probe_at), 1)
        # 偏好主站且未封：不探測邏輯干擾
        self.assertEqual(choose_endpoint(
            0, [0, 0], t0, probe_at), 0)

    def test_data_freshness(self):
        from datetime import timedelta
        now = datetime(2026, 12, 21, 12, 0, 0,
                       tzinfo=timezone.utc)
        self.assertEqual(data_freshness(
            now - timedelta(minutes=5), now), "fresh")
        self.assertEqual(data_freshness(
            now - timedelta(hours=24), now), "fresh")
        self.assertEqual(data_freshness(
            now - timedelta(hours=24, seconds=1), now),
            "stale")
        self.assertEqual(data_freshness(
            now - timedelta(days=30), now), "stale")
        self.assertEqual(data_freshness(None, now),
                         "unknown")
        self.assertEqual(data_freshness(
            now + timedelta(minutes=30), now), "fresh")
        self.assertEqual(data_freshness(
            now + timedelta(hours=2), now), "unknown")

    def test_penalty_decay(self):
        t0 = 100_000.0
        self.assertFalse(should_decay_penalty(t0, t0 + 60))
        self.assertFalse(should_decay_penalty(
            t0, t0 + STREAK_DECAY_S))
        self.assertTrue(should_decay_penalty(
            t0, t0 + STREAK_DECAY_S + 1))
        self.assertTrue(should_decay_penalty(
            -1e9, t0))  # 首次啟動無懲罰可衰減（no-op）

    def test_stream_cap_aborts_over_limit(self):
        # 鏡像 delegate：chunk 入 buffer 前驗上限，
        # 超限 chunk 不收、立即 abort
        def receive(chunks):
            buf = 0
            for n in chunks:
                if buf + n > MAX_RESPONSE_BYTES:
                    return ("oversize", buf)
                buf += n
            return ("ok", buf)
        self.assertEqual(receive([MAX_RESPONSE_BYTES]),
                         ("ok", MAX_RESPONSE_BYTES))
        self.assertEqual(
            receive([MAX_RESPONSE_BYTES, 1]),
            ("oversize", MAX_RESPONSE_BYTES))
        self.assertEqual(receive([10**9]), ("oversize", 0))

    def test_user_agent_follows_shell(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        yml = (root / "project.yml").read_text()
        import re as _re
        shell = _re.search(
            r'MARKETING_VERSION:\s*"([^"]+)"', yml).group(1)
        self.assertEqual(user_agent(shell),
                         f"PedestrianAlert/{shell} (personal)")
        # fallback 與現行殼版一致（升殼須同步 fallback）
        self.assertEqual(user_agent(None),
                         f"PedestrianAlert/{shell} (personal)")
        self.assertEqual(user_agent(""), user_agent(None))
        # header 注入字元剔除
        self.assertEqual(
            user_agent("1.0\r\nX-Evil: 1"),
            "PedestrianAlert/1.0X-Evil1 (personal)")

    def test_swift_transport_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        swift = (root / "Sources/RoadAhead.swift").read_text()
        for needle in (
                "final class OverpassTransport: NSObject, "
                "URLSessionDataDelegate",
                "URLSessionConfiguration.ephemeral",
                "config.timeoutIntervalForResource =",
                "config.httpCookieStorage = nil",
                "config.httpShouldSetCookies = false",
                "config.urlCache = nil",
                "config.waitsForConnectivity = false",
                "willPerformHTTPRedirection",
                "response.statusCode == 307",
                "response.statusCode == 308",
                "buffer.count + data.count",
                "RoadAhead.Parameters.maxResponseBytes",
                "NSURLErrorTimedOut",
                "recordEndpointBlock(index: usedIndex",
                "timestamp_osm_base",
                "dataFreshness(",
                "chooseEndpoint(",
                "applyPenaltyDecay()",
                "mach_continuous_time()",
                "NWPathMonitor",
                "lastFailureWasOffline",
                "CFBundleShortVersionString",
                "static let totalDeadlineS = 15.0",
                "static let maxDataAgeS = 24.0 * 3_600.0",
                "static let primaryProbeIntervalS = 900.0",
                "static let streakDecayS = 3_600.0"):
            self.assertIn(needle, swift)
        # 不再用 shared session / 手寫舊 UA
        self.assertNotIn("URLSession.shared.dataTask", swift)
        self.assertNotIn("PedestrianAlert/0.1.2", swift)
        # delegate completionHandler 帶 @Sendable
        self.assertIn("@escaping @Sendable", swift)

    def test_privacy_disclosure_sync(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        hosts = ("overpass-api.de", "ovp.dresel.systems")
        for rel in ("App/ContentView.swift",
                    "WebUI/index.html", "App/Info.plist",
                    "project.yml",
                    "ci/PrivacyInfo.xcprivacy",
                    "Sources/RoadAhead.swift"):
            text = (root / rel).read_text()
            for host in hosts:
                self.assertIn(host, text, f"{rel} missing {host}")
            self.assertIn("IP", text, rel)
            self.assertIn("User-Agent", text, rel)
        # Info.plist 片段與 project.yml 定位字串逐值一致
        import plistlib, re as _re
        info = plistlib.loads(
            (root / "App/Info.plist").read_bytes())
        yml = (root / "project.yml").read_text()
        yml_loc = _re.search(
            r"NSLocationWhenInUseUsageDescription: (.+)",
            yml).group(1).strip()
        self.assertEqual(
            yml_loc,
            info["NSLocationWhenInUseUsageDescription"])
        # Network framework 已宣告（NWPathMonitor）
        self.assertIn("Network.framework", yml)
        self.assertIn("import Network",
                      (root / "Sources/RoadAhead.swift")
                      .read_text())

class ParseRelationGroup(unittest.TestCase):
    """parse/relation 組：父 relation 膨脹降級、截斷
    不完整、去重優先幾何版、成員 tags 查表、限制
    繼承只認 multipolygon outer。"""

    def test_dedup_prefers_geometry_version_both_orders(self):
        body = {"type": "relation", "id": 9,
                "tags": {"type": "multipolygon",
                         "area:highway": "residential",
                         "motorcycle": "no"},
                "members": [{"type": "way", "ref": 1,
                             "role": "outer"},
                            {"type": "way", "ref": 2,
                             "role": "outer"}]}
        geom = {"type": "relation", "id": 9,
                "tags": {"type": "multipolygon",
                         "area:highway": "residential"},
                "members": [{"type": "way", "ref": 1,
                             "role": "outer",
                             "geometry": [(0, 0), (10, 0)]}]}
        local = [{"type": "way", "id": ref,
                  "tags": {"highway": "residential"},
                  "geometry": [(-5, 5), (5, 5)]}
                 for ref in (1, 2)]
        for elements in ([body, geom] + local,
                         [geom, body] + local):
            _, relations, incomplete, _ = select_elements(elements)
            self.assertEqual(len(relations), 1)
            self.assertFalse(incomplete)
            rel = relations[0]
            # 幾何版成員保留、body 版獨有成員聯集進來
            by_ref = {m["ref"]: m for m in rel["members"]}
            self.assertEqual(by_ref[1]["geometry"], [(0, 0), (10, 0)])
            self.assertIn(2, by_ref)
            # tags 聯集：限制不因幾何版缺席而消失
            self.assertEqual(rel["tags"]["motorcycle"], "no")

    def test_relation_does_not_eat_way_quota_and_distance_sort(self):
        # 父 relation 先輸出且數量多：舊 prefix 截斷會把
        # 路面 way 擠掉。分開額度＋距離排序後最近 way 必留。
        relations = [{"type": "relation", "id": 100 + i,
                      "tags": {"type": "route"},
                      "members": [{"type": "way", "ref": 1,
                                   "role": ""}]}
                     for i in range(50)]
        far = {"type": "way", "id": 1,
               "tags": {"highway": "residential"},
               "geometry": [(-20, 25), (20, 25)]}
        near = {"type": "way", "id": 2,
                "tags": {"highway": "residential"},
                "geometry": [(-20, 3), (20, 3)]}
        mid = {"type": "way", "id": 3,
               "tags": {"highway": "residential"},
               "geometry": [(-20, 12), (20, 12)]}
        ways, rels, incomplete, tags_by_id = select_elements(
            relations + [far, mid, near],
            max_ways=2, max_relations=4)
        self.assertEqual([w["id"] for w in ways], [2, 3])
        # 丟掉可用 way 幾何標不完整；丟 route relation
        # （刻意忽略）本身不算不完整，但 way 截斷已標
        self.assertTrue(incomplete)
        # 截斷前建好的 tags 查表含被截 way
        self.assertIn(1, tags_by_id)
        # 無截斷不標不完整
        ways, rels, incomplete, _ = select_elements(
            [near, mid], max_ways=2, max_relations=4)
        self.assertFalse(incomplete)
        # 無限制 route relation 無交集證據：沉默丟棄
        # 不佔配額、不標不完整（配額買回定案）
        _, rels, incomplete, _ = select_elements(
            relations, max_ways=2, max_relations=4)
        self.assertEqual(len(rels), 0)
        self.assertFalse(incomplete)
        # 可用 multipolygon relation 被截：標不完整，
        # 且可用者優先保留
        mps = [{"type": "relation", "id": 200 + i,
                "tags": {"type": "multipolygon",
                         "area:highway": "residential"},
                "members": [{"type": "way", "ref": 1,
                             "role": "outer",
                             "geometry": [(0, 5 + i),
                                          (5, 5 + i)]}]}
               for i in range(3)]
        _, rels, incomplete, _ = select_elements(
            relations[:5] + mps, max_ways=2, max_relations=2)
        self.assertEqual([r["id"] for r in rels], [200, 201])
        self.assertTrue(incomplete)

    def test_truncation_incomplete_degrades_no_road_to_waiting(self):
        self.assertEqual(
            no_road_status(130.0, 100.0, 5.0, incomplete=True),
            "waiting")
        self.assertEqual(
            no_road_status(130.0, 100.0, 5.0, incomplete=False),
            "noRoad")

    def test_member_tags_resolved_from_way_elements(self):
        # out geom 成員無 tags：查表補上後，成員橋面
        # 標籤逐環判定生效（舊死碼永遠放行）
        member = {"type": "way", "ref": 5, "role": "outer",
                  "geometry": [(0, 0), (10, 0), (10, 5),
                               (0, 5), (0, 0)]}
        tags_by_id = {5: {"bridge": "viaduct"}}
        member_tags = resolve_member_tags(member, tags_by_id)
        self.assertEqual(member_tags, {"bridge": "viaduct"})
        rel = {"type": "multipolygon",
               "area:highway": "residential"}
        self.assertEqual(relation_road_rings(
            rel, [("outer", member_tags, member["geometry"])]), [])
        # 無橋面標籤時同一環成立；成員自帶 tags 優先
        self.assertEqual(len(relation_road_rings(
            rel, [("outer", resolve_member_tags(member, {5: {}}),
                   member["geometry"])])), 1)
        self.assertEqual(resolve_member_tags(
            {**member, "tags": {"highway": "residential"}},
            tags_by_id), {"highway": "residential"})

    def test_degrade_to_way_only_matrix(self):
        for code, parse_failed, already, expected in (
                (200, True, False, True),    # remark/maxsize
                (200, False, False, False),
                (400, False, False, True),
                (408, False, False, True),
                (504, False, False, True),
                (429, False, False, False),  # 限流不重打
                (0, False, False, False),    # 離線/傳輸
                (502, False, False, False),
                (503, False, False, False),
                (403, False, False, False),
                (200, True, True, False),    # 已降級不迴圈
                (504, False, True, False)):
            with self.subTest(code=code, already=already):
                self.assertEqual(
                    should_degrade_to_way_only(
                        code, parse_failed, already), expected)
        self.assertTrue(should_degrade_to_way_only(
            0, False, False, url_error_code=-1001))
        self.assertFalse(should_degrade_to_way_only(
            0, False, False, url_error_code=-1009))
        self.assertEqual(DEGRADED_WAY_ONLY_COOLDOWN_S, 300.0)

    def test_swift_ql_and_wiring(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        for needle in (
                'rel(bw.roads)["type"~"^ *multipolygon *$",i]',
                "way(r.roads); out tags qt;",
                "private func startQuery(",
                "wayOnly: t < wayOnlyUntil",
                'phase: "degradedWayOnly"',
                "var incomplete: Bool = false",
                "cacheIncomplete = parsed.incomplete",
                "地圖資料不完整，未提示不代表無路口",
                "relationInheritsRestrictions(",
                "wayTagsById[",
                # 第30項後半：road 熱參數接線（QL 半徑/
                # 遲滯/hold/間隔走 HotParameters，
                # queryRadiusM 不再是死參數）
                "struct HotParameters",
                "around:\\(radiusText)",
                "hotParameters.queryRadiusM",
                "func applyHotParameters(",
                "hot: hotParameters"):
            self.assertIn(needle, swift)
        self.assertNotIn("around:30", swift)
        # prefix 截斷當查無路的舊路徑不得回歸
        self.assertNotIn("elements.prefix(p.maxElements)", swift)
        # way-only QL 不查 relation（降級段在完整段之前）
        way_only_q = swift.split("let q = wayOnly ? ", 1)[1] \
            .split('""" : """', 1)[0]
        self.assertNotIn("rel(", way_only_q)
        self.assertIn("out geom qt", way_only_q)


class LoadSheddingAndCaps(unittest.TestCase):
    """第18項：MainActor parse/evaluate 無上限、無熱降載、
    GPS 耗電。parse 移背景＋點數上限、recompute 節流、
    thermal/lowpower 降載（GPS 精度/查詢間隔/critical
    停定位）。Swift 契約以靜態斷言鎖住，降載表數值
    鏡像驗單調降級。"""

    # 鏡像 RoadAhead.loadParams（thermal, lowPower）
    @staticmethod
    def load_params(thermal, low_power, base_query=12.0):
        # pauses 一律 False（靜止自動暫停誤殺投影）；
        # desired 下限 nearestTen、不用 hundred；砍
        # 精度者 query_max 放寬 20->30，精確門檻不放寬
        # 靠 note 明示 label（文案）＋ load=（log）。
        if thermal == "critical":
            return dict(recompute=2.0, query=float("inf"),
                        suspended=True, desired="nearestTen",
                        pauses=False, label="thermal-critical",
                        query_max=30.0,
                        note="（降載 thermal-critical）")
        if thermal == "serious":
            label = ("thermal-serious+lowpower" if low_power
                     else "thermal-serious")
            return dict(
                recompute=1.0,
                query=max(base_query * (4 if low_power else 3),
                          45 if low_power else 30),
                suspended=False, desired="nearestTen",
                pauses=False, label=label, query_max=30.0,
                note=f"（降載 {label}：定位精度降低，"
                     "精確投影需誤差≤5公尺）")
        if thermal == "fair" and not low_power:
            return dict(recompute=0.35, query=base_query * 1.5,
                        suspended=False, desired="best",
                        pauses=False, label="thermal-fair",
                        query_max=20.0,
                        note="（降載 thermal-fair："
                             "查詢/重算已降頻）")
        if low_power:
            return dict(recompute=0.5,
                        query=max(base_query * 2, 20),
                        suspended=False, desired="nearestTen",
                        pauses=False, label="lowpower",
                        query_max=30.0,
                        note="（降載 lowpower：定位精度降低，"
                             "精確投影需誤差≤5公尺）")
        return dict(recompute=0.2, query=base_query,
                    suspended=False, desired="best",
                    pauses=False, label="nominal",
                    query_max=20.0, note="")

    def test_load_table_monotonic(self):
        nominal = self.load_params("nominal", False)
        fair = self.load_params("fair", False)
        low = self.load_params("nominal", True)
        serious = self.load_params("serious", False)
        serious_low = self.load_params("serious", True)
        critical = self.load_params("critical", False)
        # recompute/查詢間隔隨熱與低電量單調拉長
        self.assertLess(nominal["recompute"], fair["recompute"])
        self.assertLess(fair["recompute"], low["recompute"])
        self.assertLess(low["recompute"], serious["recompute"])
        self.assertLess(serious["recompute"],
                        critical["recompute"])
        self.assertLess(nominal["query"], fair["query"])
        self.assertLess(fair["query"], low["query"])
        self.assertLess(low["query"], serious["query"])
        self.assertLess(serious["query"], serious_low["query"])
        # 只有 critical 停定位/查詢
        for params in (nominal, fair, low, serious, serious_low):
            self.assertFalse(params["suspended"])
        self.assertTrue(critical["suspended"])
        self.assertEqual(self.load_params("fair", True), low)
        # (1) pausesAutomatically 一律關：靜止不誤殺投影
        for params in (nominal, fair, low, serious,
                       serious_low, critical):
            self.assertFalse(params["pauses"])
        # (2) desiredAccuracy 下限 NearestTen、不用 Hundred；
        # 砍精度者查詢門檻同步放寬 30m，精確門檻維持 5m
        # 不放寬，note 明示 label 與精確條件；nominal 無 note
        self.assertEqual(GPS_ENTER_ACCURACY_M, 5.0)
        for params in (nominal, fair):
            self.assertEqual(params["desired"], "best")
            self.assertEqual(params["query_max"], 20.0)
        for params in (low, serious, serious_low, critical):
            self.assertEqual(params["desired"], "nearestTen")
            self.assertEqual(params["query_max"], 30.0)
        self.assertEqual(nominal["note"], "")
        for params in (fair, low, serious, serious_low,
                       critical):
            self.assertIn(params["label"], params["note"])
        for params in (low, serious, serious_low):
            self.assertIn("精確投影需誤差≤5公尺",
                          params["note"])

    def test_swift_caps_and_background_parse(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        for needle in (
                "static let maxResponseBytes = 2_097_152",
                "static let maxElements = 512",
                "static let maxWays = 256",
                "static let maxPointsPerWay = 256",
                "static let maxTotalPoints = 8_192",
                "static let maxCandidateSegments = 512",
                "static let maxRelationMembers = 4_096",
                "static let maxRawPointsPerWay = 1_024",
                "static let maxGeometryPoints = 65_536",
                "data.count <= p.maxResponseBytes",
                "static let maxRelationElements = 128",
                "static let degradedWayOnlyCooldownS = 300.0",
                "mergedElement(\n                    existing, el, elementKey: key,",
                "$0.tier != $1.tier",
                "relationInheritsRestrictions(", 
                "shouldDegradeToWayOnly(", 
                "way(r.roads); out tags qt;",
                "degraded=wayOnly",
                "incompleteNoRoad",
                "candidates.sort { $0.minDistSq < $1.minDistSq }",
                "nonisolated private static func parse(",
                "struct Way: Hashable, Sendable",
                "ways.prefix(Parameters.maxWays)",
                "var edgeBudget = Parameters.maxTotalPoints",
                "appendCandidate(",
                # (5) members 先交集本地 way＋預算、幾何
                # 預算、正規化快取、normalized 變體
                "localWayIds.contains(mid)",
                "members.prefix(memberBudget)",
                "var collectBudget = p.maxRelationMembers",
                "segments.count + innerSegments.count",
                "var wayGeometryBudget = p.maxGeometryPoints * 3 / 4",
                "var areaGeometryBudget = p.maxGeometryPoints / 4",
                "func cachedNormalized(",
                "mergeNormalizedFilterTags(",
                "acceptNormalized(",
                "widthEstimateWithSourceNormalized(",
                "relationIsRoadNormalized(",
                "isFilterOrAccessKey(",
                # (3) 子路徑切分、(4) 依使用者距離排序
                "runs.append(current)",
                "segDistSq(\n                        kept[i - 1], kept[i], to: user)",
                "user: RoadAhead.ENU"):
            self.assertIn(needle, swift)
        # parse 內不再逐筆重跑正規化/merge（只剩快取本體）
        parse_body = swift.split(
            "nonisolated private static func parse(", 1)[1]
        parse_body = parse_body.split(
            "private func recompute(", 1)[0]
        self.assertEqual(
            parse_body.count("RoadAhead.normalizedTags("), 1)
        self.assertNotIn("mergeFilterTags(", parse_body)
        self.assertNotIn("accept(tags:", parse_body)
        # 總點封頂不再 continue 跳近大 way 留遠小 way
        self.assertNotIn(
            "> p.maxTotalPoints { continue }", parse_body)
        # 正規化手寫掃描，不逐 key 編譯 regex
        norm_body = swift.split("private static func normKey", 1)[1]
        norm_body = norm_body.split(
            "static func normalizedTags", 1)[0]
        self.assertNotIn("options: .regularExpression", norm_body)
        # parse 在進 MainActor 前完成（背景佇列），
        # 不是回主執行緒才 parse：Self.parse 出現在其後
        # 第一個 MainActor 套用之前。
        parse_call = swift.index(
            "Self.parse($0, center: center, user: userENU, hot: hot)")
        # 第28項：套用任務降 utility，不與警告 publish
        # 搶 MainActor 優先級；parse 仍在其之前背景完成
        self.assertLess(
            parse_call,
            swift.index(
                "Task(priority: .utility) { @MainActor",
                parse_call))

    def test_swift_thermal_lowpower_shedding(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        for needle in (
                "static func loadParams(",
                "isLowPowerModeEnabled",
                "thermalState",
                "kCLLocationAccuracyNearestTenMeters",
                "suspended: true",
                # 第21項後半：精度/暫停賦值移共用政策
                # SharedLocationPolicy（兩消費者同源，
                # 細節見 ci/test_shared_location.py）
                "SharedLocationPolicy.configure(m, load: load)",
                "SharedLocationPolicy.applyLoad(manager, load: load)",
                "private func refreshLoadParams()",
                "manager.stopUpdatingLocation()",
                "manager.startUpdatingLocation()",
                "guard !load.suspended, !wasSuspended else { return }",
                "裝置過熱，道路層已暫停並縮回 6 公尺",
                # (2) 查詢門檻隨降載放寬、label 進文案/log
                "var queryMaxAccuracyM: Double",
                "queryMaxAccuracyM: load.queryMaxAccuracyM",
                "s.statusText += load.note",
                "load=\\(tok(s.loadLabel))"):
            self.assertIn(needle, swift)
        # GPS 不再恆 Best；desired 下限 NearestTen，
        # 不用 Hundred（查詢/精確門檻永遠過不了）
        self.assertNotIn(
            "m.desiredAccuracy = kCLLocationAccuracyBest", swift)
        self.assertNotIn(
            "kCLLocationAccuracyHundredMeters", swift)
        # (1) pausesAutomatically 一律 false，靜止自動
        # 暫停不誤殺投影（五個降載分支全 false）
        self.assertNotIn("pausesAutomatically: true", swift)
        self.assertEqual(
            swift.count("pausesAutomatically: false"), 5)

    # (3) 鏡像 addCandidate 子路徑切分（keepRadius=60）
    @staticmethod
    def keep_subpaths(raw, keep=60.0):
        def seg_dist_sq(a, b, u=(0.0, 0.0)):
            dx, dy = b[0] - a[0], b[1] - a[1]
            len_sq = dx * dx + dy * dy
            t = (min(max(((u[0] - a[0]) * dx
                          + (u[1] - a[1]) * dy) / len_sq, 0), 1)
                 if len_sq > 0 else 0)
            cx, cy = a[0] + t * dx - u[0], a[1] + t * dy - u[1]
            return cx * cx + cy * cy
        runs, current, pending = [], [], None
        for i, pt in enumerate(raw):
            inside = pt[0] ** 2 + pt[1] ** 2 <= keep ** 2
            if inside:
                if not current and pending is not None:
                    current.append(pending)
                current.append(pt)
                pending = None
            elif current:
                current.append(pt)
                runs.append(current)
                current, pending = [], pt
            else:
                if (i > 0 and pending is not None
                        and seg_dist_sq(pending, pt) <= keep ** 2):
                    runs.append([pending, pt])
                pending = pt
        if current:
            runs.append(current)
        return [r for r in runs if len(r) >= 2]

    def test_keep_radius_subpaths_not_spliced(self):
        # 進出 60m 兩次：出口鄰點 (-70,0) 與再入鄰點
        # (70,0) 若拼接，假段直穿使用者 (0,0)；切子
        # 路徑後任何一段都不連接兩鄰點、不穿原點。
        raw = [(70.0, 0.0), (10.0, 0.0), (-70.0, 0.0),
               (-70.0, 80.0), (70.0, 80.0), (70.0, 0.0),
               (10.0, 0.0)]
        runs = self.keep_subpaths(raw)
        self.assertEqual(runs, [
            [(70.0, 0.0), (10.0, 0.0), (-70.0, 0.0)],
            [(70.0, 0.0), (10.0, 0.0)]])
        for run in runs:
            for a, b in zip(run, run[1:]):
                self.assertNotEqual({a, b},
                                    {(-70.0, 0.0), (70.0, 0.0)})
        # 兩端皆外但段跨越圓盤：自成子路徑保留
        self.assertEqual(
            self.keep_subpaths([(-70.0, 5.0), (70.0, 5.0)]),
            [[(-70.0, 5.0), (70.0, 5.0)]])
        # 全在半徑外且不跨越：不保留
        self.assertEqual(
            self.keep_subpaths([(70.0, 70.0), (80.0, 80.0)]), [])

    # (4) 鏡像總點封頂：依使用者距離排序，近大 way
    # 截窗保留、不跳過改留遠小 way
    @staticmethod
    def cap_by_user(candidates, user, max_total, max_ways=256):
        def seg_dist_sq(a, b):
            dx, dy = b[0] - a[0], b[1] - a[1]
            len_sq = dx * dx + dy * dy
            t = (min(max(((user[0] - a[0]) * dx
                          + (user[1] - a[1]) * dy) / len_sq,
                         0), 1) if len_sq > 0 else 0)
            cx = a[0] + t * dx - user[0]
            cy = a[1] + t * dy - user[1]
            return cx * cx + cy * cy
        ranked = sorted(
            candidates,
            key=lambda c: min(seg_dist_sq(a, b)
                              for a, b in zip(c[1], c[1][1:])))
        out, total = [], 0
        for cid, pts, is_area in ranked:
            if len(out) >= max_ways:
                break
            remaining = max_total - total
            if len(pts) > remaining:
                if remaining < (3 if is_area else 2):
                    break
                if is_area:
                    step = (len(pts) - 1) / (remaining - 1)
                    kept = [pts[round(i * step)]
                            for i in range(remaining)]
                else:
                    nearest = min(
                        range(len(pts)),
                        key=lambda i: (pts[i][0] - user[0]) ** 2
                        + (pts[i][1] - user[1]) ** 2)
                    start = min(max(nearest - remaining // 2, 0),
                                len(pts) - remaining)
                    kept = pts[start:start + remaining]
                out.append((cid, kept))
                break
            total += len(pts)
            out.append((cid, pts))
        return out

    def test_total_cap_keeps_near_large_not_far_small(self):
        # 使用者離查詢中心 20m：近使用者大 way（256 點）
        # 優先於近中心遠使用者小 way；預算只剩 10 點時
        # 大 way 截窗 10 點保留，遠小 way 不進。
        near_large = (1, [(20.0 + i * 0.01, 1.0)
                          for i in range(256)], False)
        far_small = (2, [(0.0, 0.0), (1.0, 0.0)], False)
        out = self.cap_by_user([far_small, near_large],
                               user=(20.0, 0.0), max_total=10)
        self.assertEqual([cid for cid, _ in out], [1])
        self.assertEqual(len(out[0][1]), 10)
        # 截窗含離使用者最近點周圍連續段
        self.assertIn((20.0, 1.0), out[0][1])

    # (5) 鏡像父 relation 先交集本地 way＋members 預算：
    # 非本地 ref 不 merge，掃描量受預算封頂
    @staticmethod
    def parent_merged_refs(member_refs, local_ids, budget):
        merged = []
        for ref in member_refs[:budget]:
            if ref and ref in local_ids:
                merged.append(ref)
        return merged

    def test_parent_merge_intersects_local_ways(self):
        refs = list(range(1, 100_001))
        merged = self.parent_merged_refs(
            refs, local_ids={2, 5, 99999}, budget=4096)
        self.assertEqual(merged, [2, 5])

    # (5) 鏡像 Swift 手寫正規化，與舊 regex 版等價
    @staticmethod
    def norm_key_manual(k):
        t = str(k).strip().lower().replace("：", ":")
        spaced, i = [], 0
        while i < len(t):
            ch = t[i]
            if ch.isspace():
                j = i
                while j < len(t) and t[j].isspace():
                    j += 1
                if j < len(t) and t[j] == ":":
                    i = j
                else:
                    spaced.append(ch)
                    i += 1
            elif ch == ":":
                spaced.append(ch)
                i += 1
                while i < len(t) and t[i].isspace():
                    i += 1
            else:
                spaced.append(ch)
                i += 1
        out = []
        for ch in spaced:
            if ch.isspace() or ch in "-_":
                if not out or out[-1] != "_":
                    out.append("_")
            else:
                out.append(ch)
        return "".join(out).strip("_:")

    @staticmethod
    def norm_enum_manual(v):
        out = []
        for ch in str(v).strip().lower():
            if ch.isspace() or ch in "-_":
                if not out or out[-1] != "_":
                    out.append("_")
            else:
                out.append(ch)
        return "".join(out).strip("_")

    def test_manual_normalization_matches_regex(self):
        for k in ("Highway", " area : highway ", "AREA：HIGHWAY",
                  "motor-vehicle", "access : conditional",
                  "_layer_", "a - b", "a_-b", "::x::",
                  "lanes:forward", "  ", "oneway"):
            with self.subTest(k=k):
                self.assertEqual(self.norm_key_manual(k),
                                 _norm_key(k))
        for v in ("Living Street", "living-street", "-yes-",
                  "parking_aisle", "  TRUE ", "a - b", ""):
            with self.subTest(v=v):
                self.assertEqual(self.norm_enum_manual(v),
                                 _norm_enum(v))

    def test_swift_recompute_throttle(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        for needle in (
                "private func recompute(force: Bool = false)",
                "elapsed < effectiveInterval",
                "trailingRecompute",
                "private func recomputeNow()",
                "self.recompute(force: true)"):
            self.assertIn(needle, swift)


class RangeCrossValidationItem24(unittest.TestCase):
    """第24項前半：bev.rangeM × roadAhead.displayRangeM
    交叉驗證。舊法兩欄各驗各的（rangeM 只驗 1–20、
    displayRangeM 只驗 6/10），不一致照單全收比例尺與
    膠囊矛盾；道路層畸形降級拿掉後 rangeM=10 殘留縮放
    無標籤；rangeM 超界整包 stale 蓋掉警告。修法：
    一致（6/6、10/10）保留，任一畸形/不一致只降道路層
    並縮回 6（宣稱 10m 者整層拿掉、本就 6m 者保留降級
    膠囊），整包與警告/障礙照常；
    bev 核心欄位畸形仍整包打回。node 抽 validatePayload
    實跑（比照 sanitize JS 行為測試）。"""

    def test_validate_payload_range_cross(self):
        import json, shutil, subprocess
        node = shutil.which("node")
        if not node:
            # REQUIRE_NODE=1（CI/discovery）缺 node 是 fail，
            # 不得 skip 假綠；本地無旗標才 skip。
            import os
            if os.environ.get("REQUIRE_NODE") == "1":
                self.fail("REQUIRE_NODE=1 but node not in PATH")
            self.skipTest("node unavailable")
        root = pathlib.Path(__file__).resolve().parent.parent
        bridge = (root / "WebUI/bridge.js").read_text()

        def extract(name):
            start = bridge.index("function " + name)
            depth, end = 0, start
            for i in range(bridge.index("{", start),
                           len(bridge)):
                if bridge[i] == "{":
                    depth += 1
                elif bridge[i] == "}":
                    depth -= 1
                    if depth == 0:
                        end = i + 1
                        break
            return bridge[start:end]

        # validatePayload 依賴第24項後半的語意驗證
        # （sanitizeRoadAhead/degradedRoadAhead＋白名單
        # 常數），一併抽出實跑合併後行為。I1 語意混合式
        # 驗證後 sanitizeRoadAhead 另依賴
        # roadIncompleteSuffix/roadTextDistanceM/
        # roadSegmentMinDistM（文案後綴/文案距離/段幾何
        # 粗驗），validatePayload 另呼叫
        # sanitizeDegradedReasons（其依賴 isStr/isNum/
        # isBool 已在清單）與 degradedReasonItems，
        # 漏抽會 ReferenceError——與
        # test_bridge_contract harness 同清單。
        consts = "".join(re.findall(
            r"var ROAD_\w+ = \[.*?\];", bridge, re.S))
        # harness 常數抽 bridge.js var 宣告原文注入，
        # 不手刻假常數（BEV_RANGE 改值時 harness 須跟著
        # 變，抽不到即紅不假綠）。
        bev_decl = re.search(
            r"var BEV_RANGE = [0-9.]+;", bridge)
        self.assertIsNotNone(
            bev_decl, "bridge.js var BEV_RANGE 宣告抽不到")
        script = (
            "var lastSeq=0; " + bev_decl.group(0) + consts
            + "".join(extract(n) for n in (
                "clamp", "isNum", "isBool", "isStr",
                "sanitizeRoadSegments", "degradedRoadAhead",
                "roadIncompleteSuffix", "roadTextDistanceM",
                "roadSegmentMinDistM",
                "degradedReasonItems",
                "sanitizeDegradedReasons",
                "sanitizeRoadAhead", "validatePayload"))
            + """
var seq=0;
function payload(rangeM, disp, extra){
  var p={v:1,seq:++seq,tsMs:0,stateAgeMs:0,level:'danger',
    levelRaw:4,bannerText:'前方有障礙',nearestArrow:'',
    nearestTitle:'柱子',nearestDistance:'',nearestSub:'',
    settingsOpen:false,gateReady:true,isRunning:true,
    cameraReady:true,tiltValid:true,detectorReady:true,
    depthReady:true,muted:false,gyroReady:true,
    soundReady:true,vibrationReady:true,tiltDeg:70,
    rollDeg:0,blindZoneM:0.5,hfovDeg:50,fps:30,
    muteRemaining:0,
    bev:{rangeM:rangeM,corridorHalfM:0.3,hfovDeg:50,
         blindZoneM:0.5,gateReady:true},
    settings:{phoneHeightM:1.2,longEdgeFovDeg:60,
      depthScale:1,walkSpeed:1.4,soundOn:true,
      vibrationOn:true,depthOn:true,previewOn:true},
    obstacles:[{id:'o1',label:'柱子',superClass:'static',
      distText:'',distRangeText:'',ttcText:'',srcText:'',
      color:'#ff4545',dist:2,lat:0,bearing:0,widthM:0.5,
      heightM:null,level:'danger',levelRaw:4,
      inCorridor:true,tooClose:false,depthUnknown:false}],
    roadAhead:{status:'ok',displayRangeM:disp,
      statusText:'前方車路',nearestRoadM:8,onRoad:false,
      sideRoad:false,
      segments:[[[-2,7],[2,7],[2,9],[-2,9]]]}};
  if(extra)extra(p);
  return p;
}
function run(p){
  lastSeq=0;
  var ok=validatePayload(p);
  return [ok, p.roadAhead==null?null:'kept',
          p.bev?p.bev.rangeM:null, p.level,
          p.obstacles.length];
}
var out={};
out.ok1010=run(payload(10,10));
out.ok66=run(payload(6,6));
out.bev6disp10=run(payload(6,10));
out.bev10disp6=run(payload(10,6));
out.rangeStr=run(payload('10',10));
out.range7=run(payload(7,10));
out.range100=run(payload(100,10));
out.rangeMissing=run(payload(10,10,
  function(p){delete p.bev.rangeM;}));
out.rangeBadDisp6=run(payload('x',6));
out.disp7bev10=run(payload(10,7));
out.segBadBev10=run(payload(10,10,
  function(p){p.roadAhead.segments='x';}));
out.noRoadBev10=run(payload(10,10,
  function(p){delete p.roadAhead;}));
out.noRoadBev6=run(payload(6,10,
  function(p){delete p.roadAhead;}));
var dbl=payload(6,10); lastSeq=0;
out.double=[validatePayload(dbl),validatePayload(dbl),
            dbl.roadAhead&&dbl.roadAhead.status,
            dbl.bev.rangeM];
out.bevMissing=run(payload(10,10,
  function(p){delete p.bev;}));
out.corridorBad=run(payload(99,10,
  function(p){p.bev.corridorHalfM=99;}));
console.log(JSON.stringify(out));
""")
        proc = subprocess.run([node, "-e", script],
                              capture_output=True, text=True,
                              timeout=10)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        out = json.loads(proc.stdout)
        # 一致保留；不一致/畸形只降道路層縮回 6、不殺包，
        # danger 與障礙原樣
        self.assertEqual(out["ok1010"],
                         [True, "kept", 10, "danger", 1])
        self.assertEqual(out["ok66"],
                         [True, "kept", 6, "danger", 1])
        # 不一致/畸形一律只降道路層縮回 6：降級 waiting
        # 膠囊保留揭露（不無聲消失）、rangeM 不殘留 10；
        # 舊殼無道路層且 bev=6 才維持無層
        for key in ("bev6disp10", "bev10disp6", "rangeStr",
                    "range7", "range100", "rangeMissing",
                    "rangeBadDisp6", "disp7bev10",
                    "segBadBev10", "noRoadBev10"):
            self.assertEqual(out[key],
                             [True, "kept", 6, "danger", 1], key)
        self.assertEqual(out["noRoadBev6"],
                         [True, None, 6, "danger", 1])
        # 雙重驗證冪等（render＋processRender）
        self.assertEqual(out["double"],
                         [True, True, "waiting", 6])
        # bev 核心畸形仍整包打回，不因 range 降級放寬
        self.assertEqual(out["bevMissing"][0], False)
        self.assertEqual(out["corridorBad"][0], False)


class OverpassFixtureAreaRecompute(unittest.TestCase):
    """第27項前半：area/recompute/Overpass 真形狀 fixture。

    ci/fixtures/overpass_area_recompute.json 為合成的
    Overpass `out geom` 回應形狀（osm3s/elements/tags/
    members/geometry lat-lon，非真實地點資料）：multipolygon
    area:highway=residential（outer e[-10,10] n[5,9]、
    inner 交通島 e[-2,2] n[6,8]）＋同路中心線 width=13
    雙表示＋成員 way 重複輸出＋way 重複 body 版＋
    pedestrian/motorcycle=no/motorway 近路排除＋東側
    service 巷。loader 鏡像 Swift parse：lat/lon->ENU
    （111320*cosLat/110540）、select_elements 去重、
    relation_road_rings 拼環扣洞、成員 consumed、
    accept/width_estimate_with_source。recompute 鏡像
    recomputeNow：同一快取幾何只換 user ENU/heading
    重投影、trigger/angle state 跨輪保留，不重查/重parse。
    """

    CENTER = (25.0, 121.5)  # fixture 查詢中心 lat/lon

    def _load(self, data=None):
        import json
        if data is None:
            path = (pathlib.Path(__file__).resolve().parent
                    / "fixtures"
                    / "overpass_area_recompute.json")
            data = json.loads(path.read_text())
        # Swift parse guard：remark（maxsize/逾時）整筆不可用
        if data.get("remark") is not None:
            return None
        clat, clon = self.CENTER
        cos_lat = math.cos(math.radians(clat))

        def enu(geom):
            return [((pt["lon"] - clon) * 111320 * cos_lat,
                     (pt["lat"] - clat) * 110540)
                    for pt in geom or []]

        elements = []
        for el in data["elements"]:
            el = dict(el)
            if el.get("geometry") is not None:
                el["geometry"] = enu(el["geometry"])
            if el.get("members") is not None:
                el["members"] = [
                    {**m, "geometry": enu(m.get("geometry"))}
                    for m in el["members"]]
            elements.append(el)
        way_els, relations, incomplete, tags_by_id = \
            select_elements(elements)
        ways, consumed = [], set()
        for rel in relations:
            members = [(m.get("role", ""),
                        resolve_member_tags(m, tags_by_id),
                        m.get("geometry") or [])
                       for m in rel.get("members") or []]
            rings = relation_road_rings(
                rel.get("tags") or {}, members)
            if rings:
                consumed.update(
                    m.get("ref") for m in rel.get("members")
                    or [])
            highway = (_tokens(normalize_tags(
                rel.get("tags") or {}).get("area:highway"))
                or [""])[0]
            for outer, holes in rings:
                ways.append((outer, 0, True, "area",
                             highway, holes))
        for el in way_els:
            if el.get("id") in consumed:
                continue
            tags = el.get("tags") or {}
            if not accept(tags):
                continue
            width, source = width_estimate_with_source(tags)
            ntags = normalize_tags(tags)
            highway = (_tokens(ntags.get("highway"))
                       or _tokens(ntags.get("area:highway"))
                       or [""])[0]
            is_area = "area:highway" in ntags
            ways.append((el["geometry"], width, is_area,
                         "area" if is_area else source,
                         highway))
        return {"ways": ways, "incomplete": incomplete,
                "osm_base": (data.get("osm3s") or {}).get(
                    "timestamp_osm_base")}

    def _recompute(self, cache, user, heading, state):
        # 同快取重投影：幾何平移到 user 相對座標後 evaluate
        shifted = []
        for way in cache["ways"]:
            enu = [(e - user[0], n - user[1])
                   for e, n in way[0]]
            if len(way) > 5:
                holes = [[(e - user[0], n - user[1])
                          for e, n in hole]
                         for hole in way[5]]
                shifted.append((enu,) + way[1:5] + (holes,))
            else:
                shifted.append((enu,) + way[1:])
        return evaluate_detail(
            shifted, heading=heading,
            angle_state=state.setdefault("angle", {}),
            trigger_state=state.setdefault("trigger", {}))

    def test_fixture_parse_area_exclusions_dedup(self):
        cache = self._load()
        self.assertFalse(cache["incomplete"])
        # area 環 + 同路中心線 + service 巷；成員 way 不重複、
        # pedestrian/motorcycle=no/motorway 全排除、
        # 重複 body 版不吃掉幾何版
        self.assertEqual(len(cache["ways"]), 3)
        self.assertEqual(
            sum(1 for w in cache["ways"] if w[2]), 1)
        area = next(w for w in cache["ways"] if w[2])
        self.assertEqual(len(area[5]), 1)  # inner 洞保留
        # osm3s 時間戳新鮮度：fixture 時刻 fresh、+25h stale
        base = datetime.fromisoformat(
            cache["osm_base"].replace("Z", "+00:00"))
        self.assertEqual(data_freshness(base, base), "fresh")
        from datetime import timedelta
        self.assertEqual(
            data_freshness(base, base + timedelta(hours=25)),
            "stale")
        # remark 回應整筆拒絕（不拿半截幾何判 noRoad）
        self.assertIsNone(self._load(
            {"remark": "runtime error: Query timed out",
             "elements": []}))

    def test_fixture_recompute_same_cache(self):
        cache = self._load()
        state = {}
        # 北向原點：area 近緣 5m 勝中心線推估（雙表示只採
        # area）、排除路 1-3m 不藏；洞在顯示內不畫段
        r = self._recompute(cache, (0, 0), 0, state)
        self.assertAlmostEqual(r["nearest"], 5.0, delta=0.03)
        self.assertEqual(
            r["nearest_info"]["width_source"], "area")
        self.assertFalse(r["on_road"])
        self.assertEqual(r["segs"], [])
        # 移動重算（不重查）：北移 4m 近緣剩 1m
        r = self._recompute(cache, (0, 4), 0, state)
        self.assertAlmostEqual(r["nearest"], 1.0, delta=0.03)
        self.assertFalse(r["on_road"])
        # 站交通島（inner 洞）上：不宣稱 on_road，
        # 入路取島北緣外路面 1m
        r = self._recompute(cache, (0, 7), 0, state)
        self.assertFalse(r["on_road"])
        self.assertAlmostEqual(r["nearest"], 1.0, delta=0.03)
        # 深入 area 南帶 0.5m（>0.3 進門檻）：on_road
        r = self._recompute(cache, (0, 5.5), 0, state)
        self.assertTrue(r["on_road"])
        self.assertEqual(r["nearest"], 0.0)
        # 只轉向重算：東向 service 巷 e=8、寬 5.6，
        # 近緣 5.2m；area 在左側不進中心線判定
        r = self._recompute(cache, (0, 0), 90, {})
        self.assertAlmostEqual(r["nearest"], 5.2, delta=0.03)
        self.assertEqual(
            r["nearest_info"]["width_source"], "default")
        self.assertFalse(r["on_road"])



class MapDiagnosticsItem29(unittest.TestCase):
    """第29項：結構化 map log 欄位＋export 摘要契約。

    Swift 無法在此環境執行，以原始碼契約斷言欄位齊全、
    固定格式順序、query 拆欄與 consumer drop 接線，
    防後續改版把診斷欄位吞回去。
    """

    @classmethod
    def setUpClass(cls):
        root = pathlib.Path(__file__).resolve().parent.parent
        cls.road = (root / "Sources/RoadAhead.swift").read_text()
        cls.engine = (root / "Sources/WarningEngine.swift").read_text()
        cls.bridge = (root / "Sources/WebBridge.swift").read_text()
        cls.diag = (root / "Sources/WebDiagnostics.swift").read_text()

    def test_state_diag_fields(self):
        for needle in (
                "var rawNearestRoadM: Double?",
                "var precise: Bool",
                "var suppressionReason: String",
                "var cacheAgeS: Int?",
                "var cacheWays: Int",
                "var cacheIncomplete: Bool",
                "var headingSource: String",
                "var queryPhase: String",
                "var queryHost: String",
                "var queryDetail: String",
                "var loadLabel: String",
                "var triggerDiag: String"):
            self.assertIn(needle, self.road)
        # 舊混雜欄位不得復活（註解提及除外）
        self.assertNotIn("var queryStatus", self.road)
        self.assertNotIn("s.queryStatus", self.road)
        self.assertNotIn("queryStatus =", self.road)

    def test_map_log_fixed_format_order(self):
        start = self.road.index("static func mapLogLine")
        end = self.road.index("static func mapLogGateKey")
        body = self.road[start:end]
        fields = ["map v=1", "status=", "onRoad=", "sideRoad=",
                  "precise=", "suppress=", "nearestM=",
                  "rawNearestM=", "accM=", "headingDeg=",
                  "headingAccDeg=", "headingSrc=", "widthSrc=",
                  "widthM=", "cacheAgeS=", "cacheWays=",
                  "cacheIncomplete=", "queryPhase=", "queryHost=",
                  "queryDetail=", "load=", "wait=", "retryIn=",
                  "rangeM=", "segs=", "trig="]
        positions = [body.index(f) for f in fields]
        self.assertEqual(positions, sorted(positions))

    def test_gate_key_buckets(self):
        start = self.road.index("static func mapLogGateKey")
        body = self.road[start:start + 2000]
        self.assertIn("bucket(s.rawNearestRoadM)", body)
        self.assertIn("(s.cacheAgeS ?? -1) / 10", body)
        self.assertIn('hasPrefix("retryIn=")', body)
        self.assertIn("s.suppressionReason", body)
        self.assertIn("s.headingSource", body)

    def test_suppression_and_heading_source_wiring(self):
        for token in ('"imprecise"', '"roadLatch"',
                      '"holdAbsent"', '"sideOnly"',
                      '"incomplete"', '"cacheExpired"',
                      '"spatialExpired"', '"locExpired"',
                      '"noLocation"'):
            self.assertIn(token, self.road)
        self.assertIn("s.rawNearestRoadM = nearest", self.road)
        self.assertIn("HeadingSource.course.rawValue", self.road)
        self.assertIn("compassMagnetic.rawValue", self.road)
        self.assertIn("compassTrue.rawValue", self.road)

    def test_trigger_miss_diag(self):
        for needle in ("missAngle", "missShallow",
                       "missCovered", "missArea", "missCenter",
                       "var triggerDiag: String",
                       "s.triggerDiag = evaluation.triggerDiag"):
            self.assertIn(needle, self.road)

    def test_query_split_phases(self):
        for phase in ('phase: "idle"', 'phase: "querying"',
                      'phase: "ok"', 'phase: "offline"',
                      'phase: "circuitOpen"',
                      'phase: "endpointBlocked"',
                      'phase: "locationError"',
                      'phase: "degradedWayOnly"'):
            self.assertIn(phase, self.road)
        self.assertIn("s.loadLabel = load.label", self.road)

    def test_consumer_drops_logged(self):
        for needle in ('consumer: "mailbox"',
                       'consumer: "watermarkLocation"',
                       'consumer: "watermarkHeading"',
                       'consumer: "recompute"',
                       'consumer: "publish"',
                       '"flushStale"', '"pendingOverwritten"',
                       '"coalescedLocation"',
                       '"cleared\\(kind)"'):
            self.assertIn(needle, self.road)
        self.assertIn('consumer: "dto"', self.bridge)
        self.assertIn('consumer: "dtoSegments"', self.bridge)
        self.assertIn('"degenerate"', self.bridge)
        self.assertIn('"truncated24"', self.bridge)
        self.assertIn('consumer: "pip"', self.engine)
        self.assertIn("noteMapConsumerOK", self.bridge)
        self.assertIn("noteMapConsumerOK", self.engine)

    def test_export_road_summary(self):
        for needle in ("func setRoadSummary",
                       "func noteMapDrop",
                       "func noteMapConsumerOK",
                       "前方車路摘要:",
                       "map consumer drops:",
                       "var roadSummary: String?",
                       "var mapDropCounts: [String: Int]?"):
            self.assertIn(needle, self.diag)
        self.assertIn("setRoadSummary(mapLine)", self.engine)
        self.assertIn("RoadAhead.mapLogLine(s)", self.engine)
        self.assertIn("RoadAhead.mapLogGateKey(s)", self.engine)



class WarningIsolationItem28(unittest.TestCase):
    """第28項 display-only 間接通道隔離契約：
    (1) 授權彈窗：單一 AuthorizationCoordinator
        持有 pending/awaiting，偵測中開啟車路/自動
        步速、啟動偵測只登記 pending 不跳框，停止
        尾段＋回前景共用 idleRedeem 一次一框，冷
        啟動不跳框，不暫停偵測。
    (2) MainActor 卡頓：evaluateDetailed 在 utility
        背景 queue 執行（單一在途＋最新 pending 合併、
        epoch/generation/錨點複核），road 的 MainActor
        任務全 utility、警告 publish userInitiated，
        road onState 不觸發 settings snapshot 重建。
    (3) green/rangeM：green 前提與可見地面驗證固定
        6m 偵測封頂，完全不讀 road 的 bev.rangeM；
        同一多邊形在 rangeM 6/10/畸形下 green 結果
        不變，延伸 >6m 的多邊形在 rangeM=10 也不
        得通過（舊法會通過）。JS 以 node 抽函式實跑，
        Swift 以靜態契約鎖接線。"""

    @staticmethod
    def _extract_js(bridge, name):
        start = bridge.index("function " + name)
        depth, end = 0, start
        for i in range(bridge.index("{", start), len(bridge)):
            if bridge[i] == "{":
                depth += 1
            elif bridge[i] == "}":
                depth -= 1
                if depth == 0:
                    end = i + 1
                    break
        return bridge[start:end]

    def test_green_independent_of_road_range(self):
        import json, shutil, subprocess
        node = shutil.which("node")
        if not node:
            # REQUIRE_NODE=1（CI/discovery）缺 node 是 fail，
            # 不得 skip 假綠；本地無旗標才 skip。
            import os
            if os.environ.get("REQUIRE_NODE") == "1":
                self.fail("REQUIRE_NODE=1 but node not in PATH")
            self.skipTest("node unavailable")
        root = pathlib.Path(__file__).resolve().parent.parent
        bridge = (root / "WebUI/bridge.js").read_text()
        # greenPrerequisites 另查 degradedReasonItems
        # （結構化降級非空不給綠；其依賴 isNum 已在
        # 清單），漏抽會 ReferenceError。
        funcs = ("isNum", "corridorHalfOf", "depthAgeLiveMs",
                 "depthFreshEffective", "depthBackendName",
                 "depthBackendKind", "calibrationOk",
                 "degradedReasonItems",
                 "nativeVisiblePolygon", "greenPrerequisites")
        # 同上：DETECT_CAP_M/CORRIDOR_HALF 抽 bridge.js
        # var 宣告原文，抽不到即紅（手刻假常數會讓封頂/
        # 走廊改值時 harness 仍測舊值假綠）。
        import re as _re
        decls = []
        for name in ("DETECT_CAP_M", "CORRIDOR_HALF"):
            m = _re.search(
                r"var " + name + r" = [0-9.]+;", bridge)
            self.assertIsNotNone(
                m, f"bridge.js var {name} 宣告抽不到")
            decls.append(m.group(0))
        script = (
            " ".join(decls)
            + "var depthAnchorSeq=7, depthAgeAtReceiptMs=0,"
            " depthReceivedMono=0;"
            "function monoNow(){return 0;}"
            + "".join(self._extract_js(bridge, n)
                      for n in funcs)
            + """
function poly(maxD){
  var left=[], right=[];
  for(var d=0.4; d<=maxD+0.001; d+=0.2){
    var dist=Math.round(d*10)/10;
    var half=0.57+0.2*dist;
    left.push([-half,dist]); right.push([half,dist]);
  }
  return left.concat(right.reverse());
}
function payload(rangeM, maxD){
  return {level:'clear',gateReady:true,isRunning:true,
    modeLabel:'偵測中',gen:1,seq:7,detectorReady:true,
    cameraReady:true,gyroReady:true,fps:30,
    blindZoneM:0.5,tiltDeg:70,tiltValid:true,rollDeg:0,
    hfovDeg:50,depthReady:true,depthFresh:true,
    depthAgeMs:0,geometryCalibrated:true,
    depthScaleCalibrated:true,
    depthBackend:'YOLO26n-depth',soundReady:true,
    vibrationReady:true,muted:false,muteRemaining:0,
    wakeLockHeld:true,warnTargetId:null,obstacles:[],
    settings:{phoneHeightM:1.2,depthOn:true,
      soundOn:true,vibrationOn:true},
    bev:{rangeM:rangeM,corridorHalfM:0.3,
      visiblePolygon:poly(maxD)},
    roadAhead:{status:'ok',displayRangeM:rangeM,
      segments:[]}};
}
var out={};
out.range6=greenPrerequisites(payload(6,6));
out.range10=greenPrerequisites(payload(10,6));
out.range100=greenPrerequisites(payload(100,6));
out.rangeStr=greenPrerequisites(payload('10',6));
var noRange=payload(6,6); delete noRange.bev.rangeM;
out.rangeMissing=greenPrerequisites(noRange);
var noRoad=payload(10,6); delete noRoad.roadAhead;
out.noRoad=greenPrerequisites(noRoad);
// 多邊形延伸到 8m：rangeM=10 舊法驗證通過給綠，
// 固定封頂後兩種 range 都不得通過
out.extended6=greenPrerequisites(payload(6,8));
out.extended10=greenPrerequisites(payload(10,8));
out.nativeVisArity=nativeVisiblePolygon.length;
console.log(JSON.stringify(out));
""")
        proc = subprocess.run([node, "-e", script],
                              capture_output=True, text=True,
                              timeout=10)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        out = json.loads(proc.stdout)
        for key in ("range6", "range10", "range100",
                    "rangeStr", "rangeMissing", "noRoad"):
            self.assertTrue(out[key], key)
        self.assertFalse(out["extended6"])
        self.assertFalse(out["extended10"])
        self.assertEqual(out["nativeVisArity"], 1)
        # 靜態：green 與可見地面驗證不讀 rangeM
        # （剝除註解後檢查程式碼本身）
        import re
        strip = lambda code: re.sub(
            r"/\*.*?\*/", "", code, flags=re.S)
        green = strip(self._extract_js(
            bridge, "greenPrerequisites"))
        self.assertNotIn("rangeM", green)
        vis = strip(self._extract_js(
            bridge, "nativeVisiblePolygon"))
        self.assertIn("DETECT_CAP_M + 0.01", vis)
        self.assertNotIn("rangeM", vis)

    def test_swift_authorization_timing(self):
        # I4/Q7 後時機真相在 AuthorizationPlan.decide
        # 純函式＋AuthorizationCoordinator 執行，
        # Engine 只送 trigger、消費者不自行 request。
        # 以下綁條件形狀與呼叫關係：偵測中/背景只
        # 登記 pending、redeem 點、single-flight
        # 一次一框、awaiting 逾時退 pending、冷啟動
        # 不跳框、request 實際發出才清 pending。
        # 不是舊錨點 roadAuthorizationPending/
        # requestAuthorizationIfNeeded 換名。
        root = pathlib.Path(__file__).resolve().parent.parent
        engine = (root / "Sources/WarningEngine.swift") \
            .read_text()
        road = (root / "Sources/RoadAhead.swift").read_text()
        shared = (root / "Sources/SharedLocation.swift") \
            .read_text()
        content = (root / "App/ContentView.swift").read_text()
        speed = (root / "Sources/SpeedFusion.swift") \
            .read_text()
        self.assertNotIn("roadAuthorizationPending", engine)
        self.assertNotIn("requestAuthorizationIfNeeded",
                         engine + road + content)
        # --- plan 形狀完整錨定（Q7 簽名） ---
        # Trigger 七案、Context/Decision 欄位與預設、
        # 寬限/沉降常數、decide 參數形狀逐項鎖死，
        # 形狀漂移不得靠鏡像測試默默跟隨。
        plan = shared.split(
            "enum AuthorizationPlan {", 1)[1].split(
                "static func neededKinds(", 1)[0]
        trigger_cases = (
            "case coldLaunch", "case consumerEnabled",
            "case detectionStarted", "case idleRedeem",
            "case explicitMotionRequest",
            "case explicitLocationRequest",
            "case stateChanged")
        for prev, nxt in zip(trigger_cases,
                             trigger_cases[1:]):
            self.assertLess(plan.index(prev),
                            plan.index(nxt))
        self.assertIn(
            "static let awaitingGraceAfterActiveS: "
            "TimeInterval = 15", plan)
        self.assertIn(
            "static let redeemSettleS: TimeInterval = 0.8",
            plan)
        context_shape = plan.split(
            "struct Context:", 1)[1].split(
                "struct Decision:", 1)[0]
        for needle in (
                "var isDetecting: Bool",
                "var appActive: Bool",
                "var roadEnabled: Bool",
                "var autoSpeedEnabled: Bool",
                "var locationIssue: "
                "RoadAhead.AuthorizationIssue?",
                "var motionState: MotionAuthorizationState",
                "var motionIssue: String?",
                "var locationServicesEnabled: Bool = true",
                "var motionProbeFailed: Bool = false"):
            with self.subTest(needle=needle):
                self.assertIn(needle, context_shape)
        decision_shape = plan.split(
            "struct Decision:", 1)[1].split(
                "static func decide(", 1)[0]
        decision_fields = (
            "var pendingAfter: Set<AuthorizationKind>",
            "var awaitingAfter: Set<AuthorizationKind>",
            "var requestNow: AuthorizationKind?",
            "var guidanceText: String?",
            "var needsSettings: Bool",
            "var needsMotionRequest: Bool",
            "var needsLocationRequest: Bool = false",
            "var voiceOverText: String?",
            "var expiredAwaiting: "
            "Set<AuthorizationKind> = []")
        for prev, nxt in zip(decision_fields,
                             decision_fields[1:]):
            self.assertLess(decision_shape.index(prev),
                            decision_shape.index(nxt))
        # --- decide 純函式分流 ---
        decide = shared.split(
            "static func decide(", 1)[1].split(
                "static func neededKinds(", 1)[0]
        for needle in (
                "trigger: Trigger, context: Context,",
                "pending: Set<AuthorizationKind>,",
                "awaiting: Set<AuthorizationKind>,",
                "awaitingIssuedContinuous:\n"
                "            [AuthorizationKind: "
                "TimeInterval] = [:],",
                "nowContinuous: TimeInterval = 0,",
                "appBecameActiveContinuous: "
                "TimeInterval? = nil)",
                "-> Decision {"):
            with self.subTest(needle=needle):
                self.assertIn(needle, decide)
        # 入口先以 needed 修剪 pending/awaiting：授權
        # 已決定/兩開關皆關的殘留不留待 redeem。
        self.assertIn("pending.intersection(needed)",
                      decide)
        self.assertIn("awaiting.intersection(needed)",
                      decide)
        # awaiting 逾時退 pending（switch 之前判定，
        # 同輪 redeem 可再兌現）：僅 appActive 且有
        # becameActive 起點，起算取 issued/becameActive
        # 較晚者，超過寬限才退；inactive（框還開著）
        # 不逾時。退回順序 subtract→formUnion 鎖死。
        expiry = decide.split(
            "var expiredAwaiting", 1)[1].split(
                "var requestNow", 1)[0]
        self.assertIn(
            "if context.appActive, let becameActive =",
            expiry)
        self.assertIn(
            "let issued = "
            "awaitingIssuedContinuous[kind]\n"
            "                    ?? becameActive",
            expiry)
        self.assertIn(
            "nowContinuous - max(issued, becameActive)",
            expiry)
        self.assertIn("> awaitingGraceAfterActiveS", expiry)
        self.assertIn("expiredAwaiting.insert(kind)", expiry)
        self.assertLess(
            expiry.index(
                "awaitingAfter.subtract(expiredAwaiting)"),
            expiry.index(
                "pendingAfter.formUnion(expiredAwaiting)"))
        self.assertLess(
            decide.index(
                "pendingAfter.formUnion(expiredAwaiting)"),
            decide.index(
                "let singleFlightBlocked = "
                "!awaitingAfter.isEmpty"))
        self.assertLess(
            decide.index("let singleFlightBlocked"),
            decide.index("switch trigger {"))
        # 冷啟動 persisted-on：清 pending、不請求、
        # 不清 awaiting，didBecomeActive redeem 無從
        # 在 launch 跳框；guidance 按鈕引導（見
        # guidance 測試）。
        cold = decide.split("case .coldLaunch:", 1)[1] \
            .split("case .consumerEnabled:", 1)[0]
        self.assertIn("pendingAfter = []", cold)
        self.assertNotIn("requestNow =", cold)
        self.assertNotIn("awaitingAfter", cold)
        self.assertNotIn("singleFlightBlocked", cold)
        # 開關關→開：偵測中/非前景/single-flight
        # （awaiting 未決）只登記 needed 扣除
        # awaiting 者不跳框；閒置前景明確手勢才
        # 請求一項，其餘 needed 留 pending 並移除
        # 已請求項（一次一框）。
        consumer = decide.split(
            "case .consumerEnabled:", 1)[1].split(
                "case .detectionStarted:", 1)[0]
        self.assertLess(
            consumer.index(
                "if context.isDetecting "
                "|| !context.appActive\n"
                "                || singleFlightBlocked {"),
            consumer.index(
                "pendingAfter.formUnion(\n"
                "                    needed.subtracting"
                "(awaitingAfter))"))
        self.assertLess(
            consumer.index("needed.subtracting(awaitingAfter)"),
            consumer.index(
                "} else if let kind = "
                "firstNeeded(needed) {"))
        self.assertLess(
            consumer.index("requestNow = kind"),
            consumer.index(
                "needed.subtracting([kind])"))
        self.assertLess(
            consumer.index("needed.subtracting([kind])"),
            consumer.index("pendingAfter.remove(kind)"))
        # 偵測啟動一律 defer：只登記、永不請求（不看
        # isDetecting 當下值，start 內 isRunning 尚未
        # 立起也不得跳框暫停偵測）。
        detection = decide.split(
            "case .detectionStarted:", 1)[1].split(
                "case .idleRedeem:", 1)[0]
        self.assertIn("pendingAfter.formUnion(needed)",
                      detection)
        self.assertNotIn("requestNow", detection)
        self.assertNotIn("singleFlightBlocked", detection)
        # redeem：未偵測＋前景＋無 awaiting 未決才
        # 兌現一項並自 pending 移除；偵測中/背景/
        # single-flight 保留。probe 失敗的 motion
        # 自 redeemable 扣除不自動重試，location
        # 照常兌現（redeemable 形狀鎖死）。
        redeem = decide.split("case .idleRedeem:", 1)[1] \
            .split("case .explicitMotionRequest:", 1)[0]
        self.assertIn(
            "let redeemable = context.motionProbeFailed\n"
            "                ? pendingAfter.subtracting"
            "([.motion])\n"
            "                : pendingAfter",
            redeem)
        self.assertIn(
            "if !context.isDetecting, context.appActive,\n"
            "               !singleFlightBlocked,\n"
            "               let kind = "
            "firstNeeded(redeemable) {",
            redeem)
        self.assertLess(
            redeem.index("requestNow = kind"),
            redeem.index("pendingAfter.remove(kind)"))
        # 「授權步態」明確按鈕：motion 仍 needed 才
        # 動作，偵測中/背景/single-flight 只登記
        # pending 不跳框，閒置前景才請求並移除。
        explicit = decide.split(
            "case .explicitMotionRequest:", 1)[1].split(
                "case .explicitLocationRequest:", 1)[0]
        self.assertIn("needed.contains(.motion)", explicit)
        self.assertLess(
            explicit.index(
                "if context.isDetecting "
                "|| !context.appActive\n"
                "                    || singleFlightBlocked {"),
            explicit.index(
                "pendingAfter.insert(.motion)"))
        self.assertLess(
            explicit.index(
                "pendingAfter.insert(.motion)"),
            explicit.index("requestNow = .motion"))
        self.assertLess(
            explicit.index("requestNow = .motion"),
            explicit.index("pendingAfter.remove(.motion)"))
        # 「授權定位」明確按鈕（冷啟動 persisted-on
        # 打破迴圈）：形狀與步態鈕對稱，location
        # 仍 needed 才動作，同受 single-flight 閘門。
        explicit_loc = decide.split(
            "case .explicitLocationRequest:", 1)[1].split(
                "case .stateChanged:", 1)[0]
        self.assertIn("needed.contains(.location)",
                      explicit_loc)
        self.assertLess(
            explicit_loc.index(
                "if context.isDetecting "
                "|| !context.appActive\n"
                "                    || singleFlightBlocked {"),
            explicit_loc.index(
                "pendingAfter.insert(.location)"))
        self.assertLess(
            explicit_loc.index(
                "pendingAfter.insert(.location)"),
            explicit_loc.index("requestNow = .location"))
        self.assertLess(
            explicit_loc.index("requestNow = .location"),
            explicit_loc.index(
                "pendingAfter.remove(.location)"))
        # 狀態變化只修剪（入口 intersection＋逾時），
        # 不請求；尾段已發出請求者進 awaiting，
        # guidance 以 pendingAfter/awaitingAfter
        # 推導並逐欄對應 Decision（含
        # needsLocationRequest/voiceOver/expired）。
        state_changed = decide.split(
            "case .stateChanged:", 1)[1]
        self.assertNotIn("requestNow =", state_changed)
        self.assertLess(state_changed.index("break"),
                        state_changed.index(
                            "if let requestNow {"))
        self.assertIn("awaitingAfter.insert(requestNow)",
                      state_changed)
        self.assertIn(
            "let guidance = guidance(\n"
            "            context: context, "
            "pending: pendingAfter,\n"
            "            awaiting: awaitingAfter)",
            state_changed)
        for needle in (
                "pendingAfter: pendingAfter,",
                "awaitingAfter: awaitingAfter,",
                "requestNow: requestNow,",
                "guidanceText: guidance.text,",
                "needsSettings: guidance.needsSettings,",
                "needsMotionRequest: "
                "guidance.needsMotionRequest,",
                "needsLocationRequest:\n"
                "                guidance.needsLocationRequest,",
                "voiceOverText: guidance.voiceOverText,",
                "expiredAwaiting: expiredAwaiting)"):
            with self.subTest(needle=needle):
                self.assertIn(needle, state_changed)
        # needed 形狀：location 供 road/auto-speed
        # 共用，僅定位服務開啟且 notDetermined；
        # motion 僅 auto-speed 且 notDetermined
        # （拒絕/精確關閉/服務關閉走設定引導，
        # 不登記待跳框）。條件順序鎖死。
        needed = shared.split(
            "static func neededKinds(", 1)[1].split(
                "private static func firstNeeded(", 1)[0]
        needed_order = (
            "if (context.roadEnabled "
            "|| context.autoSpeedEnabled),",
            "context.locationServicesEnabled,",
            "context.locationIssue == .notDetermined",
            "needed.insert(.location)",
            "if context.autoSpeedEnabled,",
            "context.motionState == .notDetermined",
            "needed.insert(.motion)")
        for prev, nxt in zip(needed_order,
                             needed_order[1:]):
            self.assertLess(needed.index(prev),
                            needed.index(nxt))
        # 一次一框優先序 location 先於 motion。
        first = shared.split(
            "private static func firstNeeded(", 1)[1] \
            .split("static func guidance(", 1)[0]
        self.assertLess(first.index("contains(.location)"),
                        first.index("contains(.motion)"))
        # --- coordinator 執行：issued 才清 pending ---
        coordinator = shared.split(
            "final class AuthorizationCoordinator", 1)[1]
        # becameActive 起點由 didBecomeActive 觀察者
        # 以 continuous 時鐘記錄（逾時寬限起算）。
        init_seg = coordinator.split(
            "init() {", 1)[1].split(
                "private func normalized(", 1)[0]
        self.assertIn(
            "UIApplication.didBecomeActiveNotification",
            init_seg)
        self.assertIn(
            "self?.appBecameActiveContinuous =\n"
            "                    ContinuousClock.now()",
            init_seg)
        # context 正規化：定位服務/probe 失敗以中心/
        # 協調者現值覆寫，becameActive 未記錄且
        # 前景時補記，Engine 建構點不需自填。
        normalized = coordinator.split(
            "private func normalized(", 1)[1].split(
                "func handle(", 1)[0]
        self.assertIn(
            "context.locationServicesEnabled =\n"
            "            SharedLocationAuthorization.shared\n"
            "                .locationServicesEnabled",
            normalized)
        self.assertIn(
            "context.motionProbeFailed = motionProbeFailed",
            normalized)
        self.assertIn(
            "appBecameActiveContinuous == nil",
            normalized)
        # handle：detectionStarted 先遞增 epoch 並
        # 取消沉降 redeem（退 pending），explicit
        # motion 先清 probe 失敗 latch，兩者皆在
        # decide 之前；decide 吃 pending/awaiting/
        # issued 時刻/continuous 現在/becameActive，
        # 逾時項清 issued 時刻。idleRedeem 沉降延後
        # 發出（先登記 awaiting 擋第二框），其餘
        # requestNow 立即 issue，無請求直接套用
        # decision；最後 onChange 通知重推導。
        handle = coordinator.split(
            "func handle(", 1)[1].split(
                "private func issue(", 1)[0]
        self.assertIn("let context = normalized(rawContext)",
                      handle)
        self.assertLess(
            handle.index(
                "if trigger == .detectionStarted {"),
            handle.index("detectionEpoch += 1"))
        self.assertLess(
            handle.index("detectionEpoch += 1"),
            handle.index(
                "cancelRedeemSettle(restorePending: true)"))
        self.assertLess(
            handle.index(
                "cancelRedeemSettle(restorePending: true)"),
            handle.index("AuthorizationPlan.decide("))
        self.assertLess(
            handle.index(
                "if trigger == .explicitMotionRequest {"),
            handle.index("motionProbeFailed = false"))
        self.assertLess(
            handle.index("motionProbeFailed = false"),
            handle.index("AuthorizationPlan.decide("))
        for needle in (
                "trigger: trigger, "
                "context: normalized(context),",
                "pending: pending, awaiting: awaiting,",
                "awaitingIssuedContinuous:\n"
                "                awaitingIssuedContinuous,",
                "nowContinuous: ContinuousClock.now(),",
                "appBecameActiveContinuous:\n"
                "                appBecameActiveContinuous)"):
            with self.subTest(needle=needle):
                self.assertIn(needle, handle)
        self.assertLess(
            handle.index(
                "for kind in decision.expiredAwaiting {"),
            handle.index(
                "awaitingIssuedContinuous[kind] = nil"))
        settle_branch = handle.split(
            "if trigger == .idleRedeem {", 1)[1].split(
                "} else {", 1)[0]
        self.assertIn("pending = decision.pendingAfter",
                      settle_branch)
        self.assertIn("awaiting = decision.awaitingAfter",
                      settle_branch)
        self.assertIn("scheduleRedeemSettle(kind: kind)",
                      settle_branch)
        self.assertNotIn(".requestAuthorization()",
                         settle_branch)
        self.assertIn("issue(kind, decision: decision)",
                      handle)
        self.assertIn("pruneIssuedTimestamps()", handle)
        self.assertLess(handle.index("onChange?()"),
                        handle.index("return decision"))
        # issue：請求權集中，location 經共用中心、
        # motion 經注入 probe，兩路以 issued Bool
        # 回報；issued 才套用 decision 並記 issued
        # 時刻，未發出保留 pending、不進 awaiting
        # 假裝已請求，motion 未發出立 probe 失敗
        # latch 恢復按鈕。
        issue = coordinator.split(
            "private func issue(", 1)[1].split(
                "private func scheduleRedeemSettle(", 1)[0]
        self.assertIn(
            "issued = SharedLocationAuthorization.shared\n"
            "                .requestAuthorization()",
            issue)
        self.assertIn("issued = motionProbe?() ?? false",
                      issue)
        issued = issue.split("if issued {", 1)[1].split(
            "} else {", 1)[0]
        self.assertIn("pending = decision.pendingAfter",
                      issued)
        self.assertIn("awaiting = decision.awaitingAfter",
                      issued)
        self.assertIn("awaitingIssuedContinuous[kind] =",
                      issued)
        not_issued = issue.split("} else {", 1)[1]
        self.assertIn(
            "pending = decision.pendingAfter.union([kind])",
            not_issued)
        self.assertIn(
            "awaiting = decision.awaitingAfter\n"
            "                .subtracting([kind])",
            not_issued)
        self.assertIn(
            "if kind == .motion { motionProbeFailed = true }",
            not_issued)
        # redeem 沉降：redeemSettleS 後 epoch/lifecycle
        # /awaiting 複核，窗內 start/進背景不發框退回
        # pending；通過才實際發出，未發出同樣退回
        # pending（motion 立 probe 失敗），兩路皆
        # onChange 重推導。
        settle = coordinator.split(
            "private func scheduleRedeemSettle(", 1)[1] \
            .split("private func cancelRedeemSettle(", 1)[0]
        self.assertIn("AuthorizationPlan.redeemSettleS",
                      settle)
        self.assertIn(
            "guard self.detectionEpoch == epoch,", settle)
        self.assertIn("AppLifecycleEpoch.shared", settle)
        self.assertIn("self.awaiting.contains(kind)", settle)
        self.assertEqual(settle.count("self.pending.insert(kind)"),
                         2)
        self.assertEqual(
            settle.count(".requestAuthorization()"), 1)
        self.assertIn("self.motionProbe?() ?? false",
                      settle)
        self.assertIn("self.motionProbeFailed = true",
                      settle)
        self.assertGreaterEqual(settle.count("onChange?()"), 2)
        # 取消沉降：restorePending 時 awaiting 退回
        # pending 並清 issued 時刻，不遺失待請求項。
        cancel_settle = coordinator.split(
            "private func cancelRedeemSettle(", 1)[1] \
            .split("func noteMotionProbeFinished(", 1)[0]
        self.assertIn("redeemSettleTask?.cancel()",
                      cancel_settle)
        self.assertIn(
            "if restorePending, let kind = redeemSettleKind,",
            cancel_settle)
        self.assertIn("awaiting.remove(kind)", cancel_settle)
        self.assertIn("pending.insert(kind)", cancel_settle)
        # probe 完成回報：仍 notDetermined＋auto 開
        # 退回 pending＋probe 失敗（按鈕恢復、不卡
        # awaiting），已決定清 pending/latch。
        # 殘留（F3 回報）：SpeedFusion 已呼叫
        # onMotionProbeFinished，但 Engine 尚未賦值
        # 接到此入口；此處只鎖 coordinator 形狀，
        # 不以缺席斷言鎖死待接線狀態。
        note_probe = coordinator.split(
            "func noteMotionProbeFinished(", 1)[1].split(
                "func requestLocationAuthorizationFromUser(",
                1)[0]
        self.assertIn("awaiting.remove(.motion)", note_probe)
        self.assertIn(
            "if context.motionState == .notDetermined,\n"
            "           context.autoSpeedEnabled {",
            note_probe)
        self.assertIn("pending.insert(.motion)", note_probe)
        self.assertIn("motionProbeFailed = true", note_probe)
        self.assertIn("pending.remove(.motion)", note_probe)
        self.assertIn("motionProbeFailed = false", note_probe)
        self.assertIn("onChange?()", note_probe)
        # 明確「授權定位」入口只送 explicit trigger
        # 給 handle，不直接跳框（Engine/ContentView
        # 呈現接線殘留見 guidance 測試註記）。
        loc_entry = coordinator.split(
            "func requestLocationAuthorizationFromUser(",
            1)[1].split("func health(", 1)[0]
        self.assertIn(
            "handle(.explicitLocationRequest, "
            "context: context)", loc_entry)
        self.assertNotIn(".requestAuthorization()", loc_entry)
        # health 快照純推導：不跳框、不登記 pending、
        # start 永不被授權擋（欄位預設 false 且
        # 全 shared/engine 無立 true 處）。
        health_shape = shared.split(
            "struct AuthorizationHealth:", 1)[1].split(
                "/// 單一授權協調者", 1)[0]
        for needle in (
                "var pending: Set<AuthorizationKind>",
                "var awaiting: Set<AuthorizationKind>",
                "var awaitingAgeContinuousS: Double?",
                "var needsLocationRequest: Bool",
                "var voiceOverText: String?",
                "var startBlockedByAuthorization: "
                "Bool = false"):
            with self.subTest(needle=needle):
                self.assertIn(needle, health_shape)
        health = coordinator.split(
            "func health(", 1)[1].split(
                "func voiceOverText(", 1)[0]
        self.assertIn("AuthorizationPlan.guidance(", health)
        self.assertIn("pending: pending,", health)
        self.assertIn("awaiting: awaiting)", health)
        self.assertNotIn(".requestAuthorization()", health)
        self.assertNotIn("handle(", health)
        self.assertNotIn("startBlockedByAuthorization",
                         health)
        self.assertEqual(
            shared.count("startBlockedByAuthorization"), 2)
        self.assertNotIn(
            "startBlockedByAuthorization = true",
            shared + engine)
        # 兩開關皆關取消全部（含沉降/issued/latch）；
        # prune 只修剪不回呼，motion 已決定清 latch。
        cancel = coordinator.split(
            "func cancelPending()", 1)[1].split(
                "func prune(", 1)[0]
        self.assertIn(
            "cancelRedeemSettle(restorePending: false)",
            cancel)
        self.assertIn("pending = []", cancel)
        self.assertIn("awaiting = []", cancel)
        self.assertIn("awaitingIssuedContinuous = [:]",
                      cancel)
        self.assertIn("motionProbeFailed = false", cancel)
        self.assertIn("onChange?()", cancel)
        prune = coordinator.split(
            "func prune(", 1)[1].split(
                "private func pruneIssuedTimestamps(", 1)[0]
        self.assertIn("let context = normalized(rawContext)",
                      prune)
        self.assertIn(
            "let needed = AuthorizationPlan.neededKinds"
            "(context)", prune)
        self.assertIn("pending.formIntersection(needed)",
                      prune)
        self.assertIn("awaiting.formIntersection(needed)",
                      prune)
        self.assertIn(
            "if context.motionState != .notDetermined {",
            prune)
        self.assertNotIn("onChange", prune)
        # 全 App 唯一 location 跳框點在共用中心且只限
        # notDetermined，guard 先於 request、發出回
        # true 協調者才清 pending；中心請求呼叫恰
        # 兩處且皆在 coordinator 內（立即 issue＋
        # redeem 沉降發出），消費者/View 不得直接
        # request。
        request = shared.split(
            "func requestAuthorization() -> Bool {",
            1)[1].split(
                "func registerAuthorizationHandler(", 1)[0]
        self.assertLess(
            request.index(
                "guard manager.authorizationStatus "
                "== .notDetermined"),
            request.index(
                "manager.requestWhenInUseAuthorization()"))
        self.assertIn("else { return false }", request)
        self.assertLess(
            request.index(
                "manager.requestWhenInUseAuthorization()"),
            request.index("return true"))
        self.assertEqual(
            shared.count(
                "requestWhenInUseAuthorization()"), 1)
        self.assertEqual(
            shared.count(".requestAuthorization()"), 2)
        self.assertEqual(
            coordinator.count(".requestAuthorization()"), 2)
        self.assertEqual(
            shared.split(
                "final class AuthorizationCoordinator",
                1)[0].count(".requestAuthorization()"), 0)
        self.assertEqual(
            shared.count("motionProbe?() ?? false"), 2)
        for src in (engine, road, content, speed):
            self.assertNotIn(
                "requestWhenInUseAuthorization()", src)
            self.assertNotIn(".requestAuthorization()", src)
        # motion probe 唯一觸發點在 SpeedFusion 且只限
        # notDetermined；Engine 只注入 closure 給
        # coordinator（全 Engine 一處），不自行 probe。
        probe = speed.split(
            "func probeMotionAuthorization() -> Bool {",
            1)[1].split("func refreshStatus()", 1)[0]
        self.assertLess(
            probe.index(
                "guard motionAuthorizationState "
                "== .notDetermined"),
            probe.index("pedometer.queryPedometerData("))
        self.assertIn("else { return false }", probe)
        # probe 完成/錯誤回呼在 query 之後發出（供
        # coordinator 退回 pending 恢復按鈕；Engine
        # 賦值接線殘留見 note_probe 註記）。
        self.assertLess(
            probe.index("pedometer.queryPedometerData("),
            probe.index("self.onMotionProbeFinished?()"))
        self.assertEqual(
            speed.count("queryPedometerData("), 1)
        self.assertEqual(
            engine.count("probeMotionAuthorization()"), 1)
        self.assertNotIn("probeMotionAuthorization",
                         content)
        # --- Engine trigger 接線 ---
        # road 開關開啟：先送 consumerEnabled 給協調者
        # （偵測中由 decide 登記 pending），才在偵測中
        # 啟動 road service；didSet 不直接 defer/request。
        # 關閉：清 guidance 後，auto-speed 仍開只修剪、
        # 皆關才 cancelPending。
        road_did_set = engine.split(
            "@Published var roadAheadEnabled", 1)[1].split(
                "@Published private(set) var roadAheadState",
                1)[0]
        self.assertLess(
            road_did_set.index(".consumerEnabled"),
            road_did_set.index("roadAheadService.start()"))
        self.assertIn("context: authorizationContext",
                      road_did_set)
        self.assertNotIn("deferAuthorizationRequest()",
                         road_did_set)
        self.assertLess(
            road_did_set.index(
                "clearAuthorizationGuidance: true"),
            road_did_set.index("if autoSpeedEnabled {"))
        self.assertLess(
            road_did_set.index(".stateChanged"),
            road_did_set.index(
                "authorizationCoordinator.cancelPending()"))
        # auto-speed 開關同入口：consumerEnabled 先於
        # 偵測中 speedFusion.start；關閉分流同上。
        auto_did_set = engine.split(
            "@Published var autoSpeedEnabled", 1)[1].split(
                "/// 前方車路", 1)[0]
        self.assertLess(
            auto_did_set.index(".consumerEnabled"),
            auto_did_set.index("speedFusion.start()"))
        self.assertLess(
            auto_did_set.index("if roadAheadEnabled {"),
            auto_did_set.index(".stateChanged"))
        self.assertLess(
            auto_did_set.index(".stateChanged"),
            auto_did_set.index(
                "authorizationCoordinator.cancelPending()"))
        # 啟動偵測：detectionStarted 先於兩消費者
        # start，偵測中不跳框（含 pedometer）。
        start = engine.split(
            "startMotion()\n        // 偵測啟動同一 defer",
            1)[1].split("if pipEnabled {", 1)[0]
        self.assertLess(
            start.index(".detectionStarted"),
            start.index("speedFusion.start()"))
        self.assertLess(
            start.index(".detectionStarted"),
            start.index("roadAheadService.start()"))
        self.assertNotIn("requestAuthorization", start)
        # 冷啟動接線：probe/onChange 注入在 init 先行；
        # road refresh guidance 與 coordinator
        # coldLaunch 延後到首幀後 activateAfterFirstFrame
        # （v1.42 首幀前不建 CLLocationManager；不登記
        # pending 不跳框語意不變）。
        wiring = engine.split(
            "authorizationCoordinator.motionProbe", 1)[1] \
            .split("speedFusion.onEstimate", 1)[0]
        self.assertIn(
            "self?.speedFusion.probeMotionAuthorization()",
            wiring)
        self.assertIn(
            "authorizationCoordinator.onChange", wiring)
        self.assertNotIn(".coldLaunch", wiring)
        self.assertNotIn("requestAuthorization()", wiring)
        activate = engine.split(
            "func activateAfterFirstFrame() {", 1)[1].split(
                "func noteInterfaceReadyForModelWork(", 1)[0]
        self.assertIn(".coldLaunch", activate)
        self.assertIn(
            "roadAheadService"
            ".refreshAuthorizationGuidance()", activate)
        self.assertNotIn("requestAuthorization()", activate)
        # redeem helper 只送 idleRedeem；兌現條件在
        # decide（未偵測＋前景），helper 本身不跳框。
        helper = engine.split(
            "private func redeemAuthorizationIfIdle() {",
            1)[1].split(
                "func requestMotionAuthorizationFromUser()",
                1)[0]
        self.assertIn(".idleRedeem", helper)
        self.assertIn("context: authorizationContext",
                      helper)
        self.assertNotIn("requestAuthorization", helper)
        # redeem 呼叫點恰三處：idle 重複 stop、正常
        # stop 尾段（isRunning 已立 false 之後）、回
        # 前景未偵測路徑（isRunning 路徑先 return）。
        self.assertEqual(
            engine.count("redeemAuthorizationIfIdle()"), 4)
        stop = engine.split(
            "func stop(preservePiPForBackground:"
            " Bool = false) {", 1)[1].split(
                "private func clearTrackingState(", 1)[0]
        idle_stop = stop.split(
            "guard isRunning else {", 1)[1].split(
                "bumpGeneration()", 1)[0]
        self.assertIn("redeemAuthorizationIfIdle()",
                      idle_stop)
        self.assertLess(
            stop.index("isRunning = false"),
            stop.rindex("redeemAuthorizationIfIdle()"))
        foreground = engine.split(
            "func handleReturnToForeground() {", 1)[1] \
            .split("private func handlePiPEvent(", 1)[0]
        self.assertEqual(
            foreground.count(
                "redeemAuthorizationIfIdle()"), 1)
        self.assertLess(
            foreground.index("if isRunning {"),
            foreground.index(
                "redeemAuthorizationIfIdle()"))
        self.assertLess(
            foreground.index("cancelPiPNoStartWatchdog()"),
            foreground.index(
                "redeemAuthorizationIfIdle()"))
        # guidance refresh 同步 road deferred 旗標：
        # pending 含 location 才 defer（文案待停止後
        # 請求），否則 note 已發出清 deferred。
        refresh = engine.split(
            "private func refreshAuthorizationGuidance()",
            1)[1].split(
                "private func redeemAuthorizationIfIdle()",
                1)[0]
        self.assertLess(
            refresh.index(".contains(.location) {"),
            refresh.index(
                "roadAheadService"
                ".deferAuthorizationRequest()"))
        self.assertLess(
            refresh.index(
                "roadAheadService"
                ".deferAuthorizationRequest()"),
            refresh.index(".noteAuthorizationRequestIssued()"))
        # --- RoadAhead deferred 文案形狀 ---
        # defer 只立旗標＋偵測中首發 deferred 文案，
        # 不跳框不啟動定位；note 清旗標＋偵測中曾
        # deferred 才重發非 deferred 文案。
        defer = road.split(
            "func deferAuthorizationRequest() {", 1)[1] \
            .split("func noteAuthorizationRequestIssued()",
                   1)[0]
        self.assertIn("authorizationRequestDeferred = true",
                      defer)
        self.assertIn("if running, !wasDeferred,", defer)
        self.assertIn("deferred: true", defer)
        self.assertNotIn("requestAuthorization", defer)
        self.assertNotIn("startUpdatingLocation", defer)
        note = road.split(
            "func noteAuthorizationRequestIssued() {",
            1)[1].split(
                "func refreshAuthorizationGuidance()",
                1)[0]
        self.assertIn(
            "authorizationRequestDeferred = false", note)
        self.assertIn("if running, wasDeferred,", note)
        self.assertIn("deferred: false", note)
        self.assertNotIn("requestAuthorization", note)
        # 冷啟動 refresh：只登記引導意圖，idle 非 off
        # 收回 off，不發 error snapshot、不跳框。
        road_refresh = road.split(
            "func refreshAuthorizationGuidance() {",
            1)[1].split(
                "private func currentAuthorizationIssue()",
                1)[0]
        self.assertIn("wantsAuthorizationGuidance = true",
                      road_refresh)
        self.assertIn(
            'if !running, state.status != "off" {',
            road_refresh)
        self.assertNotIn("latchFailure", road_refresh)
        self.assertNotIn("requestAuthorization",
                         road_refresh)
        # 延後文案明示時機且維持 6 公尺，不宣稱查詢。
        auth_text = road.split(
            "static func authorizationText(", 1)[1].split(
                "static func waitingClassification(",
                1)[0]
        nd_text = auth_text.split(
            "case .notDetermined:", 1)[1]
        self.assertLess(
            nd_text.index("定位授權待停止偵測後請求"),
            nd_text.index("等待定位授權"))
        self.assertIn("道路層維持 6 公尺", nd_text)
        self.assertNotIn("立即查詢", nd_text)
        self.assertNotIn("查詢中", nd_text)

    def test_swift_mainactor_isolation(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        engine = (root / "Sources/WarningEngine.swift").read_text()
        road = (root / "Sources/RoadAhead.swift").read_text()
        service = road.split(
            "final class RoadAheadService", 1)[1]
        # evaluate 在 utility 背景 queue，不在 MainActor
        self.assertIn('label: "pedestrian.roadahead.evaluate"',
                      service)
        self.assertIn("qos: .utility", service)
        dispatch = service.split(
            "private func dispatchEvaluation(", 1)[1]
        dispatch = dispatch.split(
            "private func completeEvaluation(", 1)[0]
        self.assertIn("evaluationQueue.async", dispatch)
        self.assertIn("RoadAhead.evaluateDetailed(", dispatch)
        self.assertIn("pendingEvaluation = ctx", dispatch)
        self.assertIn('reason: "coalesced"', dispatch)
        # recomputeNow 只快照派工，不直接 evaluate
        recompute_now = service.split(
            "private func recomputeNow()", 1)[1]
        recompute_now = recompute_now.split(
            "private func dispatchEvaluation(", 1)[0]
        self.assertIn("dispatchEvaluation(EvaluationContext(",
                      recompute_now)
        self.assertNotIn("evaluateDetailed(", recompute_now)
        # 完成複核：世代/epoch/授權/降載/快取/錨點
        complete = service.split(
            "private func completeEvaluation(", 1)[1]
        complete = complete.split(
            "private func finishEvaluation(", 1)[0]
        for needle in ("generation != ctx.generation",
                       "evaluationEpoch != ctx.epoch",
                       "currentAuthorizationIssue() != nil",
                       "appliedLoad?.suspended == true",
                       "cacheTTLS", "anchorAge",
                       "$0.seq == evaluationSeq",
                       "pending.latch = latch",
                       "refreshLoadParams()"):
            self.assertIn(needle, complete)
        # 任一遲滯重置作廢在途/pending evaluate
        reset = service.split(
            "private func resetRoadLatch(", 1)[1]
        reset = reset.split(
            "private func resetHysteresisState()", 1)[0]
        self.assertIn("evaluationEpoch += 1", reset)
        self.assertIn("pendingEvaluation = nil", reset)
        # road 的 MainActor 任務全 utility，無預設優先級
        self.assertNotIn("Task { @MainActor", service)
        self.assertGreaterEqual(
            service.count("Task(priority: .utility)"), 6)
        # 警告 publish（含聲震）userInitiated
        self.assertIn("Task(priority: .userInitiated)",
                      engine)
        # road onState 不觸發 settings snapshot 重建
        on_state = engine.split(
            "roadAheadService.onState", 1)[1]
        on_state = on_state.split(
            "speedFusion.onEstimate", 1)[0]
        self.assertNotIn("refreshSettingsSnapshot()", on_state)
        # query 幾何比對在背景 completion，MainActor 不
        # 再 Set 雜湊全 ways
        self.assertIn("Set($0.ways) != Set(previousWays)",
                      service)
        self.assertNotIn("Set(parsed.ways) != Set(self.ways)",
                         service)

class OverpassTransportParseAuthRepair(unittest.TestCase):
    """I6: transport token 身分、parse 兩階段 work
    budget、授權統一失效、429 持久化、way-only
    incomplete、hot busy 本地取消、Accept-Language。
    鏡像純邏輯＋Swift 靜態契約（常數同步鎖定）。"""

    @staticmethod
    def swift():
        root = pathlib.Path(__file__).resolve().parent.parent
        return (root / "Sources/RoadAhead.swift").read_text()

    def test_old_session_same_task_identifier_late_callback(self):
        # 鏡像 OverpassTransport: token 單調＋session/
        # task 物件身分，taskIdentifier 跨 session 重複
        # 的舊回呼不得誤殺新查詢，completion 恰一次。
        class Transport:
            def __init__(self):
                self.next_token = 0
                self.current = None
                self.calls = []
            def start(self, session, task_id):
                if self.current is not None:
                    self.calls.append("busy")
                    return None
                self.next_token += 1
                ctx = {"token": self.next_token,
                       "session": session, "task_id": task_id}
                self.current = ctx
                return ctx
            def finish(self, token, note):
                if self.current is None \
                        or self.current["token"] != token:
                    return False
                self.current = None
                self.calls.append(note)
                return True
            def delegate(self, session, task_id, note):
                cur = self.current
                if cur is None or cur["session"] is not session:
                    return False
                return self.finish(cur["token"], note)
            def cancel(self):
                if self.current is not None:
                    self.finish(self.current["token"],
                                "cancelled")
        t = Transport()
        s1, s2 = object(), object()
        old = t.start(s1, task_id=7)
        t.cancel()  # 同步釋放槽位
        new = t.start(s2, task_id=7)  # 同 taskIdentifier
        self.assertIsNotNone(new)
        self.assertGreater(new["token"], old["token"])
        # 舊 session 遲到回呼 no-op，新查詢仍在途
        self.assertFalse(t.delegate(s1, 7, "old-late"))
        self.assertIsNotNone(t.current)
        self.assertFalse(t.finish(old["token"], "old-timer"))
        self.assertIsNotNone(t.current)
        # 新查詢完成恰一次，重複 finish no-op
        self.assertTrue(t.delegate(s2, 7, "ok"))
        self.assertFalse(t.finish(new["token"], "again"))
        self.assertEqual(t.calls, ["cancelled", "ok"])

    def test_adversarial_parse_work_bounded_near_kept(self):
        # 鏡像兩階段: 先廉價排名(抽樣封頂/配額分開)，
        # 再完整幾何; 所有迴圈扣 work token。
        WORK = 1_200_000
        def parse(elements):
            work = WORK
            incomplete = False
            dropped_nearest = None
            def spend(n):
                nonlocal work, incomplete
                if n > work:
                    incomplete = True
                    return False
                work -= n
                return True
            def note_dropped(d):
                nonlocal incomplete, dropped_nearest
                incomplete = True
                if d is not None:
                    dropped_nearest = d if \
                        dropped_nearest is None else \
                        min(dropped_nearest, d)
            # 階段1: dedup merge 有界(tags/members 封頂)
            deduped = {}
            for el in elements:
                if not spend(2):
                    break
                key = (el["type"], el["id"])
                if key in deduped:
                    cur = deduped[key]
                    for _ in range(min(el.get("members", 0),
                                       4096)):
                        if not spend(2):
                            break
                        if cur["members"] < 4096:
                            cur["members"] += 1
                        else:
                            incomplete = True
                    if el.get("tag_chars", 0) > 512:
                        incomplete = True
                else:
                    deduped[key] = dict(el)
                    deduped[key]["members"] = min(
                        el.get("members", 0), 4096)
            # 排名: tags 超限隔離、抽樣距離、配額分開
            ways, area, parent = [], [], []
            for el in deduped.values():
                if el.get("tag_entries", 0) > 64 or \
                        el.get("tag_chars", 0) > 4096:
                    note_dropped(el["dist"])
                    continue
                if not spend(min(el.get("points", 2), 16)):
                    continue
                if el["type"] == "way":
                    ways.append(el)
                elif el.get("area"):
                    area.append(el)
                else:
                    parent.append(el)
            def trim(items, quota):
                items = sorted(items, key=lambda e: e["dist"])
                for d in items[quota:]:
                    note_dropped(d["dist"])
                return items[:quota]
            ways = trim(ways, 512)
            area = trim(area, 64)
            parent = trim(parent, 64)
            # 階段2: 幾何配額分開(way 3/4、area 1/4)
            kept = []
            way_geo, area_geo = 49152, 16384
            geo_cache = {}
            for el in sorted(ways, key=lambda e: e["dist"]):
                pts = min(el.get("points", 2), 1024)
                if el["id"] in geo_cache:
                    kept.append(el["id"])
                    continue
                if pts > way_geo or not spend(pts):
                    note_dropped(el["dist"])
                    continue
                way_geo -= pts
                geo_cache[el["id"]] = pts
                kept.append(el["id"])
            for el in area:
                pts = min(el.get("points", 2), 1024)
                if pts > area_geo or not spend(pts):
                    note_dropped(el["dist"])
                    continue
                area_geo -= pts
                kept.append(el["id"])
            return kept, incomplete, dropped_nearest, WORK - work

        near = {"type": "way", "id": 1, "dist": 3.0,
                "points": 10}
        # 大量重複 relation + 巨大 members(2MiB 回應
        # 內 members 總量物理上限約 6 萬)
        dup_rels = [{"type": "relation", "id": 9,
                     "dist": 25.0, "members": 4000,
                     "tag_chars": 9000, "points": 100}
                    for _ in range(15)]
        kept, inc, dropped, used = parse(dup_rels + [near])
        self.assertIn(1, kept)
        self.assertTrue(inc)
        self.assertLessEqual(used, WORK)
        # 巨大 tags 近 way 隔離，正常近路保留
        huge_tags = {"type": "way", "id": 2, "dist": 2.0,
                     "points": 10, "tag_entries": 500,
                     "tag_chars": 100000}
        kept, inc, dropped, used = parse([huge_tags, near])
        self.assertEqual(kept, [1])
        self.assertTrue(inc)
        self.assertEqual(dropped, 2.0)
        # 海量微小遠 way 不擠掉近路
        micro = [{"type": "way", "id": 1000 + i,
                  "dist": 28.0, "points": 2}
                 for i in range(20000)]
        kept, inc, dropped, used = parse(micro + [near])
        self.assertIn(1, kept)
        self.assertTrue(inc)
        self.assertLessEqual(used, WORK)
        # area relation 不吃光 way 幾何配額
        areas = [{"type": "relation", "id": 500 + i,
                  "dist": 5.0, "area": True, "points": 1024}
                 for i in range(64)]
        kept, inc, dropped, used = parse(areas + [near])
        self.assertIn(1, kept)
        # 重複幾何只計一次預算
        dup_geo = [dict(near) for _ in range(5)]
        kept, inc, dropped, used = parse(dup_geo)
        self.assertEqual(kept, [1])

    def test_429_persistence_clamp_and_clock(self):
        # 鏡像 blockRemainingS/globalBackoffRemainingS
        def remaining(issued, duration, deadline, now,
                      cap=30 * 86400):
            if not (issued > 0 and duration > 0
                    and deadline > issued):
                return None
            duration = min(duration, cap)
            deadline = min(deadline, issued + duration)
            r = min(max(deadline - now, 0), duration)
            return r if r > 0 else None
        t0 = 1_700_000_000.0
        # 重啟仍封: issued+3600，600s 後重啟剩 3000
        self.assertEqual(
            remaining(t0, 3600, t0 + 3600, t0 + 600), 3000)
        # 往後調鐘不延長: now 回到 issued 前夾 duration
        self.assertEqual(
            remaining(t0, 3600, t0 + 3600, t0 - 99999), 3600)
        # 往前調鐘可繞過(殘留): 過 deadline 即解封
        self.assertIsNone(
            remaining(t0, 3600, t0 + 3600, t0 + 3601))
        # deadline > issued+duration 夾限
        self.assertEqual(
            remaining(t0, 60, t0 + 999999, t0 + 30), 30)
        # 損壞丟棄
        for bad in [(0, 60, 60), (t0, -1, t0 + 60),
                    (t0, 60, t0), (t0, 0, t0 + 60)]:
            self.assertIsNone(remaining(*bad, t0))
        # 全域 backoff 夾 300
        self.assertEqual(
            remaining(t0, 9999, t0 + 9999, t0, cap=300), 300)

    def test_way_only_no_road_waiting_and_hot_local_cancel(self):
        # way-only: cacheIncomplete 傳播，查無路 waiting
        def status(has_road, incomplete, way_only):
            cache_incomplete = incomplete or way_only
            if has_road:
                return "ok-degraded" if cache_incomplete \
                    else "ok"
            return "waiting" if cache_incomplete else "noRoad"
        self.assertEqual(status(False, False, True), "waiting")
        self.assertEqual(status(True, False, True),
                         "ok-degraded")
        self.assertEqual(status(False, False, False), "noRoad")
        # hot 在途變更: 本地取消不計 streak/backoff，
        # 新查詢立即發出，節流只在接受後提交
        state = {"streak": 2, "backoff_until": 100.0,
                 "last_attempt": 50.0, "in_flight": True}
        def local_cancel(note):
            return note in ("busy", "cancelled")
        def on_completion(note, accepted_new):
            if local_cancel(note):
                if accepted_new:
                    state["last_attempt"] = 60.0
                    state["in_flight"] = True
                return
            state["streak"] += 1
        on_completion("cancelled", accepted_new=True)
        self.assertEqual(state["streak"], 2)
        self.assertEqual(state["backoff_until"], 100.0)
        self.assertTrue(state["in_flight"])
        # busy 不吃節流額度
        state["last_attempt"] = 50.0
        on_completion("busy", accepted_new=False)
        self.assertEqual(state["last_attempt"], 50.0)

    def test_auth_revoke_and_reauthorize_no_revive(self):
        # 鏡像 invalidateRoadData 統一失效
        svc = {"generation": 1, "task": True,
               "ways": [1], "cache": True,
               "backoff_until": 999.0, "streak": 2,
               "way_only_until": 888.0, "loc": True}
        def invalidate():
            if not (svc["task"] or svc["cache"]
                    or svc["ways"] or svc["loc"]):
                return False
            svc["generation"] += 1
            svc["task"] = False
            svc["ways"] = []
            svc["cache"] = False
            svc["loc"] = False
            return True
        self.assertTrue(invalidate())  # 撤銷當下取消在途
        self.assertFalse(svc["task"])
        self.assertEqual(svc["ways"], [])
        # 保留退避/streak/way-only 冷卻
        self.assertEqual(svc["backoff_until"], 999.0)
        self.assertEqual(svc["streak"], 2)
        self.assertEqual(svc["way_only_until"], 888.0)
        # 每秒複核不重複 bump
        gen = svc["generation"]
        self.assertFalse(invalidate())
        self.assertEqual(svc["generation"], gen)
        # 重新授權不復活舊路: 無新 fix/新查詢前無路
        self.assertEqual(svc["ways"], [])
        self.assertFalse(svc["cache"])

    def test_swift_wiring(self):
        swift = self.swift()
        for needle in (
                "static let parseWorkBudget = 1_200_000",
                "static let parseAreaWorkBudget = 300_000",
                "static let parseRankSamplesPerElement = 16",
                "static let maxTagEntriesPerElement = 64",
                "var droppedNearestDistFromCenterM: Double?",
                "private final class RequestContext",
                "nextToken &+= 1",
                "ctx.session === session",
                "ctx.task === task",
                "func invalidateRoadData() -> Bool",
                "transport.cancel(); task = nil",
                "roadAhead.rateLimit.v1",
                "func loadPersistedRateLimit()",
                "func persistRateLimitState()",
                "func recordEndpointBlock(",
                "func recordGlobalBackoff(",
                "cacheIncomplete = parsed.incomplete || wayOnly",
                "degraded=wayOnly",
                "isLocalCancel(",
                "dispatchPendingHotQuery(",
                "pendingHotRequery",
                "spendWork(",
                "noteDropped(distFromCenterM:",
                "byEndpoint[keyOf(f), default: []]",
                "enuCache[cacheKey]"):
            self.assertIn(needle, swift)
        # 不用 taskIdentifier 作身分(只准註解提及)
        self.assertNotIn(".taskIdentifier", swift)
        self.assertNotIn("currentTaskID", swift)
        # hot 用 transport.cancel 同步釋放，非只 task?.cancel
        hot = swift.split("func applyHotParameters(", 1)[1]
        hot = hot.split("override init()", 1)[0]
        self.assertIn("invalidateRoadData()", hot)
        self.assertNotIn("task?.cancel()", hot)
        # Accept-Language 明設 en(請求建構斷言)
        start_q = swift.split("private func startQuery(", 1)[1]
        start_q = start_q.split("private func handleQueryFailure",
                                1)[0]
        self.assertIn('req.setValue("en",', start_q)
        self.assertIn('forHTTPHeaderField: "Accept-Language")',
                      start_q)
        # completion 寫快取前複核授權 + 本地取消先行
        self.assertIn("currentAuthorizationIssue()\n"
                      "                        == nil", swift)
        # 節流提交在 startQuery 接受之後(maybeQuery 段)
        maybe = swift.split("private func maybeQuery(", 1)[1]
        maybe = maybe.split("@discardableResult", 1)[0]
        self.assertLess(maybe.index("let accepted = startQuery("),
                        maybe.index("lastAttemptAt = t"))
        # 持久化不存座標: persist 函式內無 lat/lon/coord
        persist = swift.split(
            "private func persistRateLimitState()", 1)[1]
        persist = persist.split(
            "private func recordEndpointBlock(", 1)[0]
        for bad in ("latitude", "longitude", "coordinate",
                    "queryCenter"):
            self.assertNotIn(bad, persist)
        for field in ("issuedAtEpoch", "durationS",
                      "deadlineEpoch", '"host"'):
            self.assertIn(field, persist)
        # invalidate 保留退避: 函式內不重置 backoff/streak
        inv = swift.split(
            "private func invalidateRoadData()", 1)[1]
        inv = inv.split("private static let rateLimitDefaultsKey",
                        1)[0]
        self.assertNotIn("backoffUntil =", inv)
        self.assertNotIn("failStreak =", inv)
        self.assertNotIn("wayOnlyUntil =", inv)
        self.assertIn("generation += 1", inv)
        self.assertIn("transport.cancel()", inv)




def distance_display(nearest_m, accuracy_m, heading_accuracy_deg,
                     precise, on_road=False, angle_deg=90.0,
                     width_m=None, width_error_coeff=0.0,
                     heading_magnetic=False,
                     display_nearest_m=None):
    """鏡像 RoadAhead.distanceDisplay：文案與 kind/
    平滑顯示/不確定度（向上捨入 0.1）/區間同源。
    kind 非 integer 不得印單點。"""
    nearest = max(nearest_m, 0)
    shown = (max(display_nearest_m, 0)
             if display_nearest_m is not None else nearest)
    shown_q = (math.floor(shown * 10 + 0.5) / 10
               if math.isfinite(shown) else None)
    text = distance_text(
        nearest_m, accuracy_m, heading_accuracy_deg, precise,
        on_road=on_road, angle_deg=angle_deg, width_m=width_m,
        width_error_coeff=width_error_coeff,
        heading_magnetic=heading_magnetic,
        display_nearest_m=display_nearest_m)
    if heading_accuracy_deg is None:
        return {"text": text,
                "display": None if on_road else shown_q,
                "uncertainty": None,
                "kind": "onRoad" if on_road else "unknown",
                "lo": None, "hi": None}
    unc = distance_uncertainty_m(
        nearest, accuracy_m, heading_accuracy_deg, angle_deg,
        width_m, width_error_coeff)
    unc_q = (math.ceil(unc * 10) / 10
             if math.isfinite(unc) else None)
    if on_road:
        return {"text": text, "display": None,
                "uncertainty": unc_q, "kind": "onRoad",
                "lo": None, "hi": None}
    if not math.isfinite(unc) or \
            unc > DISTANCE_MAX_UNCERTAINTY_M:
        return {"text": text, "display": shown_q,
                "uncertainty": unc_q, "kind": "unknown",
                "lo": None, "hi": None}
    if precise and unc <= DISTANCE_INTEGER_MAX_UNCERTAINTY_M:
        kind = "footEdge" if nearest < 1 else "integer"
        return {"text": text, "display": shown_q,
                "uncertainty": unc_q, "kind": kind,
                "lo": None, "hi": None}
    lo = max(0, math.floor(shown - unc))
    hi = min(math.ceil(shown + unc), ROAD_EXIT_M)
    hi = max(hi, 1 if lo == 0 else lo)
    return {"text": text, "display": shown_q,
            "uncertainty": unc_q, "kind": "interval",
            "lo": float(lo), "hi": float(hi)}


def pip_road_label(state):
    """鏡像 WarningEngine.pipRoadLabel 組合式：
    onRoad > 前方距離+側邊後綴 > sideOnly >
    waiting/poorGPS 無距離；kind 最嚴重。"""
    if not state.get("running", True) or \
            not state.get("enabled", True) or \
            state.get("status") == "off":
        return (None, None, "degraded", False)
    if not state.get("fresh", True):
        return ("⚠ 車路資料過期·未提示≠無路",
                "⚠ 車路過期·未提示≠無路", "degraded", False)
    auth = {"denied": ("車路定位未授權·去設定", "車路未授權"),
            "restricted": ("車路定位受限·去設定", "車路受限"),
            "reducedAccuracy": ("精確定位關閉·去設定",
                                "精確定位關"),
            "notDetermined": ("車路等待·定位授權",
                              "車路待授權")}
    if state.get("authorizationIssue") in auth:
        label, short = auth[state["authorizationIssue"]]
        return (label, short, "degraded", True)
    if state.get("onRoad") or state.get("status") == "onRoad" \
            or state.get("distanceKind") == "onRoad":
        ref = not state.get("precise") or \
            (state.get("accuracyM") or 99) > 3
        return ("⚠ 可能在車道上" +
                ("·僅供參考" if ref else "·看車"),
                "⚠ 在車道上", "unsafe", True)
    side = state.get("sideDirection")
    suffix = ""
    if side:
        edge = {"left": "左緣", "right": "右緣"}.get(
            side, "側緣")
        suffix = "＋" + edge + \
            ("?" if state.get("sideShallow") else "")
    hysteresis = state.get("precise") and (
        (state.get("accuracyM") or 0) > GPS_ENTER_ACCURACY_M
        or (state.get("headingAccuracyDeg") or 99)
        > HEADING_ENTER_ACCURACY_DEG)
    kind = state.get("distanceKind")
    if kind == "integer" and \
            state.get("displayNearestM") is not None and \
            (state.get("uncertaintyM") or 99) <= 1.5:
        shown = state["displayNearestM"]
        return ("入路約%dm·留意" % math.floor(shown + 0.5)
                + suffix,
                "入路約%dm" % math.floor(shown + 0.5),
                "degraded" if hysteresis or side else "info",
                True)
    if kind == "interval" and \
            state.get("intervalLoM") is not None:
        lo, hi = state["intervalLoM"], state["intervalHiM"]
        hi_t = str(int(hi)) if hi == int(hi) else "%.1f" % hi
        label = ("入路可能腳邊–%sm·誤差" % hi_t if lo <= 0
                 else "入路%d–%sm·誤差" % (int(lo), hi_t))
        short = ("入路可能腳邊·誤差" if lo <= 0
                 else "入路可能近至%dm·誤差" % int(lo))
        return (label + suffix, short, "degraded", True)
    if kind == "footEdge":
        return ("車路邊在腳邊·留意", "車路在腳邊",
                "degraded", True)
    if kind == "unknown":
        return ("附近可能有車路·無法定距" + suffix,
                "附近可能有車路", "degraded", True)
    if kind == "sideOnly" or state.get("sideRoad") or \
            state.get("status") == "sideRoad":
        label_side = {"left": "左側", "right": "右側"}.get(
            side, "側前方")
        maybe = state.get("sideShallow") or \
            not state.get("precise")
        return (label_side + ("可能有車路·留意" if maybe
                              else "車路邊緣·留意"),
                label_side + "有車路", "degraded", True)
    status = state.get("status")
    if status == "poorGPS":
        return ("車路定位差·未提示≠無路", "車路定位差",
                "degraded", True)
    if status == "headingUnknown":
        return ("車路朝向不明·未提示≠無路", "車路朝向不明",
                "degraded", True)
    if status == "error":
        return ("車路查詢失敗·未提示≠無路", "車路查詢失敗",
                "degraded", True)
    if status == "waiting":
        return ("車路等待·未提示≠無路", "車路等待中",
                "degraded", True)
    if status == "ok":
        return (("未提示≠無路口"
                 if (state.get("displayRangeM") or 6) > 6
                 else None),
                None,
                "degraded" if hysteresis else "info", True)
    if status == "noRoad":
        if hysteresis or not state.get("precise"):
            return ("車路定位誤差·未提示≠無路",
                    "車路定位誤差", "degraded", True)
        return (None, None, "degraded", True)
    return ("車路狀態不明·未提示≠無路", "車路狀態不明",
            "degraded", True)


def pip_layout(w, h, banner, ui, tilt, corridor, capsule,
               pad_x, pad_y, legend, cap, cap_top):
    """鏡像 PiPRadarLayout.compute 矩形數學。"""
    def clamp_rect(x, y, rw, rh):
        cw = min(rw, max(1, w - 16))
        ch = min(rh, max(1, h - banner - 8))
        return (min(max(x, 8), max(8, w - 8 - cw)),
                min(max(y, banner + 4),
                    max(banner + 4, h - 4 - ch)), cw, ch)

    def intersects(a, b):
        return a[0] < b[0] + b[2] and b[0] < a[0] + a[2] \
            and a[1] < b[1] + b[3] and b[1] < a[1] + a[3]

    tilt_r = clamp_rect(10, banner + 8, tilt[0], tilt[1])
    capsule_r = None
    if capsule:
        cw = capsule[0] + pad_x * 2
        ch = capsule[1] + pad_y * 2 + 2
        capsule_r = clamp_rect(w - 8 - cw, banner + 8, cw, ch)
        if intersects(capsule_r, tilt_r):
            capsule_r = clamp_rect(
                w - 8 - cw, tilt_r[1] + tilt_r[3] + 4 * ui,
                cw, ch)
    corridor_r = None
    if corridor:
        y = banner + 8
        corridor_r = clamp_rect(w / 2 - corridor[0] / 2, y,
                                corridor[0], corridor[1])
        for _ in range(3):
            blockers = [r for r in (tilt_r, capsule_r)
                        if r and intersects(corridor_r, r)]
            if not blockers:
                break
            y = max(r[1] + r[3] for r in blockers) + 4 * ui
            corridor_r = clamp_rect(
                w / 2 - corridor[0] / 2, y,
                corridor[0], corridor[1])
    cap_r = None
    if cap:
        y = cap_top
        cap_r = clamp_rect(w / 2 - cap[0] / 2, y,
                           cap[0], cap[1])
        for _ in range(3):
            blockers = [r for r in
                        (tilt_r, capsule_r, corridor_r)
                        if r and intersects(cap_r, r)]
            if not blockers:
                break
            y = max(r[1] + r[3] for r in blockers) + 4 * ui
            cap_r = clamp_rect(w / 2 - cap[0] / 2, y,
                               cap[0], cap[1])
    legend_r = None
    if legend:
        lw, lh = legend[0] + 8, legend[1] + 7
        legend_r = clamp_rect(w - 8 - lw, h - 4 - lh, lw, lh)
    return {"tilt": tilt_r, "corridor": corridor_r,
            "capsule": capsule_r, "legend": legend_r,
            "cap": cap_r}


class PipDtoStructuredDisplay(unittest.TestCase):
    """PiP/DTO 結構化顯示：kind 邊界、組合式短句、
    layout 矩陣、Swift 接線靜態斷言。"""

    def test_distance_display_kind_boundaries(self):
        # precise 且 uncertainty<=1.5 才 integer
        d = distance_display(5.0, 1.0, 5.0, True)
        self.assertEqual(d["kind"], "integer")
        self.assertLessEqual(d["uncertainty"], 1.5)
        self.assertEqual(d["display"], 5.0)
        # 遲滯帶：precise 閂未退但誤差大 -> interval
        d = distance_display(5.0, 5.5, 5.0, True)
        self.assertEqual(d["kind"], "interval")
        self.assertGreater(d["uncertainty"], 1.5)
        # poorGPS 保留區間，不丟成單點/只說誤差大
        d = distance_display(5.0, 4.0, 10.0, False)
        self.assertEqual(d["kind"], "interval")
        self.assertIsNotNone(d["lo"])
        # lo=0 明示可能腳邊
        d = distance_display(2.0, 4.0, 10.0, False)
        self.assertEqual(d["lo"], 0.0)
        self.assertIn("腳邊", d["text"])
        # uncertainty>6 / 朝向未知 -> unknown
        self.assertEqual(
            distance_display(5.0, 20.0, 30.0, False)["kind"],
            "unknown")
        self.assertEqual(
            distance_display(5.0, 1.0, None, False)["kind"],
            "unknown")
        # onRoad / footEdge 分離
        self.assertEqual(
            distance_display(0, 1.0, 5.0, True,
                             on_road=True)["kind"], "onRoad")
        self.assertEqual(
            distance_display(0.5, 1.0, 5.0, True)["kind"],
            "footEdge")
        # 平滑顯示量化 0.1、與 raw 差 <=0.51
        d = distance_display(5.0, 1.0, 5.0, True,
                             display_nearest_m=4.54)
        self.assertEqual(d["display"], 4.5)
        self.assertLessEqual(abs(d["display"] - 5.0), 0.51)
        # uncertainty 向上捨入 0.1 不低報
        d = distance_display(5.0, 1.01, 0.0, True)
        self.assertGreaterEqual(d["uncertainty"], 1.01)
        self.assertAlmostEqual(
            d["uncertainty"] * 10,
            round(d["uncertainty"] * 10), places=6)

    def test_pip_label_composition_matrix(self):
        base = {"running": True, "enabled": True,
                "fresh": True, "precise": True,
                "accuracyM": 1.0, "headingAccuracyDeg": 5.0}
        # ok integer + side 後綴不取代前方、kind 降級
        label, short, kind, fresh = pip_road_label(dict(
            base, status="ok", distanceKind="integer",
            displayNearestM=5.0, uncertaintyM=1.0,
            sideDirection="right"))
        self.assertEqual(label, "入路約5m·留意＋右緣")
        self.assertEqual(kind, "degraded")
        # ok integer 無 side/遲滯 -> info（永不綠）
        self.assertEqual(pip_road_label(dict(
            base, status="ok", distanceKind="integer",
            displayNearestM=5.0, uncertaintyM=1.0))[2],
            "info")
        # 遲滯帶 integer 不白底
        self.assertEqual(pip_road_label(dict(
            base, status="ok", distanceKind="integer",
            displayNearestM=5.0, uncertaintyM=1.4,
            accuracyM=6.0))[2], "degraded")
        # poorGPS interval 保留區間+側邊，短句保守
        label, short, kind, _ = pip_road_label(dict(
            base, status="poorGPS", precise=False,
            distanceKind="interval", intervalLoM=2.0,
            intervalHiM=7.0, sideDirection="left"))
        self.assertEqual(label, "入路2–7m·誤差＋左緣")
        self.assertEqual(short, "入路可能近至2m·誤差")
        self.assertEqual(kind, "degraded")
        # lo=0
        label, short, _, _ = pip_road_label(dict(
            base, status="poorGPS", precise=False,
            distanceKind="interval", intervalLoM=0.0,
            intervalHiM=7.0))
        self.assertEqual(label, "入路可能腳邊–7m·誤差")
        self.assertEqual(short, "入路可能腳邊·誤差")
        # onRoad x side：onRoad 優先 unsafe
        label, _, kind, _ = pip_road_label(dict(
            base, status="onRoad", onRoad=True,
            distanceKind="onRoad", sideDirection="right"))
        self.assertIn("車道上", label)
        self.assertEqual(kind, "unsafe")
        # sideOnly 方向讀結構化欄位
        label, _, kind, _ = pip_road_label(dict(
            base, status="sideRoad",
            distanceKind="sideOnly", sideDirection="left"))
        self.assertEqual(label, "左側車路邊緣·留意")
        self.assertEqual(kind, "degraded")
        # poorGPS 無距離 / waiting / error 授權分流
        self.assertIn("定位差", pip_road_label(dict(
            base, status="poorGPS", precise=False,
            distanceKind="none"))[0])
        self.assertIn("未授權", pip_road_label(dict(
            base, status="error",
            authorizationIssue="denied"))[0])
        self.assertIn("精確定位關閉", pip_road_label(dict(
            base, status="waiting",
            authorizationIssue="reducedAccuracy"))[0])
        # 過期永不 info/白底
        label, _, kind, fresh = pip_road_label(dict(
            base, status="ok", fresh=False,
            distanceKind="integer", displayNearestM=5.0,
            uncertaintyM=1.0))
        self.assertEqual(kind, "degraded")
        self.assertFalse(fresh)
        self.assertIn("過期", label)

    def test_pip_layout_rect_matrix(self):
        # 640x360/320x180/200x120/160x90 x 長文案：
        # 矩形夾限不超窗、膠囊不撞 tilt、cap 避膠囊
        for (w, h) in [(640, 360), (320, 180),
                       (200, 120), (160, 90)]:
            banner = min(40, max(22, h * 0.16))
            ui = min(1, max(0.65, h / 300))
            ego_y = h - min(20, max(8, h * 0.055))
            scale = min(w / 8.4,
                        (ego_y - banner
                         - min(10, max(4, h * 0.025))) / 10.75)
            layout = pip_layout(
                w, h, banner, ui,
                tilt=(44 * ui, 22 * ui),
                corridor=(150 * ui, 18 * ui),
                capsule=(min(190 * ui, w - 32), 15 * ui),
                pad_x=8 * ui, pad_y=3 * ui,
                legend=(min(260 * ui, w - 24), 12 * ui),
                cap=(86 * ui, 15 * ui),
                cap_top=ego_y - 6 * scale - 28 * ui)
            for name, rect in layout.items():
                if rect is None:
                    continue
                x, y, rw, rh = rect
                self.assertGreaterEqual(x, 8, (w, h, name))
                self.assertLessEqual(x + rw, w - 8 + 0.01,
                                     (w, h, name))
                self.assertGreaterEqual(y, banner + 4 - 0.01,
                                        (w, h, name))
                self.assertLessEqual(y + rh, h - 4 + 0.01,
                                     (w, h, name))

    def test_swift_wiring(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        road = (root / "Sources/RoadAhead.swift").read_text()
        for needle in ("var displayNearestM",
                       "var uncertaintyM",
                       "var distanceKind",
                       "var intervalLoM",
                       "var sideDirection",
                       "var sideShallow",
                       "static func distanceDisplay",
                       's.distanceKind = "sideOnly"'):
            self.assertIn(needle, road)
        bridge = (root / "Sources/WebBridge.swift").read_text()
        for needle in ("var displayNearestM: Double?",
                       "var uncertaintyM: Double?",
                       "var distanceKind: String?",
                       "var sideDirection: String?",
                       "var sideShallow: Bool?",
                       "enum RoadSegmentPolygons",
                       "0, 30, 1)", "0, 100, 1)",
                       "abs(d - max($0, 0)) > 0.51"):
            self.assertIn(needle, bridge)
        engine = (root / "Sources/WarningEngine.swift") \
            .read_text()
        for needle in ("var pipDisplayState",
                       "var roadPillText",
                       "pipStatusText: String "
                       "{ pipDisplayState.fullText }",
                       "RoadSegmentPolygons.convert",
                       "roadLabelShort: pipRoad.shortLabel",
                       "roadFullText: pipRoad.fullText"):
            self.assertIn(needle, engine)
        # side 方向不從 statusText 猜左右
        pip_label = engine[engine.index(
            "private func pipRoadLabel()"):]
        pip_label = pip_label[:pip_label.index(
            "private func updatePiPWarningBanner")]
        self.assertNotIn('contains("左側")', pip_label)
        self.assertNotIn('contains("右側")', pip_label)
        self.assertNotIn(".prefix(24)", pip_label)
        pip = (root / "Sources/PiPController.swift").read_text()
        for needle in ("var roadExpiresAtUptime",
                       "var updatedAtUptime",
                       "func roadStaleAt",
                       "func isLiveAt",
                       "struct PiPRadarLayout",
                       "let headroomM = 0.75",
                       "drawnEdgeGrades",
                       "layout.reserveRects"):
            self.assertIn(needle, pip)
        # VO 覆寫行已刪、updateRadar 不補章
        self.assertNotIn(
            "accessibilityLabel = pendingRadar.roadLabel",
            pip)
        self.assertNotIn("stamped.updatedAt = Date()", pip)
        self.assertNotIn("var roadExpiresAt: Date?", pip)


class EvaluatePerfIncompleteDispatchI2(unittest.TestCase):
    """I2：evaluate perf 語意等價預濾＋派工退避＋
    舊投影/pending＋incomplete 兩級＋便宜併修。
    工作量以確定性計數斷言，不靠計時。"""

    CROSS = ([(-9, 5), (9, 5)], 4.0)

    def test_perf_spatial_cull_worst_case_bounded(self):
        # 256 條遠路（lat≈50）全 cull：records=0、
        # culled=全部段數、seen/angle 仍插（遲滯鏈）。
        ways = [([(50 + i * 0.01, j * 0.5)
                   for j in range(32)], 4.0)
                for i in range(256)]
        angle_state = {}
        result = evaluate_detail(ways, angle_state=angle_state)
        self.assertEqual(result["work"]["records"], 0)
        self.assertEqual(result["work"]["culled"], 256 * 31)
        self.assertIsNone(result["nearest"])
        self.assertEqual(len(angle_state), 0)  # mode None
        # 近路不被 cull 誤殺：同批加一條前方橫路
        result = evaluate_detail([self.CROSS] + ways[:255])
        self.assertAlmostEqual(result["nearest"], 3.0)
        self.assertGreater(result["work"]["culled"], 7000)

    def test_perf_covered_budget_fail_open_bounded(self):
        # 256 個 256 邊 area 表面、段落入比例小：
        # 邊測試預算封頂、超支 fail-open 不抑制。
        surfaces = []
        for k in range(1024):
            poly = [(8 * math.cos(2 * math.pi * i / 256),
                     5 + 8 * math.sin(2 * math.pi * i / 256))
                    for i in range(256)]
            surfaces.append((poly, "residential", None, 1.0,
                             poly_bbox(poly), []))
        budget = [COVERED_WORK_BUDGET]
        exhausted = [False]
        covered = centerline_covered_by_area(
            (-30, 12), (30, 12), "residential", surfaces,
            budget, exhausted, half_width_m=6.5)
        self.assertFalse(covered)  # fail-open 不漏路
        self.assertTrue(exhausted[0])
        spent = COVERED_WORK_BUDGET - budget[0]
        # 超支至多多花一次中點檢查（256 邊）
        self.assertLessEqual(spent, COVERED_WORK_BUDGET + 256)

    def test_perf_nearest_segments_bucket_bounded(self):
        # 512 段散布格點：近重複只比鄰格，檢查數
        # 遠小於全比 512^2/2。
        entries = []
        for i in range(256):
            lat = (i % 32) * 1.0 - 16
            fwd = (i // 32) * 1.0
            poly = [(lat, fwd), (lat + 0.4, fwd),
                    (lat + 0.4, fwd + 0.4), (lat, fwd + 0.4)]
            entries.append((float(i), poly, "default"))
            # 近重複偏移段：必落 centroid 鄰格被比對
            entries.append((float(i) + 0.5,
                            [(x + 0.05, y) for x, y in poly],
                            "default"))
        work = {}
        segs = nearest_segments(entries, work)
        self.assertEqual(len(segs), MAX_SEGMENTS)
        self.assertGreater(work["near_dup_checks"], 0)
        self.assertLess(work["near_dup_checks"], 512 * 20)

    def test_perf_covered_cache_hit_neighbor(self):
        # 鄰段擴展重查同段走 SegmentKey 快取。
        area = ([(2, 3), (5, 3), (5, 7), (2, 7)], 0, True,
                "area", "residential", [])
        road = ([(-9, 5), (9, 5), (0, 12)], 2.0,
                False, "default", "residential")
        result = evaluate_detail([area, road])
        self.assertIsNotNone(result["nearest"])
        self.assertGreaterEqual(
            result["work"]["covered_cache_hits"], 1)

    def test_incomplete_far_does_not_block_no_road(self):
        far, relevant = classify_incomplete(
            incomplete=True,
            dropped_nearest_dist_from_center_m=50.0,
            user_dist_from_center_m=10.0)
        self.assertEqual((far, relevant), (True, False))
        result = evaluate_detail(
            [], cache_incomplete=True,
            dropped_nearest_dist_from_center_m=50.0,
            user_dist_from_center_m=10.0)
        self.assertTrue(result["incomplete_far"])
        self.assertFalse(result["incomplete_relevant"])

    def test_incomplete_relevant_blocks_and_unknown(self):
        # 距離近、未知、way-only（只標 incomplete）
        # 皆 Relevant；stride 偏差分級。
        for kwargs in (
                {"incomplete": True,
                 "dropped_nearest_dist_from_center_m": 15.0,
                 "user_dist_from_center_m": 10.0},
                {"incomplete": True,
                 "dropped_nearest_dist_from_center_m": 100.0,
                 "relevance_unknown": True},
                {"incomplete": True}):
            far, relevant = classify_incomplete(**kwargs)
            self.assertTrue(relevant, kwargs)
        self.assertEqual(classify_incomplete(
            stride_max_deviation_m=0.2), (True, False))
        self.assertEqual(classify_incomplete(
            stride_max_deviation_m=0.5,
            stride_deviation_dist_from_center_m=50.0,
            user_dist_from_center_m=10.0), (True, False))
        self.assertEqual(classify_incomplete(
            stride_max_deviation_m=0.5), (False, True))
        result = evaluate_detail([], cache_incomplete=True)
        self.assertTrue(result["incomplete_relevant"])

    def test_incomplete_relevant_with_road_suffix_wiring(self):
        result = evaluate_detail(
            [self.CROSS], cache_incomplete=True)
        self.assertAlmostEqual(result["nearest"], 3.0)
        self.assertTrue(result["incomplete_relevant"])
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        # 有路維持狀態加後綴、無路 waiting＋suppression
        self.assertIn("·地圖不完整", swift)
        self.assertIn(
            "let incompleteNoRoad = "
            "evaluation.incompleteRelevant", swift)
        self.assertIn('incompleteNoRoad ? "incomplete"',
                      swift)
        self.assertIn("var incompleteFar: Bool", swift)
        self.assertIn("var incompleteRelevant: Bool", swift)

    def test_hole_overlimit_marked_incomplete(self):
        holes = [[(i, 4), (i + 0.5, 4), (i + 0.5, 4.5)]
                 for i in range(MAX_HOLES_PER_WAY + 1)]
        near_area = ([(-4, 3), (4, 3), (4, 9), (-4, 9)],
                     0, True, "area", "residential", holes)
        result = evaluate_detail([near_area])
        self.assertIsNone(result["nearest"])
        self.assertTrue(result["incomplete_relevant"])
        far_holes = [[(50 + i, 50), (50.5 + i, 50),
                      (50.5 + i, 50.5)]
                     for i in range(MAX_HOLES_PER_WAY + 1)]
        far_area = ([(46, 46), (54, 46), (54, 54), (46, 54)],
                    0, True, "area", "residential", far_holes)
        result = evaluate_detail(
            [far_area], heading_accuracy_deg=0.0)
        # 決策區＋邊距外已證明無關：跳過 clean 且
        # 沉默（不假 Far 也不 Relevant，不擋 noRoad）
        self.assertFalse(result["incomplete_far"])
        self.assertFalse(result["incomplete_relevant"])

    def test_dispatch_interval_and_completion_decision(self):
        # duty 退避 start-to-start：1.5×耗時、封頂2s
        self.assertEqual(
            evaluate_dispatch_interval_s(0.2, 0.05), 0.2)
        self.assertEqual(
            evaluate_dispatch_interval_s(0.2, 1.0), 1.5)
        self.assertEqual(
            evaluate_dispatch_interval_s(0.2, 5.0), 2.0)
        self.assertEqual(
            evaluate_dispatch_interval_s(1.0, 0.5), 1.0)
        # 分級：≤2 正常、2–5 降級、>5 skip；
        # global/local invalid 優先於錨點分級
        self.assertEqual(evaluation_completion_decision(
            False, False, 0.5), "publish")
        self.assertEqual(evaluation_completion_decision(
            False, False, 2.0), "publish")
        self.assertEqual(evaluation_completion_decision(
            False, False, 3.0), "publish_degraded")
        self.assertEqual(evaluation_completion_decision(
            False, False, 5.0), "publish_degraded")
        self.assertEqual(evaluation_completion_decision(
            False, False, 5.1), "skip_stale")
        self.assertEqual(evaluation_completion_decision(
            True, False, 0.1), "invalid_global")
        self.assertEqual(evaluation_completion_decision(
            False, True, 0.1), "invalid_local")
        self.assertEqual(evaluation_completion_decision(
            True, True, 9.0), "invalid_global")
        for decision, advances in (
                ("publish", True),
                ("publish_degraded", True),
                ("skip_stale", True),
                ("invalid_global", False),
                ("invalid_local", False)):
            self.assertEqual(
                completion_advances_latches(decision),
                advances)

    def test_pending_priority_and_backoff_wiring(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        complete = swift.split(
            "private func completeEvaluation(", 1)[1].split(
            "private func finishEvaluation(", 1)[0]
        # refresh 先行、再取 pending 算決策；整包
        # latch 注入 pending；invalid 不注入
        self.assertLess(
            complete.index("refreshLoadParams()"),
            complete.index("var pending ="))
        self.assertLess(complete.index("var pending ="),
                        complete.index("let decision ="))
        self.assertIn("pending.latch = latch", complete)
        self.assertIn("advanceLatches(", complete)
        self.assertIn("case .invalid(let reason):", complete)
        self.assertLess(
            complete.index("dispatchEvaluation(pending)"),
            complete.index("recompute(force: true)"))
        self.assertIn("invalidEvaluationFingerprint", complete)
        self.assertIn("invalidEvaluationBackoffUntil", complete)
        dispatch = swift.split(
            "private func dispatchEvaluation(", 1)[1].split(
            "private func scheduleEvaluationWakeup(", 1)[0]
        self.assertIn("evaluateDispatchIntervalS", dispatch)
        self.assertIn("scheduleEvaluationWakeup", dispatch)
        self.assertIn("lastEvaluateDurationS", dispatch)
        # resetRoadLatch 丟 pending 保留
        reset = swift.split(
            "private func resetRoadLatch(", 1)[1].split(
            "private func resetHysteresisState()", 1)[0]
        self.assertIn("pendingEvaluation = nil", reset)

    def test_empty_area_first_does_not_block(self):
        empty_area = ([], 0, True, "area", "residential", [])
        result = evaluate_detail([empty_area, self.CROSS])
        self.assertAlmostEqual(result["nearest"], 3.0)
        self.assertTrue(result["incomplete_relevant"])

    def test_touches_does_not_inherit_latch(self):
        contributor = [(-1, 5), (1, 5), (1, 5.3), (-1, 5.3)]
        touches = [(0, 5), (2, 5), (2, 5.3), (0, 5.3)]
        # 前方交集 0.3：進門檻 0.5 不過、退門檻 0.25 過
        quals = centerline_qualifying(
            [contributor, touches], keys=["a", "b"],
            latched={"b"})
        self.assertEqual(quals, [])
        quals = centerline_qualifying(
            [contributor, touches], keys=["a", "b"],
            latched={"a"})
        self.assertEqual(len(quals), 1)
        self.assertEqual(quals[0][3], [0])  # contributor
        self.assertIn(1, quals[0][4])  # touches 只顯示

    def test_hole_assigned_to_owning_lobe_only(self):
        # T 自觸兩 lobe（下 fwd2-6、上 fwd6-10），
        # 洞在上 lobe：下 lobe 照畫不被異地洞擋。
        ring = [(-4, 2), (4, 2), (4, 10), (-4, 10),
                (-4, 6), (4, 6)]
        hole = [(-1, 7), (1, 7), (1, 9), (-1, 9)]
        result = evaluate_detail(
            [(ring, 0, True, "area", "residential", [hole])])
        self.assertAlmostEqual(result["nearest"], 2.0)
        self.assertTrue(result["segs"])


class Q3IncompleteCoveredRegression(unittest.TestCase):
    """Q3 幾何 incomplete/covered 回歸：封死假
    noRoad/onRoad（下界誠實、未知 sticky、決策子段
    covered、tags 隔離、配額買回）。"""

    def test_no_bare_incomplete_assignment_static(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        # 裸賦值只准在 noteDropped/noteIncomplete 定義處
        # 各一處；其餘一律走下界/bbox 判級，不得洗 Far。
        self.assertEqual(swift.count("incomplete = true"), 1)
        self.assertEqual(
            swift.count("incompleteRelevant = true"), 1)
        self.assertEqual(swift.count("incompleteFar = true"), 1)
        self.assertNotIn("centerSq", swift)
        self.assertIn("way(r.roads); out tags qt;", swift)

    def test_overpass_ql_print_semicolons_static(self):
        # 2026-12-21 實測 error400：print 是獨立
        # statement，union/query 後少 `;` 直接 `out`
        # 伺服器回 parse error ';' expected。
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        self.assertIn("];); out geom qt;", swift)
        self.assertIn('~".",i]; out body qt;', swift)
        self.assertIn("way(r.roads); out tags qt;", swift)
        self.assertNotIn(";) out geom", swift)
        self.assertNotIn('~".",i] out body', swift)
        self.assertNotIn("way(r.roads) out tags", swift)

    def test_u_shape_protrusion_truncated_relevant(self):
        # U 型/長 way 前綴全在遠處、尾段凸出進決策區
        # 被截：全點 bbox 判級 Relevant，不假 Far。
        enu = [(50.0 + i * 0.01, 50.0) for i in range(299)] \
            + [(-5.0, 5.0), (5.0, 5.0)]
        result = evaluate_detail(
            [(enu, 6.0, False, "default", "residential")],
            heading_accuracy_deg=0.0)
        self.assertTrue(result["incomplete_relevant"])
        self.assertFalse(result["incomplete_far"])

    def test_area_prefix_far_tail_near_relevant(self):
        ring = [(50.0, 50.0), (54.0, 50.0), (54.0, 54.0),
                (50.0, 54.0)] * 80 + [(-4.0, 3.0), (4.0, 3.0),
                                       (4.0, 9.0), (-4.0, 9.0)]
        result = evaluate_detail(
            [(ring, 0, True, "area", "residential", [])],
            heading_accuracy_deg=0.0)
        self.assertTrue(result["incomplete_relevant"])

    def test_trunk_half_width_lower_bound(self):
        expand = 13.0 / 2 * MITER_LIMIT_RATIO
        far_bound = enu_bbox_lower_bound(
            [(30.0, 0.0), (40.0, 0.0)], expand)
        self.assertAlmostEqual(far_bound, 13.75)
        self.assertEqual(classify_incomplete(
            incomplete=True,
            dropped_nearest_dist_from_center_m=far_bound),
            (True, False))
        near_bound = enu_bbox_lower_bound(
            [(25.0, 0.0), (40.0, 0.0)], expand)
        self.assertAlmostEqual(near_bound, 8.75)
        self.assertEqual(classify_incomplete(
            incomplete=True,
            dropped_nearest_dist_from_center_m=near_bound),
            (False, True))
        # area 環不扣半寬：bbox 距離即下界
        self.assertAlmostEqual(enu_bbox_lower_bound(
            [(30.0, 0.0), (40.0, 0.0)], 0.0), 30.0)

    def test_unknown_sticky_not_washed_by_far_drop(self):
        far, relevant = classify_incomplete(
            incomplete=True,
            dropped_nearest_dist_from_center_m=100.0,
            relevance_unknown=True)
        self.assertTrue(relevant)
        self.assertFalse(far)
        # stride 偏差未知（inf 編碼）同樣 sticky
        self.assertEqual(classify_incomplete(
            stride_max_deviation_m=math.inf), (False, True))
        # stride 偏差實算：省略點到弦最大偏差
        dev, dist = stride_deviation(
            [(0.0, 0.0), (3.0, 4.0), (10.0, 0.0)], [0, 2])
        self.assertAlmostEqual(dev, 4.0)
        self.assertAlmostEqual(dist, 5.0)

    def test_heading_accuracy_wedge_relevant(self):
        box = (3.0, 4.0, 4.0, 6.0)
        self.assertFalse(bbox_intersects_decision(box, 0.0, 0.0))
        self.assertTrue(bbox_intersects_decision(box, 0.0, 20.0))
        # heading 未知保守圓盤，不假 Far
        self.assertTrue(bbox_intersects_decision(box, 0.0, None))
        holes = [[(2.5, 4.5), (3.0, 4.5), (3.0, 5.0)]
                 for _ in range(MAX_HOLES_PER_WAY + 1)]
        area = ([(2.0, 4.0), (4.0, 4.0), (4.0, 6.0),
                 (2.0, 6.0)], 0, True, "area",
                "residential", holes)
        result = evaluate_detail(
            [area], heading_accuracy_deg=20.0)
        self.assertTrue(result["incomplete_relevant"])
        result = evaluate_detail(
            [area], heading_accuracy_deg=0.0)
        self.assertTrue(result["incomplete_far"])
        self.assertFalse(result["incomplete_relevant"])

    def test_bowtie_isolated_near_relevant_not_no_road(self):
        bowtie = [(-4.0, 2.0), (4.0, 10.0), (4.0, 2.0),
                  (-4.0, 10.0)]
        lobes, discarded = clean_area_polygons_detailed(
            bowtie, budget=[0])
        self.assertEqual(lobes, [])
        self.assertTrue(discarded)
        # 近決策區整環隔離（超量）標 Relevant，不宣稱
        # noRoad；零面積退化環 discarded=False。
        ring = bowtie * 300
        result = evaluate_detail(
            [(ring, 0, True, "area", "residential", [])],
            heading_accuracy_deg=0.0)
        self.assertIsNone(result["nearest"])
        self.assertTrue(result["incomplete_relevant"])
        _lobes, discarded = clean_area_polygons_detailed(
            [(0.0, 5.0), (1.0, 5.0), (2.0, 5.0)])
        self.assertFalse(discarded)

    def test_covered_behind_80pct_front_retained(self):
        # 長段 80% 身後在 area 內、前方跨走廊：
        # 決策子段比例為 0，不得整段抑制。
        behind = [(-5.0, -40.0), (5.0, -40.0), (5.0, -8.0),
                  (-5.0, -8.0)]
        surfaces = [(behind, "residential", (0.0, 1.0), 3.2,
                     poly_bbox(behind), [], True)]
        self.assertFalse(centerline_covered_by_area(
            (0.0, -40.0), (0.0, 10.0), "residential",
            surfaces, half_width_m=2.0))
        result = evaluate_detail([
            (behind, 0, True, "area", "residential", []),
            ([(-9.0, 5.0), (9.0, 5.0)], 6.0, False,
             "default", "residential")])
        self.assertAlmostEqual(result["nearest"], 2.0)

    def test_diagonal_area_no_double_veto(self):
        # 不合格斜交 area（eligible=False）即使全覆蓋
        # 也不抑制中心線。
        poly = [(-5.0, -5.0), (5.0, -5.0), (5.0, 15.0),
                (-5.0, 15.0)]
        surfaces = [(poly, "residential", (0.0, 1.0), 2.0,
                     poly_bbox(poly), [], False)]
        self.assertFalse(centerline_covered_by_area(
            (0.0, 0.0), (0.0, 10.0), "residential",
            surfaces, half_width_m=2.0))
        # 同幾何 eligible 且同等級全覆蓋才抑制
        surfaces[0] = surfaces[0][:6] + (True,)
        self.assertTrue(centerline_covered_by_area(
            (0.0, 0.0), (0.0, 10.0), "residential",
            surfaces, half_width_m=2.0))

    def test_covered_unknown_on_road_fail_closed(self):
        side = ([(-5.0, 2.0), (5.0, 2.0), (5.0, 5.0),
                 (-5.0, 5.0)], 0, True, "area",
                "residential", [])
        road = ([(0.0, -5.0), (0.0, 5.0)], 6.0, False,
                "default", "residential")
        result = evaluate_detail(
            [side, road], covered_work_budget=0)
        self.assertTrue(result["incomplete_relevant"])
        self.assertFalse(result["on_road"])

    def test_tags_invalid_isolated_and_member_miss(self):
        bad = {"type": "way", "id": 1, "tags": ["highway"],
               "geometry": [(-5.0, 5.0), (5.0, 5.0)]}
        good = {"type": "way", "id": 2,
                "tags": {"highway": "residential"},
                "geometry": [(-5.0, 6.0), (5.0, 6.0)]}
        ways, _rels, incomplete, tags_by_id = \
            select_elements([bad, good])
        self.assertEqual([w["id"] for w in ways], [2])
        self.assertTrue(incomplete)
        self.assertNotIn(1, tags_by_id)
        self.assertIsNone(resolve_member_tags(
            {"ref": 99}, tags_by_id))
        self.assertIsNone(resolve_member_tags(
            {"ref": 2, "tags": "bad"}, tags_by_id))
        # 成員 tags 不明 relation 隔離，中心線照常
        self.assertEqual(relation_road_rings(
            {"type": "multipolygon",
             "area:highway": "residential"},
            [("outer", None,
              [(-5.0, 3.0), (5.0, 3.0), (5.0, 9.0),
               (-5.0, 9.0), (-5.0, 3.0)])]), [])

    def test_quota_ineligible_and_parent_no_intersection(self):
        footways = [{"type": "way", "id": 100 + i,
                     "tags": {"highway": "footway"},
                     "geometry": [(-5.0, 3.0), (5.0, 3.0)]}
                    for i in range(20)]
        road = {"type": "way", "id": 2,
                "tags": {"highway": "residential"},
                "geometry": [(-5.0, 20.0), (5.0, 20.0)]}
        ways, _rels, incomplete, _ = select_elements(
            footways + [road], max_ways=1)
        self.assertEqual([w["id"] for w in ways], [2])
        self.assertFalse(incomplete)
        parent = {"type": "relation", "id": 7,
                  "tags": {"type": "route",
                           "motorcycle": "no"},
                  "members": [{"type": "way", "ref": 999,
                               "role": ""}]}
        _ways, rels, incomplete, _ = select_elements(
            [parent, road])
        self.assertEqual(rels, [])
        self.assertFalse(incomplete)

    def test_ownerless_hole_no_on_road(self):
        # 洞跨 lobe/歸屬不明套相交 lobe 扣除，島上
        # 不宣稱 onRoad 且標 Relevant。
        ring = [(-4.0, -4.0), (4.0, -4.0), (4.0, 4.0),
                (-4.0, 4.0)]
        hole = [(-1.0, -1.0), (6.0, -1.0), (6.0, 1.0),
                (-1.0, 1.0)]
        result = evaluate_detail(
            [(ring, 0, True, "area", "residential", [hole])],
            heading_accuracy_deg=0.0)
        self.assertFalse(result["on_road"])
        self.assertTrue(result["incomplete_relevant"])


class Q4StateDispatchQuery(unittest.TestCase):
    """Q4 狀態/派工/查詢：duty 退避、完成決策分級、
    LatchState 打包、backoff 重啟、Retry-After
    way-only、速度不可信 floor、靜止死區、course
    相對品質、failure 信箱不對稱。"""

    @staticmethod
    def swift():
        return (pathlib.Path(__file__).resolve().parent.parent
                / "Sources" / "RoadAhead.swift").read_text()

    def test_duty_cap_simulation(self):
        # start-to-start 模擬：耗時≤1.33s duty≤66%；
        # 更慢封頂2s（投影不被 completion+耗時拖死）。
        for duration in (0.1, 0.35, 0.5, 1.0, 1.33):
            interval = evaluate_dispatch_interval_s(
                0.2, duration)
            starts = [i * interval for i in range(20)]
            busy = sum(duration for _ in starts)
            span = starts[-1] + interval
            self.assertLessEqual(busy / span, 0.67, duration)
        self.assertEqual(
            evaluate_dispatch_interval_s(0.2, 3.0), 2.0)
        # recompute 節流與 duty 拆開：recompute 只
        # load 間隔，duty 只在 dispatch 閘門。
        swift = self.swift()
        recompute = swift.split(
            "private func recompute(force:", 1)[1].split(
                "private func recomputeNow()", 1)[0]
        self.assertIn(
            "let effectiveInterval = load.recomputeIntervalS",
            recompute)
        self.assertNotIn("evaluateDispatchIntervalS", recompute)
        dispatch = swift.split(
            "private func dispatchEvaluation(", 1)[1].split(
                "private func scheduleEvaluationWakeup(", 1)[0]
        self.assertIn("evaluateDispatchIntervalS", dispatch)
        # dispatch 入口 guard running/gen/epoch/seq
        for needle in ("guard running, ctx.generation == generation",
                       "ctx.epoch == evaluationEpoch",
                       "ctx.seq == evaluationSeq",
                       'reason: "superseded"'):
            self.assertIn(needle, dispatch)

    def test_refresh_order_critical_no_pending_dispatch(self):
        swift = self.swift()
        complete = swift.split(
            "private func completeEvaluation(", 1)[1].split(
                "private func finishEvaluation(", 1)[0]
        # 先 refreshLoadParams 再取 pending 算 valid：
        # critical 轉換先清 pending/epoch。
        self.assertLess(
            complete.index("refreshLoadParams()"),
            complete.index("var pending ="))
        self.assertLess(
            complete.index("var pending ="),
            complete.index("let decision ="))
        # globalGate 分支丟 pending＋force recompute，
        # 不派 pending；派 pending 只 publish/skip/local
        global_branch = complete.split(
            "case .globalGate:", 1)[1].split(
                "case .localStale:", 1)[0]
        self.assertNotIn("dispatchEvaluation(pending)",
                         global_branch)
        self.assertIn("recompute(force: true)", global_branch)
        self.assertEqual(
            complete.count("dispatchEvaluation(pending)"), 3)
        # valid 含目前 spatial/center/ways 一致性
        for needle in ("spatialCurrentlyValid",
                       "ctx.centerLat", "ctx.lastSuccessAt",
                       "lastSuccessAt != ctx.lastSuccessAt"):
            self.assertIn(needle, complete)

    def test_skip_advances_latch_chain_invalid_no_inject(self):
        # skip/publish 同走 advance_latches 整包推進：
        # 第一輪進路延伸，第二輪退出帶借閂續存。
        latch = empty_latch_state()
        latch, precise, has_road, extended, shown = \
            advance_latches(latch, "trig1", 5.0, False,
                            (1, False), 3.0, 10.0, 100.0)
        self.assertTrue(precise and has_road and extended)
        self.assertEqual(shown, 5.0)
        self.assertEqual(latch["trigger"], "trig1")
        latch2, _p, has_road2, extended2, _s = \
            advance_latches(latch, "trig2", 10.2, False,
                            (1, False), 3.0, 10.0, 101.0)
        self.assertTrue(has_road2 and extended2)
        # 換路段不借舊閂：新路 10.2 須重進 9.5
        _l, _p, has_road3, _e, _s = advance_latches(
            latch, "trig3", 10.2, False, (2, False),
            3.0, 10.0, 101.0)
        self.assertFalse(has_road3)
        # invalid 不推進、不注入（決策層＋接線層）
        self.assertFalse(completion_advances_latches(
            evaluation_completion_decision(True, False, 0.1)))
        swift = self.swift()
        complete = swift.split(
            "private func completeEvaluation(", 1)[1].split(
                "private func finishEvaluation(", 1)[0]
        invalid_branch = complete.split(
            "case .invalid(let reason):", 1)[1]
        self.assertNotIn("pending.latch", invalid_branch)
        self.assertNotIn("advanceLatches(", invalid_branch)
        self.assertEqual(
            complete.count("pending.latch = latch"), 2)

    def test_old_projection_grading(self):
        self.assertEqual(evaluation_completion_decision(
            False, False, 2.0), "publish")
        self.assertEqual(evaluation_completion_decision(
            False, False, 4.9), "publish_degraded")
        self.assertEqual(evaluation_completion_decision(
            False, False, 5.1), "skip_stale")
        swift = self.swift()
        finish = swift.split(
            "private func finishEvaluation(", 1)[1].split(
                "private func waitingInfo(", 1)[0]
        # 降級發布：無 polygon/無距離/waiting 文案/
        # 錨點不洗新鮮度
        for needle in ("if degraded {", "s.segments = []",
                       "s.nearestRoadM = nil",
                       's.status = "waiting"',
                       "投影資料較舊",
                       "s.updatedUptime = ctx.anchor"):
            self.assertIn(needle, finish)
        # skip 無 pending 主動 waiting+recompute(force)
        complete = swift.split(
            "private func completeEvaluation(", 1)[1].split(
                "private func finishEvaluation(", 1)[0]
        skip_branch = complete.split(
            "case .skipStale:", 1)[1].split(
                "case .invalid(let reason):", 1)[0]
        self.assertIn("投影資料過期，等待新輸入", skip_branch)
        self.assertIn("recompute(force: true)", skip_branch)
        self.assertIn("pending.latch = latch", skip_branch)

    def test_global_backoff_restart_not_bypassed(self):
        # 重啟 lastAttempt 未持久化恆衰減：streak 可
        # 重置，未到期 global backoff 不得清。
        self.assertEqual(
            penalty_decay_action(-1e9, 1000.0, 120.0),
            (True, False))
        self.assertEqual(
            penalty_decay_action(-1e9, 1000.0, 0.0),
            (True, True))
        self.assertEqual(
            penalty_decay_action(900.0, 1000.0, 120.0),
            (False, False))
        swift = self.swift()
        decay = swift.split(
            "private func applyPenaltyDecay()", 1)[1].split(
                "private func startPathMonitor()", 1)[0]
        self.assertIn("penaltyDecayAction(", decay)
        self.assertIn(
            "guard action.clearGlobalBackoff else { return }",
            decay)
        # consume-once marker 持久化＋record 只延長
        for needle in ("persistedGlobalBackoffConsumed",
                       '"consumed": persistedGlobalBackoffConsumed',
                       "backoffUntil = max(backoffUntil,"):
            self.assertIn(needle, swift)

    def test_retry_after_no_degrade_requery(self):
        # Retry-After>0 不立即降級（同站換站都不行）
        self.assertFalse(should_degrade_to_way_only(
            400, False, False, retry_after_s=60.0))
        self.assertFalse(should_degrade_to_way_only(
            504, False, False, retry_after_s=5.0))
        self.assertFalse(should_degrade_to_way_only(
            200, True, False, retry_after_s=5.0))
        self.assertTrue(should_degrade_to_way_only(
            400, False, False, retry_after_s=0.0))
        self.assertTrue(should_degrade_to_way_only(
            400, False, False))
        swift = self.swift()
        # 走 handleQueryFailure 後設 way-only 意圖，
        # notBefore=退避到期；floor 未滿延後意圖；
        # load snapshot floor 傳入 startQuery。
        self.assertIn(
            "self.wayOnlyNotBefore = self.backoffUntil",
            swift)
        self.assertIn(
            "self.wayOnlyNotBefore =\n"
            "                            self.lastAttemptAt + loadFloorS",
            swift)
        self.assertIn("loadFloorS: load.queryIntervalFloorS",
                      swift)
        self.assertIn("pendingWayOnlyIntent", swift)

    def test_spatial_invalid_3s_recovers_stationary(self):
        base = dict(last_success_at=170.0, moved_m=19.0,
                    accuracy_m=0.0,
                    speed_mps=0.1, speed_accuracy_mps=0.2,
                    spatial_valid=False,
                    move_candidate_age_s=3.0,
                    move_candidate_new_fix=True)
        # 遲滯帶 19m 未達靜止觸發 24.5：失效<3s 不查
        self.assertFalse(should_query(
            now=200.0, last_attempt_at=100.0,
            spatial_invalid_age_s=2.9, **base))
        # 持續≥3s＋候選確認＋冷卻滿：恢復查詢
        self.assertTrue(should_query(
            now=200.0, last_attempt_at=100.0,
            spatial_invalid_age_s=3.0, **base))
        # 候選未確認不查；冷卻30s 未滿不查
        self.assertFalse(should_query(
            now=200.0, last_attempt_at=100.0,
            spatial_invalid_age_s=3.0,
            **{**base, "move_candidate_age_s": 0.0,
               "move_candidate_new_fix": False}))
        self.assertFalse(should_query(
            now=129.0, last_attempt_at=100.0,
            spatial_invalid_age_s=3.0,
            **{**base, "last_success_at": 100.0}))
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0,
            spatial_invalid_age_s=3.0,
            **{**base, "last_success_at": 100.0}))
        # 靜止觸發本身不降低
        self.assertEqual(
            effective_move_trigger_m(0.0, True), 25.0)

    def test_course_relative_quality_and_query_gate(self):
        # 磁北羅盤（含+25）course24 可進；精確羅盤
        # 擋粗 course；絕對門檻不降低（見 course 組）。
        self.assertTrue(course_usable_for_query(25.0, False, 1.0))
        self.assertFalse(course_usable_for_query(30.0, False, 1.0))
        self.assertTrue(course_usable_for_query(30.0, True, 1.0))
        self.assertFalse(course_usable_for_query(20.0, False, 6.0))
        self.assertTrue(course_usable_for_query(20.0, False, 5.0))
        swift = self.swift()
        maybe = swift.split(
            "private func maybeQuery(", 1)[1].split(
                "private func startQuery(", 1)[0]
        self.assertIn("courseUsableForQuery(", maybe)
        self.assertIn("latched: courseState.useCourse", maybe)

    def test_failure_mailbox_asymmetry(self):
        # full 不被 headingOnly 覆蓋，兩者都套用
        box = CallbackMailboxMirror()
        box.offer_failure(False, 100.0)
        box.offer_failure(True, 101.0)
        kinds = [k for k, _p in box.take()]
        self.assertEqual(
            kinds, ["locationFailure", "headingFailure"])
        box = CallbackMailboxMirror()
        box.offer_failure(True, 100.0)
        box.offer_failure(False, 101.0)
        kinds = [k for k, _p in box.take()]
        self.assertEqual(
            kinds, ["headingFailure", "locationFailure"])
        # 時間閘：failure 前 location 丟棄計數，
        # failure 後新 location 保留恢復
        box = CallbackMailboxMirror()
        box.offer("location", (99.0, "old"))
        box.offer_failure(False, 100.0)
        kinds = [k for k, _p in box.take()]
        self.assertEqual(kinds, ["locationFailure"])
        self.assertEqual(
            box.drop_counts.get("preFailureLocation"), 1)
        box = CallbackMailboxMirror()
        box.offer_failure(False, 100.0)
        box.offer("location", (101.0, "new"))
        kinds = [k for k, _p in box.take()]
        self.assertEqual(kinds, ["locationFailure", "location"])
        # heading 受兩種 failure 把關；location 不受
        # headingFailure 把關（不對稱）
        box = CallbackMailboxMirror()
        box.offer("heading", (99.0, "old"))
        box.offer("location", (99.0, "loc"))
        box.offer_failure(True, 100.0)
        kinds = [k for k, _p in box.take()]
        self.assertEqual(kinds, ["location", "headingFailure"])
        self.assertEqual(
            box.drop_counts.get("preFailureHeading"), 1)
        # Swift 接線：兩槽＋時間閘計數＋anchor 不推
        swift = self.swift()
        for needle in ("locationFailure", "headingFailure",
                       "preFailureLocation",
                       "preFailureHeading",
                       "headingFailureAt"):
            self.assertIn(needle, swift)

    def test_untrusted_speed_floor_and_waiting_retry(self):
        # 速度不可信達觸發：間隔封頂 floor，查詢在
        # 空間失效前發出（不推導位移速度）。
        schedule = query_schedule(
            now=200.0, last_attempt_at=100.0,
            last_success_at=150.0, moved_m=15.0,
            load_interval_s=18.0, load_floor_s=8.0,
            move_candidate_age_s=3.0,
            move_candidate_new_fix=True)
        self.assertEqual(schedule[1], 8.0)
        self.assertTrue(schedule[0])
        # waiting retryIn 取最大項不低報
        self.assertEqual(waiting_next_query_in_s(
            5.0, 42.0, 3.0, 10.0, 0.0), 42.0)
        self.assertEqual(waiting_next_query_in_s(
            5.0, 0.0, 0.0, 0.0, 0.0), 5.0)
        swift = self.swift()
        waiting = swift.split(
            "private func waitingInfo(", 1)[1].split(
                "private func emit(", 1)[0]
        self.assertIn("waitingNextQueryInS(", waiting)
        self.assertIn("wayOnlyNotBefore - netNow", waiting)

    def test_cheap_p2_wiring(self):
        swift = self.swift()
        # pendingState generation 把關
        self.assertIn("pendingStateGeneration == generation",
                      swift)
        self.assertIn("pendingStaleGeneration", swift)
        # failure/heading/expired 文案「資料過期」一致
        for needle in ("定位失敗，資料過期",
                       "朝向資料過期或不明",
                       "定位資料過期"):
            self.assertIn(needle, swift)
        # hold floor 身分綁定＋不延長 hold
        self.assertEqual(display_basis(
            100.0, 110.0, road_id=(1, False),
            prev_road_id=(1, False)), 103.0)
        self.assertEqual(display_basis(
            100.0, 110.0, road_id=(2, False),
            prev_road_id=(1, False)), 100.0)
        # query TTL 自到達起算註明＋critical 取消在途
        self.assertIn("cache TTL 自回應到達起算", swift)
        refresh = swift.split(
            "private func refreshLoadParams()", 1)[1].split(
                "func start()", 1)[0]
        self.assertIn("transport.cancel(); task = nil",
                      refresh)


if __name__ == "__main__":
    unittest.main(verbosity=2)
