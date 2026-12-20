#!/usr/bin/env python3
"""追蹤三層合成鏡像測試（Howard 規格，10 代理討論定案）。

鏡像 Sources/TrackingFilter.swift 的 BoxKalmanFilter /
WarningHysteresis / DistanceMovingAverage 公式與
DepthEstimator 前景中位數、WarningEngine 遲滯豁免/取消語意。
只鎖公式與狀態機一致性；真機偵測品質不在此宣稱。

案例：閃爍框有-無-有不觸發/不取消、連續 2 幀不觸發 3 幀觸發、
danger 豁免首幀觸發、消失 5 幀撐著第 6 幀取消、取消後須重新
連續 3 幀、Kalman 預測跟上等速移動且漏偵測外推、距離前景
中位數不被背景拉遠、移動平均壓單幀跳遠、參數預設 5/3/5 與
熱更新 bounds/整數驗證（原始碼契約）。
"""
import math
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent


class KalmanAxis:
    def __init__(self, pos, q, r):
        self.pos, self.vel = pos, 0.0
        self.p00, self.p01, self.p11 = r, 0.0, 0.25
        self.q, self.r = q, r

    def predict(self, dt):
        dt = min(max(dt, 0), 0.5)
        if dt <= 0:
            return
        self.pos += self.vel * dt
        dt2 = dt * dt
        n00 = self.p00 + 2 * dt * self.p01 + dt2 * self.p11 \
            + self.q * dt2 * dt2 / 4
        n01 = self.p01 + dt * self.p11 + self.q * dt2 * dt / 2
        n11 = self.p11 + self.q * dt2
        self.p00, self.p01, self.p11 = n00, n01, n11

    def update(self, m):
        s = self.p00 + self.r
        k0, k1 = self.p00 / s, self.p01 / s
        innov = m - self.pos
        self.pos += k0 * innov
        self.vel += k1 * innov
        n00 = (1 - k0) * self.p00
        n01 = (1 - k0) * self.p01
        n11 = self.p11 - k1 * self.p01
        self.p00, self.p01, self.p11 = max(n00, 1e-9), n01, max(n11, 1e-9)
        self.vel = min(max(self.vel, -2), 2)


class BoxKalman:
    def __init__(self, bbox, t):
        cx, cy, w, h = bbox
        self.cx = KalmanAxis(cx, 0.02, 0.0004)
        self.cy = KalmanAxis(cy, 0.02, 0.0004)
        self.lw = KalmanAxis(math.log(max(w, 1e-4)), 0.05, 0.0025)
        self.lh = KalmanAxis(math.log(max(h, 1e-4)), 0.05, 0.0025)
        self.last_t = t

    def _predict(self, t):
        dt = t - self.last_t
        if dt <= 0:
            return
        for a in (self.cx, self.cy, self.lw, self.lh):
            a.predict(dt)
        self.last_t = t

    def predicted(self, t):
        import copy
        c = copy.deepcopy(self)
        c._predict(t)
        return (c.cx.pos, c.cy.pos,
                math.exp(c.lw.pos), math.exp(c.lh.pos))

    def update(self, bbox, t):
        self._predict(t)
        cx, cy, w, h = bbox
        self.cx.update(cx)
        self.cy.update(cy)
        self.lw.update(math.log(max(w, 1e-4)))
        self.lh.update(math.log(max(h, 1e-4)))
        self.last_t = t


class Hysteresis:
    def __init__(self):
        self.seen = self.missed = 0
        self.active = False

    def observe_seen(self, trigger=3, immediate=False):
        self.missed = 0
        self.seen += 1
        if immediate or self.seen >= max(1, trigger):
            self.active = True
        return self.active

    def observe_missed(self, cancel=5):
        self.seen = 0
        self.missed += 1
        if self.missed > max(1, cancel):
            self.active = False
        return self.active


