#!/usr/bin/env python3
"""前方車路幾何合成測試（鏡像 RoadAhead.evaluate / accept /
widthEstimate 與 RoadAheadService 過期/重查邏輯）。

鏡像設計（Swift 需同步，否則本檔只是規格）：
1. 最近邊距離：走廊中心線（lat=0）與路面多邊形交集的入路
   距離 nearest = max(0, 交集區間近端 fwd)，回報至退出門檻
   10.5m。舊法裁到走廊 ±0.9m 取 min fwd，斜交時取到走廊
   側緣而低報（人沿中心線還沒走到那點），只擦走廊側邊、
   中心線沒進路也觸發。擦邊門檻：同一 way 相鄰路段交集先
   合併（節點切段不誤判），合併區間長 ≥0.5m 且多邊形嚴格
   跨中心線兩側才觸發；只擦角落/邊恰壓中心線不報。已在
   路面內（onRoad）者即使交集短也 near=0 照畫。顯示多邊形
   不裁到走廊（只算距離/觸發）。
2. 寬度：width:carriageway/width 實測（單位解析、1.8–60m
   合理範圍，不再 clamp 25 低估寬路）> est_width 推估
   （另須與車道/等級參考寬同量級 0.25–3.5 倍）>
   max(lanes×法規車道寬, 等級預設) > 等級預設；無效標籤
   往下 fallback。oneway/分隔單向車道面：trunk/primary/
   secondary/tertiary 雙向預設取半（_link 與巷道實寬不減）。
   來源（width/est_width/lanes/default）全程保留供 log/文案。
   等級預設
   為原預設與法規下限推估取最大值：trunk13/primary12/
   secondary10/tertiary7/unclassified5.6/service5.6/
   residential4.5/living_street4，_link 取所屬等級半寬下限4.5。
   法規車道寬：trunk3.25、primary/secondary/tertiary3.0、其餘2.8。
3. 分類：service / living_street 納入車路；停車場排除
   （service=parking_aisle 或 amenity=parking），其餘既有排除不變
   （tunnel/covered/bridge/layer≠0/access=no|private/motor_vehicle=no）。
   注意 Overpass 查詢 regex 也要同步加 service|living_street。
4. 快取（統一 TTL 60s）：顯示可用期限與靜止重查期限同一個
   cacheTTLS，age≤60s 可用、>60 過期（不畫、縮回 6m）且
   立刻可重查，不再有 60–120s 死區。失敗不寫快取（不更新
   成功時間/查詢中心/幾何，只記 attempt 節流＋backoff），
   退避結束或 TTL 到期由 1s 計時器主動重試，不靠定位回呼
   （定位太舊 >TTL 不拿舊座標查）。空間過期：離查詢中心
   >20m（查詢半徑30−顯示10）前方已超出查詢覆蓋，舊幾何
   判 waiting 不判假 noRoad。移動觸發/最小間隔見第10點、
   GPS 精度≤20m、backoff 未到期不查。
5. area:highway 多邊形與中心線都評估，nearest 取最近邊最小
   者；area 命中不全域 return（遠處 area 不得藏近處巷道）。
6. 顯示段封頂 24：先全掃收集全部候選（area＋中心線），依
   最近邊距離排序取最近 24 段；不可按 Overpass 順序先到先截，
   否則最近的路面可能被擠掉不畫。
7. 平行/淺角（夾角<35°）不再一律抑制：路面多邊形切入前方
   走廊 ±0.9m 就入候選（已在車道 near=0、前方同向車道、
   Y 型匯入、淺角穿越），最近邊/觸發再由中心線交集判定
   （第1點，只擦走廊側邊不觸發）。35–55° 斜交放寬入廊：
   不須完整橫跨走廊，與走廊 lat 重疊≥0.9m（半個走廊寬、
   至少觸及中線）即入候選。35°/55° 邊界帶角度遲滯（每路段
   狀態跨輪保留）：淺角已觸發升至40°才解除、橫切已觸發
   退至50°才解除、斜交重疊退至0.45m才解除，朝向抖動
   跨硬邊界不閃爍。Swift 狀態鍵=OSM id+段序+端點指紋，
   鏡像以 (way序, 段序) 代替；未傳 angle_state=每輪全新。
8. 精度/車路門檻遲滯與距離分級：精度進入 GPS≤5m/朝向
   ≤15°、退出 6.5m/20°；車路進入最近邊≤9.5m、退出
   >10.5m，消失後顯示延伸 hold 3s 才縮回（hold 內回
   ≤10.5m 直接恢復，evaluate 回報至 10.5m 不截斷）。距離文案禁止 0.1m 假精確：不確定度
   hypot(GPS誤差, 距離×sin(朝向誤差)) 精確且≤1.5m 才報
   整數，其餘報整數區間，>10m/朝向誤差未知無法定距。
   不精確（含沒查到路）狀態 poorGPS，主畫面膠囊在
   rangeM=6 時仍可見（bridge.js roadStatusVisible）。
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
10. Overpass 降頻/限流/熔斷/備援：最小間隔12s（≤5次/分）、
   移動觸發15m 且位移須超過 GPS 誤差半徑（上限18m<
   空間有效20m），靜止抖動不狂查。Retry-After 收
   delta-seconds 與 HTTP-date，夾上限300s，負/NaN/inf
   視為沒給。失敗指數退避10→20→40…夾300s＋0–25%抖動，
   連敗≥3熔斷至少60s、退避後單次探測、成功閉合；
   429 下限60s。主站失敗（傳輸/200不可用/408/429/5xx）
   輪替備援站，但退避全域先行，不繞限流；關閉開關不
   重置退避/熔斷/節流（只清座標與快取）。
OSM 過濾矩陣（第19項）：正規化（key/列舉值大小寫、空白、
   連字號）後判定；access 階層 access<vehicle<motor_vehicle
   <motorcycle 最特定者決定有效機車權限，方向標籤逐向、
   任一向一般可走才收，受限值含 destination/delivery/
   customers/permit 等（access=destination 有效值即
   destination，一併排除，推翻舊「access=destination 收」）；
   條件標籤不評估時間，限制型條件同等以上特定度即排除、
   許可型條件不救援無條件限制；bridge/tunnel/covered/
   indoor/location 變體與 layer/level 非零或不可解析值
   一律非地面排除；relation 只收 multipolygon 路面
   （outer 拼接、inner 不畫），其他 relation 的限制標籤
   併入成員 way，轉彎限制 relation 不刪路。QL 同步查
   relation 路面與帶限制標籤的父 relation，regex 不分
   大小寫且容忍空白/living-street 變體。
"""
import math, pathlib, re, unittest
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime

CORRIDOR_HALF = 0.9
CENTERLINE_MIN_OVERLAP_M = 0.5
ROAD_ENTER_M = 9.5
ROAD_EXIT_M = 10.5
ROAD_HOLD_S = 3.0
CACHE_TTL_S = 60.0
QUERY_RADIUS_M = 30.0
DISPLAY_ROAD_M = 10.0
CACHE_VALID_RADIUS_M = QUERY_RADIUS_M - DISPLAY_ROAD_M
QUERY_MIN_INTERVAL_S = 12.0
QUERY_MOVE_TRIGGER_M = 15.0
QUERY_MOVE_TRIGGER_MAX_M = 18.0
BACKOFF_BASE_S = 10.0
BACKOFF_MAX_S = 300.0
RETRY_AFTER_MAX_S = 300.0
CIRCUIT_OPEN_STREAK = 3
CIRCUIT_OPEN_MIN_S = 60.0
ENDPOINTS = ["https://overpass-api.de/api/interpreter",
             "https://overpass.kumi.systems/api/interpreter"]
