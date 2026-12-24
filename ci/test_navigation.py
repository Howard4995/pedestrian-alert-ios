#!/usr/bin/env python3
"""v1.83 步行導航靜態契約 + 幾何鏡像測試。

契約：NavigationManager 狀態機/MapKit 步行路線/偏離
證據累積 single-flight 重規劃/到達判定/語音警告優先
丟棄不補播/不碰 AVAudioSession/座標目的地路線不存
磁碟不上雲不進 JS 不進 log；LocationHub navigation
consumer（heading 比照 map）；ContentView 原生入口/
搜尋 sheet/膠囊/結束一鍵/語音開關；警告邏輯零改
（只注入 warningActiveProvider 唯讀查詢）。
幾何鏡像：點到 polyline 投影、hAcc 分級門檻、轉彎
箭頭方位角差，與 Sources/NavigationManager.swift 同式。
"""
import math
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def read(rel):
    return (ROOT / rel).read_text(encoding="utf-8")


# ---- 幾何鏡像（與 Swift 同式） ----

def en_offset(frm, to):
    r = 6_371_000.0
    dlat = (to[0] - frm[0]) * math.pi / 180
    dlon = (to[1] - frm[1]) * math.pi / 180
    if dlon > math.pi:
        dlon -= 2 * math.pi
    if dlon < -math.pi:
        dlon += 2 * math.pi
    return (dlon * r * math.cos(frm[0] * math.pi / 180),
            dlat * r)


def project(fix, points, cum):
    best = None
    for i in range(len(points) - 1):
        a = en_offset(fix, points[i])
        b = en_offset(fix, points[i + 1])
        dx, dy = b[0] - a[0], b[1] - a[1]
        len2 = dx * dx + dy * dy
        t = min(1, max(0, -(a[0] * dx + a[1] * dy) / len2)) \
            if len2 > 0 else 0
        perp = math.hypot(a[0] + t * dx, a[1] + t * dy)
        prog = cum[i] + t * (cum[i + 1] - cum[i])
        if best is None or perp < best[1]:
            best = (prog, perp)
    return best


def deviation_threshold(hacc):
    if hacc < 0 or hacc > 50:
        return None
    return 25 if hacc <= 10 else (35 if hacc <= 25 else 50)


def turn_arrow(delta):
    while delta > 180:
        delta -= 360
    while delta < -180:
        delta += 360
    a = abs(delta)
    if a < 25:
        return "↑"
    if a > 160:
        return "↩"
    if delta > 0:
        return "↗" if a < 60 else ("→" if a < 120 else "↘")
    return "↖" if a < 60 else ("←" if a < 120 else "↙")


class GeometryMirrorTest(unittest.TestCase):
    def test_projection_on_straight_route(self):
        # 北向 200m 路線（緯度差），fix 在中點東 10m。
        pts = [(25.0, 121.5), (25.0018, 121.5)]
        cum = [0, 200.0]
        fix = (25.0009, 121.5 + 10 / (111320 *
               math.cos(math.radians(25.0))))
        prog, perp = project(fix, pts, cum)
        self.assertAlmostEqual(prog, 100, delta=3)
        self.assertAlmostEqual(perp, 10, delta=1)

    def test_projection_clamps_to_ends(self):
        pts = [(25.0, 121.5), (25.0018, 121.5)]
        prog, _ = project((24.999, 121.5), pts, [0, 200.0])
        self.assertAlmostEqual(prog, 0, delta=1)
        prog, _ = project((25.003, 121.5), pts, [0, 200.0])
        self.assertAlmostEqual(prog, 200, delta=1)

    def test_deviation_thresholds_by_hacc(self):
        self.assertEqual(deviation_threshold(5), 25)
        self.assertEqual(deviation_threshold(20), 35)
        self.assertEqual(deviation_threshold(40), 50)
        self.assertIsNone(deviation_threshold(80))
        self.assertIsNone(deviation_threshold(-1))

    def test_turn_arrows(self):
        self.assertEqual(turn_arrow(0), "↑")
        self.assertEqual(turn_arrow(90), "→")
        self.assertEqual(turn_arrow(-90), "←")
        self.assertEqual(turn_arrow(45), "↗")
        self.assertEqual(turn_arrow(-45), "↖")
        self.assertEqual(turn_arrow(180), "↩")
        self.assertEqual(turn_arrow(350), "↑")


class NavigationContractTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.nav = read("Sources/NavigationManager.swift")
        cls.hub = read("Sources/LocationHub.swift")
        cls.engine = read("Sources/WarningEngine.swift")
        cls.content = read("App/ContentView.swift")
        cls.project = read("project.yml")

    def test_state_machine_and_mapkit(self):
        for needle in ["case idle", "case searching",
                       "case routing", "case navigating",
                       "case arrived", "case failed",
                       "MKLocalSearchCompleter",
                       "MKLocalSearch.Request(completion:",
                       "MKDirections", "transportType = .walking",
                       "ObservableObject"]:
            self.assertIn(needle, self.nav)

    def test_location_consumer_heading(self):
        self.assertIn("case navigation", self.hub)
        self.assertIn("navigationActive", self.hub)
        self.assertIn("mapActive || navigationActive", self.hub)
        self.assertIn("startConsumer(.navigation)", self.nav)
        self.assertIn("stopConsumer(.navigation)", self.nav)
        self.assertIn("addHeadingObserver", self.nav)
        self.assertIn("addLocationObserver", self.nav)
        # 不自建 CLLocationManager，共用 hub。
        self.assertNotIn("CLLocationManager()", self.nav)

    def test_deviation_reroute_arrival(self):
        for needle in ["deviationCount >= 3",
                       "now - deviationFirstAt >= 8",
                       "now - lastRerouteAt >= 30",
                       "rerouting", "沿用原路線",
                       "destDist <= 20",
                       "horizontalAccuracy <= 30"]:
            self.assertIn(needle, self.nav)

    def test_voice_warning_priority_no_session_touch(self):
        self.assertIn("AVSpeechSynthesizer", self.nav)
        self.assertIn("warningActiveProvider", self.nav)
        self.assertIn("voiceEnabled: Bool = true", self.nav)
        # 不碰警告音的 audio session。
        self.assertNotIn("AVAudioSession.sharedInstance", self.nav)
        self.assertNotIn("setCategory", self.nav)
        # 引擎只注入唯讀警告查詢，警告邏輯零改。
        self.assertIn("navigation.warningActiveProvider",
                      self.engine)
        self.assertIn("state.level >= .caution", self.engine)
        self.assertIn("let navigation: NavigationManager",
                      self.engine)

    def test_privacy_no_persistence_no_js_no_log(self):
        for banned in ["print(", "NSLog", "os_log",
                       "WebBridge", "evaluateJavaScript",
                       "FileManager", "write(to"]:
            self.assertNotIn(banned, self.nav)
        # UserDefaults 只存語音開關，不存目的地/座標。
        self.assertEqual(self.nav.count("UserDefaults"), 2)
        self.assertIn('"navVoiceEnabled"', self.nav)
        for banned in ["destinationName\"",
                       "forKey: \"navDestination",
                       "forKey: \"destination"]:
            self.assertNotIn(banned, self.nav)

    def test_ui_entry_sheet_capsule(self):
        for needle in ["NavigationOverlayView",
                       "NavigationSearchSheet",
                       "navSheetOpen", "結束導航",
                       "語音轉彎提示", "搜尋並開始導航",
                       "beginSearchSession",
                       "endSearchSession", "endNavigation"]:
            self.assertIn(needle, self.content)

    def test_version_183(self):
        self.assertIn('PEDESTRIAN_IPA_VERSION: "1.83"',
                      self.project)
        self.assertIn("步行導航", self.project)


if __name__ == "__main__":
    unittest.main(verbosity=2)
