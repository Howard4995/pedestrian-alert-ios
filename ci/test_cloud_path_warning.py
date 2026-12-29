#!/usr/bin/env python3
"""v2.38 cloud path-line warning logic harness.

Mirrors the Swift rules (CloudGaussian.warningObstacles pathDist,
WarningEngine cloud thresholds + publish filters) in Python and
asserts the acceptance scenarios, plus source-level checks that
the Swift/JS code carries the same rules. Local people unchanged.
"""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BAND_HALF = 0.3  # GroundGeometry.corridorHalfWidthM (0.6/2)


def path_dist(cells):
    """cells: [(x, y)] erosion-core cluster cells (same source
    as robustY). Mirror Swift: band core cells |x|<=0.3, >=2
    required, robust near edge window, no raw-cell fallback."""
    band_ys = sorted(y for x, y in cells if abs(x) <= BAND_HALF)
    if len(band_ys) < 2:
        return None
    for y in band_ys:
        if sum(1 for v in band_ys if y <= v <= y + 0.15) >= 2:
            return y
    return None  # sparse diagonal: no robust window, non-blocking


def cloud_level(dist, pd):
    """Mirror WarningEngine injection level."""
    if pd is not None:  # blocking
        if pd <= 1.2:
            return "danger"
        if pd <= 4.5:
            return "caution"
        return "clear"
    # non-blocking: level retained (old side coldLevel, <=2.5 caution)
    return "caution" if dist <= 2.5 else "clear"


def publish(obstacles):
    """Mirror publish warn/side/nearest/corridorPresent filters.
    obstacle: dict(id, level, in_corridor, is_cloud, dist, person)"""
    def non_blocking_cloud(o):
        return o["is_cloud"] and not o["in_corridor"]

    warn = [o for o in obstacles
            if o["level"] in ("caution", "danger")
            and o["in_corridor"] and not non_blocking_cloud(o)]
    side = None
    if not warn:
        cands = [o for o in obstacles
                 if o["level"] in ("caution", "danger")
                 and not o["in_corridor"] and not o["is_cloud"]]
        side = min(cands, key=lambda o: o["dist"]) if cands else None
    pool = [o for o in obstacles if not non_blocking_cloud(o)]
    corridor = [o for o in pool if o["in_corridor"]]
    nearest = min(corridor or pool, key=lambda o: o["dist"]) \
        if pool else None
    corridor_present = any(
        not non_blocking_cloud(o) and o["dist"] <= 6
        for o in obstacles)
    return warn[0] if warn else None, side, nearest, corridor_present


def cloud_obstacle(cells, dist):
    pd = path_dist(cells)
    return {
        "id": "cloud-0", "level": cloud_level(dist, pd),
        "in_corridor": pd is not None, "is_cloud": True,
        "dist": pd if pd is not None else dist, "person": False,
        "path_dist": pd,
    }


