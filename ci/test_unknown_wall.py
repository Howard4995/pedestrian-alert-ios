#!/usr/bin/env python3
"""右牆維修（5 代理共識 A+B+C-lite）合成鏡像測試。

鏡像 Sources/DepthEstimator.swift unknownObstaclesDetailed
的縱向側平面分類（TierA 抑制/TierB 整形）、measuredWidthM
與不對稱決策區間公式，以及 WebUI/bridge.js thinBoxDims
三軸薄盒表（含舊殼 fallback；node 可用時抽出 JS 函數
實跑比對）。只鎖公式/門檻內部一致性與原始碼契約；
真機深度品質不在此宣稱。

案例：右牆抑制+blockedRight、左牆、前牆 blocksAhead
保留、走廊柱保留、侵入牆 TierB、牆+突出柱不抑制、
DA 相對錨定不抑制、weak 窄柱不抑制、
widthM != halfWidth*2、區間 [0.7,2] 不進走廊 /
[0.5,2] 進 / 貼邊 [0.6,2] 進、舊殼 fallback。
"""
import json
import math
import pathlib
import shutil
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent


def pct(sorted_xs, q):
    return sorted_xs[int((len(sorted_xs) - 1) * q)]


def median(xs):
    s = sorted(xs)
    return s[len(s) // 2]


def clamp(v, lo, hi):
    return min(hi, max(lo, v))


def classify_side_plane(depths, lats, *, is_core=True,
                        is_wall=False, strip_discarded=False,
                        relative_anchored=False,
                        valid_area=100000, min_area=100,
                        height_ok=True):
    """鏡像 DepthEstimator 縱向側平面判準。

    回傳 innerEdge（float）或 None（不抑制/不整形）。
    weak 窄柱在 Swift 端以 is_core=False / is_wall
    路徑排除（weak 只走 narrowTall/isWall），此處以
    is_core=False 表示。
    """
    sd = sorted(depths)
    sl = sorted(lats)
    depth_p05, depth_p10 = pct(sd, 0.05), pct(sd, 0.10)
    depth_p50, depth_p95 = pct(sd, 0.50), pct(sd, 0.95)
    lat_p10, lat_p90 = pct(sl, 0.10), pct(sl, 0.90)
    lat_med = sl[len(sl) // 2]
    lat_spread90 = lat_p90 - lat_p10
    if not (is_core and not is_wall and not strip_discarded
            and not relative_anchored
            and len(depths) >= min_area and height_ok
            and depth_p95 - depth_p05 >= 1.2
            and depth_p10 >= 0.35
            and len(depths) <= valid_area * 0.35
            and ((lat_p10 > 0 and lat_p90 > 0)
                 or (lat_p10 < 0 and lat_p90 < 0))
            and lat_spread90
            <= min(0.35, 0.18 + 0.03 * depth_p50)):
        return None
    paired = sorted(zip(depths, lats))
    third = max(1, len(paired) // 3)
    near_bin, far_bin = paired[:third], paired[-third:]
    d_near = median([p[0] for p in near_bin])
    d_far = median([p[0] for p in far_bin])
    if d_far > d_near + 0.3:
        slope = abs(median([p[1] for p in far_bin])
                    - median([p[1] for p in near_bin])) \
            / (d_far - d_near)
    else:
        slope = math.inf
    bins = {}
    for d, lat in zip(depths, lats):
        residual = lat_med - lat if lat_med > 0 \
            else lat - lat_med
        if residual > 0.22:
            bins[int(d / 0.5)] = bins.get(int(d / 0.5), 0) + 1
    cluster_threshold = max(24, min_area // 2)
    has_protrusion = any(c >= cluster_threshold
                         for c in bins.values())
    if slope <= 0.12 and not has_protrusion:
        return abs(lat_med) - lat_spread90 / 2 - 0.10
    return None


def tier_of(inner_edge):
    if inner_edge is None:
        return "normal"
    return "A" if inner_edge > 0.75 else "B"


def tier_b_obstacle(lat_p10, lat_p90, inner_edge):
    """鏡像 TierB 整形：halfWidth/區間/caution 封頂。"""
    spread90 = lat_p90 - lat_p10
    return {
        "halfWidth": clamp(spread90 / 2 + 0.10, 0.15, 0.35),
        "latLo": lat_p10 - 0.10,
        "latHi": lat_p90 + 0.10,
        "maxCautionOnly": inner_edge >= 0.35,
        "blocksAhead": False,
        "measuredWidthM": clamp(spread90, 0.05, 12.0),
    }


def in_corridor_interval(lo, hi, corridor_half=0.6):
    return hi >= -corridor_half and lo <= corridor_half


def wall_pixels(lat_center, spread=0.2, d_lo=0.8, d_hi=3.3,
                n=600, slope=0.0):
    depths, lats = [], []
    for i in range(n):
        f = i / (n - 1)
        d = d_lo + (d_hi - d_lo) * f
        # lat 在 spread 內均勻散布（確定性鋸齒）
        off = ((i * 37) % 101) / 100.0 - 0.5
        depths.append(d)
        lats.append(lat_center + off * spread
                    + slope * (d - d_lo))
    return depths, lats


def thin_box_dims(o):
    """鏡像 bridge.js thinBoxDims（node 抽測另行比對）。"""
    has_safety = isinstance(o.get("safetyHalfWidthM"),
                            (int, float))
    if has_safety:
        safety_half = clamp(o["safetyHalfWidthM"], 0, 3.4)
    elif o.get("superClass") == "unknown" \
            and isinstance(o.get("widthM"), (int, float)):
        safety_half = clamp(o["widthM"] / 2, 0, 3.4)
    else:
        safety_half = None
    if isinstance(o.get("heightM"), (int, float)):
        return {"w": clamp(o.get("widthM") or 0.3, 0.15, 8.0),
                "h": clamp(o["heightM"], 0.15, 3.0),
                "d": 0.15, "safetyHalf": safety_half}
    measured = o.get("widthM")
    if o.get("superClass") == "unknown" and not has_safety \
            and measured is not None:
        measured = clamp(measured * 0.35, 0.15, 0.6)
    sc = o.get("superClass")
    if sc == "vehicle":
        return {"w": clamp(0.45 if measured is None
                           else measured, 0.15, 4.0),
                "h": 1.55, "d": 0.55,
                "safetyHalf": safety_half}
    if sc == "person":
        return {"w": clamp(0.45 if measured is None
                           else measured, 0.15, 0.6),
                "h": 1.7, "d": 0.30,
                "safetyHalf": safety_half}
    if sc == "static":
        w = clamp(0.45 if measured is None else measured,
                  0.15, 4.0)
        return {"w": w, "h": clamp(w, 0.15, 1.9),
                "d": 0.30, "safetyHalf": safety_half}
    return {"w": 0.45 if measured is None
            else clamp(measured, 0.15, 4.0),
            "h": 1.25, "d": 0.30, "safetyHalf": safety_half}


class SidePlaneTest(unittest.TestCase):
    def test_right_wall_tier_a_blocked_right(self):
        depths, lats = wall_pixels(1.2)
        inner = classify_side_plane(depths, lats)
        self.assertIsNotNone(inner)
        self.assertGreater(inner, 0.75)
        self.assertEqual(tier_of(inner), "A")
        # TierA 語意：不發障礙、只擋右側（latMed>0）
        self.assertGreater(median(lats), 0)

    def test_left_wall_tier_a(self):
        depths, lats = wall_pixels(-1.3)
        inner = classify_side_plane(depths, lats)
        self.assertEqual(tier_of(inner), "A")
        self.assertLess(median(lats), 0)

    def test_front_wall_blocks_ahead_retained(self):
        # 前牆：forward 延伸小、lat 跨走廊 -> 非側平面
        depths, lats = [], []
        for i in range(800):
            depths.append(2.0 + ((i * 13) % 17) / 100.0)
            lats.append(-1.2 + 2.4 * (i % 100) / 99.0)
        inner = classify_side_plane(depths, lats,
                                    is_wall=True)
        self.assertIsNone(inner)
        # 即使不標 is_wall，延伸不足也不抑制
        self.assertIsNone(classify_side_plane(depths, lats))

    def test_corridor_pillar_retained(self):
        depths, lats = wall_pixels(0.1, spread=0.3,
                                   d_lo=1.8, d_hi=2.2, n=400)
        self.assertIsNone(classify_side_plane(depths, lats))

    def test_intruding_wall_tier_b(self):
        depths, lats = wall_pixels(0.65)
        inner = classify_side_plane(depths, lats)
        self.assertEqual(tier_of(inner), "B")
        sl = sorted(lats)
        ob = tier_b_obstacle(pct(sl, 0.10), pct(sl, 0.90),
                             inner)
        self.assertFalse(ob["blocksAhead"])
        # innerEdge ~0.45 >= 0.35 -> caution 封頂
        self.assertTrue(ob["maxCautionOnly"])
        # halfWidth 無 0.35 下限、無 touches +0.4
        self.assertLess(ob["halfWidth"], 0.35)
        self.assertAlmostEqual(
            ob["halfWidth"],
            clamp((pct(sl, 0.90) - pct(sl, 0.10)) / 2 + 0.10,
                  0.15, 0.35), places=9)
        # 區間侵入走廊 -> inCorridor
        self.assertTrue(in_corridor_interval(ob["latLo"],
                                             ob["latHi"]))

    def test_tier_b_inner_below_035_full_core(self):
        depths, lats = wall_pixels(0.5)
        inner = classify_side_plane(depths, lats)
        self.assertEqual(tier_of(inner), "B")
        self.assertLess(inner, 0.35)
        sl = sorted(lats)
        ob = tier_b_obstacle(pct(sl, 0.10), pct(sl, 0.90),
                             inner)
        self.assertFalse(ob["maxCautionOnly"])

    def test_wall_with_protruding_pillar_not_suppressed(self):
        depths, lats = wall_pixels(1.2)
        # 突出柱：lat 朝走廊殘差 0.45m、同 forward bin 成簇
        for i in range(120):
            depths.append(1.6 + (i % 10) / 100.0)
            lats.append(0.75 + ((i * 7) % 11) / 100.0 - 0.05)
        self.assertIsNone(classify_side_plane(depths, lats))

    def test_da_relative_anchored_not_suppressed(self):
        depths, lats = wall_pixels(1.2)
        self.assertIsNone(classify_side_plane(
            depths, lats, relative_anchored=True))

    def test_weak_narrow_and_strip_not_suppressed(self):
        depths, lats = wall_pixels(1.2)
        self.assertIsNone(classify_side_plane(
            depths, lats, is_core=False))  # weak 窄柱路徑
        self.assertIsNone(classify_side_plane(
            depths, lats, strip_discarded=True))

    def test_slanted_wall_slope_rejected(self):
        depths, lats = wall_pixels(1.2, slope=0.3)
        self.assertIsNone(classify_side_plane(depths, lats))

    def test_close_face_mass_rejected(self):
        depths, lats = wall_pixels(1.2, d_lo=0.1, d_hi=1.6)
        self.assertIsNone(classify_side_plane(depths, lats))


class IntervalAndWidthTest(unittest.TestCase):
    def test_interval_corridor_overlap(self):
        self.assertFalse(in_corridor_interval(0.7, 2.0))
        self.assertTrue(in_corridor_interval(0.5, 2.0))
        self.assertTrue(in_corridor_interval(0.6, 2.0))
        self.assertFalse(in_corridor_interval(-2.0, -0.7))
        self.assertTrue(in_corridor_interval(-2.0, -0.6))

    def test_width_m_not_half_width_times_two(self):
        # 一般未知障礙：實測跨度 0.3，halfWidth 安全公式
        # 0.35 下限 + pad 0.19 + touches 0.4 = 0.94
        measured = 0.3
        half_width = max(0.35, 0.24 / 2 / 0.8) + 0.19 + 0.4
        self.assertNotAlmostEqual(measured, half_width * 2)
        # 原始碼契約：發出 widthM 禁止 halfWidth*2
        engine = (ROOT / "Sources/WarningEngine.swift") \
            .read_text()
        self.assertNotIn("halfWidth*2", engine)
        self.assertNotIn("halfWidth * 2", engine)
        self.assertIn("cached.measuredWidthM", engine)
        self.assertIn("coast.measuredWidthM", engine)

    def test_merge_interval_union_lat_not_midpoint(self):
        # 合併存真區間聯集、latM 保留最近碎片值
        lo = min(0.7, 0.9)
        hi = max(2.0, 1.4)
        lat_m = 1.0  # 最近碎片 lat，不改 (lo+hi)/2=1.35
        self.assertEqual((lo, hi), (0.7, 2.0))
        self.assertNotEqual(lat_m, (lo + hi) / 2)
        self.assertFalse(in_corridor_interval(lo, hi))


class ThinBoxDimsTest(unittest.TestCase):
    CASES = [
        # (input, w, h, d, safetyHalf)
        ({"superClass": "unknown", "widthM": 0.3,
          "safetyHalfWidthM": 0.94}, 0.3, 1.25, 0.30, 0.94),
        ({"superClass": "unknown", "widthM": None,
          "safetyHalfWidthM": 0.5}, 0.45, 1.25, 0.30, 0.5),
        # 舊殼 fallback：widthM=舊安全直徑 1.5 -> 核心縮小
        ({"superClass": "unknown", "widthM": 1.5},
         0.525, 1.25, 0.30, 0.75),
        ({"superClass": "vehicle", "widthM": 1.8,
          "safetyHalfWidthM": 1.1}, 1.8, 1.55, 0.55, 1.1),
        ({"superClass": "person", "widthM": 0.9,
          "safetyHalfWidthM": 0.6}, 0.6, 1.7, 0.30, 0.6),
        ({"superClass": "static", "widthM": 2.5,
          "safetyHalfWidthM": 1.4}, 2.5, 1.9, 0.30, 1.4),
        ({"superClass": "static", "widthM": 3.0,
          "heightM": 5.0, "safetyHalfWidthM": 1.6},
         3.0, 3.0, 0.15, 1.6),
    ]

    def test_python_mirror(self):
        for inp, w, h, d, safety in self.CASES:
            got = thin_box_dims(inp)
            self.assertAlmostEqual(got["w"], w, places=9)
            self.assertAlmostEqual(got["h"], h, places=9)
            self.assertAlmostEqual(got["d"], d, places=9)
            self.assertAlmostEqual(got["safetyHalf"], safety,
                                   places=9)

    def test_js_extracted_matches(self):
        node = shutil.which("node")
        if not node:
            self.skipTest("node unavailable")
        js = (ROOT / "WebUI/bridge.js").read_text()
        start = js.index("function thinBoxDims(o) {")
        depth = 0
        end = start
        for i in range(start, len(js)):
            if js[i] == "{":
                depth += 1
            elif js[i] == "}":
                depth -= 1
                if depth == 0:
                    end = i + 1
                    break
        harness = (
            "function clamp(v,lo,hi){"
            "return Math.min(hi,Math.max(lo,v));}\n"
            "function isNum(v){return typeof v==='number'"
            "&&isFinite(v);}\n"
            + js[start:end] + "\n"
            + "var cases=" + json.dumps(
                [c[0] for c in self.CASES]) + ";\n"
            + "console.log(JSON.stringify("
              "cases.map(thinBoxDims)));\n")
        out = subprocess.run([node, "-e", harness],
                             capture_output=True, text=True,
                             timeout=30)
        self.assertEqual(out.returncode, 0, out.stderr)
        results = json.loads(out.stdout)
        for (inp, w, h, d, safety), got in zip(
                self.CASES, results):
            self.assertAlmostEqual(got["w"], w, places=9)
            self.assertAlmostEqual(got["h"], h, places=9)
            self.assertAlmostEqual(got["d"], d, places=9)
            self.assertAlmostEqual(got["safetyHalf"], safety,
                                   places=9)


class SourceContractTest(unittest.TestCase):
    def test_swift_contracts(self):
        depth = (ROOT / "Sources/DepthEstimator.swift") \
            .read_text()
        for needle in ("sidePlaneBlockedLeft",
                       "sidePlaneBlockedRight",
                       "measuredWidthM", "latLoM", "latHiM",
                       "isRelativeAnchored"):
            self.assertIn(needle, depth)
        engine = (ROOT / "Sources/WarningEngine.swift") \
            .read_text()
        for needle in ("unknownSidePlaneBlockedLeft",
                       "sidePlaneBlockedRight:",
                       "latLoOff", "latHiOff"):
            self.assertIn(needle, engine)
        bridge = (ROOT / "Sources/WebBridge.swift") \
            .read_text()
        self.assertIn("safetyHalfWidthM", bridge)
        self.assertIn("widthTruncated", bridge)
        pip = (ROOT / "Sources/PiPController.swift") \
            .read_text()
        for needle in ("safetyHalfWidthM", "widthTruncated",
                       "superClassRaw", "thinBoxDims"):
            self.assertIn(needle, pip)
        js = (ROOT / "WebUI/bridge.js").read_text()
        self.assertIn("function thinBoxDims(o)", js)
        self.assertIn("eye = [0, 10.0, 2.8]", js)
        self.assertIn("speedChip", js)
        self.assertNotIn("g.cube(", js)


if __name__ == "__main__":
    unittest.main()
