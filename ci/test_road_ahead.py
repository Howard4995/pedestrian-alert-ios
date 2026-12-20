#!/usr/bin/env python3
"""前方車路幾何合成測試（鏡像 RoadAhead.evaluate / accept /
widthEstimate 與 RoadAheadService 過期/重查邏輯）。

鏡像設計（Swift 需同步，否則本檔只是規格）：
1. 最近邊距離：道路多邊形先裁剪到前方走廊 lat∈[-0.9, 0.9]，
   nearest = max(0, 裁剪後多邊形 min fwd)；觸發與否也看裁剪後
   fwd 是否落在 [0, 10.5]。顯示多邊形不裁到走廊（只算距離/觸發）。
   舊 AABB min(fwd) 在斜交時會把走廊外的近角算進來而誤報過近，
   甚至走廊內路段還在 10.5m 外就誤觸發。
2. 寬度標籤優先：width 真值 > max(lanes×法規車道寬, 等級預設)
   > 等級預設，clamp 上限 25；無效標籤往下 fallback。等級預設
   為原預設與法規下限推估取最大值：trunk13/primary12/
   secondary10/tertiary7/unclassified5.6/service5.6/
   residential4.5/living_street4，_link 取所屬等級半寬下限4.5。
   法規車道寬：trunk3.25、primary/secondary/tertiary3.0、其餘2.8。
3. 分類：service / living_street 納入車路；停車場排除
   （service=parking_aisle 或 amenity=parking），其餘既有排除不變
   （tunnel/covered/bridge/layer≠0/access=no|private/motor_vehicle=no）。
   注意 Overpass 查詢 regex 也要同步加 service|living_street。
4. 過期：資料 age≤60s 才可用（>60 視為過期，不畫、範圍縮回 6m）；
   靜止時資料一過期就可重查，不再被 120s cache 擋住形成
   60–120s「已過期又不重查」死區。移動≥12m、最小間隔 8s、
   GPS 精度≤20m、backoff 未到期不查，維持不變。
"""
import math, unittest

CORRIDOR_HALF = 0.9
ROAD_EXIT_M = 10.5
STALE_LIMIT_S = 60.0
QUERY_MIN_INTERVAL_S = 8.0
QUERY_MOVE_TRIGGER_M = 12.0
GPS_QUERY_MAX_ACCURACY_M = 20.0
GPS_FIX_MAX_AGE_S = 5.0

CAR_HIGHWAYS = {
    "trunk", "trunk_link", "primary",
    "primary_link", "secondary", "secondary_link", "tertiary",
    "tertiary_link", "unclassified", "residential",
    "service", "living_street",
}

def to_user(e, n, heading):
    h = math.radians(heading)
    return (e*math.cos(h)-n*math.sin(h), e*math.sin(h)+n*math.cos(h))

def clip_corridor(poly, half=CORRIDOR_HALF):
    """Sutherland–Hodgman：把多邊形裁到 -half ≤ lat ≤ half。"""
    def clip_edge(pts, keep, boundary):
        out = []
        for cur, prv in zip(pts, pts[-1:] + pts[:-1]):
            if keep(cur) != keep(prv):
                t = (boundary - prv[0]) / (cur[0] - prv[0])
                out.append((boundary, prv[1] + t * (cur[1] - prv[1])))
            if keep(cur):
                out.append(cur)
        return out
    poly = clip_edge(poly, lambda p: p[0] >= -half, -half)
    return clip_edge(poly, lambda p: p[0] <= half, half)

def evaluate(ways, heading=0.0):
    out, nearest = [], None
    for enu, width in ways:
        for (e1, n1), (e2, n2) in zip(enu, enu[1:]):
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
            if angle < 35:
                continue
            lats = [p[0] for p in poly]
            if angle < 55 and not (min(lats) < -CORRIDOR_HALF
                                   and max(lats) > CORRIDOR_HALF):
                continue
            clipped = clip_corridor(poly)
            if not clipped:
                continue
            fwds = [p[1] for p in clipped]
            if max(fwds) < 0 or min(fwds) > ROAD_EXIT_M:
                continue
            near = max(0.0, min(fwds))
            nearest = near if nearest is None else min(nearest, near)
            out.append(poly)
    return out, nearest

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