GPS_QUERY_MAX_ACCURACY_M = 20.0
GPS_FIX_MAX_AGE_S = 5.0
GPS_ENTER_ACCURACY_M = 5.0
GPS_EXIT_ACCURACY_M = 6.5
HEADING_ENTER_ACCURACY_DEG = 15.0
HEADING_EXIT_ACCURACY_DEG = 20.0

CAR_HIGHWAYS = {
    "trunk", "trunk_link", "primary",
    "primary_link", "secondary", "secondary_link", "tertiary",
    "tertiary_link", "unclassified", "residential",
    "service", "living_street",
}

def to_user(e, n, heading):
    h = math.radians(heading)
    return (e*math.cos(h)-n*math.sin(h), e*math.sin(h)+n*math.cos(h))

def centerline_intervals(poly):
    """中心線 lat=0 與多邊形交集區間（鏡像 Swift
    centerlineIntervals）：邊跨 lat=0 內插交點，排序兩兩
    配對（even-odd，非凸多邊形可有多段）。"""
    if len(poly) < 3:
        return []
    crossings = []
    for prev, cur in zip(poly, poly[1:] + poly[:1]):
        if (prev[0] < 0) != (cur[0] < 0):
            t = (0 - prev[0]) / (cur[0] - prev[0])
            crossings.append(prev[1] + t * (cur[1] - prev[1]))
    crossings.sort()
    return [(crossings[j], crossings[j + 1])
            for j in range(0, len(crossings) - 1, 2)]

def centerline_qualifying(polys, max_m=ROAD_EXIT_M):
    """合格交集區間（鏡像 Swift centerlineQualifying）：
    相鄰路段交集合併後，區間長 ≥0.5m（擦角不觸發）、
    多邊形嚴格跨中心線兩側（邊壓中心線不觸發）、伸到
    前方且近端 ≤max_m。回傳 (near, lo, hi, poly_idx)。"""
    hits = []
    for idx, poly in enumerate(polys):
        for lo, hi in centerline_intervals(poly):
            hits.append((lo, hi, idx))
    hits.sort(key=lambda h: h[0])
    merged = []
    for lo, hi, idx in hits:
        if merged and lo <= merged[-1][1] + 1e-9:
            mlo, mhi, midx = merged[-1]
            merged[-1] = (mlo, max(mhi, hi),
                          midx if idx in midx else midx + [idx])
        else:
            merged.append((lo, hi, [idx]))
    out = []
    for lo, hi, idxs in merged:
        if hi < 0 or hi - lo < CENTERLINE_MIN_OVERLAP_M \
                or lo > max_m:
            continue
        # 節點恰在中心線時相鄰段邊壓中心線、本身無交集，
        # 但它是同一路面跨到另一側的證據，也要畫：邊在
        # 區間 fwd 範圍內觸及 lat=0 者併入。
        idxs = list(idxs)
        for i, poly in enumerate(polys):
            if i in idxs:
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
        lats = [pt[0] for i in idxs for pt in polys[i]]
        if not (min(lats) < 0 and max(lats) > 0):
            continue
        out.append((max(0.0, lo), lo, hi, idxs))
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
                out.append((prv[0] + t * (cur[0] - prv[0]),
                            prv[1] + t * (cur[1] - prv[1])))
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

def contains_origin(poly):
    """原點在多邊形內部（鏡像 RoadAhead.containsOrigin）：
    邊界上不算在內，路緣貼腳與已在車道內分開。"""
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
    """area 環清理/退化隔離（鏡像 RoadAhead.cleanAreaPolygon）：
    非有限/去重後 <3 點/零面積/自交/回折尖刺回 []，只跳過
    該 way，不計 nearest/on_road、不進顯示段。"""
    out = []
    for p in poly:
        if not (math.isfinite(p[0]) and math.isfinite(p[1])):
            return []
        if out and math.hypot(p[0] - out[-1][0],
                              p[1] - out[-1][1]) <= 1e-6:
            continue
        out.append((float(p[0]), float(p[1])))
    while len(out) > 1 and math.hypot(
            out[0][0] - out[-1][0],
            out[0][1] - out[-1][1]) <= 1e-6:
        out.pop()
    if len(out) < 3 or abs(_signed_area2(out)) <= 2e-6:
        return []
    n = len(out)
    if n <= 160:
        for i in range(n):
            a, b = out[i], out[(i + 1) % n]
            c = out[(i + 2) % n]
            v1 = (a[0] - b[0], a[1] - b[1])
            v2 = (c[0] - b[0], c[1] - b[1])
            if abs(v1[0] * v2[1] - v1[1] * v2[0]) <= 1e-12 \
                    and v1[0] * v2[0] + v1[1] * v2[1] > 0:
                return []
            for j in range(i + 1, n):
                if j == i + 1 or (i == 0 and j == n - 1):
                    continue
                d, e = out[j], out[(j + 1) % n]
                if max(min(a[0], b[0]), min(d[0], e[0])) > \
                        min(max(a[0], b[0]),
                            max(d[0], e[0])) + 1e-12:
                    continue
                if max(min(a[1], b[1]), min(d[1], e[1])) > \
                        min(max(a[1], b[1]),
                            max(d[1], e[1])) + 1e-12:
                    continue
                if _segments_intersect(a, b, d, e):
                    return []
    return out

def area_angle_allows(poly, inside):
    """area 平行/斜交過濾（鏡像 RoadAhead.areaAngleAllows）：
    面積二階矩主軸判走向；平行側路/身後已由中心線交集
    擋下，淺角細長放行（前方同向車道/Y 型匯入，第7項），
    斜交細長套走廊重疊 ≥0.9m 門檻，非細長放行。"""
    if inside:
        return True
    area = _signed_area2(poly) / 2
    if abs(area) <= 1e-12:
        return False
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
        return False
    aspect = math.inf if lambda_min <= 1e-12 else \
        math.sqrt(lambda_max / lambda_min)
    if aspect < 1.8:
        return True
    v1 = (lambda_max - cyy, cxy)
    v2 = (cxy, lambda_max - cxx)
    axis = v1 if v1[0] ** 2 + v1[1] ** 2 >= \
        v2[0] ** 2 + v2[1] ** 2 else v2
    if axis == (0, 0):
        axis = (1, 0) if cxx >= cyy else (0, 1)
    angle = math.degrees(math.atan2(abs(axis[0]), abs(axis[1])))
    if angle < SHALLOW_MAX_DEG or angle >= CROSS_ENTER_DEG:
        return True
    overlap = min(max(p[0] for p in poly), CORRIDOR_HALF) \
        - max(min(p[0] for p in poly), -CORRIDOR_HALF)
    return overlap >= DIAGONAL_ENTER_OVERLAP_M - 1e-9

def simplify_area_display(ring, near, inside):
    """area 顯示抽稀 ≤8 點保最近邊（鏡像
    RoadAhead.simplifyAreaDisplay）：保護入路邊端點（已在
    路面內保護離原點最近兩點），Visvalingam 最小耳逐點
    移除，弦不自交、中心線入點不漂移 >0.01m；減不到
    8 點或退化回 [] 只不畫該段。"""
    if len(ring) < 3:
        return []
    pts = list(ring)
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
    changed = True
    while changed and len(pts) > 3:
        changed = False
        for i in range(len(pts)):
            if not protected[i] and _point_on_segment(
                    pts[i], pts[i - 1],
                    pts[(i + 1) % len(pts)]):
                del pts[i]
                del protected[i]
                changed = True
                break
    def entry_ok(trial):
        if inside:
            return contains_origin(trial)
        if near > DISPLAY_ROAD_M:
            return True
        return any(abs(lo - near) <= 0.01 and hi > lo
                   for lo, hi in centerline_intervals(trial))
    while len(pts) > 8:
        cand = sorted(
            range(len(pts)),
            key=lambda i: abs(_cross(
                pts[i - 1], pts[i], pts[(i + 1) % len(pts)])))
        removed = False
        for i in cand:
            if protected[i]:
                continue
            n = len(pts)
            a, b = pts[i - 1], pts[(i + 1) % n]
            bad = False
            for j in range(n):
                if j in (i, (i - 1) % n, (i + 1) % n,
                         (i - 2) % n):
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
            removed = True
            break
        if not removed:
            break
    if len(pts) < 3 or len(pts) > 8 \
            or abs(_signed_area2(pts)) <= 2e-9:
        return []
    if any(not (math.isfinite(p[0]) and math.isfinite(p[1]))
           or abs(p[0]) > DISPLAY_LAT_M + 1e-9
           or p[1] < DISPLAY_FWD_MIN_M - 1e-9
           or p[1] > DISPLAY_ROAD_M + 1e-9 for p in pts):
        return []
    return pts