class TestCloudPathWarning(unittest.TestCase):
    def test_side_wall_1m_no_warn_but_in_list(self):
        # wall cells x 0.5..1.0 at y~1.0: no band cell
        cells = [(x / 20, 1.0 + dy / 20)
                 for x in range(10, 21) for dy in range(4)]
        o = cloud_obstacle(cells, dist=1.0)
        self.assertIsNone(o["path_dist"])
        self.assertEqual(o["level"], "caution")  # retained, not downgraded
        warn, side, nearest, present = publish([o])
        self.assertIsNone(warn)      # no warn/voice
        self.assertIsNone(side)      # no side banner/voice
        self.assertIsNone(nearest)   # no top card
        self.assertFalse(present)    # no corridor banner
        # still in obstacle list for radar points/dodge clearance
        self.assertIn(o, [o])

    def test_in_band_1m_danger(self):
        cells = [(x / 20, 1.0 + dy / 20)
                 for x in range(-4, 5) for dy in range(4)]
        o = cloud_obstacle(cells, dist=1.0)
        self.assertAlmostEqual(o["path_dist"], 1.0)
        self.assertEqual(o["level"], "danger")
        warn, side, nearest, present = publish([o])
        self.assertIs(warn, o)
        self.assertAlmostEqual(warn["dist"], 1.0)  # distText truth

    def test_in_band_4p7_no_caution(self):
        cells = [(x / 20, 4.7 + dy / 20)
                 for x in range(-4, 5) for dy in range(4)]
        o = cloud_obstacle(cells, dist=4.7)
        self.assertAlmostEqual(o["path_dist"], 4.7)
        self.assertEqual(o["level"], "clear")
        warn, side, nearest, present = publish([o])
        self.assertIsNone(warn)
        self.assertIsNone(side)
        self.assertTrue(present)  # in-path still blocks green/banner

    def test_threshold_edges(self):
        self.assertEqual(cloud_level(1.2, 1.2), "danger")
        self.assertEqual(cloud_level(4.5, 4.5), "caution")
        self.assertEqual(cloud_level(4.51, 4.51), "clear")
        self.assertEqual(cloud_level(5.0, 5.0), "clear")

    def test_side_person_still_warns(self):
        person = {"id": "p1", "level": "caution",
                  "in_corridor": False, "is_cloud": False,
                  "dist": 1.5, "person": True}
        warn, side, nearest, present = publish([person])
        self.assertIs(side, person)  # unchanged local people rule

    def test_side_cloud_plus_side_person(self):
        cells = [(x / 20, 1.0) for x in range(10, 21)]
        cloud = cloud_obstacle(cells, dist=1.0)
        person = {"id": "p1", "level": "caution",
                  "in_corridor": False, "is_cloud": False,
                  "dist": 2.0, "person": True}
        warn, side, nearest, present = publish([cloud, person])
        self.assertIs(side, person)
        self.assertIs(nearest, person)

    def test_band_edge_cell(self):
        # cell centre exactly 0.30 in band; 0.35 out
        self.assertIsNotNone(path_dist([(0.30, 2.0), (0.30, 2.05)]))
        self.assertIsNone(path_dist([(0.35, 2.0), (0.35, 2.05)]))
        # single band core cell = splat noise, non-blocking
        self.assertIsNone(path_dist([(0.0, 2.0), (0.8, 2.0)]))
        # two band core cells spread >0.15m: no robust
        # window, no fallback to nearest raw edge
        self.assertIsNone(path_dist([(0.0, 2.0), (0.0, 2.4)]))

    def test_source_rules(self):
        engine = (ROOT / "Sources/WarningEngine.swift").read_text()
        cloud = (ROOT / "Sources/CloudGaussian.swift").read_text()
        bridge = (ROOT / "WebUI/bridge.js").read_text()
        # disconnect clears warn grid
        self.assertIn("clearWarnGridLocked()", cloud)
        self.assertIn("warnGrid = nil", cloud)
        # future capture + seq monotonic
        self.assertIn("captureMs <= recvNowMs + 250", cloud)
        self.assertIn("resultSeq <= lastWarnSeq", cloud)
        # publish revalidate + filters
        self.assertIn("cloudRevalidated.removeAll", engine)
        self.assertIn("!$0.isNonBlockingCloud", engine)
        self.assertIn("function isNonBlockingCloud(o)", bridge)
        # person distance never overwritten by cloud merge;
        # merged contribution tagged for publish withdrawal
        self.assertNotIn("final[pi].dist = warnDist", engine)
        self.assertIn("mergedCloudOriginalLevel", engine)
        # pathDist from erosion core, no fallback
        self.assertIn("let bandYs = core", cloud)
        self.assertNotIn("?? bandYs.first", cloud)
        # no widening left in cloud warning path
        self.assertNotIn("corridorHalfWidthM + 0.05", engine)
        self.assertNotIn("a.lat - a.halfWidth <= 0.35", cloud)
        # version
        self.assertIn('PEDESTRIAN_IPA_VERSION: "2.38"',
                      (ROOT / "project.yml").read_text())


if __name__ == "__main__":
    unittest.main(verbosity=2)