def width_estimate(tags):
    def num(v):
        if v is None: return None
        return _parse_float(str(v).strip().replace("m", "").strip())
    for key in ("width:carriageway", "width", "est_width"):
        w = num(tags.get(key))
        if w is not None and w > 0:
            return min(max(w, 2), 25)
    highway = tags.get("highway") or tags.get("area:highway") or ""
    fallback = DEFAULT_WIDTH.get(highway, 4.5)
    lanes = num(tags.get("lanes")) or 0
    if lanes <= 0:
        lanes = sum(num(tags.get(k)) or 0 for k in
                    ("lanes:forward", "lanes:backward", "lanes:both_ways"))
    if lanes > 0:
        by_lanes = lanes * LANE_WIDTH.get(highway, 2.8)
        return min(max(max(by_lanes, fallback), 2.5), 25)
    return fallback

def accept(tags):
    h = tags.get("highway") or tags.get("area:highway") or ""
    if h not in CAR_HIGHWAYS:
        return False
    area = tags.get("area:highway")
    if area is not None and area not in CAR_HIGHWAYS:
        return False
    if tags.get("service") in (
            "parking_aisle", "driveway", "emergency_access",
            "drive-through"):
        return False
    if tags.get("amenity") == "parking":
        return False
    if (tags.get("tunnel") == "yes" or tags.get("covered") == "yes"
            or tags.get("bridge") == "yes"):
        return False
    layer = _parse_float(tags.get("layer"))
    if layer is not None and layer != 0:
        return False
    def val(k):
        return str(tags.get(k, "")).strip().lower()
    if (val("access") in ("no", "private")
            or val("motor_vehicle") == "no"
            or val("vehicle") == "no"):
        return False
    if val("motorcycle") in ("no", "private", "destination",
                             "permit", "customers"):
        return False
    if val("motorroad") in ("yes", "true") or val("expressway") == "yes":
        return False
    return True

def is_fresh(now, last_success_at):
    """成功資料可用期限：age≤60s；從未成功視為不新鮮。"""
    return (last_success_at is not None
            and now - last_success_at <= STALE_LIMIT_S)

def display_range_m(extended, now, last_success_at):
    """過期即縮回視覺範圍 6m，即使先前已延伸到 10m。"""
    return 10.0 if extended and is_fresh(now, last_success_at) else 6.0

def location_usable(age_s, accuracy_m):
    return accuracy_m >= 0 and age_s <= GPS_FIX_MAX_AGE_S

def should_query(now, last_query_at, last_success_at, moved_m,
                 backoff_until=0.0, task_running=False, accuracy_m=5.0):
    if accuracy_m < 0 or accuracy_m > GPS_QUERY_MAX_ACCURACY_M:
        return False
    if now < backoff_until or task_running:
        return False
    if now - last_query_at < QUERY_MIN_INTERVAL_S:
        return False
    if moved_m >= QUERY_MOVE_TRIGGER_M:
        return True
    # 靜止：資料還新鮮就不重查；一過期（或從未成功且 backoff 已過）
    # 就重查，不被舊 120s cache 擋成死區。
    return not is_fresh(now, last_success_at)


