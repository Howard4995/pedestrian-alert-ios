#!/usr/bin/env python3
"""JPEG latch 連線內自動恢復來源契約測試（v1.78 規格）。

鎖 Sources/CloudGaussian.swift 的探測狀態機契約：
latch 後 15 秒首次探測、退避 30→60 秒封頂、探測前
invalidate+重建 VT、強制 keyframe（含 SPS/PPS）、
4 秒窗等探測 seq 本身的 ack、探測期間 JPEG 不中斷、
成功清 latch/退避歸零、失敗留 JPEG 且 reason 加
「探測失敗」、只在已連線+偵測中跑、disconnect/
send-error/receive-failure 都 invalidate VT、首次
2.5 秒門檻不放寬、膠囊 jpeg·探測中、探測幀不計
cloud fps；且警告信用窗/1500ms/30fps 不被動到。
真機/合成 server 驗收不在此宣稱。
"""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = (ROOT / "Sources" / "CloudGaussian.swift").read_text(
    encoding="utf-8")


def func_body(name):
    """以大括號配對取出函式本體（不含簽名行）。"""
    m = re.search(r"func %s\b" % re.escape(name), SRC)
    assert m, name
    start = SRC.index("{", m.end())
    depth = 0
    for i in range(start, len(SRC)):
        if SRC[i] == "{":
            depth += 1
        elif SRC[i] == "}":
            depth -= 1
            if depth == 0:
                return SRC[start:i + 1]
    raise AssertionError("unbalanced: " + name)


class ProbeTiming(unittest.TestCase):
    def test_constants_15_60_4(self):
        self.assertRegex(SRC, r"probeFirstDelay: TimeInterval = 15\b")
        self.assertRegex(SRC, r"probeMaxDelay: TimeInterval = 60\b")
        self.assertRegex(SRC, r"probeWindow: TimeInterval = 4\b")

    def test_first_latch_schedules_15_repeated_latch_keeps_timer(self):
        body = func_body("latchJPEG")
        self.assertIn("wasLatched", body)
        self.assertIn("if !wasLatched", body)
        self.assertIn("probeBackoff = Self.probeFirstDelay", body)
        self.assertIn("scheduleProbe(after: probeBackoff)", body)

    def test_failure_backoff_doubles_capped_60(self):
        body = func_body("failProbe")
        self.assertIn(
            "probeBackoff = min(Self.probeMaxDelay, probeBackoff * 2)",
            body)
        self.assertIn("scheduleProbe(after: probeBackoff)", body)
        # 15 -> 30 -> 60 -> 60
        seq, b = [], 15
        for _ in range(4):
            seq.append(b)
            b = min(60, b * 2)
        self.assertEqual(seq, [15, 30, 60, 60])

    def test_ack_window_armed_at_send(self):
        body = func_body("handleEncoded")
        send = body.index("sendFrame(meta: meta, payload: au.data")
        arm = body.index("armProbeDeadline", send)
        self.assertLess(send, arm)
        deadline = func_body("armProbeDeadline")
        self.assertIn("Self.probeWindow", deadline)
        self.assertIn("failProbe()", deadline)


class ProbeFrame(unittest.TestCase):
    def test_invalidate_and_rebuild_vt_before_probe(self):
        body = func_body("startProbe")
        # 註解先提及 makeVTSession 名稱，須比對實際呼叫形狀
        self.assertLess(body.index("invalidateVTSession()"),
                        body.index("makeVTSession(w:"))
        self.assertIn("kVTEncodeFrameOptionKey_ForceKeyFrame", body)

    def test_keyframe_with_sps_pps_required(self):
        # annexB keyframe 帶兩個 parameter set（SPS/PPS）
        self.assertIn("CMVideoFormatDescriptionGetH264ParameterSetAtIndex",
                      SRC)
        body = func_body("handleEncoded")
        self.assertIn("au.keyframe", body)  # 非 keyframe 探測失敗

    def test_probe_seq_assigned_at_send_monotonic(self):
        body = func_body("handleEncoded")
        self.assertLess(body.index("seq += 1"),
                        body.index("sendFrame(meta: meta"))
        self.assertIn('meta["seq"] = assignedSeq', body)
        self.assertIn("probeSeq = assignedSeq", body)

    def test_jpeg_sent_before_probe_and_not_blocked(self):
        submit = func_body("submit")
        jpeg_send = submit.index(
            "sendFrame(meta: meta, payload: jpeg, seq: seq)")
        probe = submit.index("startProbe(buffer: buffer")
        self.assertLess(jpeg_send, probe)
        # 探測回呼不碰 submitBusy mailbox
        encoded = func_body("handleEncoded")
        probe_branch = encoded[encoded.index("if pending.isProbe"):
                               encoded.index(
                                   "// v1.74 舊連線編碼回呼")]
        self.assertNotIn("release()", probe_branch)
        self.assertNotIn("submitBusy =", probe_branch)