def evaluate(ways, heading=0.0, angle_state=None):
    # ways 元素：(enu, width) 中心線，或 (enu, width, True)
    # area:highway 路面多邊形。兩者都評估、nearest 取最近邊
    # 最小者；area 命中不得全域抑制中心線（遠處 area 藏近巷道）。
    # angle_state：dict 跨輪保留每路段遲滯模式（原地更新、
    # 修剪本輪未見路段）；None=每輪全新判定。
    if angle_state is None:
        angle_state = {}
    seen = set()
    out, nearest, on_road = [], None, False
    for way_idx, way in enumerate(ways):
        enu, width = way[0], way[1]
        if len(way) > 2 and way[2]:
            raw_poly = [to_user(e, n, heading) for e, n in enu]
            # 退化隔離（第20項）：自交/共線/NaN 環只跳過
            # 該 way，不計 nearest/on_road、不進顯示段
            poly = clean_area_polygon(raw_poly)
            if not poly:
                continue
            inside = contains_origin(poly)
            if inside:
                on_road = True
            # 最近邊=中心線交集入路距離；只擦走廊側邊的
            # area 不觸發，平行側路不嚴格跨中心線、身後
            # 路面交集 hi≤0（恰止於腳邊亦然）不觸發，前方
            # 路緣恰在腳邊（lo=0、hi>0）保留；已在路面內
            # near=0 照畫。斜交細長再套主軸入廊過濾。
            quals = [q for q in centerline_qualifying([poly])
                     if q[2] > 1e-9]
            near = min((q[0] for q in quals), default=None)
            if near is None and inside:
                near = 0.0
            if near is None or not area_angle_allows(poly, inside):
                continue
            nearest = near if nearest is None else min(nearest, near)
            # 先真裁剪到顯示範圍再抽稀保最近邊 ≤8 點
            # （JS 契約）；減不到/退化只不畫該段，nearest 已計
            sampled = simplify_area_display(
                clip_display(poly), near, inside)
            if len(sampled) >= 3:
                out.append((near, sampled))
            continue
        candidate_polys, inside_idx = [], set()
        for seg_idx, ((e1, n1), (e2, n2)) in \
                enumerate(zip(enu, enu[1:])):
            a, b = to_user(e1, n1, heading), to_user(e2, n2, heading)
            dx, dy = b[0]-a[0], b[1]-a[1]
            length = math.hypot(dx, dy)
            if length <= 0.01:
                continue
            angle = math.degrees(math.atan2(abs(dx), abs(dy)))
            half = width/2
            nx, ny = -dy/length*half, dx/length*half
            poly = [(a[0]+nx, a[1]+ny), (b[0]+nx, b[1]+ny),
                    (b[0]-nx, b[1]-ny), (a[0]-nx, a[1]-ny)]
            # 已在車道判定獨立於角度/走廊過濾
            inside = contains_origin(poly)
            if inside:
                on_road = True
            # <35° 平行/淺角不抑制，靠走廊重疊判定；
            # 35–55° 斜交重疊≥0.9m 入廊（不須完整橫跨）；
            # 35°/55° 邊界帶遲滯。未入廊不提示接近，
            # 但人已在路面內時仍畫該段（nearest=0）。
            lats = [p[0] for p in poly]
            overlap = min(max(lats), CORRIDOR_HALF) \
                - max(min(lats), -CORRIDOR_HALF)
            key = (way_idx, seg_idx)
            seen.add(key)
            mode = next_angle_mode(
                angle_state.get(key), angle, overlap)
            if mode is None:
                angle_state.pop(key, None)
                if inside:
                    clipped_disp = clip_display(poly)
                    if len(clipped_disp) >= 3:
                        out.append((0.0, clipped_disp))
                continue
            angle_state[key] = mode
            if inside:
                inside_idx.add(len(candidate_polys))
            candidate_polys.append(poly)
        # 最近邊=中心線交集入路距離（相鄰路段交集合併）；
        # 只擦走廊側邊/擦角不觸發。顯示真裁剪，<3 點不畫。
        displayed = set()
        for near, lo, hi, idxs in \
                centerline_qualifying(candidate_polys):
            nearest = near if nearest is None \
                else min(nearest, near)
            for idx, poly in enumerate(candidate_polys):
                if idx in displayed:
                    continue
                lats = [pt[0] for pt in poly]
                fwds = [pt[1] for pt in poly]
                # 節點恰在中心線的相鄰段（邊壓中心線、本身
                # 無交集）fwd 與合格區間重疊也畫，不缺一塊
                touches = (min(lats) <= 0 and max(lats) >= 0
                           and min(fwds) <= hi
                           and max(fwds) >= lo)
                if idx not in idxs and not touches:
                    continue
                displayed.add(idx)
                clipped_disp = clip_display(poly)
                if len(clipped_disp) >= 3:
                    out.append((near, clipped_disp))
        # 已在路面內但交集未達門檻：仍畫 nearest=0
        for idx in inside_idx:
            if idx in displayed:
                continue
            clipped_disp = clip_display(candidate_polys[idx])
            if len(clipped_disp) >= 3:
                out.append((0.0, clipped_disp))
    # 修剪本輪未見路段的遲滯狀態，狀態量≤本輪路段數
    for key in list(angle_state):
        if key not in seen:
            del angle_state[key]
    # 全掃完依最近邊排序取最近24段（穩定排序，同距保原序）
    out.sort(key=lambda seg: seg[0])
    return ([poly for _, poly in out[:MAX_SEGMENTS]],
            0.0 if on_road else nearest, on_road)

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
                 "secondary_link": 5, "tertiary_link": 4.5}
LANE_WIDTH = {"trunk": 3.25, "trunk_link": 3.25,
              "primary": 3.0, "primary_link": 3.0,
              "secondary": 3.0, "secondary_link": 3.0,
              "tertiary": 3.0, "tertiary_link": 3.0}

MIN_PLAUSIBLE_WIDTH_M = 1.8
MAX_PLAUSIBLE_WIDTH_M = 60.0
MAX_PLAUSIBLE_LANES = 16

def parse_length_m(raw):
    """鏡像 RoadAhead.parseLengthM：單位/小數逗號/約值/
    範圍多值取最大；全字串吻合，雜字/負值/指數拒絕。"""
    if raw is None:
        return None
    s = str(raw).strip().lower().replace(" ", "").replace("\t", "")
    if s[:1] in ("~", "≈"):
        s = s[1:]
    if not s or s[0] in "-+":
        return None
    for sep in (";", "–", "—", "-"):
        if sep in s:
            vals = [parse_length_m(part) for part in s.split(sep)]
            if len(vals) < 2 or any(v is None for v in vals):
                return None
            return max(vals)
    s = s.replace(",", ".")
    def plain(t):
        if (not t or t.count(".") > 1
                or not all(c.isdigit() or c == "." for c in t)
                or not any(c.isdigit() for c in t)):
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
    s = str(raw).strip()
    if not s or not s.isdigit():
        return None
    v = int(s)
    return v if v <= MAX_PLAUSIBLE_LANES else None