class RoadAheadGeometry(unittest.TestCase):
    def test_cross_road_ahead(self):
        # 橫向車路中心線在前方8m，路寬6 -> 近緣5m
        segs, near = evaluate([([(-20, 8), (20, 8)], 6)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 5.0, places=6)
    def test_parallel_no_trigger(self):
        segs, near = evaluate([([(2, -5), (2, 20)], 6)])
        self.assertEqual(segs, [])
        self.assertIsNone(near)
    def test_no_road(self):
        self.assertEqual(evaluate([]), ([], None))
    def test_far_road_no_trigger(self):
        segs, _ = evaluate([([(-20, 20), (20, 20)], 6)])
        self.assertEqual(segs, [])
    def test_heading_rotation(self):
        # 朝東(90°)時，東邊橫路變前方
        segs, near = evaluate([([(8, -20), (8, 20)], 6)], heading=90)
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 5.0, places=6)
        # 朝北時同一條路是平行側路，不觸發
        segs2, _ = evaluate([([(8, -20), (8, 20)], 6)], heading=0)
        self.assertEqual(segs2, [])
    def test_diagonal_crossing(self):
        segs, _ = evaluate([([(-10, 2), (10, 12)], 6)])
        self.assertTrue(segs)
    def test_behind_no_trigger(self):
        segs, _ = evaluate([([(-20, -8), (20, -8)], 6)])
        self.assertEqual(segs, [])

    # --- 最近邊距離：走廊裁剪 vs 舊 AABB ---
    def test_diagonal_nearest_uses_corridor_not_aabb(self):
        # 斜交63°：AABB 近角在走廊外 fwd=-0.68，舊算法 near=0 誤報
        # 「已在路上」；走廊內近緣實際在 lat=-0.9 處 fwd≈3.196。
        segs, near = evaluate([([(-10, 2), (10, 12)], 6)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 3.1959, places=3)
        # 顯示多邊形不裁到走廊，仍跨出 ±0.9
        self.assertLess(min(p[0] for p in segs[0]), -CORRIDOR_HALF)
    def test_diagonal_45_nearest(self):
        # 45°斜交且橫跨走廊：AABB near=0，裁剪後 ≈4.857
        segs, near = evaluate([([(-10, 0), (10, 20)], 6)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 4.8574, places=3)
    def test_diagonal_aabb_false_trigger_far(self):
        # AABB 近緣 7.32m 看似在範圍內，但走廊內路段近緣 11.20m
        # >10.5，實際還沒到，不可觸發。
        segs, near = evaluate([([(-10, 10), (10, 20)], 6)])
        self.assertEqual(segs, [])
        self.assertIsNone(near)
    def test_diagonal_aabb_false_trigger_behind(self):
        # 走廊內路段全在身後（裁剪後 max fwd≈-3.20），AABB 卻有
        # fwd=0.68 的走廊外近角，舊算法會誤觸發 near=0。
        segs, near = evaluate([([(-10, -2), (10, -12)], 6)])
        self.assertEqual(segs, [])
        self.assertIsNone(near)
    def test_on_road_nearest_clamps_zero(self):
        _, near = evaluate([([(-20, 0), (20, 0)], 6)])
        self.assertEqual(near, 0.0)
        # 斜路穿過使用者所在走廊：裁剪後 min fwd<0，一樣 clamp 0
        _, near = evaluate([([(-10, -5), (10, 5)], 6)])
        self.assertEqual(near, 0.0)
    def test_nearest_is_min_over_ways(self):
        # 斜交路裁剪近緣3.196 < 橫路近緣5，取3.196
        _, near = evaluate([([(-20, 8), (20, 8)], 6),
                            ([(-10, 2), (10, 12)], 6)])
        self.assertAlmostEqual(near, 3.1959, places=3)
    def test_corridor_edge_inclusive(self):
        # 多邊形左緣恰在 lat=0.9：仍算進走廊
        segs, near = evaluate([([(0.9, 8), (20, 8)], 6)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 5.0, places=6)
        segs, near = evaluate([([(0.91, 8), (20, 8)], 6)])
        self.assertEqual(segs, [])
        self.assertIsNone(near)
    def test_road_exit_boundary_inclusive(self):
        # 近緣恰10.5m仍回報（遲滯退出門檻），10.51m不回報
        segs, near = evaluate([([(-20, 13.5), (20, 13.5)], 6)])
        self.assertTrue(segs)
        self.assertAlmostEqual(near, 10.5, places=6)
        segs, _ = evaluate([([(-20, 13.51), (20, 13.51)], 6)])
        self.assertEqual(segs, [])
    def test_shallow_angle_no_trigger_even_crossing(self):
        # 與前向夾角約11°的路即使穿過走廊也視為平行沿路，不觸發
        segs, _ = evaluate([([(-2, -10), (2, 10)], 6)])
        self.assertEqual(segs, [])
    def test_diagonal_not_spanning_corridor_no_trigger(self):
        # 45°斜路只擦到走廊右側（裁剪近緣3.6）但未橫跨 ±0.9，
        # 依斜交規則不觸發，避免側邊斜路誤報。
        segs, near = evaluate([([(1.5, 3), (5, 6.5)], 3)])
        self.assertEqual(segs, [])
        self.assertIsNone(near)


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
    def test_clamp(self):
        self.assertEqual(width_estimate({"width": "1"}), 2)
        self.assertEqual(width_estimate({"width": "40"}), 25)
        self.assertEqual(width_estimate({"lanes": "20"}), 25)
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
        _, near = evaluate([([(-10, 6), (10, 6)],
                             width_estimate({"highway": "service"}))])
        self.assertAlmostEqual(near, 3.2, places=6)
        _, near = evaluate([([(-10, 6), (10, 6)],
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
        self.assertTrue(accept({**base, "access": "destination"}))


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
            now=130.0, last_query_at=100.0, last_success_at=100.0,
            moved_m=0))
        self.assertFalse(should_query(
            now=160.0, last_query_at=100.0, last_success_at=100.0,
            moved_m=11.9))
    def test_stationary_requery_once_stale_no_dead_zone(self):
        # 舊邏輯：60s已過期但120s cache擋重查，靜止時死區60秒。
        for now in (160.1, 180.0, 219.9):
            with self.subTest(now=now):
                self.assertTrue(should_query(
                    now=now, last_query_at=100.0,
                    last_success_at=100.0, moved_m=0))
    def test_move_triggers_even_while_fresh(self):
        self.assertTrue(should_query(
            now=130.0, last_query_at=100.0, last_success_at=100.0,
            moved_m=12.0))
    def test_min_interval_throttles(self):
        self.assertFalse(should_query(
            now=107.9, last_query_at=100.0, last_success_at=100.0,
            moved_m=50))
        self.assertTrue(should_query(
            now=108.0, last_query_at=100.0, last_success_at=100.0,
            moved_m=50))
    def test_backoff_and_inflight_block(self):
        self.assertFalse(should_query(
            now=200.0, last_query_at=100.0, last_success_at=100.0,
            moved_m=50, backoff_until=200.1))
        self.assertTrue(should_query(
            now=200.1, last_query_at=100.0, last_success_at=100.0,
            moved_m=50, backoff_until=200.1))
        self.assertFalse(should_query(
            now=200.0, last_query_at=100.0, last_success_at=100.0,
            moved_m=50, task_running=True))
    def test_never_succeeded_retries_after_backoff(self):
        self.assertFalse(should_query(
            now=110.0, last_query_at=100.0, last_success_at=None,
            moved_m=0, backoff_until=130.0))
        self.assertTrue(should_query(
            now=130.0, last_query_at=100.0, last_success_at=None,
            moved_m=0, backoff_until=130.0))
    def test_accuracy_gate(self):
        self.assertTrue(should_query(
            now=200.0, last_query_at=100.0, last_success_at=100.0,
            moved_m=50, accuracy_m=20.0))
        for acc in (-1, 20.1):
            with self.subTest(accuracy_m=acc):
                self.assertFalse(should_query(
                    now=200.0, last_query_at=100.0,
                    last_success_at=100.0, moved_m=50, accuracy_m=acc))
    def test_gps_fix_expiry(self):
        self.assertTrue(location_usable(age_s=5.0, accuracy_m=5))
        self.assertFalse(location_usable(age_s=5.1, accuracy_m=5))
        self.assertFalse(location_usable(age_s=1.0, accuracy_m=-1))


if __name__ == "__main__":
    unittest.main(verbosity=2)
