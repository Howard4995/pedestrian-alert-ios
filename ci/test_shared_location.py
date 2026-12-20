#!/usr/bin/env python3
"""第21項後半：雙 LocationManager 語意統一契約測試。

SpeedFusion 與 RoadAhead 各持 manager，但授權狀態、
精度/暫停政策、失敗分類共用 Sources/SharedLocation.swift
同一套。本檔以 python 鏡像純函式判定（授權 issue、
失敗分類、是否啟動更新），並靜態錨定兩消費者都走
共用層、不再各自硬寫精度/授權請求/暫停。
"""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Sources"


def read(name):
    return (SOURCES / name).read_text()


# --- 鏡像 RoadAhead.authorizationIssue（第21項前半判定，
# --- 共用中心與兩消費者同源） ---
def authorization_issue(status, accuracy):
    if status == "denied":
        return "denied"
    if status == "restricted":
        return "restricted"
    if status == "notDetermined":
        return "notDetermined"
    if status in ("authorizedWhenInUse", "authorizedAlways"):
        return ("reducedAccuracy"
                if accuracy == "reducedAccuracy" else None)
    return "restricted"  # @unknown default


# --- 鏡像 SharedLocationPolicy.failureKind ---
def failure_kind(code):
    return {
        "locationUnknown": "transient",
        "denied": "denied",
        "headingFailure": "headingFailure",
    }.get(code, "other")


# --- 鏡像 SharedLocationPolicy.shouldRunLocationUpdates ---
def should_run(issue, suspended):
    return issue is None and not suspended


class TestSharedLocationMirrors(unittest.TestCase):
    def test_authorization_issue_table(self):
        # 未授權先於精確度；精確關閉同樣不可用
        self.assertEqual(
            authorization_issue("denied", "fullAccuracy"),
            "denied")
        self.assertEqual(
            authorization_issue("denied", "reducedAccuracy"),
            "denied")
        self.assertEqual(
            authorization_issue("restricted", "fullAccuracy"),
            "restricted")
        self.assertEqual(
            authorization_issue("notDetermined",
                                "reducedAccuracy"),
            "notDetermined")
        self.assertEqual(
            authorization_issue("authorizedWhenInUse",
                                "reducedAccuracy"),
            "reducedAccuracy")
        self.assertEqual(
            authorization_issue("authorizedAlways",
                                "reducedAccuracy"),
            "reducedAccuracy")
        self.assertIsNone(
            authorization_issue("authorizedWhenInUse",
                                "fullAccuracy"))
        self.assertIsNone(
            authorization_issue("authorizedAlways",
                                "fullAccuracy"))

    def test_failure_kind_table(self):
        # locationUnknown 暫時性：兩邊都不 latch
        self.assertEqual(failure_kind("locationUnknown"),
                         "transient")
        self.assertEqual(failure_kind("denied"), "denied")
        self.assertEqual(failure_kind("headingFailure"),
                         "headingFailure")
        for code in ("network", "regionMonitoringFailure",
                     "rangingFailure", "unknown"):
            self.assertEqual(failure_kind(code), "other")

    def test_should_run_table(self):
        self.assertTrue(should_run(None, False))
        # critical 降載停更新（兩邊一致）
        self.assertFalse(should_run(None, True))
        for issue in ("denied", "restricted",
                      "reducedAccuracy", "notDetermined"):
            self.assertFalse(should_run(issue, False))
            self.assertFalse(should_run(issue, True))