def total_lanes(tags):
    total = parse_lane_count(tags.get("lanes"))
    if total:
        return total
    parts = [parse_lane_count(tags.get(k)) for k in
             ("lanes:forward", "lanes:backward", "lanes:both_ways")]
    parts = [v for v in parts if v is not None]
    if not parts:
        return None
    total = sum(parts)
    return total if 0 < total <= MAX_PLAUSIBLE_LANES else None

def is_single_carriageway(tags):
    def val(k):
        return str(tags.get(k, "")).strip().lower()
    return (val("oneway") in ("yes", "true", "1", "-1")
            or val("dual_carriageway") in ("yes", "true", "1")
            or val("divided") in ("yes", "true", "1")
            or val("junction") == "roundabout")

def default_width(highway, single_carriageway=False):
    base = DEFAULT_WIDTH.get(highway, 4.5)
    if single_carriageway and highway in (
            "trunk", "primary", "secondary", "tertiary"):
        return base / 2
    return base

def width_estimate_with_source(tags):
    tags = normalize_tags(tags)
    highway = (_tokens(tags.get("highway"))
               or _tokens(tags.get("area:highway"))
               or [""])[0]
    fallback = default_width(highway, is_single_carriageway(tags))
    lanes = total_lanes(tags)
    by_lanes = (lanes * LANE_WIDTH.get(highway, 2.8)
                if lanes else None)
    reference = max(by_lanes or 0, fallback)
    for key, source in (("width:carriageway", "width:carriageway"),
                        ("width", "width")):
        w = parse_length_m(tags.get(key))
        if w is not None and MIN_PLAUSIBLE_WIDTH_M <= w \
                <= MAX_PLAUSIBLE_WIDTH_M:
            return w, source
    w = parse_length_m(tags.get("est_width"))
    if (w is not None and MIN_PLAUSIBLE_WIDTH_M <= w
            <= MAX_PLAUSIBLE_WIDTH_M
            and reference * 0.25 <= w <= reference * 3.5):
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
_ENUM_KEYS = {"highway", "area:highway", "service", "amenity",
              "bridge", "tunnel", "covered", "indoor", "location",
              "motorroad", "expressway", "type", "route", "man_made",
              "area", "disused", "abandoned", "razed", "demolished",
              "destroyed", "removed"}

def _norm_key(k):
    k = str(k).strip().lower().replace("：", ":")
    k = re.sub(r"\s*:\s*", ":", k)
    k = re.sub(r"[\s\-]+", "_", k)
    return re.sub(r"_+", "_", k).strip("_:")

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
    """None=未標；True=一般可走；False=受限/未知（fail-closed）。
    受限含 no/private/destination/delivery/customers/permit/
    agricultural/forestry/emergency/dismount/use_sidepath/unknown
    與一切不在 allow 清單的值；多 token 任一受限即受限。"""
    toks = _tokens(v)
    if not toks:
        return None
    return all(t in _ACCESS_ALLOW for t in toks)

def _conditional_entries(v):
    """條件值切分：括號內 ";" 是 opening_hours 分隔，不切。"""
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
    return [_norm_enum(x.split("@")[0]) for x in parts if x.strip()]

def _motorcycle_general(tags):
    """access 階層：access<vehicle<motor_vehicle<motorcycle，
    最特定者決定；:forward/:backward 逐向判定（同階層方向
    標籤較特定），任一向一般可走即收。條件標籤不評估時間：
    同等以上特定度的限制型條件即排除（無法證明現在可走），
    許可型條件不救援無條件限制（條件外回到基礎限制）。
    舊式 date_on/hour_on 等視為 access 階層限制型條件。"""
    directions = []
    for direction in ("forward", "backward"):
        best_rank, best = -1.0, None
        for rank, key in enumerate(_ACCESS_RANKS):
            for suffix, bonus in (("", 0.0), (":" + direction, 0.5)):
                val = _access_value_allows(tags.get(key + suffix))
                if val is not None and rank + bonus > best_rank:
                    best_rank, best = rank + bonus, val
        directions.append((best_rank, True if best is None else best))
    allowed = [r for r, ok in directions if ok]
    if not allowed:
        return False
    # 條件只看最高特定度者；低於決定性無條件標籤者被覆蓋。
    cond_rank, cond_restrictive = -1.0, False
    for rank, key in enumerate(_ACCESS_RANKS):
        for suffix in (":conditional", ":forward:conditional",
                       ":backward:conditional"):
            raw = tags.get(key + suffix)
            if raw is None:
                continue
            entries = _conditional_entries(raw)
            restrictive = (not entries or any(
                e not in _ACCESS_ALLOW for e in entries))
            if rank > cond_rank:
                cond_rank, cond_restrictive = rank, restrictive
            elif rank == cond_rank:
                cond_restrictive = cond_restrictive or restrictive
    if any(k in tags for k in ("date_on", "date_off", "day_on",
                               "day_off", "hour_on", "hour_off")):
        if cond_rank < 0:
            cond_rank, cond_restrictive = 0, True
    if cond_restrictive and cond_rank > min(allowed):
        return False
    return True

def _ground_level(tags):
    """橋/隧/covered/indoor 非 no 值（含 viaduct/building_passage/
    arcade/room 等變體）即非地面；location 只收地面值；
    layer/level 每個 token 須可解析且為 0（"0;1"、"+1"、
    不可解析值都排除，不再放行）。"""
    for key in ("bridge", "tunnel", "covered", "indoor",
                "motorroad", "expressway"):
        if any(t not in _GROUND_NO for t in _tokens(tags.get(key))):
            return False
    if any(t not in ("surface", "on_ground", "ground", "outdoor",
                     "outside")
           for t in _tokens(tags.get("location"))):
        return False
    if any(t in ("bridge", "tunnel")
           for t in _tokens(tags.get("man_made"))):
        return False
    for key in ("layer", "level"):
        raw = tags.get(key)
        if raw is None:
            continue
        for tok in re.split(r"[;,]", str(raw)):
            tok = tok.strip()
            if not tok:
                continue
            num = _parse_float(tok)
            if num is None or num != 0:
                return False
    return True

_FILTER_KEYS = {"bridge", "tunnel", "covered", "indoor", "location",
                "layer", "level", "motorroad", "expressway",
                "service", "amenity", "man_made", "disused",
                "abandoned", "razed", "demolished", "destroyed",
                "removed"}

def merge_filter_tags(base, extra):
    """relation 限制標籤併入成員 way：只併過濾相關 key，
    衝突以 ";" 合併讓限制優先（route relation 標
    motorcycle=no 不得被成員 way 的 yes 繞過，反之亦然）。"""
    out = normalize_tags(base)
    for k, v in normalize_tags(extra).items():
        if k in _FILTER_KEYS or _is_access_key(k):
            out[k] = out[k] + ";" + v if k in out and out[k] != v else v
    return out

def accept(tags):
    tags = normalize_tags(tags)
    # highway / area:highway 雙標籤任一非車路即拒；多 token
    # （residential;service）須全為車路。
    seen = False
    for key in ("highway", "area:highway"):
        toks = _tokens(tags.get(key))
        if toks:
            seen = True
            if any(t not in CAR_HIGHWAYS for t in toks):
                return False
    if not seen:
        return False
    if "area:highway" in tags and any(
            t in _GROUND_NO for t in _tokens(tags.get("area"))):
        return False
    # 生命週期：已停用/拆除的路不顯示。
    for key in ("disused", "abandoned", "razed", "demolished",
                "destroyed", "removed"):
        if any(t not in _GROUND_NO for t in _tokens(tags.get(key))):
            return False
    if any(k.split(":")[0] in ("disused", "abandoned", "razed",
                               "demolished")
           and k.split(":", 1)[1] in ("highway", "area:highway")
           for k in tags if ":" in k):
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
    return _motorcycle_general(tags)

