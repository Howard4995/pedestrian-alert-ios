#!/usr/bin/env python3
"""PDR 階梯一鏡像測試：座標變換/TTL/步長/安全契約。
Swift 本體在 Sources/PDR.swift；本檔以同公式鏡像驗
數學，並靜態斷言 display-only 隔離（幽靈不進
Obstacle[]/publish 決策）。"""
import math
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent


def world(lat, dist, yaw_deg, px=0.0, pz=0.0):
    r = math.radians(yaw_deg)
    return (px + math.cos(r) * lat + math.sin(r) * dist,
            pz - math.sin(r) * lat + math.cos(r) * dist)


def relative(wx, wz, yaw_deg, px=0.0, pz=0.0):
    r = math.radians(yaw_deg)
    dx, dz = wx - px, wz - pz
    return (math.cos(r) * dx - math.sin(r) * dz,
            math.sin(r) * dx + math.cos(r) * dz)


def ttl_weight(age, dynamic=False):
    if dynamic:
        return 0.0 if age >= 3 else (1.0 if age <= 2 else 3 - age)
    if age <= 10:
        return 1.0
    if age >= 30:
        return 0.0
    return 1 - (age - 10) / 20


class TestPDRMath(unittest.TestCase):
    def test_roundtrip(self):
        for yaw in (0, 30, -45, 90, 179):
            wx, wz = world(0.5, 3.0, yaw, 1.0, 2.0)
            lat, dist = relative(wx, wz, yaw, 1.0, 2.0)
            self.assertAlmostEqual(lat, 0.5, places=9)
            self.assertAlmostEqual(dist, 3.0, places=9)

    def test_matches_existing_coast_rotation(self):
        # 既有 yawRotated: latNow=cosΔ·lat−sinΔ·dist,
        # distNow=sinΔ·lat+cosΔ·dist。世界座標路徑須一致。
        lat0, dist0, yaw_then, yaw_now = 0.4, 2.5, 10.0, 40.0
        wx, wz = world(lat0, dist0, yaw_then)
        lat1, dist1 = relative(wx, wz, yaw_now)
        d = math.radians(yaw_now - yaw_then)
        self.assertAlmostEqual(
            lat1, math.cos(d) * lat0 - math.sin(d) * dist0, places=9)
        self.assertAlmostEqual(
            dist1, math.sin(d) * lat0 + math.cos(d) * dist0, places=9)

    def test_walk_past_obstacle_goes_behind(self):
        # 障礙前方 3m，使用者直走 4m 後應在身後 -1m。
        wx, wz = world(0.0, 3.0, 0.0)
        lat, dist = relative(wx, wz, 0.0, px=0.0, pz=4.0)
        self.assertAlmostEqual(dist, -1.0, places=9)

    def test_turn_180_obstacle_behind(self):
        wx, wz = world(0.0, 3.0, 0.0)
        lat, dist = relative(wx, wz, 180.0)
        self.assertAlmostEqual(dist, -3.0, places=9)

    def test_weinberg_stride(self):
        stride = min(max(0.9 * 0.4 ** 0.25, 0.40), 0.95)
        self.assertAlmostEqual(stride, 0.716, places=2)

    def test_ttl_decay(self):
        self.assertEqual(ttl_weight(0), 1.0)
        self.assertEqual(ttl_weight(10), 1.0)
        self.assertAlmostEqual(ttl_weight(20), 0.5)
        self.assertEqual(ttl_weight(30), 0.0)
        self.assertEqual(ttl_weight(31), 0.0)
        self.assertEqual(ttl_weight(2, dynamic=True), 1.0)
        self.assertEqual(ttl_weight(3, dynamic=True), 0.0)


class TestPDRSafetyContract(unittest.TestCase):
    def test_ghost_type_isolated(self):
        pdr = (ROOT / "Sources/PDR.swift").read_text()
        self.assertIn("struct RetainedGhost", pdr)
        self.assertIn("display-only", pdr)
        # PDR 不得引用警告決策型別。
        for banned in ("WarningLevel", "avoidDirection",
                       "warnTarget", "gateReady"):
            self.assertNotIn(banned, pdr)

    def test_engine_ghosts_not_in_publish_decision(self):
        eng = (ROOT / "Sources/WarningEngine.swift").read_text()
        # 幽靈只寫 retainedGhosts，不 append 進 obstacles。
        self.assertIn("retainedGhosts = pdr.ghosts", eng)
        self.assertNotRegex(
            eng, r"newObstacles\.append\(.*[Gg]host")
        self.assertNotRegex(
            eng, r"obstacles\s*\+=.*retainedGhosts")

    def test_bridge_ghost_optional(self):
        bridge = (ROOT / "WebUI/bridge.js").read_text()
        self.assertIn("retainedGhosts", bridge)
        # 幽靈繪製不得用等級色。
        ghost_block = bridge.split("PDR 幽靈")[1][:1200]
        for color in ("#C2452D", "#D99A2B", "#2E9E57"):
            self.assertNotIn(color, ghost_block)


if __name__ == "__main__":
    unittest.main()