def foreground_median(samples):
    s = sorted(samples)
    anchor = s[int((len(s) - 1) * 0.35)]
    fg = [x for x in s if x <= max(anchor * 1.25, anchor + 0.4)]
    return fg[len(fg) // 2] if fg else anchor


class TrackingFilterTests(unittest.TestCase):
    def test_trigger_three_frames(self):
        h = Hysteresis()
        self.assertFalse(h.observe_seen())
        self.assertFalse(h.observe_seen())
        self.assertTrue(h.observe_seen())

    def test_immediate_exemption(self):
        h = Hysteresis()
        self.assertTrue(h.observe_seen(immediate=True))

    def test_flicker_no_trigger(self):
        h = Hysteresis()
        for seen in (True, True, False, True, True, False, True):
            active = h.observe_seen() if seen else h.observe_missed()
            self.assertFalse(active)

    def test_cancel_after_five_missed(self):
        h = Hysteresis()
        for _ in range(3):
            h.observe_seen()
        for i in range(5):  # 消失 5 幀撐著
            self.assertTrue(h.observe_missed(), i)
        self.assertFalse(h.observe_missed())  # 第 6 幀取消

    def test_retrigger_needs_three_again(self):
        h = Hysteresis()
        for _ in range(3):
            h.observe_seen()
        for _ in range(6):
            h.observe_missed()
        self.assertFalse(h.observe_seen())
        self.assertFalse(h.observe_seen())
        self.assertTrue(h.observe_seen())

    def test_kalman_tracks_constant_velocity(self):
        kf = BoxKalman((0.3, 0.5, 0.1, 0.3), 0.0)
        for i in range(1, 11):  # cx 以 0.2/s 右移，10fps
            t = i * 0.1
            kf.update((0.3 + 0.2 * t, 0.5, 0.1, 0.3), t)
        # 消失 5 幀（0.5s）預測應接近真位置 0.3+0.2*1.5=0.6
        px, _, pw, _ = kf.predicted(1.5)
        self.assertAlmostEqual(px, 0.6, delta=0.03)
        self.assertAlmostEqual(pw, 0.1, delta=0.02)

    def test_kalman_smooths_jitter(self):
        kf = BoxKalman((0.5, 0.5, 0.1, 0.3), 0.0)
        for i in range(1, 21):
            jitter = 0.02 if i % 2 else -0.02
            kf.update((0.5 + jitter, 0.5, 0.1, 0.3), i * 0.1)
        px, _, _, _ = kf.predicted(2.0)
        self.assertAlmostEqual(px, 0.5, delta=0.01)

    def test_foreground_median_ignores_background(self):
        # 前景 2m 佔 60%、背景 8m 佔 40%：全框中位數 2m，
        # 前景子集中位數仍 2m，不被背景拉遠。
        samples = [2.0] * 60 + [8.0] * 40
        self.assertEqual(foreground_median(samples), 2.0)
        # 前景 2m 只佔 40%：p35 錨點仍在前景，子集中位數 2m，
        # 不退回背景（舊全框中位數錨點會回 8m）。
        samples = [2.0] * 40 + [8.0] * 60
        self.assertEqual(foreground_median(samples), 2.0)

    def test_moving_average_damps_jump(self):
        window = []
        def push(v):
            window.append(v)
            del window[:-5]
            return sum(window) / len(window)
        for _ in range(5):
            push(2.0)
        self.assertAlmostEqual(push(4.0), 2.4)  # 單幀跳遠只動 0.4

    def test_source_contract(self):
        tf = (ROOT / "Sources/TrackingFilter.swift").read_text()
        we = (ROOT / "Sources/WarningEngine.swift").read_text()
        hu = (ROOT / "Sources/HotUpdate.swift").read_text()
        for name in ("BoxKalmanFilter", "WarningHysteresis",
                     "DistanceMovingAverage"):
            self.assertIn(name, tf)
            self.assertIn(name, we)
        # 三數字預設 5/3/5 且為熱更新參數
        for key, default in (("predictMissFrames", "5"),
                             ("warningTriggerFrames", "3"),
                             ("warningCancelFrames", "5")):
            self.assertIn(f'"{key}": {default}', hu)
            self.assertIn(key, we)
        # 遲滯豁免與取消接線
        self.assertIn("hysteresisImmediate", we)
        self.assertIn("observeMissed", we)
        self.assertIn("predictedBox(at: now)", we)
        # 前景中位數
        de = (ROOT / "Sources/DepthEstimator.swift").read_text()
        self.assertIn("前景子集", de)
        seg = de.split("medianHorizontalDistance(in")[1] \
            .split("UnknownObstacle")[0]
        self.assertIn("return foreground[foreground.count / 2]", seg)
        self.assertIn("anchor * 1.25", seg)


def canonical_label(label):
    import unicodedata
    return unicodedata.normalize(
        "NFC", label.strip().lower()).strip()


class TrialGateMirror:
    """ModelStore 試用閘鏡像：pending 必須等於 active；
    previous 各自記錄；未服役元件 attempted 不 quarantine。"""

    def __init__(self, active, pending, active_trial,
                 previous=None, previous_trial=None):
        self.active = active
        self.pending = pending
        self.active_trial = dict(active_trial)
        self.previous = previous
        self.previous_trial = dict(previous_trial or {})

    def consistent(self):
        if self.pending is not None and self.pending != self.active:
            return False
        return True

    def evaluate(self, version, components, attempted_here=()):
        if not self.consistent():
            return "corrupt"
        record = (self.active_trial if version == self.active
                  else self.previous_trial
                  if version == self.previous else None)
        if record is None:
            return "corrupt"
        if all(v == "confirmed" for v in record.values()):
            return "notPending"
        for comp in components:
            if record.get(comp) == "attempted" \
                    and (version, comp) not in attempted_here:
                return "quarantine"
        return "serve"


class SmokeWALMirror:
    def __init__(self):
        self.records = {}
        self.failed = set()

    def start(self, version, hash_, comp):
        if (version, hash_) in self.failed:
            return False
        self.records[(version, hash_, comp)] = "smokeStarted"
        return True

    def finish(self, version, hash_, comp, ok):
        self.records[(version, hash_, comp)] = \
            "smokePassed" if ok else "smokeFailed"
        if not ok:
            self.failed.add((version, hash_))

    def recover(self):
        quarantined = []
        for (version, hash_, comp), phase in list(
                self.records.items()):
            if phase == "smokeStarted":
                self.finish(version, hash_, comp, False)
                quarantined.append(version)
        return quarantined


def deferred_backoff(attempts):
    return min(300.0, 2.0 ** min(attempts, 9))


def ios(a, b):
    ix = max(0.0, min(a[0] + a[2], b[0] + b[2])
             - max(a[0], b[0]))
    iy = max(0.0, min(a[1] + a[3], b[1] + b[3])
             - max(a[1], b[1]))
    inter = ix * iy
    smaller = min(a[2] * a[3], b[2] * b[3])
    return inter / smaller if smaller else 0.0


def association_allowed(track_label, track_super, det_label,
                        det_super, track_box, det_box):
    if canonical_label(track_label) == canonical_label(det_label):
        return ios(track_box, det_box) >= 0.5
    # 跨類別/異 fine 不靠 containment。
    return False


def vehicle_immediate(in_corridor, dist, closing, growing,
                      conf, threshold, too_close=False):
    if not in_corridor or conf < threshold:
        return False
    if too_close:
        return True
    return dist is not None and dist <= 1.2 \
        and (closing or growing)


class Q6StateMachineTests(unittest.TestCase):
    def test_pending_not_active_corrupt(self):
        gate = TrialGateMirror(
            "2", "1", {"detector": "untested",
                       "depth": "untested"})
        self.assertEqual(gate.evaluate("2", ["detector"]),
                         "corrupt")

    def test_previous_attempted_quarantine_untested_serve(self):
        gate = TrialGateMirror(
            "2", "2", {"detector": "confirmed",
                       "depth": "confirmed"},
            previous="1",
            previous_trial={"detector": "attempted",
                            "depth": "untested"})
        self.assertEqual(gate.evaluate("1", ["detector"]),
                         "quarantine")
        gate.previous_trial["detector"] = "untested"
        self.assertEqual(gate.evaluate("1", ["detector"]),
                         "serve")

    def test_depth_attempted_relative_mode_no_quarantine(self):
        gate = TrialGateMirror(
            "2", "2", {"detector": "confirmed",
                       "depth": "attempted"})
        self.assertEqual(gate.evaluate("2", ["detector"]),
                         "serve")
        self.assertEqual(
            gate.evaluate("2", ["detector", "depth"]),
            "quarantine")

    def test_wal_incomplete_quarantine_no_retry(self):
        wal = SmokeWALMirror()
        self.assertTrue(wal.start("2", "abc", "detector"))
        self.assertEqual(wal.recover(), ["2"])
        self.assertFalse(wal.start("2", "abc", "detector"))

    def test_deferred_backoff_capped(self):
        self.assertEqual(deferred_backoff(1), 2.0)
        self.assertEqual(deferred_backoff(20), 300.0)

    def test_ios_only_same_fine_label(self):
        big = (0.0, 0.0, 1.0, 1.0)
        small = (0.4, 0.4, 0.2, 0.2)
        self.assertTrue(association_allowed(
            "person", "person", " Person ", "person",
            big, small))
        self.assertFalse(association_allowed(
            "bicycle", "vehicle", "person", "person",
            big, small))

    def test_parked_vehicle_no_hysteresis_exemption(self):
        self.assertFalse(vehicle_immediate(
            True, 1.0, False, False, 0.9, 0.5))
        self.assertTrue(vehicle_immediate(
            True, 1.0, True, False, 0.9, 0.5))
        self.assertFalse(vehicle_immediate(
            False, 1.0, True, False, 0.9, 0.5))

    def test_canonical_label(self):
        self.assertEqual(canonical_label("  Bicycle\n"),
                         "bicycle")
        self.assertEqual(canonical_label("PERSON"), "person")

    def test_swift_contracts(self):
        ms = (ROOT / "Sources/ModelStore.swift").read_text()
        for token in ("evaluateTrialGate", "pendingConsistent",
                      "previousTrial", "smokeStarted",
                      "recoverIncompleteSmokeWAL",
                      "deferredInstallStatus",
                      "retryDeferredInstallIfIdle",
                      "markTombstone", "confirmStatus"):
            self.assertIn(token, ms)
        det = (ROOT / "Sources/Detector.swift").read_text()
        for token in ("canonicalLabel", "loadDetailed",
                      "ScoreDiagnostics", "saturated",
                      "generationSnapshot"):
            self.assertIn(token, det)
        tf = (ROOT / "Sources/TrackingFilter.swift").read_text()
        for token in ("TrackAssociationPolicy",
                      "VehicleHysteresisPolicy",
                      "DistinctCaptureConfirmation"):
            self.assertIn(token, tf)


if __name__ == "__main__":
    unittest.main(verbosity=2)
