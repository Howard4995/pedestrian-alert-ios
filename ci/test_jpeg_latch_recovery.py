#!/usr/bin/env python3
"""H.264-only 雲端上行來源契約測試（v2.06）。

鎖 Sources/CloudGaussian.swift：
- 不再走 JPEG 逐幀上傳、不再 latch/fallback JPEG；
- 既有線格式不變：meta codec=h264、annexB、keyframe
  帶 SPS/PPS、hello uplink=h264、Jupyter comm 外包；
- 短 GOP / 頻繁 IDR，連線與解析度變更強制 keyframe；
- latest-frame-wins mailbox；
- 警告信用窗/1500ms/30fps 不被動到。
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


class H264OnlyUplink(unittest.TestCase):
    def test_no_jpeg_upload_or_latch(self):
        self.assertNotIn("jpegRepresentation", SRC)
        self.assertNotIn("latchJPEG", SRC)
        self.assertNotIn("jpegLatch", SRC)
        self.assertNotIn('meta["codec"] = "jpeg"', SRC)
        self.assertNotIn('snap.codec = "jpeg"', SRC)
        self.assertNotIn("已切 JPEG", SRC)

    def test_submit_always_h264(self):
        body = func_body("processSubmit")
        self.assertIn('meta["codec"] = "h264"', body)
        self.assertNotIn("jpegRepresentation", body)
        self.assertNotIn('meta["codec"] = "jpeg"', body)
        self.assertIn("kVTEncodeFrameOptionKey_ForceKeyFrame", body)

    def test_hello_still_requests_h264(self):
        self.assertIn(r'{\"type\":\"hello\",\"uplink\":\"h264\"}', SRC)
        self.assertIn('"uplink": "h264"', SRC)

    def test_annexb_keyframe_carries_sps_pps(self):
        self.assertIn("CMVideoFormatDescriptionGetH264ParameterSetAtIndex",
                      SRC)
        body = func_body("annexB")
        self.assertIn("if keyframe", body)

    def test_jupyter_wraps_original_packet(self):
        body = func_body("sendFrame")
        self.assertIn("jupyterBinary", body)
        self.assertIn('msgType: "comm_msg"', body)
        self.assertIn("buffers: [msg]", body)
        self.assertIn("needKeyframe = true", body)


class LowLatencyRecovery(unittest.TestCase):
    def test_short_gop(self):
        self.assertRegex(SRC, r"maxKeyFrameInterval: Int = 6\b")
        self.assertIn(
            "kVTCompressionPropertyKey_MaxKeyFrameInterval", SRC)
        self.assertIn(
            "Self.maxKeyFrameInterval", SRC)
        self.assertNotIn(
            "kVTCompressionPropertyKey_MaxKeyFrameInterval, 30",
            SRC)

    def test_connect_forces_idr(self):
        self.assertIn("needKeyframe = true",
                      func_body("resetH264RetryState"))
        self.assertGreaterEqual(SRC.count("needKeyframe = true"), 6)

    def test_resolution_change_rebuilds_encoder(self):
        body = func_body("makeVTSession")
        self.assertIn("vtEncodeW == w, vtEncodeH == h", body)
        self.assertIn("invalidateVTSession()", body)
        self.assertIn("needKeyframe = true", body)

    def test_no_ack_retries_h264_without_jpeg(self):
        body = func_body("processSubmit")
        self.assertIn("now - firstH264At > 2.5", body)
        self.assertIn("lastAckAt < firstH264At", body)
        self.assertIn("invalidateVTSession()", body)
        self.assertIn("不切 JPEG", body)

    def test_server_fallback_does_not_switch_jpeg(self):
        self.assertIn('case "fallback":', SRC)
        fallback = SRC.split('case "fallback":', 1)[1].split(
            "default:", 1)[0]
        self.assertIn("invalidateVTSession()", fallback)
        self.assertIn("不切 JPEG", fallback)
        self.assertNotIn("jpegRepresentation", fallback)
        self.assertNotIn('codec"] = "jpeg"', fallback)


class LatestFrameWins(unittest.TestCase):
    def test_busy_keeps_latest_frame(self):
        body = func_body("submit")
        self.assertIn("latestSubmit = request", body)
        self.assertIn("latest-frame-wins", body)

    def test_drain_latest_after_encode(self):
        self.assertIn("releaseSubmitAndDrainLatest()",
                      func_body("handleEncoded"))
        drain = func_body("releaseSubmitAndDrainLatest")
        self.assertIn("latestSubmit", drain)
        self.assertIn("processSubmit(next!)", drain)


class UntouchedInvariants(unittest.TestCase):
    def test_first_no_response_threshold_still_2_5(self):
        self.assertIn("now - firstH264At > 2.5", SRC)
        self.assertIn("lastAckAt < firstH264At", SRC)

    def test_credit_window_and_warning_age_unchanged(self):
        self.assertIn("sentSeq - ackedSeq >= 12", SRC)
        self.assertIn("static let warningMaxAgeMs = 1500", SRC)

    def test_target_fps_default_30_unchanged(self):
        self.assertIn("return v >= 10 && v <= 30 ? v : 30", SRC)

    def test_vt_invalidated_on_teardown_paths(self):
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


if __name__ == "__main__":
    unittest.main()