def relation_road_rings(tags, members):
    """relation 本體成路只限 multipolygon 路面：outer 成員
    （空 role 視為 outer）拼接成環，inner 洞不畫；成員 way
    的過濾標籤併入 relation 標籤逐環判定。route/restriction
    等其他 relation 不當路面（轉彎限制不刪路，限制標籤由
    merge_filter_tags 併入成員 way）。members 為
    (role, member_tags, [(e, n), ...]) 清單，回傳通過的環。"""
    tags = normalize_tags(tags)
    if _tokens(tags.get("type")) != ["multipolygon"]:
        return []
    segments = []
    for role, member_tags, geom in members:
        if _norm_enum(role or "outer") == "inner":
            continue
        merged = merge_filter_tags(tags, member_tags)
        # 成員自身 highway 非車路（如行人環）不得借 relation 通過。
        for key in ("highway", "area:highway"):
            toks = _tokens(normalize_tags(member_tags).get(key))
            if toks and any(t not in CAR_HIGHWAYS for t in toks):
                merged = None
        if merged is not None and accept(merged) and len(geom) >= 2:
            segments.append(list(geom))
    # 端點拼接：OSM 共用節點座標相同，逐段接龍（含反向）。
    rings = []
    while segments:
        ring = segments.pop(0)
        changed = True
        while changed and ring[0] != ring[-1]:
            changed = False
            for i, seg in enumerate(segments):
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
                segments.pop(i); changed = True; break
        if len(ring) >= 3:
            rings.append(ring)
    return rings

def is_fresh(now, last_success_at):
    """統一 TTL：顯示可用與靜止重查同期限，age≤60s 新鮮；
    從未成功視為不新鮮。"""
    return (last_success_at is not None
            and now - last_success_at <= CACHE_TTL_S)

def cache_valid(now, last_success_at, dist_from_center_m):
    """時間未逾 TTL 且未離開空間有效半徑，快取幾何才可用。"""
    return (is_fresh(now, last_success_at)
            and dist_from_center_m <= CACHE_VALID_RADIUS_M)

def no_road_status(now, last_success_at, dist_from_center_m):
    """查不到路時的狀態：快取有效才准判 noRoad，時間/空間
    過期一律 waiting，不拿舊幾何假裝沒路。"""
    return ("noRoad" if cache_valid(now, last_success_at,
                                    dist_from_center_m)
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

def should_query(now, last_attempt_at, last_success_at, moved_m,
                 backoff_until=0.0, task_running=False, accuracy_m=5.0,
                 loc_age_s=0.0):
    """moved_m = 離上次成功查詢中心的距離（無快取時任意值）。
    定位回呼與到期計時器共用同一判定（計時器傳 loc_age_s）。"""
    if accuracy_m < 0 or accuracy_m > GPS_QUERY_MAX_ACCURACY_M:
        return False
    if loc_age_s > CACHE_TTL_S:
        return False
    if now < backoff_until or task_running:
        return False
    if now - last_attempt_at < QUERY_MIN_INTERVAL_S:
        return False
    # 快取未逾統一 TTL 且未移動達觸發距離才不查；TTL 到期
    # （靜止也一樣）、移動達觸發、或從未成功，都重查。
    if (is_fresh(now, last_success_at)
            and moved_m < effective_move_trigger_m(accuracy_m)):
        return False
    return True

def effective_move_trigger_m(accuracy_m):
    if not math.isfinite(accuracy_m) or accuracy_m < 0:
        return QUERY_MOVE_TRIGGER_M
    return min(max(QUERY_MOVE_TRIGGER_M, accuracy_m),
               QUERY_MOVE_TRIGGER_MAX_M)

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
        return min(secs, RETRY_AFTER_MAX_S)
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
               RETRY_AFTER_MAX_S)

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

def should_rotate_endpoint(code):
    return code in (0, 200, 408, 429) or code >= 500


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

def road_display_step(state, nearest_m, precise, now):
    """鏡像 RoadAhead.roadDisplayStep：state=(has_road,
    extended_since, absent_since)，回新 state。進入9.5m、
    退出10.5m；消失 hold 3s 只維持延伸縮放，hold 內回
    ≤10.5m 直接恢復，逾 hold 須重進9.5m；不精確立即縮。"""
    has_road, extended_since, absent_since = state
    if absent_since is not None and now - absent_since >= ROAD_HOLD_S:
        has_road, extended_since, absent_since = False, None, None
    has_road = update_road_latch(
        has_road or absent_since is not None, nearest_m)
    if has_road and precise:
        if extended_since is None:
            extended_since = now
        absent_since = None
    elif extended_since is not None and precise and not has_road:
        if absent_since is None:
            absent_since = now
        if now - absent_since >= ROAD_HOLD_S:
            extended_since, absent_since = None, None
    else:
        extended_since, absent_since = None, None
    return (has_road, extended_since, absent_since)