class ProbeOutcome(unittest.TestCase):
    def test_success_only_exact_probe_seq(self):
        self.assertIn("ackSeq == self.probeSeq", SRC)
        self.assertIn("resultSeq == self.probeSeq", SRC)
        self.assertNotIn("ackSeq >= self.probeSeq", SRC)
        self.assertNotIn("resultSeq >= self.probeSeq", SRC)

    def test_success_clears_latch_backoff_capsule_h264(self):
        body = func_body("clearLatchForH264")
        self.assertIn("jpegLatch = false", body)
        self.assertIn("probeBackoff = Self.probeFirstDelay", body)
        self.assertIn('snap.codec = "h264"', body)
        self.assertIn("cancelProbeTimers()", body)
        self.assertIn("firstH264At = 0", body)

    def test_failure_keeps_jpeg_reason_suffix(self):
        body = func_body("failProbe")
        self.assertIn('"\\(base)·探測失敗"', body)
        self.assertIn('snap.codec = "jpeg"', body)
        self.assertNotIn("jpegLatch = false", body)

    def test_capsule_probing_label(self):
        self.assertIn('snap.codec = "jpeg·探測中"',
                      func_body("startProbe"))
        submit = func_body("submit")
        self.assertIn('"jpeg·探測中" : "jpeg"', submit)

    def test_probe_grid_not_counted_in_cloud_fps(self):
        self.assertIn("probeSeqExcludedFromFps = assignedSeq", SRC)
        self.assertIn(
            "if resultSeq != probeSeqExcludedFromFps", SRC)


class ProbeGatingAndVT(unittest.TestCase):
    def test_timer_requires_connected_and_detecting(self):
        body = func_body("probeTimerFired")
        self.assertIn("snapConnected()", body)
        self.assertIn("now - lastSubmitUptime <= 2", body)
        self.assertIn("task != nil", body)
        self.assertIn('uplinkCodec == "h264"', body)

    def test_stop_detection_cancels_due_and_success(self):
        submit = func_body("submit")
        self.assertIn("submitNow - self.lastSubmitUptime > 2",
                      submit)
        self.assertIn("self.probeDue = false", submit)
        self.assertIn("now - lastSubmitUptime <= 2",
                      func_body("probeSucceeded"))

    def test_reset_cancels_probe(self):
        self.assertIn("cancelProbeTimers()",
                      func_body("resetH264RetryState"))

    def test_vt_invalidated_on_all_teardown_paths(self):
        # v1.96 teardown 統一經 clearConnectionState
        # （disconnect/改 URL/receive-failure/send-error/
        # watchdog 共用）+ 新連線/探測前/探測失敗呼叫
        self.assertGreaterEqual(
            SRC.count("invalidateVTSession()"), 6)
        self.assertIn("invalidateVTSession()",
                      func_body("clearConnectionState"))
        self.assertIn("clearConnectionState()",
                      func_body("failConnection"))
        self.assertIn("clearConnectionState()",
                      func_body("teardownConnection"))
        self.assertIn("VTCompressionSessionInvalidate",
                      func_body("invalidateVTSession"))


class UntouchedInvariants(unittest.TestCase):
    def test_first_no_response_threshold_still_2_5(self):
        self.assertIn("now - self.firstH264At > 2.5", SRC)
        self.assertIn("self.lastAckAt < self.firstH264At", SRC)

    def test_credit_window_and_warning_age_unchanged(self):
        self.assertIn("self.sentSeq - self.ackedSeq >= 12", SRC)
        self.assertIn("static let warningMaxAgeMs = 1500", SRC)

    def test_target_fps_default_30_unchanged(self):
        self.assertIn("return v >= 10 && v <= 30 ? v : 30", SRC)


if __name__ == "__main__":
    unittest.main()