class TestSharedLocationWiring(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shared = read("SharedLocation.swift")
        cls.speed = read("SpeedFusion.swift")
        cls.road = read("RoadAhead.swift")
        cls.all_swift = {
            p.name: p.read_text()
            for p in SOURCES.glob("*.swift")}

    def test_single_authorization_request_path(self):
        # requestWhenInUse 只在共用中心發出，且只有
        # AuthorizationCoordinator 可呼叫中心請求；
        # 消費者（SpeedFusion/RoadAhead）不得自行
        # request（舊 requestAuthorizationIfNeeded
        # 入口已移除，改收協調者通知）。
        for name, src in self.all_swift.items():
            if name == "SharedLocation.swift":
                continue
            self.assertNotIn(".requestWhenInUseAuthorization()",
                             src, name)
            self.assertNotIn("requestAuthorizationIfNeeded",
                             src, name)
        self.assertIn(".requestWhenInUseAuthorization()",
                      self.shared)
        self.assertIn("final class AuthorizationCoordinator",
                      self.shared)
        self.assertIn("enum AuthorizationPlan", self.shared)
        for src in (self.speed, self.road):
            self.assertIn(
                "SharedLocationAuthorization.shared", src)
        # road 只收 defer/issued 通知；motion probe
        # 只經協調者注入呼叫。
        self.assertIn("func deferAuthorizationRequest()",
                      self.road)
        self.assertIn("func noteAuthorizationRequestIssued()",
                      self.road)
        self.assertIn("func probeMotionAuthorization()",
                      self.speed)
        engine = self.all_swift["WarningEngine.swift"]
        self.assertIn("authorizationCoordinator.motionProbe",
                      engine)
        self.assertIn("probeMotionAuthorization()", engine)

    def test_shared_authorization_state(self):
        # 兩消費者註冊中心廣播、授權回呼回報中心去重；
        # SpeedFusion 不再 manager 未建立假報
        # notDetermined，RoadAhead 授權判定讀中心現值
        for src in (self.speed, self.road):
            self.assertIn("registerAuthorizationHandler", src)
            self.assertIn("registerLoadHandler", src)
            self.assertIn("noteAuthorizationChange()", src)
        self.assertNotIn(
            "locationManager?.authorizationStatus"
            " ?? .notDetermined", self.speed)
        self.assertIn(
            "SharedLocationAuthorization.shared.state", self.speed)
        self.assertIn(
            "SharedLocationAuthorization.shared.state", self.road)
        # 中心 manager 只管授權、不啟動更新
        self.assertNotIn("startUpdatingLocation", self.shared)
        self.assertNotIn("startUpdatingHeading", self.shared)

    def test_unified_accuracy_and_pause_policy(self):
        # desiredAccuracy/pauses 賦值只在共用政策；
        # SpeedFusion 不再恆 Best 抵銷 RoadAhead 降載
        for name, src in self.all_swift.items():
            if name in ("SharedLocation.swift",):
                continue
            self.assertNotIn(".desiredAccuracy =", src, name)
            self.assertNotIn(
                ".pausesLocationUpdatesAutomatically =", src,
                name)
        self.assertNotIn("kCLLocationAccuracyBest", self.speed)
        for src in (self.speed, self.road):
            self.assertIn("SharedLocationPolicy.configure", src)
            self.assertIn("SharedLocationPolicy.applyLoad", src)
            self.assertIn(
                "SharedLocationPolicy.shouldRunLocationUpdates",
                src)
        # 統一設定值：filter None、pauses 隨降載表
        # （一律 false）、fitness、背景關閉
        for needle in (
                "manager.distanceFilter = kCLDistanceFilterNone",
                "manager.headingFilter = kCLHeadingFilterNone",
                "manager.activityType = .fitness",
                "manager.allowsBackgroundLocationUpdates = false",
                "load.pausesAutomatically"):
            self.assertIn(needle, self.shared)
        self.assertNotIn("pausesAutomatically: true", self.road)

    def test_unified_failure_classification(self):
        # 兩消費者 didFail 都走共用分類；暫時性錯誤
        # 不 latch（RoadAhead 不再一律清定位＋朝向）
        for src in (self.speed, self.road):
            self.assertIn(
                "SharedLocationPolicy.failureKind", src)
        self.assertIn("case .locationUnknown: return .transient",
                      self.shared)
        self.assertIn("case .denied: return .denied",
                      self.shared)
        self.assertIn(
            "case .headingFailure: return .headingFailure",
            self.shared)

    def test_load_shed_broadcast(self):
        # 熱/低電量由中心監聽通知廣播兩邊；RoadAhead
        # 計時器 refreshLoad 為背靠（去重不重複套用）
        self.assertIn("thermalStateDidChangeNotification",
                      self.shared)
        self.assertIn("NSProcessInfoPowerStateDidChange",
                      self.shared)
        self.assertIn("func refreshLoad()", self.shared)
        self.assertIn("refreshLoad()", self.road)
        self.assertIn("refreshLoad()", self.speed)
        # critical 停 GPS 文案兩邊明示
        self.assertIn("裝置過熱，GPS 已暫停", self.speed)
        self.assertIn("裝置過熱，道路層已暫停", self.road)



# --- 鏡像 AuthorizationPlan.decide/guidance ---
def needed_kinds(road, auto, loc_issue, motion,
                 services=True):
    needed = set()
    if ((road or auto) and services
            and loc_issue == "notDetermined"):
        needed.add("location")
    if auto and motion == "notDetermined":
        needed.add("motion")
    return needed


def paired_age(capture_uptime, received_uptime,
               received_cont, now_uptime, now_cont):
    # 鏡像 PairedFreshnessAnchor.ageSeconds：取大者
    return max(now_uptime - capture_uptime,
               max(0, received_uptime - capture_uptime)
               + (now_cont - received_cont))


def plan_guidance(detecting, road, auto, loc_issue, motion,
                  pending, awaiting, motion_issue=None,
                  services=True, probe_failed=False):
    if not road and not auto:
        return None, False, False, False
    parts = []
    needs_settings = False
    needs_motion = False
    needs_location = False
    # 四象限 scope（與實際量測一致）
    scope = []
    if road:
        scope.append("道路層維持 6 公尺")
    if auto:
        scope.append("GPS 步速不可用、步態量測仍可用"
                     if motion == "authorized"
                     else "步速使用設定值")
    scope_text = "、".join(scope)
    if not services:
        needs_settings = True
        parts.append("系統定位服務已關閉：" + scope_text)
    elif loc_issue in ("denied", "restricted",
                       "reducedAccuracy"):
        needs_settings = True
        parts.append("定位設定引導：" + scope_text)
    elif loc_issue == "notDetermined":
        if "location" in awaiting:
            parts.append("等待定位授權回應")
        elif "location" in pending or detecting:
            parts.append("定位授權待停止偵測後請求")
        else:
            needs_location = True
            parts.append("請按「授權定位」")
    if auto:
        if motion in ("denied", "restricted"):
            needs_settings = True
            parts.append("步態設定引導")
        elif motion == "unavailable":
            parts.append("不支援步數計量")
        elif motion == "notDetermined":
            if "motion" in awaiting:
                parts.append("等待步態授權回應")
            elif probe_failed and not detecting:
                needs_motion = True
                parts.append("請按「授權步態」重試")
            elif "motion" in pending or detecting:
                parts.append("步態授權待停止偵測後請求")
            else:
                needs_motion = True
                parts.append("請按「授權步態」")
        if motion_issue and motion not in (
                "denied", "restricted", "unavailable"):
            parts.append(motion_issue)
    if not parts:
        return None, False, False, False
    return ("；".join(parts), needs_settings,
            needs_motion, needs_location)


def plan_decide(trigger, detecting, active, road, auto,
                loc_issue, motion, pending=frozenset(),
                awaiting=frozenset(), motion_issue=None,
                services=True, probe_failed=False,
                awaiting_issued=None, now_cont=0,
                became_active_cont=None):
    needed = needed_kinds(road, auto, loc_issue, motion,
                          services)
    pending_after = set(pending) & needed
    awaiting_after = set(awaiting) & needed
    expired = set()
    if active and became_active_cont is not None:
        issued = awaiting_issued or {}
        for kind in list(awaiting_after):
            start = max(issued.get(kind, became_active_cont),
                        became_active_cont)
            if now_cont - start > 15:
                expired.add(kind)
        awaiting_after -= expired
        pending_after |= expired
    single_flight = bool(awaiting_after)
    request = None

    def first(kinds):
        return ("location" if "location" in kinds
                else "motion" if "motion" in kinds else None)

    if trigger == "coldLaunch":
        pending_after = set()
    elif trigger == "consumerEnabled":
        if detecting or not active or single_flight:
            pending_after |= needed - awaiting_after
        elif needed:
            request = first(needed)
            pending_after |= needed - {request}
            pending_after.discard(request)
    elif trigger == "detectionStarted":
        pending_after |= needed
    elif trigger == "idleRedeem":
        redeemable = (pending_after - {"motion"}
                      if probe_failed else pending_after)
        if (not detecting and active
                and not single_flight and redeemable):
            request = first(redeemable)
            pending_after.discard(request)
    elif trigger == "explicitMotionRequest":
        if "motion" in needed:
            if detecting or not active or single_flight:
                pending_after.add("motion")
            else:
                request = "motion"
                pending_after.discard("motion")
    elif trigger == "explicitLocationRequest":
        if "location" in needed:
            if detecting or not active or single_flight:
                pending_after.add("location")
            else:
                request = "location"
                pending_after.discard("location")
    if request:
        awaiting_after.add(request)
    text, settings, motion_req, loc_req = plan_guidance(
        detecting, road, auto, loc_issue, motion,
        pending_after, awaiting_after, motion_issue,
        services, probe_failed)
    return {
        "pending": pending_after,
        "awaiting": awaiting_after,
        "request": request,
        "guidance": text,
        "needsSettings": settings,
        "needsMotionRequest": motion_req,
        "needsLocationRequest": loc_req,
        "expiredAwaiting": expired,
        # start 永不被授權擋（無 awaiting gate）
        "startBlocked": False,
    }


class TestAuthorizationPlanMatrix(unittest.TestCase):
    LOCS = (None, "notDetermined", "denied",
            "restricted", "reducedAccuracy")
    MOTIONS = ("authorized", "notDetermined", "denied",
               "restricted", "unavailable")

    def test_matrix_invariants(self):
        # 偵測中/閒置 × location/motion 狀態 × 開關：
        # 偵測中永不跳框、request 必在 needed 內、
        # pendingAfter 必為 needed 子集、步態按鈕
        # 只在閒置未 pending/awaiting 時出現。
        for detecting in (False, True):
            for road in (False, True):
                for auto in (False, True):
                    for loc in self.LOCS:
                        for motion in self.MOTIONS:
                            for trigger in (
                                    "coldLaunch",
                                    "consumerEnabled",
                                    "detectionStarted",
                                    "idleRedeem",
                                    "explicitMotionRequest",
                                    "stateChanged"):
                                d = plan_decide(
                                    trigger, detecting, True,
                                    road, auto, loc, motion,
                                    pending={"location",
                                             "motion"})
                                needed = needed_kinds(
                                    road, auto, loc, motion)
                                if detecting:
                                    self.assertIsNone(
                                        d["request"],
                                        (trigger, road, auto,
                                         loc, motion))
                                if d["request"]:
                                    self.assertIn(
                                        d["request"], needed)
                                self.assertLessEqual(
                                    d["pending"], needed)
                                if d["needsMotionRequest"]:
                                    self.assertTrue(auto)
                                    self.assertEqual(
                                        motion,
                                        "notDetermined")
                                    self.assertFalse(
                                        detecting)
                                    self.assertNotIn(
                                        "motion",
                                        d["pending"])
                                if not road and not auto:
                                    self.assertIsNone(
                                        d["guidance"])
                                    self.assertEqual(
                                        d["pending"], set())

    def test_detecting_defers_both_kinds(self):
        # road 與 auto-speed 同一 defer 入口：偵測中
        # 開開關/start 只登記 {location, motion}。
        for trigger in ("consumerEnabled",
                        "detectionStarted"):
            d = plan_decide(trigger, True, True, True,
                            True, "notDetermined",
                            "notDetermined")
            self.assertIsNone(d["request"])
            self.assertEqual(d["pending"],
                             {"location", "motion"})
            self.assertIn("待停止偵測後", d["guidance"])

    def test_idle_redeem_one_at_a_time(self):
        # 閒置開開關先 location、motion 留 pending；
        # redeem 兌現 motion，一次一框。
        d = plan_decide("consumerEnabled", False, True,
                        True, True, "notDetermined",
                        "notDetermined")
        self.assertEqual(d["request"], "location")
        self.assertEqual(d["pending"], {"motion"})
        d2 = plan_decide("idleRedeem", False, True,
                         True, True, None,
                         "notDetermined",
                         pending=d["pending"])
        self.assertEqual(d2["request"], "motion")
        self.assertEqual(d2["pending"], set())
        # 偵測中/背景 redeem 不跳、保留 pending。
        for detecting, active in ((True, True),
                                  (False, False)):
            d3 = plan_decide(
                "idleRedeem", detecting, active, True,
                True, "notDetermined", "notDetermined",
                pending={"location", "motion"})
            self.assertIsNone(d3["request"])
            self.assertEqual(d3["pending"],
                             {"location", "motion"})

    def test_cold_launch_no_prompt_motion_button(self):
        # persisted-on 冷啟動不跳框、不登記；motion
        # notDetermined 以明確按鈕打破跨 session 迴圈。
        d = plan_decide("coldLaunch", False, True, False,
                        True, None, "notDetermined")
        self.assertIsNone(d["request"])
        self.assertEqual(d["pending"], set())
        self.assertTrue(d["needsMotionRequest"])
        d2 = plan_decide("explicitMotionRequest", False,
                         True, False, True, None,
                         "notDetermined")
        self.assertEqual(d2["request"], "motion")
        self.assertFalse(d2["needsMotionRequest"])
        # 偵測中按按鈕只登記 pending。
        d3 = plan_decide("explicitMotionRequest", True,
                         True, False, True, None,
                         "notDetermined")
        self.assertIsNone(d3["request"])
        self.assertEqual(d3["pending"], {"motion"})

    def test_guidance_flags(self):
        # denied/restricted/reduced 與 motion denied
        # 引導設定；全授權無 guidance。
        for loc in ("denied", "restricted",
                    "reducedAccuracy"):
            d = plan_decide("stateChanged", False, True,
                            True, False, loc, "authorized")
            self.assertTrue(d["needsSettings"], loc)
            self.assertIsNotNone(d["guidance"])
        d = plan_decide("stateChanged", False, True,
                        False, True, None, "denied")
        self.assertTrue(d["needsSettings"])
        d = plan_decide("stateChanged", False, True,
                        True, True, None, "authorized")
        self.assertIsNone(d["guidance"])
        self.assertFalse(d["needsSettings"])
        self.assertFalse(d["needsMotionRequest"])
        # 兩開關皆關取消 pending、guidance 清。
        d = plan_decide("stateChanged", False, True,
                        False, False, "notDetermined",
                        "notDetermined",
                        pending={"location", "motion"})
        self.assertEqual(d["pending"], set())
        self.assertIsNone(d["guidance"])


class TestAuthorizationWiring(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shared = read("SharedLocation.swift")
        cls.speed = read("SpeedFusion.swift")
        cls.road = read("RoadAhead.swift")
        cls.engine = read("WarningEngine.swift")

    def test_coordinator_and_engine_interface(self):
        # 對外介面固定命名（I10 整合對齊）。
        for needle in (
                "@Published private(set) var "
                "authorizationGuidanceText",
                "authorizationNeedsSettings",
                "authorizationNeedsMotionRequest",
                "func requestMotionAuthorizationFromUser()",
                "func openAuthorizationSettings()",
                "authorizationVoiceOverText"):
            self.assertIn(needle, self.engine)
        # redeem 共用點：停止尾段＋回前景；defer 入口
        # 含 autoSpeed/road didSet 與 start()。
        self.assertGreaterEqual(
            self.engine.count("redeemAuthorizationIfIdle()"),
            3)
        self.assertIn(".detectionStarted", self.engine)
        self.assertGreaterEqual(
            self.engine.count(".consumerEnabled"), 2)
        self.assertIn("cancelPending()", self.engine)
        # guidance/VO 授權未給不宣稱查詢。
        self.assertNotIn("立即查詢", self.shared)
        self.assertNotIn("立即查詢", self.engine)

    def test_pedometer_authorization_gate(self):
        # 查 authorizationStatus；notDetermined 不
        # startUpdates、denied/restricted 進
        # motionIssue、error 不吞。
        self.assertIn("CMPedometer.authorizationStatus()",
                      self.speed)
        self.assertIn("case .notDetermined:", self.speed)
        self.assertIn("motionIssue = \"步態授權未開啟",
                      self.speed)
        self.assertIn("步態量測錯誤", self.speed)
        self.assertIn("queryPedometerData", self.speed)
        # startUpdates 只在 authorized 分支。
        auth_branch = self.speed.split(
            "case .authorized:", 1)[1].split(
            "case .notDetermined:", 1)[0]
        self.assertIn("pedometer.startUpdates",
                      auth_branch)

    def test_broadcast_single_path_dedup(self):
        # 移除 manager==nil 閘門雙重阻擋；同
        # (status, accuracy) 去重 no-op；publish 以
        # 中心現值注入不看 manager。
        self.assertNotIn("self.manager == nil", self.road)
        self.assertIn("lastAuthorizationState", self.road)
        self.assertIn(
            "appliedState == lastAuthorizationState",
            self.road)
        self.assertNotIn(
            "if manager != nil {\n"
            "            authorizationIssue",
            self.road)
        # road stop 不清 guidance、只關開關才清。
        self.assertIn(
            "func stop(clearAuthorizationGuidance: "
            "Bool = false)", self.road)
        self.assertIn("clearAuthorizationGuidance: true",
                      self.engine)

    def test_speedfusion_publish_throttle(self):
        # 上升 >0.05 立即、其餘約 5Hz、status 1Hz
        # 且相同不發；融合數學不合併（fuse 每筆算）。
        self.assertIn("rise > 0.05", self.speed)
        self.assertIn(
            "t - lastEstimatePublishUptime >= 0.2",
            self.speed)
        self.assertIn("pendingEstimate", self.speed)
        self.assertIn("fullText != lastStatusText",
                      self.speed)
        self.assertIn(
            "t - lastStatusPublishUptime < 1.0",
            self.speed)
        self.assertIn("private func fuse(", self.speed)

class TestQ7AuthorizationMatrix(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shared = read("SharedLocation.swift")
        cls.speed = read("SpeedFusion.swift")
        cls.pip = read("PiPController.swift")
        cls.camera = read("CameraSession.swift")

    def test_single_flight_awaiting(self):
        # awaiting 非空不重發第二框（任一 trigger）
        for trigger in ("consumerEnabled", "idleRedeem",
                        "explicitMotionRequest",
                        "explicitLocationRequest"):
            d = plan_decide(
                trigger, False, True, True, True,
                "notDetermined", "notDetermined",
                pending={"motion"},
                awaiting={"location"})
            self.assertIsNone(d["request"], trigger)
            self.assertEqual(d["awaiting"], {"location"})
        self.assertIn("singleFlightBlocked", self.shared)

    def test_awaiting_timeout_returns_pending(self):
        # 回 active 超寬限仍 notDetermined 退 pending；
        # inactive（框開著）不逾時；寬限內不退。
        d = plan_decide(
            "stateChanged", False, True, True, False,
            "notDetermined", "authorized",
            awaiting={"location"},
            awaiting_issued={"location": 100},
            now_cont=200, became_active_cont=150)
        self.assertEqual(d["expiredAwaiting"], {"location"})
        self.assertEqual(d["pending"], {"location"})
        self.assertEqual(d["awaiting"], set())
        d2 = plan_decide(
            "stateChanged", False, False, True, False,
            "notDetermined", "authorized",
            awaiting={"location"},
            awaiting_issued={"location": 100},
            now_cont=10000, became_active_cont=150)
        self.assertEqual(d2["awaiting"], {"location"})
        d3 = plan_decide(
            "stateChanged", False, True, True, False,
            "notDetermined", "authorized",
            awaiting={"location"},
            awaiting_issued={"location": 100},
            now_cont=160, became_active_cont=150)
        self.assertEqual(d3["awaiting"], {"location"})
        self.assertIn("awaitingGraceAfterActiveS",
                      self.shared)
        self.assertIn("awaitingIssuedContinuous",
                      self.shared)

    def test_motion_probe_error_restores_button(self):
        # probe 失敗：pending 保留、不自動 redeem、
        # 按鈕恢復；location 仍可 redeem。
        d = plan_decide(
            "idleRedeem", False, True, False, True,
            None, "notDetermined", pending={"motion"},
            probe_failed=True)
        self.assertIsNone(d["request"])
        self.assertTrue(d["needsMotionRequest"])
        d2 = plan_decide(
            "idleRedeem", False, True, True, True,
            "notDetermined", "notDetermined",
            pending={"location", "motion"},
            probe_failed=True)
        self.assertEqual(d2["request"], "location")
        self.assertIn("noteMotionProbeFinished",
                      self.shared)
        self.assertIn("onMotionProbeFinished", self.speed)

    def test_guidance_four_quadrants(self):
        # road×autoSpeed scope 與實際量測一致
        cases = {
            (True, False): "道路層維持 6 公尺",
            (False, True): "步速使用設定值",
            (True, True): "道路層維持 6 公尺",
        }
        for (road, auto), needle in cases.items():
            d = plan_decide(
                "stateChanged", False, True, road, auto,
                "denied", "notDetermined")
            self.assertIn(needle, d["guidance"])
        # auto+步態已授權：不宣稱設定值
        d = plan_decide(
            "stateChanged", False, True, False, True,
            "denied", "authorized")
        self.assertIn("步態量測仍可用", d["guidance"])
        self.assertNotIn("步速使用設定值", d["guidance"])
        # 兩關：無 guidance
        d = plan_decide(
            "stateChanged", False, True, False, False,
            "denied", "denied")
        self.assertIsNone(d["guidance"])
        self.assertIn("GPS 步速不可用、步態量測仍可用",
                      self.shared)

    def test_services_off_and_precise_settings_only(self):
        d = plan_decide(
            "consumerEnabled", False, True, True, True,
            "notDetermined", "authorized", services=False)
        self.assertIsNone(d["request"])
        self.assertTrue(d["needsSettings"])
        self.assertIn("系統定位服務已關閉", d["guidance"])
        self.assertIn("locationServicesEnabled",
                      self.shared)
        self.assertIn("App 內無法開啟", self.shared)

    def test_cold_start_location_button_no_prompt(self):
        d = plan_decide(
            "coldLaunch", False, True, True, False,
            "notDetermined", "authorized")
        self.assertIsNone(d["request"])
        self.assertTrue(d["needsLocationRequest"])
        d2 = plan_decide(
            "explicitLocationRequest", False, True,
            True, False, "notDetermined", "authorized")
        self.assertEqual(d2["request"], "location")
        # 偵測中按鈕只登記 pending，start 不被擋
        d3 = plan_decide(
            "explicitLocationRequest", True, True,
            True, False, "notDetermined", "authorized")
        self.assertIsNone(d3["request"])
        self.assertFalse(d3["startBlocked"])

    def test_paired_continuous_age_takes_max(self):
        # 睡眠：uptime 停走（年齡 0.5）continuous 走
        # 3600，年齡取大者不過期洗白。
        age = paired_age(100, 100.5, 1000, 101, 4600)
        self.assertGreater(age, 3600)
        # 正常：兩時鐘一致
        self.assertAlmostEqual(
            paired_age(100, 100.5, 1000, 101, 1001), 1.5)
        # 收到時已舊 5 秒保留
        self.assertAlmostEqual(
            paired_age(100, 105, 1000, 105, 1000), 5)
        for needle in ("mach_continuous_time",
                       "PairedFreshnessAnchor",
                       "AppLifecycleEpoch"):
            self.assertIn(needle, self.shared)
        # PiP 橫幅不再 wall Date
        self.assertNotIn("lastWarningAt: Date", self.pip)
        self.assertIn("reevaluateFreshnessOnWake",
                      self.pip)

    def test_revocation_clears_queued_and_compass(self):
        self.assertIn("state.issue == nil", self.speed)
        self.assertIn("publishEstimate(nil)", self.speed)
        self.assertIn(
            "locationManagerShouldDisplayHeadingCalibration",
            self.speed)
        self.assertIn(
            "locationManagerShouldDisplayHeadingCalibration",
            self.shared)
        # pedometer revoke/grant 對稱
        self.assertIn("startPedometerIfAuthorized",
                      self.speed)
        self.assertIn("stopPedometer()", self.speed)

    def test_pip_honesty_fields(self):
        for needle in ("PiPCapabilityState",
                       "profileEntitlementClaim",
                       "platformRiskDisclosureText",
                       "anchorOcclusionReason",
                       "armingPlaceholderTimeoutS",
                       "shortPreservesSafetyTokens",
                       "honestRoadLabelKind",
                       "isVoiceOverRunning",
                       "diagnosticText"):
            self.assertIn(needle, self.pip)
        # delegate witness 無 @Sendable
        self.assertNotIn("@escaping @Sendable", self.pip)

    def test_camera_denied_restricted_split(self):
        self.assertIn("CameraAuthorizationIssue",
                      self.camera)
        self.assertIn("家長控制", self.camera)
        self.assertIn("invalidateStaleFrameOnWake",
                      self.camera)
        self.assertIn("receivedContinuous", self.camera)


if __name__ == "__main__":
    unittest.main(verbosity=2)
