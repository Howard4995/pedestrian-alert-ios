#!/usr/bin/env python3
"""v1.83 步行導航靜態契約 + 幾何鏡像測試。

契約：NavigationManager 狀態機/MapKit 步行路線/偏離
證據累積 single-flight 重規劃/到達判定/語音警告優先
丟棄不補播/不碰 AVAudioSession/座標目的地路線不存
磁碟不上雲不進 JS 不進 log；LocationHub navigation
consumer（不需 heading，heading 只供 map）；
ContentView 原生入口/搜尋 sheet/膠囊/結束一鍵/語音
開關；警告邏輯零改（只注入 warningActiveProvider
唯讀查詢）。
雙檢查 P1 競態契約：.searching 關 sheet 取消在途
搜尋/deadline 並 generation++ 防復活；arrive 取消
在途 reroute；語音播中 0.25s 輪詢警告搶斷；到達
守衛（fix 年齡 >10s 丟、連續 2 筆確認、進度比例
守衛、adopt force 查年齡）；endNavigation/fail/關
sheet 清殘留、searchAndStart region 查新鮮度 ≤30s；
搜尋 sheet 偵測中緊急停止。
幾何鏡像：點到 polyline 投影、hAcc 分級門檻、轉彎
箭頭方位角差、到達守衛，與
Sources/NavigationManager.swift 同式。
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


def arrival_step(count, age, hacc, dest_dist, remaining,
                 total):
    """到達守衛鏡像：回 (新連續計數, 是否到達)。

    與 Swift updateProgress 同式：fix 年齡 >10s（或未來
    >5s）整筆丟並重置計數；近目的地＋進度守衛
    remaining <= max(60, total*0.15)＋hAcc<=30 才累積，
    連續 2 筆才到達，其餘重置。
    """
    if age > 10 or age < -5:
        return 0, False
    near = dest_dist <= 20 or remaining <= 15
    progress_guard = remaining <= max(60, total * 0.15)
    if near and progress_guard and 0 <= hacc <= 30:
        count += 1
        return count, count >= 2
    return 0, False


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

    def test_arrival_guard_mirror(self):
        # 單筆新鮮合格 fix 不到達，連續第 2 筆才到達。
        count, arrived = arrival_step(
            0, age=1, hacc=10, dest_dist=10,
            remaining=10, total=1000)
        self.assertEqual((count, arrived), (1, False))
        count, arrived = arrival_step(
            count, age=1, hacc=10, dest_dist=8,
            remaining=8, total=1000)
        self.assertEqual((count, arrived), (2, True))
        # 過期 fix 整筆丟並重置：舊 fix 在目的地也不算。
        count, arrived = arrival_step(
            1, age=30, hacc=10, dest_dist=0,
            remaining=0, total=1000)
        self.assertEqual((count, arrived), (0, False))
        # 未來時間戳同樣不可信。
        count, arrived = arrival_step(
            1, age=-60, hacc=10, dest_dist=0,
            remaining=0, total=1000)
        self.assertEqual((count, arrived), (0, False))
        # 環形路線起點靠近目的地：進度守衛擋下，
        # 連續多筆也不誤觸到達。
        count = 0
        for _ in range(3):
            count, arrived = arrival_step(
                count, age=1, hacc=5, dest_dist=10,
                remaining=2000, total=2000)
            self.assertFalse(arrived)
        self.assertEqual(count, 0)
        # hAcc 太差不累積；不合格筆重置連續計數。
        count, arrived = arrival_step(
            1, age=1, hacc=40, dest_dist=10,
            remaining=10, total=1000)
        self.assertEqual((count, arrived), (0, False))
        count, arrived = arrival_step(
            1, age=1, hacc=10, dest_dist=100,
            remaining=100, total=1000)
        self.assertEqual((count, arrived), (0, False))
        # 短路線：remaining<=60 進度守衛放行。
        count, arrived = arrival_step(
            1, age=1, hacc=10, dest_dist=15,
            remaining=50, total=100)
        self.assertEqual((count, arrived), (2, True))

    def test_turn_arrows(self):
        self.assertEqual(turn_arrow(0), "↑")
        self.assertEqual(turn_arrow(90), "→")
        self.assertEqual(turn_arrow(-90), "←")
        self.assertEqual(turn_arrow(45), "↗")
        self.assertEqual(turn_arrow(-45), "↖")
        self.assertEqual(turn_arrow(180), "↩")
        self.assertEqual(turn_arrow(350), "↑")


def body(src, start, end):
    """擷取 start..end 之間的函式體文字（契約斷言用）。"""
    i = src.index(start)
    j = src.index(end, i)
    return src[i:j]


class NavigationContractTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.nav = read("Sources/NavigationManager.swift")
        cls.hub = read("Sources/LocationHub.swift")
        cls.engine = read("Sources/WarningEngine.swift")
        cls.content = read("App/ContentView.swift")
        cls.project = read("project.yml")
        cls.privacy = read("ci/PrivacyInfo.xcprivacy")

    def test_state_machine_and_mapkit(self):
        for needle in ["case idle", "case searching",
                       "case routing", "case navigating",
                       "case arrived", "case failed",
                       "MKLocalSearchCompleter",
                       "MKLocalSearch.Request(completion:",
                       "MKDirections", "transportType = .walking",
                       "ObservableObject"]:
            self.assertIn(needle, self.nav)

    def test_location_consumer_no_heading(self):
        self.assertIn("case navigation", self.hub)
        self.assertIn("navigationActive", self.hub)
        self.assertIn("startConsumer(.navigation)", self.nav)
        self.assertIn("stopConsumer(.navigation)", self.nav)
        self.assertIn("addLocationObserver", self.nav)
        # 導航不需要 heading（箭頭由路線幾何算）：
        # 不訂閱 heading observer、無 headingDeg 死碼，
        # hub heading 只供 map consumer。
        self.assertNotIn("addHeadingObserver", self.nav)
        self.assertNotIn("headingDeg", self.nav)
        self.assertIn(
            "if mapActive, CLLocationManager"
            ".headingAvailable()", self.hub)
        self.assertIn("guard let self, self.mapActive else",
                      self.hub)
        self.assertNotIn("if mapActive || navigationActive",
                         self.hub)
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

    def test_cancel_in_flight_contract(self):
        # cancelInFlight 是所有競態取消的單一入口：
        # generation++＋取消 deadline/search/directions。
        cancel = body(self.nav, "private func cancelInFlight()",
                      "private func clearSessionResidues")
        for needle in ["generation += 1",
                       "deadlineWork?.cancel()",
                       "activeSearch?.cancel()",
                       "activeDirections?.cancel()",
                       "activeSearch = nil",
                       "activeDirections = nil"]:
            self.assertIn(needle, cancel)

    def test_end_search_session_cancels_searching(self):
        # P1-1：.searching 關 sheet 取消在途搜尋，
        # 遲到 callback 不得復活無定位導航；導航/
        # 規劃中（isActive）關 sheet 不取消。
        end = body(self.nav, "func endSearchSession()",
                   "private var isFailed")
        self.assertIn("guard !isActive else { return }", end)
        self.assertIn("cancelInFlight()", end)
        self.assertIn("clearSessionResidues"
                      "(clearDestination: true)", end)
        self.assertIn("stopConsumer(.navigation)", end)

    def test_arrive_cancels_reroute(self):
        # P1-2：arrive 取消在途 reroute/deadline，
        # 遲到 callback 不得打回 navigating。
        arrive = body(self.nav, "private func arrive()",
                      "private func refreshStatus")
        self.assertIn("cancelInFlight()", arrive)
        self.assertIn("rerouting = false", arrive)
        self.assertIn("state = .arrived", arrive)
        # 到達顯示保留目的地名稱，只清定位殘留。
        self.assertIn("clearSessionResidues"
                      "(clearDestination: false)", arrive)

    def test_voice_preempt_poll(self):
        # P1-3：播音期間 0.25s 輪詢警告 provider，
        # 警告出現 stopSpeaking 搶斷；播完自停。
        speak = body(self.nav, "private func speak(",
                     "private func startSpeechWatch()")
        self.assertIn("startSpeechWatch()", speak)
        watch = body(self.nav,
                     "private func startSpeechWatch()",
                     "private func stopSpeechWatch()")
        self.assertIn("Timer(timeInterval: 0.25", watch)
        self.assertIn("warningActiveProvider?() == true",
                      watch)
        self.assertIn("synthesizer.stopSpeaking"
                      "(at: .immediate)", watch)
        self.assertIn("speechWatchTicks >= 80", watch)
        # 關語音/結束/失敗/關 sheet 都停輪詢。
        self.assertGreaterEqual(
            self.nav.count("stopSpeechWatch()"), 5)

    def test_arrival_guard_contract(self):
        # P1-4：fix 年齡過濾、連續 2 筆確認、進度
        # 比例守衛、adopt force 查年齡。
        progress = body(
            self.nav, "private func updateProgress(",
            "private func refreshInstruction()")
        self.assertIn("isFresh(fix, within: 10)", progress)
        self.assertIn("arrivalCandidateCount += 1", progress)
        self.assertIn("arrivalCandidateCount >= 2", progress)
        self.assertIn("remaining <= max(60, "
                      "routeTotalM * 0.15)", progress)
        self.assertIn("nearDestination", progress)
        self.assertIn("progressGuard", progress)
        plan = body(self.nav, "private func planRoute(",
                    "private func adopt(route:")
        self.assertIn("isFresh(fix, within: 30)", plan)
        self.assertIn("isFresh(fix, within: 10)", plan)
        self.assertIn("updateProgress(fix: fix, force: true)",
                      plan)
        fresh = body(self.nav, "private func isFresh(",
                     "private func clearRoute()")
        self.assertIn("age >= -5 && age <= seconds", fresh)

    def test_residue_clearing(self):
        # P1-5：endNavigation/fail/關 sheet 清
        # latestFix/regionCenter/completer.region/目的地；
        # searchAndStart region 查新鮮度 ≤30s。
        clear = body(
            self.nav,
            "private func clearSessionResidues",
            "private func isFresh(")
        for needle in ["latestFix = nil",
                       "regionCenter = nil",
                       "completer.region = MKCoordinateRegion(",
                       "destinationItem = nil",
                       'destinationName = ""']:
            self.assertIn(needle, clear)
        end_nav = body(self.nav, "func endNavigation()",
                       "private func fail(")
        self.assertIn("cancelInFlight()", end_nav)
        self.assertIn("clearSessionResidues"
                      "(clearDestination: true)", end_nav)
        fail = body(self.nav, "private func fail(",
                    "private func cancelInFlight()")
        self.assertIn("cancelInFlight()", fail)
        self.assertIn("clearRoute()", fail)
        self.assertIn("clearSessionResidues"
                      "(clearDestination: true)", fail)
        search = body(self.nav, "func searchAndStart(",
                      "private func resolveAndRoute(")
        self.assertIn("isFresh(fix, within: 30)", search)

    def test_sheet_emergency_stop_capsule_height(self):
        # P1-6：搜尋 sheet 偵測中緊急停止（比照 PiP
        # sheet）；膠囊按鈕高度 ≥44。
        sheet = body(self.content,
                     "private struct NavigationSearchSheet",
                     ".onAppear { manager.beginSearchSession() }")
        self.assertIn("engine.isRunning", sheet)
        self.assertIn("■ 緊急停止", sheet)
        self.assertIn('accessibilityLabel("緊急停止偵測")',
                      sheet)
        self.assertIn("onEmergencyStop", sheet)
        self.assertIn("engine.stop()", self.content)
        overlay = body(self.content,
                       "private struct NavigationOverlayView",
                       "private struct NavigationSearchSheet")
        self.assertNotIn("minHeight: 36", overlay)
        self.assertNotIn("minHeight: 40", overlay)
        self.assertGreaterEqual(
            overlay.count("minHeight: 44"), 2)

    def test_privacy_wording(self):
        # PrivacyInfo 首句須涵蓋雷達地圖與步行導航
        # 兩種位置外送情境，不可只寫地圖。
        self.assertIn("開啟雷達地圖（預設關）", self.privacy)
        self.assertIn("或使用步行導航時傳給 Apple",
                      self.privacy)

    def test_version_184(self):
        self.assertIn('PEDESTRIAN_IPA_VERSION: "1.91"',
                      self.project)
        self.assertIn("步行導航", self.project)

    def test_gps_fix_gate_and_auth_recovery(self):
        # v1.84 GPS 無法調用修復：規劃前等首筆 fix、
        # 不靠 forCurrentLocation、授權回流、錯誤不吞、
        # 持久化開關授權重置時啟動補請求。
        nav = self.nav
        self.assertIn("waitForFixThenRoute", nav)
        self.assertIn("tryPendingRoute", nav)
        self.assertNotIn("MKMapItem.forCurrentLocation", nav)
        self.assertIn("addAuthorizationObserver", nav)
        self.assertIn("addErrorObserver", nav)
        self.assertIn("gpsNeedsSettings", nav)
        self.assertIn("openSettingsURLString", self.content)
        hub = (ROOT / "Sources/LocationHub.swift").read_text()
        self.assertNotIn("requestLocation()", hub)
        self.assertIn("errorObservers", hub)
        for name in ("MapOverlay.swift", "SpeedFusion.swift"):
            src = (ROOT / "Sources" / name).read_text()
            self.assertIn("requestAuthorizationIfNeeded()", src)


if __name__ == "__main__":
    unittest.main(verbosity=2)