def distance_text(nearest_m, accuracy_m, heading_accuracy_deg,
                  precise, on_road=False):
    nearest = max(nearest_m, 0)
    if heading_accuracy_deg is None:
        return ("可能已在車道上（朝向誤差未知，位置不精確）"
                if on_road else
                "附近可能有車路（朝向誤差未知，無法定距，位置不精確）")
    lateral = nearest * math.sin(
        math.radians(min(heading_accuracy_deg, 90)))
    uncertainty = math.hypot(accuracy_m, lateral)
    if not math.isfinite(uncertainty) or uncertainty > 10:
        return ("可能已在車道上（定位/朝向誤差大，位置不精確）"
                if on_road else
                "附近可能有車路（定位/朝向誤差大，無法定距，位置不精確）")
    if on_road:
        return ("可能已在車道上，請留意車輛（地圖估計）" if precise
                else "可能已在車道上（定位或朝向誤差較大，僅供參考）")
    if precise and uncertainty <= 1.5:
        if nearest < 1:
            return "車路邊緣已在腳邊或身旁，請留意（未判定在車道上）"
        return ("前方車路最近邊約 %d 公尺，請留意"
                % math.floor(nearest + 0.5))
    lo = max(0, math.floor(nearest - uncertainty))
    hi = math.ceil(nearest + uncertainty)
    if precise:
        return "前方車路最近邊約 %d–%d 公尺，請留意" % (lo, hi)
    return "附近可能有車路，約 %d–%d 公尺（誤差大，位置不精確）" % (lo, hi)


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
            "可能已在車道上，請留意車輛（地圖估計）")
        edge = distance_text(0, 1.0, 5.0, True, on_road=False)
        self.assertEqual(
            edge, "車路邊緣已在腳邊或身旁，請留意（未判定在車道上）")
        self.assertNotIn("已在車道上", edge.replace("未判定在車道上", ""))
        # 誤差大：on_road 只說可能、不報距離；非 on_road
        # 維持附近有車路區間文案
        self.assertEqual(
            distance_text(0, 6.0, 25.0, False, on_road=True),
            "可能已在車道上（定位或朝向誤差較大，僅供參考）")
        self.assertIn("附近可能有車路",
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
        self.assertIn('"onRoad" in raV', bridge)
        # 膠囊不給 nearest=0 貼「最近邊約 0 公尺」重新混同；
        # onRoad 在 rangeM=6 時仍可見
        self.assertIn("nearest > 0", bridge)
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
        # 24條中心線近緣5.0–7.3m先到、最近的 area 路面
        # （近緣1m）最後到：area 須入選，最遠中心線被擠掉。
        ways = [([(-20, 6.0 + 0.1 * i), (20, 6.0 + 0.1 * i)], 2)
                for i in range(24)]
        ways.append(([(-5, 1), (5, 1), (5, 3), (-5, 3)], 6, True))
        segs, near, _on = evaluate(ways)
        self.assertEqual(len(segs), 24)
        self.assertAlmostEqual(near, 1.0, places=6)
        mins = [min(p[1] for p in seg) for seg in segs]
        self.assertAlmostEqual(mins[0], 1.0, places=6)
        self.assertAlmostEqual(mins[-1], 7.2, places=6)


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
        # 不夾成假寬度。lanes=20 錯誤標籤同理。
        self.assertEqual(width_estimate({"width": "40"}), 40)
        self.assertEqual(width_estimate({"width": "60"}), 60)
        self.assertEqual(width_estimate({"width": "1"}), 4.5)
        self.assertEqual(width_estimate({"width": "61"}), 4.5)
        self.assertEqual(width_estimate({"width": "600"}), 4.5)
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
                 "72in": 72*0.0254}
        for raw, expected in cases.items():
            with self.subTest(width=raw):
                self.assertAlmostEqual(
                    width_estimate({"width": raw}), expected)
                self.assertAlmostEqual(parse_length_m(raw), expected)
    def test_width_parse_rejects_junk(self):
        for bad in ("5abc", "5m6", "m5", "-5", "+5", "1e2",
                    "5..5", "nan", "inf", "5mm6", "12'13\"",
                    "5 m approx", ""):
            with self.subTest(width=bad):
                self.assertIsNone(parse_length_m(bad))
                # 拒絕後 fallback 等級預設，不部分解析
                self.assertEqual(width_estimate(
                    {"highway": "residential", "width": bad}), 4.5)
    def test_oneway_default_not_doubled(self):
        # 分隔/單向車道面：雙向預設取半
        for highway, expected in (("trunk", 6.5), ("primary", 6),
                                  ("secondary", 5),
                                  ("tertiary", 3.5)):
            with self.subTest(highway=highway):
                self.assertEqual(width_estimate(
                    {"highway": highway, "oneway": "yes"}), expected)
        self.assertEqual(width_estimate(
            {"highway": "primary", "oneway": "-1"}), 6)
        self.assertEqual(width_estimate(
            {"highway": "trunk", "dual_carriageway": "yes"}), 6.5)
        self.assertEqual(width_estimate(
            {"highway": "primary", "junction": "roundabout"}), 6)
        # oneway=no 不減半；_link/巷道實寬不減半
        self.assertEqual(width_estimate(
            {"highway": "primary", "oneway": "no"}), 12)
        self.assertEqual(width_estimate(
            {"highway": "primary_link", "oneway": "yes"}), 6)
        self.assertEqual(width_estimate(
            {"highway": "residential", "oneway": "yes"}), 4.5)
        self.assertEqual(width_estimate(
            {"highway": "service", "oneway": "yes"}), 5.6)
        # lanes 與 oneway 預設取大：單向3車道 primary=9，
        # 不再被雙向預設12蓋過/雙倍
        self.assertAlmostEqual(width_estimate(
            {"highway": "primary", "oneway": "yes",
             "lanes": "3"}), 9)
        self.assertAlmostEqual(width_estimate(
            {"highway": "trunk", "oneway": "yes",
             "lanes": "2"}), 6.5)
        # 實測 width 是路面實寬，oneway 不影響
        self.assertEqual(width_estimate(
            {"highway": "primary", "oneway": "yes",
             "width": "15"}), 15)
    def test_est_width_validation(self):
        # 同量級推估接受
        self.assertEqual(width_estimate_with_source(
            {"highway": "residential", "est_width": "6"}),
            (6, "est_width"))
        self.assertEqual(width_estimate(
            {"highway": "trunk", "est_width": "30"}), 30)
        # 離譜推估拒絕：住宅巷 est25、primary est2
        self.assertEqual(width_estimate_with_source(
            {"highway": "residential", "est_width": "25"}),
            (4.5, "default"))
        self.assertEqual(width_estimate(
            {"highway": "primary", "est_width": "2"}), 12)
        # est 與 lanes 矛盾時拒絕，用 lanes
        self.assertEqual(width_estimate_with_source(
            {"highway": "primary", "lanes": "4",
             "est_width": "50"}), (12, "lanes"))
        # width 實測優先於 est_width
        self.assertEqual(width_estimate_with_source(
            {"highway": "primary", "width": "9",
             "est_width": "20"}), (9, "width"))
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
                      {"layer": "1"}, {"layer": "-1"}):
            with self.subTest(extra=extra):
                self.assertFalse(accept({**base, **extra}))
        self.assertTrue(accept({**base, "layer": "0"}))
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
            {"highway": "residential", "motorcycle": "unknown"},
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
        # 限制型條件（不評估時間）：排除
        for tags in (
                {"highway": "residential",
                 "motorcycle:conditional": "no @ (Mo-Fr 07:00-09:00)"},
                {"highway": "residential",
                 "access:conditional": "destination @ (08:00-17:00)"},
                {"highway": "residential", "access": "yes",
                 "vehicle:conditional": "private @ (22:00-06:00)"},
                {"highway": "residential",
                 "motorcycle:conditional":
                     "yes @ (Sa-Su); no @ (Mo-Fr 07:00-09:00; "
                     "Mo-Fr 17:00-19:00)"},
                # 許可型條件不救援無條件限制
                {"highway": "residential", "motorcycle": "no",
                 "motorcycle:conditional": "yes @ (Sa-Su)"},
                {"highway": "residential", "hour_on": "07:00"}):
            with self.subTest(tags=tags):
                self.assertFalse(accept(tags))
        # 更特定的無條件標籤覆蓋一般條件；許可型條件不擋
        for tags in (
                {"highway": "residential", "motorcycle": "yes",
                 "access:conditional": "no @ (22:00-06:00)"},
                {"highway": "residential",
                 "motorcycle:conditional": "yes @ (Sa-Su)"},
                {"highway": "residential", "motorcycle": "yes",
                 "hour_on": "07:00"}):
            with self.subTest(tags=tags):
                self.assertTrue(accept(tags))

    def test_bridge_tunnel_layer_variants(self):
        base = {"highway": "residential"}
        for extra in ({"bridge": "viaduct"}, {"bridge": "aqueduct"},
                      {"bridge": "movable"}, {"bridge": "boardwalk"},
                      {"tunnel": "building_passage"},
                      {"tunnel": "culvert"}, {"covered": "arcade"},
                      {"indoor": "yes"}, {"indoor": "room"},
                      {"location": "underground"},
                      {"location": "overground"},
                      {"location": "rooftop"},
                      {"man_made": "bridge"}, {"man_made": "tunnel"},
                      {"layer": "+1"}, {"layer": " 2 "},
                      {"layer": "0;1"}, {"layer": "above"},
                      {"level": "1"}, {"level": "-1"},
                      {"level": "0;2"}, {"motorroad": "designated"},
                      {"expressway": "true"}, {"disused": "yes"},
                      {"abandoned": "yes"}):
            with self.subTest(extra=extra):
                self.assertFalse(accept({**base, **extra}))
        for extra in ({"bridge": "no"}, {"tunnel": "no"},
                      {"covered": "no"}, {"indoor": "no"},
                      {"location": "surface"}, {"layer": "0"},
                      {"layer": "+0"}, {"layer": "-0.0"},
                      {"level": "0"}, {"motorroad": "no"},
                      {"embankment": "yes"}, {"ford": "yes"}):
            with self.subTest(extra=extra):
                self.assertTrue(accept({**base, **extra}))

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
        # 正規化後重複 key：限制優先，不靠順序
        self.assertFalse(accept({"highway": "residential",
                                 "motorcycle": "yes",
                                 "Motorcycle": "no"}))
        # 路寬預設也吃正規化 highway
        self.assertEqual(width_estimate({"highway": " Trunk "}), 13)

    def test_relation_filter_merge(self):
        way = {"highway": "residential", "motorcycle": "yes"}
        # route relation 限制併入：不得被成員 yes 繞過
        merged = merge_filter_tags(way, {"type": "route",
                                         "motorcycle": "no"})
        self.assertFalse(accept(merged))
        merged = merge_filter_tags(
            {"highway": "residential"},
            {"type": "route", "access": "private"})
        self.assertFalse(accept(merged))
        # relation 的 name/ref/highway 不併入，不覆寫成員分類
        merged = merge_filter_tags(way, {"type": "route",
                                         "highway": "footway",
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
        self.assertEqual(rings[0][0], rings[0][-1])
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
        self.assertTrue(is_fresh(now=160.0, last_success_at=100.0))
        self.assertFalse(is_fresh(now=160.1, last_success_at=100.0))
        self.assertFalse(is_fresh(now=100.0, last_success_at=None))
    def test_expired_shrinks_display_range(self):
        self.assertEqual(display_range_m(True, 150.0, 100.0), 10.0)
        self.assertEqual(display_range_m(True, 161.0, 100.0), 6.0)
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
        for now in (160.1, 180.0, 219.9):
            with self.subTest(now=now):
                self.assertTrue(should_query(
                    now=now, last_attempt_at=100.0,
                    last_success_at=100.0, moved_m=0))
    def test_move_triggers_even_while_fresh(self):
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=15.0))
        self.assertFalse(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=14.9))
    def test_min_interval_throttles(self):
        self.assertFalse(should_query(
            now=111.9, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50))
        self.assertTrue(should_query(
            now=112.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50))
    def test_backoff_and_inflight_block(self):
        self.assertFalse(should_query(
            now=200.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50, backoff_until=200.1))
        self.assertTrue(should_query(
            now=200.1, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50, backoff_until=200.1))
        self.assertFalse(should_query(
            now=200.0, last_attempt_at=100.0, last_success_at=100.0,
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
            now=200.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=50, accuracy_m=20.0))
        for acc in (-1, 20.1):
            with self.subTest(accuracy_m=acc):
                self.assertFalse(should_query(
                    now=200.0, last_attempt_at=100.0,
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
        self.assertEqual(no_road_status(161.0, 100.0, 15.0), "waiting")
        self.assertTrue(should_query(
            now=161.0, last_attempt_at=130.0, last_success_at=100.0,
            moved_m=15.0, backoff_until=145.0))
    def test_spatial_expiry_no_false_no_road(self):
        self.assertEqual(CACHE_VALID_RADIUS_M, 20.0)
        self.assertEqual(no_road_status(130.0, 100.0, 20.0), "noRoad")
        self.assertEqual(no_road_status(130.0, 100.0, 20.1), "waiting")
        self.assertEqual(no_road_status(130.0, 100.0, 50.0), "waiting")
        self.assertEqual(no_road_status(130.0, None, 0.0), "waiting")
        # 空間過期同時觸發重查（移動已達15m門檻）
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=20.1))
    def test_timer_proactive_retry_without_location_callback(self):
        # 計時器 tick：靜止、無新定位回呼，TTL 一到期就重查；
        # 定位年齡在 TTL 內可用，太舊不拿舊座標查。
        self.assertFalse(should_query(
            now=160.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=0, loc_age_s=30.0))
        self.assertTrue(should_query(
            now=161.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=0, loc_age_s=30.0))
        self.assertTrue(should_query(
            now=161.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=0, loc_age_s=60.0))
        self.assertFalse(should_query(
            now=200.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=0, loc_age_s=60.1))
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
        self.assertIn("static let cacheValidRadiusM = 20.0", swift)
        # 顯示與重查共用同一 TTL 判定
        self.assertGreaterEqual(
            swift.count("now - lastSuccessAt"
                        " <= RoadAhead.Parameters.cacheTTLS"), 2)
        # 到期計時器主動重試、空間過期判 waiting
        self.assertIn("locAgeS: self.now - self.lastLocAt", swift)
        self.assertIn("<= RoadAhead.Parameters.cacheValidRadiusM",
                      swift)
        # 失敗分支不寫快取
        fail = swift.split("self.failStreak += 1", 1)[1] \
            .split("self.recompute(force: true)", 1)[0]
        for write in ("self.lastSuccessAt =", "self.queryCenter =",
                      "self.ways ="):
            self.assertNotIn(write, fail)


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
        state = (False, None, None)
        # 冷啟動 10.3→9.8 都不延伸，9.5 才進入
        for near in (10.3, 9.8):
            state = road_display_step(state, near, True, 100.0)
            self.assertEqual(state, (False, None, None))
        state = road_display_step(state, 9.5, True, 101.0)
        self.assertEqual(state, (True, 101.0, None))
        # 邊界抖動 10.3↔9.8↔10.5 維持延伸不縮放
        for i, near in enumerate((10.3, 9.8, 10.5, 10.1)):
            state = road_display_step(state, near, True, 102.0 + i)
            self.assertTrue(state[0])
            self.assertEqual(state[1], 101.0)
            self.assertIsNone(state[2])
    def test_display_hold_then_recover_within_hold(self):
        state = road_display_step((False, None, None), 9.0, True, 0.0)
        # 消失：提示關閉但延伸 hold，縮放不立刻縮回
        state = road_display_step(state, None, True, 10.0)
        self.assertEqual(state, (False, 0.0, 10.0))
        state = road_display_step(state, None, True, 12.9)
        self.assertEqual(state, (False, 0.0, 10.0))
        # hold 內回到 10.3m 直接恢復，不必重進 9.5m
        state = road_display_step(state, 10.3, True, 12.95)
        self.assertEqual(state, (True, 0.0, None))
    def test_display_hold_expires_then_reenter_needs_9_5(self):
        state = road_display_step((False, None, None), 9.0, True, 0.0)
        state = road_display_step(state, None, True, 10.0)
        # hold 滿 3s 縮回
        state = road_display_step(state, None, True, 13.0)
        self.assertEqual(state, (False, None, None))
        # 之後 10.0m 不重進，9.5m 才重進
        state = road_display_step(state, 10.0, True, 14.0)
        self.assertEqual(state, (False, None, None))
        state = road_display_step(state, 9.5, True, 15.0)
        self.assertEqual(state, (True, 15.0, None))
        # 無中間 recompute、hold 後才回 10.3m 也不得復活
        state = road_display_step(state, None, True, 20.0)
        state = road_display_step(state, 10.3, True, 23.5)
        self.assertEqual(state, (False, None, None))
    def test_display_imprecise_shrinks_immediately_no_hold(self):
        state = road_display_step((False, None, None), 9.0, True, 0.0)
        state = road_display_step(state, 10.3, False, 1.0)
        # 提示閂維持（不精確膠囊），延伸立即縮回不 hold
        self.assertEqual(state, (True, None, None))
        # 精度恢復且路仍在遲滯帶內，延伸恢復
        state = road_display_step(state, 10.3, True, 2.0)
        self.assertEqual(state, (True, 2.0, None))
        # 冷啟動不精確 9.8m 不進提示，9.5m 進提示不延伸
        state = road_display_step((False, None, None), 9.8, False, 0.0)
        self.assertEqual(state, (False, None, None))
        state = road_display_step(state, 9.5, False, 1.0)
        self.assertEqual(state, (True, None, None))
    def test_distance_integer_only_when_uncertainty_small(self):
        self.assertEqual(
            distance_text(5.4, 1.0, 5.0, True),
            "前方車路最近邊約 5 公尺，請留意")
        self.assertEqual(
            distance_text(0.4, 1.0, 5.0, True),
            "車路邊緣已在腳邊或身旁，請留意（未判定在車道上）")
    def test_distance_interval_by_uncertainty(self):
        # GPS誤差4m：5.4m 只能報 1–10 區間，不可報 5.4
        text = distance_text(5.4, 4.0, 10.0, True)
        self.assertEqual(text, "前方車路最近邊約 1–10 公尺，請留意")
        self.assertNotIn(".", text)
        # 不精確同樣給區間並標示不精確
        self.assertEqual(
            distance_text(8.0, 6.0, 25.0, False),
            "附近可能有車路，約 1–15 公尺（誤差大，位置不精確）")
    def test_distance_no_number_when_uncertainty_huge(self):
        for args in ((8.0, 15.0, 30.0, False),
                     (8.0, 3.0, None, False)):
            text = distance_text(*args)
            self.assertIn("無法定距", text)
            self.assertNotRegex(text, r"\d")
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
        bridge = (root / "WebUI/bridge.js").read_text()
        # 不精確膠囊不被 rangeM>6 擋住；fallback 距離整數
        self.assertIn("roadStatusVisible", bridge)
        self.assertIn('ra.status === "poorGPS"', bridge)
        self.assertNotIn("nearest.toFixed(1)", bridge)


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
        self.assertIn(
            "raV.segments = sanitizeRoadSegments(raV.segments)",
            bridge)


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
        self.assertEqual(effective_move_trigger_m(20.0), 18.0)
        self.assertEqual(effective_move_trigger_m(-1), 15.0)
        self.assertEqual(effective_move_trigger_m(float("nan")), 15.0)
        self.assertFalse(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=17.0, accuracy_m=20.0))
        self.assertTrue(should_query(
            now=130.0, last_attempt_at=100.0, last_success_at=100.0,
            moved_m=18.0, accuracy_m=20.0))
    def test_retry_after_delta_seconds_capped(self):
        self.assertEqual(parse_retry_after_s("60"), 60.0)
        self.assertEqual(parse_retry_after_s(" 120 "), 120.0)
        self.assertEqual(parse_retry_after_s("86400"), 300.0)
        self.assertEqual(parse_retry_after_s("1e9"), 300.0)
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
            "Fri, 01 Jan 2027 00:00:00 GMT", now), 300.0)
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
        self.assertEqual(len(ENDPOINTS), 2)
        for code in (0, 200, 408, 429, 500, 502, 503, 504):
            with self.subTest(code=code):
                self.assertTrue(should_rotate_endpoint(code))
        for code in (400, 401, 403, 404):
            with self.subTest(code=code):
                self.assertFalse(should_rotate_endpoint(code))
    def test_swift_wiring(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        for needle in ("static let queryMinIntervalS = 12.0",
                       "static let queryMoveTriggerM = 15.0",
                       "overpass.kumi.systems",
                       "parseRetryAfterS", "failureWaitS",
                       "shouldRotateEndpoint",
                       "effectiveMoveTriggerM(accuracyM: acc)",
                       "circuitOpen"):
            self.assertIn(needle, swift)
        self.assertNotIn("max(retry ?? 60, 60)", swift)
        self.assertNotIn("[5.0, 15, 30]", swift)
        self.assertNotIn("backoffUntil = 0", swift)


class LoadSheddingAndCaps(unittest.TestCase):
    """第18項：MainActor parse/evaluate 無上限、無熱降載、
    GPS 耗電。parse 移背景＋點數上限、recompute 節流、
    thermal/lowpower 降載（GPS 精度/查詢間隔/critical
    停定位）。Swift 契約以靜態斷言鎖住，降載表數值
    鏡像驗單調降級。"""

    # 鏡像 RoadAhead.loadParams（thermal, lowPower）->
    # (recompute間隔, 查詢間隔倍率下限, suspended)
    @staticmethod
    def load_params(thermal, low_power, base_query=12.0):
        if thermal == "critical":
            return (2.0, float("inf"), True)
        if thermal == "serious":
            return (1.0, max(base_query * (4 if low_power else 3),
                             45 if low_power else 30), False)
        if thermal == "fair" and not low_power:
            return (0.35, base_query * 1.5, False)
        if low_power:
            return (0.5, max(base_query * 2, 20), False)
        return (0.2, base_query, False)

    def test_load_table_monotonic(self):
        nominal = self.load_params("nominal", False)
        fair = self.load_params("fair", False)
        low = self.load_params("nominal", True)
        serious = self.load_params("serious", False)
        serious_low = self.load_params("serious", True)
        critical = self.load_params("critical", False)
        # recompute/查詢間隔隨熱與低電量單調拉長
        self.assertLess(nominal[0], fair[0])
        self.assertLess(fair[0], low[0])
        self.assertLess(low[0], serious[0])
        self.assertLess(serious[0], critical[0])
        self.assertLess(nominal[1], fair[1])
        self.assertLess(fair[1], low[1])
        self.assertLess(low[1], serious[1])
        self.assertLess(serious[1], serious_low[1])
        # 只有 critical 停定位/查詢
        for params in (nominal, fair, low, serious, serious_low):
            self.assertFalse(params[2])
        self.assertTrue(critical[2])
        self.assertEqual(self.load_params("fair", True), low)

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
                "data.count <= p.maxResponseBytes",
                "elements.prefix(p.maxElements)",
                "candidates.sort { $0.minDistSq < $1.minDistSq }",
                "nonisolated private static func parse(",
                "struct Way: Sendable",
                "ways.prefix(Parameters.maxWays)",
                "var edgeBudget = Parameters.maxTotalPoints",
                "appendCandidate("):
            self.assertIn(needle, swift)
        # parse 在進 MainActor 前完成（背景佇列），
        # 不是回主執行緒才 parse
        completion = swift.split("dataTask(with: req)", 1)[1]
        self.assertLess(
            completion.index("Self.parse($0, center: center)"),
            completion.index("Task { @MainActor"))

    def test_swift_thermal_lowpower_shedding(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        for needle in (
                "static func loadParams(",
                "isLowPowerModeEnabled",
                "thermalState",
                "kCLLocationAccuracyNearestTenMeters",
                "kCLLocationAccuracyHundredMeters",
                "suspended: true",
                "m.desiredAccuracy = load.desiredAccuracyM",
                "manager.desiredAccuracy = load.desiredAccuracyM",
                "pausesLocationUpdatesAutomatically",
                "private func refreshLoadParams()",
                "manager.stopUpdatingLocation()",
                "manager.startUpdatingLocation()",
                "guard !load.suspended, !wasSuspended else { return }",
                "裝置過熱，道路層已暫停並縮回 6 公尺"):
            self.assertIn(needle, swift)
        # GPS 不再恆 Best＋永不暫停
        self.assertNotIn(
            "m.desiredAccuracy = kCLLocationAccuracyBest", swift)
        self.assertNotIn(
            "m.pausesLocationUpdatesAutomatically = false", swift)

    def test_swift_recompute_throttle(self):
        swift = (pathlib.Path(__file__).resolve().parent.parent
                 / "Sources" / "RoadAhead.swift").read_text()
        for needle in (
                "private func recompute(force: Bool = false)",
                "elapsed < load.recomputeIntervalS",
                "trailingRecompute",
                "private func recomputeNow()",
                "self.recompute(force: true)"):
            self.assertIn(needle, swift)


if __name__ == "__main__":
    unittest.main(verbosity=2)
