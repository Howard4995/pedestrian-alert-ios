#!/usr/bin/env python3
"""CI 驗證器單元測試（stdlib unittest，ubuntu/macOS 皆可跑）。

用法：python3 -m unittest ci.test_ci_static -v
  或：python3 ci/test_ci_static.py

目的：驗證器本身不 false-pass。合成 IPA 案例涵蓋歷史漏洞：
mode==0 無執行位元、fat Mach-O、minOS 錯誤、Info.plist
contains 蒙混（背景模式恰 [audio, voip]，多一個 location
即紅）、PiP 契約 mutation（背景模式漂移、FEATURE_PIP
閘門回歸應紅）、allowlist 外檔案、WebUI 多檔、WebUI/version.json 標記
缺失/格式壞、hotupdate-dist seed/私鑰掃描、簽名資產混入；以及正常 IPA 必須通過（防驗證器誤殺）。
另測 verify_models 形狀規則（depth 輸出名 var_1249 任意名、
DA3 depth_inv 恰 [1,504,504]）、四顆模型跨檔契約 mutation
（任一面漏接 DA3 必紅；方向擬合 a>0 在
ci/test_depth_direction.py）、
weights lock / requirements 釘版格式，以及熱更新 CI 把關：
workflow mutation（註解掉執行行必紅，含 bridge 契約測試、
公開 dist repo 比對 job 與熱更新狀態機 harness/stub）、版號同步（py minimum==Swift
minimum、bundled==WebUI/version.json，常數改執行期讀取亦
相容）、dist 缺席必紅（已宣告部署）、verify_dist_repo 逐
byte 比對、seed 形狀掃描（改名
backup.b64 必紅、hash/長 base64 不誤紅）、dist 根佈局（根三檔
過期/manifest 不一致/簽錯鑰/版號關係/參數違規必紅）、dist↔
WebUI 三檔同步（舊包 900ms/416 落後 WebUI 1200ms/768 必紅、
兩邊一起退回舊契約亦紅）、同步常數漂移、canonical 首包形狀
與尾零參數。
"""
import hashlib
import io
import json
import plistlib
import struct
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

CI_DIR = Path(__file__).resolve().parent
ROOT = CI_DIR.parent
sys.path.insert(0, str(CI_DIR))

import shell_changed  # noqa: E402
import static_checks  # noqa: E402
import verify_dist_repo  # noqa: E402
import verify_ipa  # noqa: E402
import verify_models  # noqa: E402


def macho_arm64(minos=(18, 0, 0), platform=2, cputype=0x0100000C):
    """最小 thin Mach-O：header + LC_BUILD_VERSION。"""
    minos_v = (minos[0] << 16) | (minos[1] << 8) | minos[2]
    cmd = struct.pack("<6I", 0x32, 24, platform, minos_v, minos_v, 0)
    header = struct.pack(
        "<8I", 0xFEEDFACF, cputype, 0, 2, 1, len(cmd), 0, 0)
    return header + cmd + b"\x00" * 64


def good_plist(**overrides):
    plist = {
        "CFBundleIdentifier": "com.howard.pedestrian",
        "CFBundleExecutable": "Pedestrian",
        "CFBundlePackageType": "APPL",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleDisplayName": "行人障礙警告",
        "CFBundleVersion": "12301",
        "CFBundleShortVersionString": "0.1.0",
        "MinimumOSVersion": "18.0",
        "NSCameraUsageDescription": "camera",
        # audio 警告音 + voip 供視訊通話型 PiP 浮窗存活
        # （開關預設關、僅使用者開 PiP 且支援才啟用多工相機）
        "UIBackgroundModes": ["audio", "voip"],
        "UISupportedInterfaceOrientations":
            ["UIInterfaceOrientationPortrait"],
        "UIDeviceFamily": [1],
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "LSRequiresIPhoneOS": True,
        "UILaunchScreen": {},
        "UIApplicationSceneManifest":
            {"UIApplicationSupportsMultipleScenes": False},
        "CFBundleIcons": {"CFBundlePrimaryIcon":
                          {"CFBundleIconName": "AppIcon"}},
    }
    plist.update(overrides)
    return plist


def build_ipa(path, exec_data=None, exec_mode=0o100755, plist=None,
              extra=None, omit=()):
    prefix = "Payload/Pedestrian.app/"
    entries = {
        prefix + "Pedestrian": (exec_data or macho_arm64(), exec_mode),
        prefix + "Info.plist": (
            plistlib.dumps(plist or good_plist()), 0o100644),
        # Assets/Privacy/WebUI 用真檔內容：verify_ipa 廉價
        # 子集驗 BOMStore magic、PrivacyInfo 與 repo 來源
        # hash、WebUI 四檔與 repo hash，假內容會被擋。
        prefix + "Assets.car": (b"BOMStore" + b"\x00" * 300,
                                0o100644),
        prefix + "PrivacyInfo.xcprivacy": (
            (CI_DIR / "PrivacyInfo.xcprivacy").read_bytes(),
            0o100644),
        prefix + "WebUI/index.html": (
            (ROOT / "WebUI/index.html").read_bytes(), 0o100644),
        prefix + "WebUI/style.css": (
            (ROOT / "WebUI/style.css").read_bytes(), 0o100644),
        prefix + "WebUI/bridge.js": (
            (ROOT / "WebUI/bridge.js").read_bytes(), 0o100644),
        prefix + "WebUI/version.json": (
            (ROOT / "WebUI/version.json").read_bytes(), 0o100644),
    }
    # 真實 .mlmodelc 佈局：偵測模型 NMS 烘入為 pipeline
    # （model0/model.mil + model0/weights/weight.bin +
    # model1/coremldata.bin NMS 段），深度為單模型
    # （model.mil + weights/weight.bin）；兩者皆有根與
    # analytics coremldata.bin。fixture 不得用假佈局把
    # verify_ipa 的 pipeline 路徑測成沒測到。
    detect_wmin = verify_ipa.MLMODELC_WEIGHT_MIN["YOLO26n.mlmodelc"]
    depth_wmin = verify_ipa.MLMODELC_WEIGHT_MIN[
        "YOLO26nDepth.mlmodelc"]
    da_wmin = verify_ipa.MLMODELC_WEIGHT_MIN[
        "DepthAnythingV2SmallF16.mlmodelc"]
    da3_wmin = verify_ipa.MLMODELC_WEIGHT_MIN[
        "DepthAnythingV3Small.mlmodelc"]
    dp_wmin = verify_ipa.MLMODELC_WEIGHT_MIN[
        "DepthPro2B.mlmodelc"]
    dps_wmin = verify_ipa.MLMODELC_WEIGHT_MIN[
        "DepthPro2S.mlmodelc"]
    for rel, data in [
            ("YOLO26n.mlmodelc/coremldata.bin", b"x" * 100),
            ("YOLO26n.mlmodelc/analytics/coremldata.bin", b"x" * 50),
            ("YOLO26n.mlmodelc/model0/coremldata.bin", b"x" * 100),
            ("YOLO26n.mlmodelc/model0/model.mil", b"mil"),
            ("YOLO26n.mlmodelc/model0/analytics/coremldata.bin",
             b"x" * 50),
            ("YOLO26n.mlmodelc/model0/weights/weight.bin",
             b"\x00" * (detect_wmin + 10)),
            ("YOLO26n.mlmodelc/model1/coremldata.bin", b"x" * 100),
            ("YOLO26n.mlmodelc/model1/analytics/coremldata.bin",
             b"x" * 50),
            ("YOLO26nDepth.mlmodelc/coremldata.bin", b"x" * 100),
            ("YOLO26nDepth.mlmodelc/analytics/coremldata.bin",
             b"x" * 50),
            ("YOLO26nDepth.mlmodelc/model.mil", b"mil"),
            ("YOLO26nDepth.mlmodelc/weights/weight.bin",
             b"\x00" * (depth_wmin + 10)),
            ("DepthAnythingV2SmallF16.mlmodelc/coremldata.bin",
             b"x" * 100),
            ("DepthAnythingV2SmallF16.mlmodelc/model.mil", b"mil"),
            ("DepthAnythingV2SmallF16.mlmodelc/weights/weight.bin",
             b"\x00" * (da_wmin + 10)),
            ("DepthAnythingV3Small.mlmodelc/coremldata.bin",
             b"x" * 100),
            ("DepthAnythingV3Small.mlmodelc/analytics/coremldata.bin",
             b"x" * 50),
            ("DepthAnythingV3Small.mlmodelc/model.mil", b"mil"),
            ("DepthAnythingV3Small.mlmodelc/weights/weight.bin",
             b"\x00" * (da3_wmin + 10)),
            ("DepthPro2B.mlmodelc/coremldata.bin", b"x" * 100),
            ("DepthPro2B.mlmodelc/analytics/coremldata.bin",
             b"x" * 50),
            ("DepthPro2B.mlmodelc/model.mil", b"mil"),
            ("DepthPro2B.mlmodelc/weights/weight.bin",
             b"\x00" * (dp_wmin + 10)),
            ("DepthPro2S.mlmodelc/coremldata.bin", b"x" * 100),
            ("DepthPro2S.mlmodelc/analytics/coremldata.bin",
             b"x" * 50),
            ("DepthPro2S.mlmodelc/model.mil", b"mil"),
            ("DepthPro2S.mlmodelc/weights/weight.bin",
             b"\x00" * (dps_wmin + 10))]:
        entries[prefix + rel] = (data, 0o100644)
    entries.update(extra or {})
    # ZIP_STORED：合成權重是零 bytes，壓縮後 IPA 會小於
    # MIN_IPA_BYTES 而誤觸大小下限，掩蓋要測的斷言。
    with zipfile.ZipFile(path, "w", zipfile.ZIP_STORED) as zf:
        for name, (data, mode) in entries.items():
            if name in omit:
                continue
            info = zipfile.ZipInfo(name)
            info.external_attr = mode << 16
            info.compress_type = zipfile.ZIP_STORED
            zf.writestr(info, data)
    return path


class VerifyIpaTests(unittest.TestCase):
    def run_verify(self, **kwargs):
        with tempfile.TemporaryDirectory() as td:
            ipa = build_ipa(Path(td) / "test.ipa", **kwargs)
            argv = sys.argv
            sys.argv = ["verify_ipa.py", str(ipa), "Pedestrian.app"]
            try:
                with io.StringIO() as buf:
                    old = sys.stdout
                    sys.stdout = buf
                    try:
                        code = verify_ipa.main()
                    finally:
                        sys.stdout = old
                    return code, buf.getvalue()
            finally:
                sys.argv = argv

    def test_good_ipa_passes(self):
        code, out = self.run_verify()
        self.assertEqual(code, 0, out)

    def test_mode_zero_fails(self):
        # 歷史 false-pass：mode==0 時 `if mode and not exec` 放行
        code, out = self.run_verify(exec_mode=0)
        self.assertEqual(code, 1, out)
        # zipfile 寫入時把 mode 0 正規化成 0o600（無檔案型別位元），
        # 兩種訊息都代表「無可用 unix mode」被擋下，不 false-pass。
        self.assertTrue(
            "no unix mode" in out or "not a regular file" in out, out)

    def test_no_execute_bit_fails(self):
        code, out = self.run_verify(exec_mode=0o100644)
        self.assertEqual(code, 1, out)

    def test_fat_macho_fails(self):
        fat = b"\xca\xfe\xba\xbe" + b"\x00" * 200
        code, out = self.run_verify(exec_data=fat)
        self.assertEqual(code, 1, out)
        self.assertIn("fat", out)

    def test_wrong_arch_fails(self):
        code, out = self.run_verify(
            exec_data=macho_arm64(cputype=0x01000007))  # x86_64
        self.assertEqual(code, 1, out)

    def test_wrong_minos_fails(self):
        code, out = self.run_verify(exec_data=macho_arm64(minos=(17, 0, 0)))
        self.assertEqual(code, 1, out)

    def test_extra_background_mode_fails(self):
        # contains 檢查會放行多一個 location；equals 必須擋
        code, out = self.run_verify(
            plist=good_plist(
                UIBackgroundModes=["audio", "voip", "location"]))
        self.assertEqual(code, 1, out)

    def test_missing_voip_background_mode_fails(self):
        # 少了 voip = 視訊型 PiP 浮窗宣告漂移，同樣必須擋
        code, out = self.run_verify(
            plist=good_plist(UIBackgroundModes=["audio"]))
        self.assertEqual(code, 1, out)

    def test_ipad_device_family_fails(self):
        # A6 回歸：交付 IPA 曾為 UIDeviceFamily=[1,2] 與
        # workflow/verify_ipa 的 [1] 斷言不一致，必須紅
        code, out = self.run_verify(
            plist=good_plist(UIDeviceFamily=[1, 2]))
        self.assertEqual(code, 1, out)
        self.assertIn("UIDeviceFamily", out)

    def test_landscape_fails(self):
        code, out = self.run_verify(plist=good_plist(
            UISupportedInterfaceOrientations=[
                "UIInterfaceOrientationPortrait",
                "UIInterfaceOrientationLandscapeLeft"]))
        self.assertEqual(code, 1, out)

    def test_allowlist_rejects_embedded_framework(self):
        code, out = self.run_verify(extra={
            "Payload/Pedestrian.app/Frameworks/Evil.framework/Evil":
                (b"x", 0o100755)})
        self.assertEqual(code, 1, out)

    def test_allowlist_rejects_extra_webui(self):
        code, out = self.run_verify(extra={
            "Payload/Pedestrian.app/WebUI/evil.js": (b"x", 0o100644)})
        self.assertEqual(code, 1, out)

    def test_missing_version_marker_fails(self):
        code, out = self.run_verify(omit=(
            "Payload/Pedestrian.app/WebUI/version.json",))
        self.assertEqual(code, 1, out)
        self.assertIn("version.json", out)

    def test_bad_version_marker_fails(self):
        # 點格式 seq 的 bundle 標記與 packVersionKey 不符，必須擋
        code, out = self.run_verify(extra={
            "Payload/Pedestrian.app/WebUI/version.json":
                (b'{"version": "2026.12.20.0"}', 0o100644)})
        self.assertEqual(code, 1, out)
        self.assertIn("version.json", out)

    def test_signing_asset_fails(self):
        code, out = self.run_verify(extra={
            "Payload/Pedestrian.app/embedded.mobileprovision":
                (b"x", 0o100644)})
        self.assertEqual(code, 1, out)

    def test_missing_model_weight_fails(self):
        code, out = self.run_verify(omit=(
            "Payload/Pedestrian.app/YOLO26nDepth.mlmodelc"
            "/weights/weight.bin",))
        self.assertEqual(code, 1, out)

    def test_missing_pipeline_nms_stage_fails(self):
        # pipeline 第二段（model1 NMS）被砍必須紅，不得只驗
        # model0 就放行（輸出契約靠 NMS 段成立）
        code, out = self.run_verify(omit=(
            "Payload/Pedestrian.app/YOLO26n.mlmodelc"
            "/model1/coremldata.bin",))
        self.assertEqual(code, 1, out)
        self.assertIn("model1", out)

    def test_missing_pipeline_model0_definition_fails(self):
        code, out = self.run_verify(omit=(
            "Payload/Pedestrian.app/YOLO26n.mlmodelc"
            "/model0/model.mil",))
        self.assertEqual(code, 1, out)

    def test_missing_da3_model_fails(self):
        # DA3 整顆缺席（coremldata）/權重缺席/權重截斷
        # 都必須紅：allowlist 允許不代表可以缺席。
        for omit in (
                "Payload/Pedestrian.app/"
                "DepthAnythingV3Small.mlmodelc/coremldata.bin",
                "Payload/Pedestrian.app/"
                "DepthAnythingV3Small.mlmodelc/weights/weight.bin"):
            code, out = self.run_verify(omit=(omit,))
            self.assertEqual(code, 1, out)
            self.assertIn("DepthAnythingV3Small", out)
        code, out = self.run_verify(extra={
            "Payload/Pedestrian.app/DepthAnythingV3Small.mlmodelc"
            "/weights/weight.bin": (b"\x00" * 10, 0o100644)})
        self.assertEqual(code, 1, out)
        self.assertIn("DepthAnythingV3Small", out)

    def test_truncated_pipeline_weight_fails(self):
        code, out = self.run_verify(extra={
            "Payload/Pedestrian.app/YOLO26n.mlmodelc"
            "/model0/weights/weight.bin": (b"\x00" * 10, 0o100644)})
        self.assertEqual(code, 1, out)
        self.assertIn("model0/weights", out)


class ModelShapeTests(unittest.TestCase):
    def test_depth_any_name_shape_ok(self):
        # var_1249 是 bundled 實檔輸出名；形狀規則不認名稱。
        # 官方 imgsz 768：768 深度輸出必須通過。
        self.assertEqual(
            verify_models._shape_errors(
                "depth", "var_1249", [1, 1, 768, 768], True), [])

    def test_depth_wrong_imgsz_fails(self):
        # 舊 640 深度模型與 768 契約不相容，必須 fail-closed
        self.assertTrue(verify_models._shape_errors(
            "depth", "var_1249", [1, 1, 640, 640], True))

    def test_io_expect_detect640_depth768(self):
        # YOLO 偵測 640x640、深度 768x768；
        # DepthAnythingV2 為 Apple 518x392 image 輸入/輸出。
        self.assertEqual(
            verify_models.IO_EXPECT[
                "Models/YOLO26n.mlpackage"]["image_input"],
            ("image", 640, 640))
        self.assertEqual(
            verify_models.IO_EXPECT[
                "Models/YOLO26nDepth.mlpackage"]["image_input"],
            ("image", 768, 768))
        da = verify_models.IO_EXPECT[
            "Models/DepthAnythingV2SmallF16.mlpackage"]
        self.assertEqual(da["image_input"], ("image", 518, 392))
        self.assertTrue(da["image_output"])
        # DA3-Small：504x504 -> depth_inv [1,504,504]
        # inverse depth（越大越近）。
        da3 = verify_models.IO_EXPECT[
            "Models/DepthAnythingV3Small.mlpackage"]
        self.assertEqual(da3["image_input"], ("image", 504, 504))
        self.assertEqual(da3["named_outputs"], ["depth_inv"])
        self.assertEqual(da3["exact_shape"], [1, 504, 504])
        self.assertTrue(da3["inverse_depth"])
        self.assertFalse(da3.get("image_output"))
        self.assertEqual(len(verify_models.MODELS), 6)
        self.assertEqual(
            set(verify_models.MODELS),
            set(verify_models.IO_EXPECT))
        self.assertEqual(
            set(verify_ipa.MLMODELC_WEIGHT_MIN),
            {"YOLO26n.mlmodelc", "YOLO26nDepth.mlmodelc",
             "DepthAnythingV2SmallF16.mlmodelc",
             "DepthAnythingV3Small.mlmodelc",
             "DepthPro2B.mlmodelc", "DepthPro2S.mlmodelc"})
        self.assertTrue({
            "YOLO26n.mlmodelc", "YOLO26nDepth.mlmodelc",
            "DepthAnythingV2SmallF16.mlmodelc",
            "DepthAnythingV3Small.mlmodelc",
            "DepthPro2B.mlmodelc", "DepthPro2S.mlmodelc"}
            <= verify_ipa.APP_TOP_LEVEL_ALLOWED)

    def test_da3_exact_shape(self):
        exact = [1, 504, 504]
        self.assertEqual(verify_models._shape_errors(
            "da3", "depth_inv", [1, 504, 504], False,
            exact_shape=exact), [])
        for bad in ([504, 504], [1, 1, 504, 504],
                    [1, 504, 503], [-1, 504, 504],
                    [1, -1, -1], [], [2, 504, 504]):
            self.assertTrue(verify_models._shape_errors(
                "da3", "depth_inv", bad, False,
                exact_shape=exact), bad)

    def test_detect_shapes(self):
        self.assertEqual(verify_models._shape_errors(
            "detect", "coordinates", [-1, 4], False), [])
        self.assertEqual(verify_models._shape_errors(
            "detect", "confidence", [-1, 80], False), [])
        self.assertTrue(verify_models._shape_errors(
            "detect", "confidence", [-1, 20], False))


class VerifyModelsWriteTests(unittest.TestCase):
    """--write 後 I/O 未驗/驗不過 fail-closed（雜湊照寫）。"""

    def run_write(self, io_errors):
        import contextlib
        from unittest import mock
        with tempfile.TemporaryDirectory() as tmp:
            hash_file = Path(tmp) / "model_hashes.json"
            out = io.StringIO()
            with mock.patch.object(
                    verify_models, "collect",
                    return_value={"Models/X": {"sha256": "0" * 64,
                                               "size": 1}}), \
                    mock.patch.object(
                        verify_models, "verify_io",
                        return_value=io_errors), \
                    mock.patch.object(
                        verify_models, "HASH_FILE", hash_file), \
                    mock.patch.object(
                        sys, "argv",
                        ["verify_models.py", "--write"]), \
                    contextlib.redirect_stdout(out):
                code = verify_models.main()
            # 雜湊照寫（既有換模型流程不變），只改 exit 語意。
            self.assertTrue(hash_file.is_file())
            return code, out.getvalue()

    def test_write_unverified_io_fails(self):
        code, out = self.run_write(
            ["coremltools not installed; model I/O not verified"])
        self.assertEqual(code, 1, out)
        self.assertIn("NOT VERIFIED", out)

    def test_write_failed_io_fails(self):
        code, out = self.run_write(["DA3 shape wrong"])
        self.assertEqual(code, 1, out)
        self.assertIn("I/O FAILED", out)

    def test_write_verified_io_passes(self):
        code, out = self.run_write([])
        self.assertEqual(code, 0, out)


class Da3ModelContractTests(unittest.TestCase):
    """五顆模型跨檔契約：任一面漏接 DA3/DepthPro2-B 必須紅。"""

    @classmethod
    def setUpClass(cls):
        cls.texts = {
            "project": (ROOT / "project.yml").read_text(),
            "verify_models": (CI_DIR / "verify_models.py")
                .read_text(),
            "verify_model_io": (CI_DIR / "verify_model_io.swift")
                .read_text(),
            "verify_ipa": (CI_DIR / "verify_ipa.py").read_text(),
            "workflow": (ROOT / ".github/workflows/ios.yml")
                .read_text(),
            "direction_test": (CI_DIR / "test_depth_direction.py")
                .read_text(),
            "depth_estimator": (ROOT / "Sources"
                                / "DepthEstimator.swift")
                .read_text(),
        }

    def errors(self, **overrides):
        texts = dict(self.texts)
        texts.update(overrides)
        return static_checks.da3_model_contract_errors(texts)

    def test_real_files_pass(self):
        self.assertEqual(self.errors(), [])

    def test_each_surface_dropping_da3_fails(self):
        mutations = {
            "project": self.texts["project"].replace(
                "Models/DepthAnythingV3Small.mlpackage",
                "Models/DepthAnythingV3SmallRemoved.mlpackage"),
            "verify_models": self.texts["verify_models"].replace(
                '"exact_shape": [1, 504, 504]',
                '"exact_shape": [504, 504]'),
            "verify_model_io": self.texts["verify_model_io"]
                .replace("bases.count != 5", "bases.count != 4"),
            "verify_ipa": self.texts["verify_ipa"].replace(
                '"DepthAnythingV3Small.mlmodelc": 27_000_000',
                '"DepthAnythingV3Small.mlmodelc": 1'),
            "workflow": self.texts["workflow"].replace(
                " Models/DepthAnythingV3Small.mlpackage", "", 1),
            "direction_test": self.texts["direction_test"]
                .replace("assertGreater(a, 0)",
                         "assertGreaterEqual(a, 0)"),
            # DepthEstimator 504 漂移（letterbox 改 V2 尺寸）
            "depth_estimator": self.texts["depth_estimator"]
                .replace("return (504, 504)",
                         "return (518, 392)"),
        }
        for key, mutated in mutations.items():
            self.assertNotEqual(mutated, self.texts[key], key)
            self.assertTrue(self.errors(**{key: mutated}), key)

    def test_depth_estimator_calibration_block_fails(self):
        # 校準擋三入口少一處（相對 DA3 可宣稱捲尺校準）必紅；
        # 相對錨定分類被拆掉（DA3 當 metric）亦必紅。
        for mutated in (
                self.texts["depth_estimator"].replace(
                    "!backendStorage.isRelativeAnchored",
                    "true", 1),
                self.texts["depth_estimator"].replace(
                    "case .depthAnythingV2, "
                    ".depthAnythingV3Small:",
                    "case .depthAnythingV2:"),
                self.texts["depth_estimator"].replace(
                    "guard a > 0,", "guard a != 0,")):
            self.assertNotEqual(
                mutated, self.texts["depth_estimator"])
            self.assertTrue(
                self.errors(depth_estimator=mutated))

    def test_verify_model_io_pattern_removed_fails(self):
        # 合成推論退回均勻圖/刪左右方向煙霧必紅。
        mutated = self.texts["verify_model_io"].replace(
            "asymmetricSyntheticPattern", "uniformGrayPattern")
        self.assertNotEqual(mutated, self.texts["verify_model_io"])
        self.assertTrue(self.errors(verify_model_io=mutated))
        mutated = self.texts["verify_model_io"].replace(
            "checkDepthDirectionSmoke", "checkNothing")
        self.assertTrue(self.errors(verify_model_io=mutated))

    def test_workflow_direction_gate_commented_fails(self):
        mutated = self.texts["workflow"].replace(
            "          python3 ci/test_depth_direction.py\n",
            "          # python3 ci/test_depth_direction.py\n", 1)
        self.assertNotEqual(mutated, self.texts["workflow"])
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))


class LockFormatTests(unittest.TestCase):
    def test_weights_lock_pinned(self):
        lock = json.loads((CI_DIR / "weights.lock.json").read_text())
        entries = {k: v for k, v in lock.items()
                   if not k.startswith("_")}
        self.assertEqual(set(entries),
                         {"yolo26n.pt", "yolo26n-depth.pt"})
        for name, e in entries.items():
            self.assertTrue(e["url"].startswith("https://github.com/"))
            self.assertIn(name, e["url"])
            self.assertRegex(e["sha256"], r"^[0-9a-f]{64}$")
            self.assertGreater(e["size"], 0)

    def test_requirements_all_pinned(self):
        for line in (CI_DIR / "requirements-coreml.txt") \
                .read_text().splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                self.assertIn("==", line)

    def test_swift_version_pinned_5(self):
        yml = (ROOT / "project.yml").read_text()
        self.assertIn('SWIFT_VERSION: "5.0"', yml)


class HotupdateStaticTests(unittest.TestCase):
    def test_bundled_marker_ok(self):
        self.assertEqual(static_checks.bundled_marker_errors(
            b'{"version": "2026.12.19-1"}'), [])

    def test_bundled_marker_rejects_seq_and_bad_date(self):
        self.assertTrue(static_checks.bundled_marker_errors(
            b'{"version": "2026.12.20.0"}'))
        self.assertTrue(static_checks.bundled_marker_errors(
            b'{"version": "2026.02.31-1"}'))
        self.assertTrue(static_checks.bundled_marker_errors(
            b'{"version": "2026.12.19-1", "extra": 1}'))
        self.assertTrue(static_checks.bundled_marker_errors(
            b'{"version": "2026.12.19-1",'
            b' "version": "2026.12.19-1"}'))

    def test_hotupdate_dist_seed_scan(self):
        with tempfile.TemporaryDirectory() as td:
            dist = Path(td)
            (dist / "manifest.json").write_text("{}")
            self.assertEqual(
                static_checks.hotupdate_dist_errors(dist), [])
            (dist / "hotupdate.seed.b64").write_text("AAAA")
            self.assertTrue(
                static_checks.hotupdate_dist_errors(dist))
        with tempfile.TemporaryDirectory() as td:
            dist = Path(td)
            (dist / "notes.txt").write_text("".join(
                ("-----BEGIN OPENSSH ", "PRIVATE KEY-----")))
            self.assertTrue(
                static_checks.hotupdate_dist_errors(dist))
        # 目錄不存在 = 已宣告部署卻缺席，必須紅（不再是
        # 未發布放行）
        self.assertTrue(static_checks.hotupdate_dist_errors(
            Path("/nonexistent-hotupdate-dist")))

    def test_bundled_marker_future_date_fails(self):
        # P1-7：2099 年標記會擋掉所有真包，必須紅；容許時區 1 天
        import datetime
        today = datetime.date(2026, 12, 20)
        self.assertTrue(static_checks.bundled_marker_errors(
            b'{"version": "2099.01.01-1"}', today=today))
        self.assertEqual(static_checks.bundled_marker_errors(
            b'{"version": "2026.12.21-1"}', today=today), [])
        self.assertTrue(static_checks.bundled_marker_errors(
            b'{"version": "2026.12.22-1"}', today=today))



def _load_ed25519():
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "test_ed25519", ROOT / "hotupdate" / "ed25519.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class PipContractTests(unittest.TestCase):
    """PiP 契約 mutation：背景模式漂移、FEATURE_PIP 閘門
    回歸、pipEnabled/desired 預設翻開、多工相機字面
    =true（含跨行）、entitlement 缺口、AVKit 移出
    critical 連結清單都必須紅/警告。現行契約：視訊通話
    型 PiP 編入正式 build、運行時開關預設關，僅使用者
    開 PiP 且裝置支援才以變數賦值啟用多工相機背景續拍，
    UIBackgroundModes 恰 [audio, voip]（非通話宣告 voip
    上架須移除；repo 無 entitlements 時警告自簽 profile
    是否含 multitasking-camera-access 為 unknown 待簽名
    確認、缺失只降級 PiP 暫停，不假綠）。"""

    PROJECT = (
        "        UIBackgroundModes:\n"
        "          - audio\n"
        "          - voip\n"
        "    settings:\n")

    def test_real_files_pass(self):
        import plistlib as _plistlib
        project = (ROOT / "project.yml").read_text()
        modes = _plistlib.loads(
            (ROOT / "App" / "Info.plist").read_bytes()
        ).get("UIBackgroundModes")
        self.assertEqual(
            static_checks.background_mode_errors(project, modes),
            [])
        texts = {
            str(p.relative_to(ROOT)): p.read_text(
                encoding="utf-8", errors="replace")
            for base in ("Sources", "App")
            for p in sorted((ROOT / base).rglob("*.swift"))}
        self.assertTrue(texts)
        self.assertEqual(
            static_checks.feature_pip_gate_errors(texts), [])
        self.assertEqual(
            static_checks.compilation_condition_errors(project),
            [])
        self.assertEqual(
            static_checks.pip_default_errors(texts), [])
        # entitlement 缺口：真實 repo 無 .entitlements 時
        # 必須警告（自簽 profile 是否含 multitasking-
        # camera-access 為 unknown、缺失只降級 PiP 暫停、
        # CI 未驗證），有檔時不得有 error
        ent_texts = {
            str(p.relative_to(ROOT)): p.read_text(
                encoding="utf-8", errors="replace")
            for p in sorted(ROOT.rglob("*.entitlements"))
            if ".git" not in p.parts}
        ent_errs, ent_warns = (
            static_checks.multitasking_entitlement_findings(
                ent_texts, project))
        self.assertEqual(ent_errs, [])
        if not ent_texts:
            self.assertTrue(ent_warns)
            self.assertIn(
                "multitasking-camera-access", ent_warns[0])
            self.assertIn("unknown", ent_warns[0])
            self.assertIn("degrades to pause", ent_warns[0])
            self.assertNotIn("MUST contain", ent_warns[0])

    def test_background_mode_drift_fails(self):
        good = ["audio", "voip"]
        self.assertEqual(static_checks.background_mode_errors(
            self.PROJECT, good), [])
        # plist 漂移：少 voip、多 location、順序漂移、缺席
        for modes in (["audio"], ["audio", "voip", "location"],
                      ["voip", "audio"], [], None):
            self.assertTrue(static_checks.background_mode_errors(
                self.PROJECT, modes), modes)
        # project.yml 漂移：少 voip、多 location、整段缺席、
        # 重複定義
        for project in (
                self.PROJECT.replace("          - voip\n", ""),
                self.PROJECT.replace(
                    "          - voip\n",
                    "          - voip\n          - location\n"),
                "    settings:\n",
                self.PROJECT + self.PROJECT):
            self.assertTrue(static_checks.background_mode_errors(
                project, good), project)

    def test_feature_pip_gate_regression_fails(self):
        for text in ("#if FEATURE_PIP\nlet x = 1\n#endif\n",
                     "#if !FEATURE_PIP\n#endif\n",
                     "#if os(iOS) && FEATURE_PIP\n#endif\n",
                     "#elseif FEATURE_PIP\n"):
            errs = static_checks.feature_pip_gate_errors(
                {"Sources/PiPController.swift": text})
            self.assertTrue(errs, text)
            self.assertIn("FEATURE_PIP", " ".join(errs))
        # 運行時開關寫法（現行契約）不得誤紅
        self.assertEqual(static_checks.feature_pip_gate_errors({
            "Sources/WarningEngine.swift":
                "@Published var pipEnabled: Bool = false\n",
            "App/ContentView.swift":
                "Toggle(isOn: $engine.pipEnabled) {}\n"}), [])
        # project.yml 把閘門定義回來同樣紅
        self.assertTrue(
            static_checks.compilation_condition_errors(
                'SWIFT_ACTIVE_COMPILATION_CONDITIONS: '
                '"$(inherited) FEATURE_PIP"\n'))
        self.assertEqual(
            static_checks.compilation_condition_errors(
                'SWIFT_ACTIVE_COMPILATION_CONDITIONS: '
                '"$(inherited)"\n'), [])

    # 現行契約的最小合成程式碼（pipEnabled 宣告/載入、
    # desired 預設 false、變數賦值含跨行各一處）
    GOOD_CODE = {
        "Sources/WarningEngine.swift": (
            "@Published var pipEnabled: Bool = false {\n"
            "    didSet { UserDefaults.standard.set("
            "pipEnabled, forKey: \"pipEnabled\") }\n}\n"
            "pipEnabled = d.object(forKey: \"pipEnabled\") "
            "as? Bool ?? false\n"),
        "Sources/CameraSession.swift": (
            "private var multitaskingCameraAccessDesired"
            " = false\n"
            "func setMultitaskingCameraAccess("
            "enabled: Bool) {\n"
            "    guard session."
            "isMultitaskingCameraAccessSupported else {\n"
            "        multitaskingCameraAccessDesired"
            " = false\n"
            "        return\n"
            "    }\n"
            "    session.isMultitaskingCameraAccessEnabled"
            " = enabled\n"
            "    multitaskingCameraAccessDesired = enabled\n"
            "}\n"
            "let wantedMultitasking ="
            " multitaskingCameraAccessDesired\n"
            "session.isMultitaskingCameraAccessEnabled =\n"
            "    wantedMultitasking\n"),
    }

    def test_pip_default_off_contract(self):
        self.assertEqual(
            static_checks.pip_default_errors(self.GOOD_CODE), [])
        we = "Sources/WarningEngine.swift"
        cs = "Sources/CameraSession.swift"
        good_cs = self.GOOD_CODE[cs]
        mutations = [
            # 預設值翻開 / 型別拿掉 / 宣告缺席 / 宣告重複
            {we: self.GOOD_CODE[we].replace(
                "Bool = false", "Bool = true"),
             cs: good_cs},
            {we: self.GOOD_CODE[we].replace(
                "var pipEnabled: Bool = false",
                "var pipEnabled = false"),
             cs: good_cs},
            {cs: good_cs},
            {we: self.GOOD_CODE[we]
             + "var pipEnabled: Bool = false\n",
             cs: good_cs},
            # 載入預設翻開 / 載入缺席
            {we: self.GOOD_CODE[we].replace(
                "?? false", "?? true"),
             cs: good_cs},
            {we: self.GOOD_CODE[we].replace(
                'pipEnabled = d.object(forKey: "pipEnabled") '
                "as? Bool ?? false\n", ""),
             cs: good_cs},
            # 程式碼直接把開關打開（含跨行字面 true）
            {we: self.GOOD_CODE[we] + "pipEnabled = true\n",
             cs: good_cs},
            {we: self.GOOD_CODE[we] + "pipEnabled =\n"
             "    true\n",
             cs: good_cs},
            {we: self.GOOD_CODE[we] + "pipEnabled.toggle()\n",
             cs: good_cs},
            # desired 預設翻開 / 缺席 / 重複 / 字面賦值 true
            # （含跨行）
            {we: self.GOOD_CODE[we],
             cs: good_cs.replace(
                 "multitaskingCameraAccessDesired = false\n",
                 "multitaskingCameraAccessDesired = true\n",
                 1)},
            {we: self.GOOD_CODE[we],
             cs: good_cs.replace(
                 "private var "
                 "multitaskingCameraAccessDesired = false\n",
                 "")},
            {we: self.GOOD_CODE[we],
             cs: good_cs
             + "private var multitaskingCameraAccessDesired"
               " = false\n"},
            {we: self.GOOD_CODE[we],
             cs: good_cs
             + "multitaskingCameraAccessDesired = true\n"},
            {we: self.GOOD_CODE[we],
             cs: good_cs
             + "multitaskingCameraAccessDesired =\n"
               "    true\n"},
            # 多工相機字面 =true：同行/跨行/括號/!false/
            # !變數反轉，全部必須紅
            {we: self.GOOD_CODE[we],
             cs: good_cs.replace("= enabled\n", "= true\n", 1)},
            {we: self.GOOD_CODE[we],
             cs: good_cs.replace(
                 "session.isMultitaskingCameraAccessEnabled"
                 " =\n    wantedMultitasking\n",
                 "session.isMultitaskingCameraAccessEnabled"
                 " =\n    true\n")},
            {we: self.GOOD_CODE[we],
             cs: good_cs + "session."
             "isMultitaskingCameraAccessEnabled = (true)\n"},
            {we: self.GOOD_CODE[we],
             cs: good_cs + "session."
             "isMultitaskingCameraAccessEnabled = !false\n"},
            {we: self.GOOD_CODE[we],
             cs: good_cs + "session."
             "isMultitaskingCameraAccessEnabled = !enabled\n"},
            # 變數賦值全拿掉（只剩字面 false/註解/空檔）：
            # 視訊型 PiP 背景續拍靜默死亡，不假綠
            {we: self.GOOD_CODE[we],
             cs: "private var "
                 "multitaskingCameraAccessDesired = false\n"
                 "session.isMultitaskingCameraAccessEnabled"
                 " = false\n"},
            {we: self.GOOD_CODE[we],
             cs: "private var "
                 "multitaskingCameraAccessDesired = false\n"
                 "// session."
                 "isMultitaskingCameraAccessEnabled"
                 " = enabled\n"},
            {we: self.GOOD_CODE[we], cs: ""},
        ]
        for texts in mutations:
            self.assertTrue(
                static_checks.pip_default_errors(texts), texts)
        # 合法寫法不得誤紅：== 比較、字面 =false 並存、
        # desired 帶型別宣告、pipEnabled 宣告跨行
        ok_variants = [
            {we: self.GOOD_CODE[we],
             cs: good_cs
             + "if session.isMultitaskingCameraAccessEnabled"
               " == true {}\n"
             + "session.isMultitaskingCameraAccessEnabled"
               " = false\n"},
            {we: self.GOOD_CODE[we],
             cs: good_cs.replace(
                 "private var multitaskingCameraAccessDesired"
                 " = false",
                 "private var multitaskingCameraAccessDesired"
                 ": Bool = false")},
            {we: self.GOOD_CODE[we].replace(
                "@Published var pipEnabled: Bool = false {",
                "@Published var pipEnabled: Bool =\n"
                "    false {"),
             cs: good_cs},
        ]
        for texts in ok_variants:
            self.assertEqual(
                static_checks.pip_default_errors(texts), [],
                texts)

    def test_multitasking_entitlement_gap(self):
        key = static_checks.MULTITASKING_CAMERA_ENTITLEMENT
        self.assertIn("multitasking-camera-access", key)
        # repo 無 entitlements：無 error，但必須警告自簽
        # profile 是否含該 entitlement 為 unknown 待簽名
        # 確認、缺失只降級 PiP 暫停、CI 未驗證不假綠
        errs, warns = (
            static_checks.multitasking_entitlement_findings(
                {}, "settings: {}\n"))
        self.assertEqual(errs, [])
        self.assertEqual(len(warns), 1)
        self.assertIn(key, warns[0])
        self.assertIn("profile", warns[0])
        self.assertIn("unknown", warns[0])
        self.assertIn("canonicalText", warns[0])
        self.assertIn("degrades to pause", warns[0])
        self.assertNotIn("MUST contain", warns[0])
        self.assertIn("NOT verified", warns[0])
        # 有 entitlements 且 key=true：乾淨
        good = ("<plist><dict><key>" + key + "</key>"
                "<true/></dict></plist>\n")
        self.assertEqual(
            static_checks.multitasking_entitlement_findings(
                {"App/Pedestrian.entitlements": good},
                'CODE_SIGN_ENTITLEMENTS: '
                '"App/Pedestrian.entitlements"\n'),
            ([], []))
        # 有檔缺 key / key=false：紅
        for bad in ("<plist><dict></dict></plist>\n",
                    "<plist><dict><key>" + key + "</key>"
                    "<false/></dict></plist>\n"):
            errs, _ = (
                static_checks
                .multitasking_entitlement_findings(
                    {"App/Pedestrian.entitlements": bad}, ""))
            self.assertTrue(errs, bad)
        # project.yml 引用不存在的 entitlements：紅（且
        # 無檔警告照樣在）
        errs, warns = (
            static_checks.multitasking_entitlement_findings(
                {}, 'CODE_SIGN_ENTITLEMENTS: '
                    '"App/Missing.entitlements"\n'))
        self.assertTrue(errs)
        self.assertTrue(warns)

    def test_avkit_critical_framework_contract(self):
        yml = (ROOT / ".github/workflows/ios.yml").read_text()
        self.assertEqual(
            static_checks.critical_framework_errors(yml), [])
        # AVKit 移出 critical 清單（allowlist 還在）必須紅
        mutated = yml.replace(
            "for fw in AVFoundation AVKit ARKit CoreLocation CoreML",
            "for fw in AVFoundation ARKit CoreLocation CoreML", 1)
        self.assertNotEqual(mutated, yml)
        self.assertTrue(
            static_checks.critical_framework_errors(mutated))
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))
        # AVKit 移出 allowlist（critical 還在）同樣紅
        mutated = yml.replace(
            "/System/Library/Frameworks/AVKit.framework/*|\\\n",
            "", 1)
        self.assertNotEqual(mutated, yml)
        self.assertTrue(
            static_checks.critical_framework_errors(mutated))


class NeedleBehaviorTests(unittest.TestCase):
    """第27項後半：static needle 盲點行為檢查。

    舊版尾段契約全是 raw 子字串：needle 寫進註解/字串
    就假綠（實作刪掉照樣過），禁止式 needle 進註解又
    誤紅。以下 mutation 證明 needle_errors/pip_landscape
    只認真程式碼；字串內容契約（引號/CJK needle）仍認
    字串、但不認註解。
    """

    NEEDLE = "preferredContentSize = CGSize(width: 640, height: 360)"

    def test_comment_only_needle_fails(self):
        for src in ("// %s\n" % self.NEEDLE,
                    "/* %s */\n" % self.NEEDLE,
                    "/* outer /* %s */ still comment */\n"
                    % self.NEEDLE):
            errs = static_checks.needle_errors(
                [(src, self.NEEDLE, "x")], "t")
            self.assertEqual(len(errs), 1, src)

    def test_string_only_code_needle_fails(self):
        src = 'let s = "%s"\n' % self.NEEDLE
        errs = static_checks.needle_errors(
            [(src, self.NEEDLE, "x")], "t")
        self.assertEqual(len(errs), 1)
        src = 'let s = """\n%s\n"""\n' % self.NEEDLE
        errs = static_checks.needle_errors(
            [(src, self.NEEDLE, "x")], "t")
        self.assertEqual(len(errs), 1)

    def test_real_code_needle_passes(self):
        src = ("// 說明\ncallVC.%s // 640x360\n"
               % self.NEEDLE)
        self.assertEqual(static_checks.needle_errors(
            [(src, self.NEEDLE, "x")], "t"), [])

    def test_string_content_needle_recognized_not_comment(self):
        # UI 文案/鍵名 needle 本身在字串裡：字串算數、
        # 註解不算數（舊版兩者都算）。
        self.assertTrue(static_checks.needle_in_code(
            'label.text = "左牆"\n', '"左牆"'))
        self.assertFalse(static_checks.needle_in_code(
            '// "左牆"\n', '"左牆"'))
        self.assertTrue(static_checks.needle_in_code(
            'let q = "way(r.roads)(around:\\(r),"\n',
            "way(r.roads)(around:\\(r),"))
        self.assertFalse(static_checks.needle_in_code(
            "// way(r.roads)(around:\\(r),\n",
            "way(r.roads)(around:\\(r),"))

    def test_js_regex_and_template_do_not_swallow_code(self):
        # bridge.js 的 /[&<>"']/ 引號與 template ${} 不可
        # 把後續真程式碼吞成字串/註解而誤紅。
        src = ('var re = /[&<>"\']/g;\n'
               'var s = `x ${a} // not comment`;\n'
               'function thinBoxDims(o) { return 1; }\n')
        self.assertTrue(static_checks.needle_in_code(
            src, "function thinBoxDims(o)", js=True))
        self.assertFalse(static_checks.needle_in_code(
            "// function thinBoxDims(o)\n",
            "function thinBoxDims(o)", js=True))
        self.assertFalse(static_checks.needle_in_code(
            'var s = "function thinBoxDims(o)";\n',
            "function thinBoxDims(o)", js=True))

    def test_pip_landscape_mutations(self):
        good = (
            "callVC.preferredContentSize = "
            "CGSize(width: 640, height: 360)\n"
            "bannerLabel.font = "
            ".systemFont(ofSize: 24, weight: .heavy)\n"
            "bannerLabel.numberOfLines = 1\n")
        self.assertEqual(
            static_checks.pip_landscape_errors(good), [])
        # 實作刪掉、只留註解：舊版假綠，現在必紅。
        commented = "".join(
            "// " + line + "\n" for line in good.splitlines())
        self.assertEqual(len(static_checks.pip_landscape_errors(
            commented)), 3)
        # 直式尺寸在註解提及不誤紅、在程式碼必紅。
        self.assertEqual(static_checks.pip_landscape_errors(
            good + "// 不得退回 CGSize(width: 360, "
                   "height: 640)\n"), [])
        errs = static_checks.pip_landscape_errors(
            good + "x = CGSize(width: 360, height: 640)\n")
        self.assertEqual(len(errs), 1)
        self.assertIn("直式", errs[0])


class DeviceFamilyTests(unittest.TestCase):
    """A6 mutation：iPhone only 三處（App/Info.plist 片段、
    project.yml info.properties UIDeviceFamily、TARGETED_
    DEVICE_FAMILY project/target 兩層）任一漂移/缺席必須紅。
    歷史事故：TARGETED 只寫 project 層、兩處 plist 都缺
    UIDeviceFamily，交付 IPA=[1,2]、verify_ipa 斷言 [1] 紅。"""

    PROJECT = (
        "    TARGETED_DEVICE_FAMILY: \"1\"\n"
        "        UIDeviceFamily:\n"
        "          - 1\n"
        "        TARGETED_DEVICE_FAMILY: \"1\"\n")

    def test_real_files_pass(self):
        project = (ROOT / "project.yml").read_text()
        family = plistlib.loads(
            (ROOT / "App" / "Info.plist").read_bytes()
        ).get("UIDeviceFamily")
        self.assertEqual(family, [1])
        self.assertEqual(
            static_checks.device_family_errors(project, family),
            [])

    def test_good_project_passes(self):
        self.assertEqual(static_checks.device_family_errors(
            self.PROJECT, [1]), [])

    def test_plist_drift_fails(self):
        for family in ([1, 2], [2], [], None, ["1"]):
            self.assertTrue(static_checks.device_family_errors(
                self.PROJECT, family), family)

    def test_project_drift_fails(self):
        for project in (
                # info.properties 漂移成 [1,2] / 整段缺席 / 重複
                self.PROJECT.replace(
                    "          - 1\n",
                    "          - 1\n          - 2\n"),
                self.PROJECT.replace(
                    "        UIDeviceFamily:\n"
                    "          - 1\n", ""),
                self.PROJECT + self.PROJECT,
                # TARGETED 只剩 project 層（A6 原始事故形狀）
                self.PROJECT.replace(
                    "        TARGETED_DEVICE_FAMILY: \"1\"\n",
                    "", 1),
                # TARGETED 任一層改 1,2
                self.PROJECT.replace(
                    'TARGETED_DEVICE_FAMILY: "1"',
                    'TARGETED_DEVICE_FAMILY: "1,2"', 1),
                # TARGETED 全缺席
                self.PROJECT.replace(
                    'TARGETED_DEVICE_FAMILY: "1"\n', "")):
            self.assertTrue(static_checks.device_family_errors(
                project, [1]), project)


class WorkflowMutationTests(unittest.TestCase):
    """P1-6：註解掉執行行/只在註解提及，把關必須紅。"""

    @classmethod
    def setUpClass(cls):
        cls.yml = (ROOT / ".github/workflows/ios.yml").read_text()

    def test_real_workflow_passes(self):
        self.assertEqual(
            static_checks.workflow_required_errors(self.yml), [])

    def test_commented_out_static_gate_fails(self):
        mutated = self.yml.replace(
            "          python3 ci/static_checks.py",
            "          # python3 ci/static_checks.py", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_commented_out_canonical_check_fails(self):
        mutated = self.yml.replace(
            "          python3 -c \"import sys; sys.path.insert(0, "
            "'hotupdate'); import hotupdate; "
            "hotupdate.canonical_test_vectors();",
            "          # canonical_test_vectors() removed", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_commented_out_bridge_contract_fails(self):
        # P0-11：bridge 契約測試只剩 py_compile/註解提及，
        # 註解掉 run 行必須紅（py_compile 不算執行把關）
        mutated = self.yml.replace(
            "          python3 ci/test_bridge_contract.py\n",
            "          # python3 ci/test_bridge_contract.py\n", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))
        # echo 印出同樣不算執行
        mutated = self.yml.replace(
            "          python3 ci/test_bridge_contract.py\n",
            '          echo "python3 '
            'ci/test_bridge_contract.py"\n', 1)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_commented_out_verify_dist_repo_fails(self):
        # P0-12：公開 dist repo 比對 run 行註解掉必須紅
        mutated = self.yml.replace(
            "          python3 ci/verify_dist_repo.py dist-repo\n",
            "          # python3 ci/verify_dist_repo.py "
            "dist-repo\n", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_verify_dist_repo_pr_gate_fails(self):
        # verify-dist-repo 拿掉 != pull_request 閘門 = 放進
        # PR gate（PR 時本機 dist 未推公開 repo、必然紅逼人
        # 繞過），必須紅；schedule 觸發拿掉同樣紅
        mutated = self.yml.replace(
            "  verify-dist-repo:\n"
            "    if: github.event_name != 'pull_request'\n",
            "  verify-dist-repo:\n", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))
        mutated = self.yml.replace(
            "  schedule:\n", "  # schedule removed\n", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_paths_filter_on_trigger_fails(self):
        # paths filter 會讓 dist-only push 連 static gate 都跳過
        mutated = self.yml.replace(
            "  push:\n    branches: [main]",
            "  push:\n    branches: [main]\n"
            "    paths: ['Sources/**']", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_removing_shell_changed_gate_fails(self):
        mutated = self.yml.replace(
            "    if: needs.static-checks.outputs.shell_changed "
            "!= 'false' && github.event_name != 'schedule'\n",
            "", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_echoed_gate_command_fails(self):
        # echo 印出把關指令不是執行（P0 繞過寫法）
        mutated = self.yml.replace(
            "          python3 ci/static_checks.py\n",
            '          echo "python3 ci/static_checks.py"\n', 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_printed_gate_command_fails(self):
        mutated = self.yml.replace(
            "          python3 ci/static_checks.py\n",
            "          python3 -c \"print('python3 "
            "ci/static_checks.py')\"\n", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_or_true_gate_command_fails(self):
        mutated = self.yml.replace(
            "          python3 ci/static_checks.py\n",
            "          python3 ci/static_checks.py || true\n", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_if_false_gate_step_fails(self):
        mutated = self.yml.replace(
            "      - name: Static contracts, CI verifier and "
            "hotupdate tests\n",
            "      - name: Static contracts, CI verifier and "
            "hotupdate tests\n        if: false\n", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))

    def test_continue_on_error_gate_step_fails(self):
        mutated = self.yml.replace(
            "      - name: Static contracts, CI verifier and "
            "hotupdate tests\n",
            "      - name: Static contracts, CI verifier and "
            "hotupdate tests\n        continue-on-error: true\n", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))


    def test_commented_out_hotupdate_state_check_fails(self):
        # P0-8：狀態機 harness 編譯行/執行行註解掉、echo
        # 冒充執行、|| true 吞失敗，都必須紅（編譯行 -o 後
        # 的同名產物路徑不算執行）。
        compile_line = (
            '          "$SWIFTC" -O Sources/HotUpdate.swift '
            'ci/webdiagnostics_stub.swift '
            'ci/hotupdate_state_check.swift '
            '-o "$RUNNER_TEMP/hotupdate_state_check"\n')
        exec_line = (
            '          HOME="$RUNNER_TEMP/hotupdate-state-home" '
            '"$RUNNER_TEMP/hotupdate_state_check" '
            'hotupdate-dist WebUI/version.json\n')
        for mutated in (
                self.yml.replace(
                    compile_line,
                    "          # state compile removed\n", 1),
                self.yml.replace(
                    exec_line,
                    "          # state exec removed\n", 1),
                self.yml.replace(
                    exec_line,
                    '          echo "$RUNNER_TEMP/'
                    'hotupdate_state_check" hotupdate-dist\n',
                    1),
                self.yml.replace(
                    exec_line,
                    exec_line.rstrip("\n") + " || true\n", 1)):
            self.assertNotEqual(mutated, self.yml)
            self.assertTrue(
                static_checks.workflow_required_errors(mutated))

    def test_stub_removed_from_either_compile_fails(self):
        # stub 須同時進 canonical 與狀態機兩處 swiftc 編譯：
        # 任一處拿掉（HotUpdate 連結 WebDiagnostics 形狀）
        # 必須紅，不得只剩一處假綠。
        for mutated in (
                self.yml.replace(
                    "ci/webdiagnostics_stub.swift "
                    "ci/canonical_vector_check.swift",
                    "ci/canonical_vector_check.swift", 1),
                self.yml.replace(
                    "ci/webdiagnostics_stub.swift "
                    "ci/hotupdate_state_check.swift",
                    "ci/hotupdate_state_check.swift", 1)):
            self.assertNotEqual(mutated, self.yml)
            self.assertTrue(
                static_checks.workflow_required_errors(mutated))


class HotUpdateStateHarnessTests(unittest.TestCase):
    """P0-8：狀態機 harness/stub 內容被刪空/改壞必須紅。"""

    @classmethod
    def setUpClass(cls):
        cls.harness = (ROOT / "ci/hotupdate_state_check.swift")\
            .read_text()
        cls.stub = (ROOT / "ci/webdiagnostics_stub.swift")\
            .read_text()

    def errors(self, harness=None, stub=None):
        return static_checks.hotupdate_state_harness_errors(
            self.harness if harness is None else harness,
            self.stub if stub is None else stub)

    def test_real_harness_and_stub_pass(self):
        self.assertEqual(self.errors(), [])

    def test_removed_state_machine_cases_fail(self):
        for needle in ("installGate(", "writeState(",
                       "confirmHealthy(",
                       "beginLaunchTrialCheck(",
                       "rollbackActiveState(",
                       "baseDirectoryOverride"):
            mutated = self.harness.replace(needle, "removed(")
            self.assertNotEqual(mutated, self.harness)
            self.assertTrue(self.errors(harness=mutated),
                            needle)

    def test_unisolated_or_hardcoded_harness_fails(self):
        for mutated in (
                self.harness + "\nlet d = UserDefaults.standard\n",
                self.harness.replace(
                    "UserDefaults(suiteName:",
                    "UserDefaults(suite:"),
                self.harness + '\nlet v = "2026.01.01-1"\n',
                self.harness + "\nThread.sleep(forTimeInterval: 1)\n",
                ""):
            self.assertTrue(self.errors(harness=mutated))

    def test_broken_stub_fails(self):
        for mutated in (
                self.stub.replace("@MainActor", ""),
                self.stub.replace("static let shared", "static let x"),
                self.stub.replace("func log(_", "func record(_"),
                "import UIKit\n" + self.stub,
                self.stub.replace(
                    "final class WebDiagnostics",
                    "final class WebDiagnostics: ObservableObject"),
                ""):
            self.assertTrue(self.errors(stub=mutated))


class ShellChangedTests(unittest.TestCase):
    """shell_changed 判定：rename/中文/symlink/.gitignore
    不得漏判跳過 build；不確定一律跑（fail-closed）。"""

    @staticmethod
    def raw(entries):
        out = b""
        for old_mode, new_mode, status, paths in entries:
            out += (f":{old_mode} {new_mode} "
                    f"{'a' * 40} {'b' * 40} {status}\0"
                    ).encode()
            for path in paths:
                out += path.encode() + b"\0"
        return out

    def decide(self, entries):
        parsed = shell_changed.parse_raw_diff(self.raw(entries))
        self.assertIsNotNone(parsed)
        return shell_changed.shell_changed(parsed)

    def test_dist_and_docs_only_skips_build(self):
        self.assertFalse(self.decide([
            ("100644", "100644", "M",
             ["hotupdate-dist/manifest.json"]),
            ("100644", "100644", "M", ["README.md"]),
            ("100644", "100644", "M", ["hotupdate/hotupdate.py"]),
        ]))

    def test_rename_out_of_shell_builds(self):
        # Sources 檔改名到文件區：舊路徑也要判定
        self.assertTrue(self.decide([
            ("100644", "100644", "R100",
             ["Sources/Foo.swift", "docs/Foo.txt"])]))
        self.assertTrue(self.decide([
            ("100644", "100644", "C100",
             ["Sources/Foo.swift", "hotupdate/Foo.txt"])]))
        # 安全區內改名仍可跳過
        self.assertFalse(self.decide([
            ("100644", "100644", "R100",
             ["hotupdate-dist/a.json",
              "hotupdate-dist/b.json"])]))

    def test_non_ascii_shell_path_builds(self):
        self.assertTrue(self.decide([
            ("000000", "100644", "A", ["Sources/中文.swift"])]))
        # quotepath 引號形狀視為不確定，照跑
        self.assertTrue(self.decide([
            ("000000", "100644", "A",
             ['"Sources/\\344\\270\\255.swift"'])]))

    def test_symlink_and_gitignore_build(self):
        self.assertTrue(self.decide([
            ("000000", "120000", "A", ["hotupdate/link"])]))
        self.assertTrue(self.decide([
            ("100644", "120000", "T", ["README.md"])]))
        self.assertTrue(self.decide([
            ("100644", "100644", "M", [".gitignore"])]))
        self.assertTrue(self.decide([
            ("100644", "100644", "M", ["Sources/.gitignore"])]))

    def test_unknown_and_empty_build(self):
        self.assertTrue(self.decide([
            ("100644", "100644", "M", ["newdir/file.txt"])]))
        self.assertTrue(shell_changed.shell_changed([]))
        self.assertTrue(shell_changed.shell_changed(None))
        self.assertIsNone(
            shell_changed.parse_raw_diff(b"garbage\0"))


class ProjectSuppressionTests(unittest.TestCase):
    """warning 抑制/script phase 不得進 project.yml。"""

    GOOD = "    SWIFT_SUPPRESS_WARNINGS: NO\n"

    def test_pinned_no_passes(self):
        self.assertEqual(
            static_checks.project_suppression_errors(self.GOOD),
            [])

    def test_suppress_yes_and_missing_fail(self):
        self.assertTrue(static_checks.project_suppression_errors(
            "    SWIFT_SUPPRESS_WARNINGS: YES\n"))
        self.assertTrue(
            static_checks.project_suppression_errors(""))

    def test_script_phase_and_xcconfig_fail(self):
        for extra in ("    preBuildScripts:\n",
                      "    postBuildScripts:\n",
                      "    configFiles:\n"):
            self.assertTrue(
                static_checks.project_suppression_errors(
                    self.GOOD + extra), extra)

    def test_suppress_flag_fails(self):
        self.assertTrue(static_checks.project_suppression_errors(
            self.GOOD
            + '    OTHER_SWIFT_FLAGS: "-suppress-warnings"\n'))


class SeedShapeTests(unittest.TestCase):
    """P1-5：改名 seed 認得出，hash/長 base64 不誤紅。合成
    token 一律 runtime 生成，不在 repo 留字面值。"""

    def setUp(self):
        import base64
        self.base64 = base64
        self.token = base64.b64encode(bytes(range(32))).decode()
        self.assertEqual(len(self.token), 44)
        self.assertTrue(self.token.endswith("="))

    def test_renamed_seed_in_dist_fails(self):
        with tempfile.TemporaryDirectory() as td:
            dist = Path(td)
            (dist / "backup.b64").write_text(self.token + "\n")
            errs = static_checks.hotupdate_dist_errors(dist)
            self.assertTrue(errs)
            # 錯誤訊息不得印出 token 本身（二次外洩）
            self.assertNotIn(self.token, " ".join(errs))
        with tempfile.TemporaryDirectory() as td:
            dist = Path(td)
            (dist / "notes.txt").write_text(
                f"backup of the thing: {self.token} keep safe")
            self.assertTrue(
                static_checks.hotupdate_dist_errors(dist))

    def test_renamed_seed_in_repo_fails(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "data.txt").write_text(self.token)
            self.assertTrue(static_checks.repo_seed_errors(root))

    @staticmethod
    def der(tag, content):
        if len(content) < 128:
            return bytes([tag, len(content)]) + content
        raw = len(content).to_bytes(2, "big")
        return bytes([tag, 0x82]) + raw + content

    def test_renamed_p12_and_pem_content_fail(self):
        # cert.bin 內的 PKCS#12 DER（改名繞過副檔名掃描）
        oid = bytes.fromhex("06092a864886f70d010701")
        auth_safe = self.der(0x30, oid + self.der(0x04, b"x" * 8))
        p12 = self.der(
            0x30, self.der(0x02, b"\x03") + auth_safe)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "cert.bin").write_bytes(p12)
            self.assertTrue(static_checks.repo_seed_errors(root))
        # notes.txt 內的 PEM 私鑰（字面值拆開避免自掃）
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "notes.txt").write_text("".join(
                ("-----BEGIN RSA ", "PRIVATE KEY-----\nAAAA\n")))
            self.assertTrue(static_checks.repo_seed_errors(root))

    def test_zip_entries_scanned(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            with zipfile.ZipFile(root / "bundle.bin", "w") as zf:
                zf.writestr("inner/notes.txt", self.token)
            self.assertTrue(static_checks.repo_seed_errors(root))
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            with zipfile.ZipFile(root / "bundle.zip", "w") as zf:
                zf.writestr("__pycache__/x.pyc", b"clean")
            self.assertTrue(static_checks.repo_seed_errors(root))
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            with zipfile.ZipFile(root / "clean.zip", "w") as zf:
                zf.writestr("readme.txt", "hello")
            self.assertEqual(
                static_checks.repo_seed_errors(root), [])

    def test_pycache_and_symlink_fail(self):
        # seed 藏在未追蹤 __pycache__：內容掃描照樣紅
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            cache = root / "__pycache__"
            cache.mkdir()
            (cache / "mod.cpython-312.pyc").write_text(self.token)
            self.assertTrue(static_checks.repo_seed_errors(root))
        # __pycache__ 被 force-add 進版控：出現即紅
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            cache = root / "__pycache__"
            cache.mkdir()
            (cache / "mod.cpython-312.pyc").write_bytes(b"clean")
            import subprocess
            subprocess.run(["git", "init", "-q", str(root)],
                           check=True)
            subprocess.run(
                ["git", "-C", str(root), "add", "-f",
                 "__pycache__/mod.cpython-312.pyc"], check=True)
            self.assertTrue(static_checks.repo_seed_errors(root))
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "real.txt").write_text("hello")
            try:
                (root / "link.txt").symlink_to(root / "real.txt")
            except OSError:
                self.skipTest("symlink unsupported")
            self.assertTrue(static_checks.repo_seed_errors(root))

    def test_whitelisted_public_key_passes(self):
        whitelist = frozenset({self.token.encode()})
        self.assertEqual(static_checks.seed_shape_hits(
            self.token.encode(), whitelist), 0)

    def test_hash_and_long_base64_do_not_false_positive(self):
        sha256_hex = "a" * 64
        long_b64 = self.base64.b64encode(b"x" * 300).decode()
        signature_b64 = self.base64.b64encode(
            bytes(range(64))).decode()
        embedded = "A" + self.token  # 更長 token 的內部片段
        for text in (sha256_hex, long_b64, signature_b64, embedded):
            self.assertEqual(
                static_checks.seed_shape_hits(text.encode()), 0,
                text[:50])


class CanonicalShapeTests(unittest.TestCase):
    """P1-6 向量形狀：首包形狀（根三檔+空 parameters {}）與
    尾零參數 0.40 的 canonical bytes。"""

    def _manifest(self, parameters):
        return {
            "version": "2026.12.20-1",
            "minShellVersion": "0.1.0",
            "files": [
                {"path": name, "sha256": "ab" * 32, "size": 3}
                for name in ("bridge.js", "index.html",
                             "style.css")],
            "parameters": parameters,
            "signature": "ignored",
        }

    def test_empty_parameters_first_pack_shape(self):
        canonical = static_checks.canonical_manifest_bytes(
            self._manifest({}))
        self.assertIn(b'"parameters":{}', canonical)

    def test_trailing_zero_parameter(self):
        canonical = static_checks.canonical_manifest_bytes(
            self._manifest({"vehicleNightThreshold": 0.40}))
        self.assertIn(b'"vehicleNightThreshold":0.4', canonical)
        self.assertNotIn(b"0.40", canonical)


class DistLayoutTests(unittest.TestCase):
    """P0-1/P1-4：被服務的根佈局整份驗證（合成簽章 dist）。"""

    def setUp(self):
        import base64
        import hashlib
        self.base64 = base64
        self.hashlib = hashlib
        self.ed = _load_ed25519()
        self.seed = bytes(range(32))
        if not hasattr(self, "_pub_cache"):
            type(self)._pub_cache = self.ed.public_key(self.seed)
        self.pub = self._pub_cache
        self.consts = {
            "public_key": base64.b64encode(self.pub).decode(),
            "minimum_pack": "2026.12.20-1",
            "shell_version": "0.1.0",
            # 收緊後包絡（與 HotUpdate.swift / hotupdate.py 同步）：
            # vehicle 0.45-0.70、person 0.35-0.60、danger
            # 1.5-2.2、caution 2.4-3.8、gap >= 0.8、ratio >= 1.4。
            "parameter_bounds": {
                "vehicleNightThreshold": (0.45, 0.70),
                "personThreshold": (0.35, 0.60),
                "dangerTtcSeconds": (1.5, 2.2),
                "cautionTtcSeconds": (2.4, 3.8),
            },
            "parameter_defaults": {
                "vehicleNightThreshold": 0.55,
                "personThreshold": 0.45,
                "dangerTtcSeconds": 1.8,
                "cautionTtcSeconds": 3.0,
            },
            "min_ttc_gap": 0.8,
            "min_ttc_ratio": 1.4,
            "ui_paths": {"index.html", "style.css", "bridge.js"},
        }
        import datetime
        self.today = datetime.date(2026, 12, 20)

    _sig_cache = {}

    def build_dist(self, base, version="2026.12.20-1",
                   min_shell="0.1.0", parameters=None,
                   sign_seed=None, sign=True):
        trio = {"index.html": b"<html>hi</html>",
                "style.css": b"css{}",
                "bridge.js": b"js();"}
        manifest = {
            "version": version,
            "minShellVersion": min_shell,
            "files": [
                {"path": name,
                 "sha256": self.hashlib.sha256(data).hexdigest(),
                 "size": len(data)}
                for name, data in sorted(trio.items())],
            "parameters": parameters or {},
        }
        if sign:
            canonical = static_checks.canonical_manifest_bytes(
                manifest)
            cache_key = (sign_seed or self.seed, canonical)
            if cache_key not in self._sig_cache:
                self._sig_cache[cache_key] = self.ed.sign(
                    sign_seed or self.seed, canonical)
            signature = self._sig_cache[cache_key]
        else:
            # 內容違規案例：簽章故意無效，斷言改查特定錯誤訊息，
            # 省純 python Ed25519 簽章時間（把關邏輯不靠簽章先行）
            signature = bytes(64)
        manifest["signature"] = self.base64.b64encode(
            signature).decode()
        pack = base / "packs" / version
        pack.mkdir(parents=True)
        for name, data in trio.items():
            (base / name).write_bytes(data)
            (pack / name).write_bytes(data)
        raw = json.dumps(manifest, indent=2).encode()
        (base / "manifest.json").write_bytes(raw)
        (pack / "manifest.json").write_bytes(raw)
        return manifest

    def errors(self, base, bundled="2026.12.19-1"):
        return static_checks.dist_layout_errors(
            base, self.consts, bundled, today=self.today)

    def test_good_first_pack_shape_passes(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(base)  # 空 parameters {}
            self.assertEqual(self.errors(base), [])

    def test_trailing_zero_parameter_pack_passes(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            # 0.50 在收緊包絡（0.45-0.70）內，canonical 尾零
            # 形狀仍須驗過（舊例 0.40 已在界外）。
            self.build_dist(
                base, parameters={"vehicleNightThreshold": 0.50})
            self.assertEqual(self.errors(base), [])

    def test_extra_historical_pack_fails(self):
        # packs 恰一版：與 hotupdate.py verify-dist 同規則。
        # 舊版歷史包留在 dist 內，static gate 曾放行、
        # verify-dist 硬擋（同一棵樹一綠一紅）；現兩邊都紅。
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(base, version="2026.12.20-2")
            old = base / "packs/2026.12.20-1"
            old.mkdir()
            for name in ("index.html", "style.css", "bridge.js",
                         "manifest.json"):
                (old / name).write_bytes(
                    (base / "packs/2026.12.20-2" / name).read_bytes())
            errs = self.errors(base)
            self.assertTrue(any("packs must contain exactly" in e
                                for e in errs), errs)

    def test_readme_dist_version_sync(self):
        f = static_checks.dist_readme_version_errors
        self.assertEqual(
            f("目前 dist `2026.12.20-25`", "2026.12.20-25"), [])
        self.assertTrue(
            f("目前 dist `2026.12.20-6`", "2026.12.20-25"))
        self.assertTrue(f("no marker", "2026.12.20-25"))
        # 多處標記有一處漂移即紅
        self.assertTrue(f(
            "目前 dist `2026.12.20-25` 目前 dist `2026.12.20-6`",
            "2026.12.20-25"))

    def test_stale_root_file_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(base)
            (base / "bridge.js").write_bytes(b"stale();")
            self.assertTrue(self.errors(base))

    def test_missing_root_file_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(base)
            (base / "style.css").unlink()
            self.assertTrue(self.errors(base))

    def test_root_manifest_differs_from_pack_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(base)
            pack_manifest = (base / "packs/2026.12.20-1"
                             / "manifest.json")
            pack_manifest.write_bytes(
                pack_manifest.read_bytes() + b"\n")
            self.assertTrue(self.errors(base))

    def test_wrong_signing_key_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(base, sign_seed=bytes(range(32, 64)))
            self.assertTrue(self.errors(base))

    def test_version_relations_fail(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(base)
            # dist 等於 bundle 標記 = 同步常態（v1.42），
            # 不再判紅；dist 落後標記才紅。
            self.assertEqual(self.errors(
                base, bundled="2026.12.20-1"), [])
            self.assertTrue(self.errors(base,
                                        bundled="2026.12.20-2"))
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            # 低於 minimumPackVersion（重播下限）
            self.build_dist(base, version="2026.12.19-2",
                            sign=False)
            self.assertTrue(any("minimumPackVersion" in e
                                for e in self.errors(base)))

    def test_min_shell_and_parameter_violations_fail(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(base, min_shell="0.2.0", sign=False)
            self.assertTrue(any("minShellVersion" in e
                                for e in self.errors(base)))
        for params in ({"unknownKnob": 1.0},
                       {"vehicleNightThreshold": 0.99},
                       {"dangerTtcSeconds": 2.2,
                        "cautionTtcSeconds": 2.4}):
            with tempfile.TemporaryDirectory() as td:
                base = Path(td)
                self.build_dist(base, parameters=params,
                                sign=False)
                self.assertTrue(
                    any("parameter" in e or "dangerTtc" in e
                        for e in self.errors(base)), params)

    def test_parameter_envelope_boundaries(self):
        # 界內（含恰在上下限）全過：danger/caution 極端值配對
        # 使 gap+ratio 同時成立。
        for params in (
                {"vehicleNightThreshold": 0.45,
                 "personThreshold": 0.60,
                 "dangerTtcSeconds": 1.5,
                 "cautionTtcSeconds": 2.4},
                {"vehicleNightThreshold": 0.70,
                 "personThreshold": 0.35,
                 "dangerTtcSeconds": 2.2,
                 "cautionTtcSeconds": 3.8}):
            with tempfile.TemporaryDirectory() as td:
                base = Path(td)
                self.build_dist(base, parameters=params)
                self.assertEqual(self.errors(base), [], params)
        # 各參數界外（含舊包絡值）必紅且訊息指名該參數。
        for params, name in (
                ({"vehicleNightThreshold": 0.44},
                 "vehicleNightThreshold"),
                ({"vehicleNightThreshold": 0.40},
                 "vehicleNightThreshold"),
                ({"vehicleNightThreshold": 0.71},
                 "vehicleNightThreshold"),
                ({"personThreshold": 0.34}, "personThreshold"),
                ({"personThreshold": 0.61}, "personThreshold"),
                ({"dangerTtcSeconds": 1.49}, "dangerTtcSeconds"),
                ({"dangerTtcSeconds": 2.21,
                  "cautionTtcSeconds": 3.8}, "dangerTtcSeconds"),
                ({"dangerTtcSeconds": 1.5,
                  "cautionTtcSeconds": 2.39}, "cautionTtcSeconds"),
                ({"cautionTtcSeconds": 3.81}, "cautionTtcSeconds")):
            with tempfile.TemporaryDirectory() as td:
                base = Path(td)
                self.build_dist(base, parameters=params,
                                sign=False)
                self.assertTrue(
                    any(name in e and "outside" in e
                        for e in self.errors(base)),
                    (params, self.errors(base)))

    def test_ttc_gap_and_ratio_boundaries(self):
        # gap 邊界（ratio 兩側都夠）：1.7->2.49 gap 0.79 紅、
        # 1.7->2.5 gap 0.80 綠。
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(
                base, sign=False,
                parameters={"dangerTtcSeconds": 1.7,
                            "cautionTtcSeconds": 2.49})
            self.assertTrue(any("TTC gap" in e
                                for e in self.errors(base)))
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(
                base, parameters={"dangerTtcSeconds": 1.7,
                                  "cautionTtcSeconds": 2.5})
            self.assertEqual(self.errors(base), [])
        # ratio 邊界（gap 兩側都夠）：danger 2.1、caution
        # 2.919 = 1.39x 紅、2.94 = 1.4x 綠。
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(
                base, sign=False,
                parameters={"dangerTtcSeconds": 2.1,
                            "cautionTtcSeconds": 2.919})
            errs = self.errors(base)
            self.assertTrue(any("TTC ratio" in e for e in errs),
                            errs)
            self.assertFalse(any("TTC gap" in e for e in errs),
                             errs)
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(
                base, parameters={"dangerTtcSeconds": 2.1,
                                  "cautionTtcSeconds": 2.94})
            self.assertEqual(self.errors(base), [])
        # 缺鍵補預設後違規：只給 danger 2.2，caution 預設
        # 3.0，gap 0.8 過但 ratio 1.36 不過，須以 ratio 紅
        # （不得誤報 gap，也不得放行）。
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(
                base, sign=False,
                parameters={"dangerTtcSeconds": 2.2})
            errs = self.errors(base)
            self.assertTrue(any("TTC ratio" in e for e in errs),
                            errs)
            self.assertFalse(any("TTC gap" in e for e in errs),
                             errs)
        # 只給 caution 2.4 vs 預設 danger 1.8：gap 0.6 紅。
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(
                base, sign=False,
                parameters={"cautionTtcSeconds": 2.4})
            self.assertTrue(any("TTC gap" in e
                                for e in self.errors(base)))
        # consts 缺 ratio 常數：dist 檢查不得靜默跳過該規則。
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(base)
            saved = self.consts.pop("min_ttc_ratio")
            try:
                errs = self.errors(base)
            finally:
                self.consts["min_ttc_ratio"] = saved
            self.assertTrue(any("ratio" in e for e in errs), errs)

    def test_extra_root_file_fails(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.build_dist(base)
            (base / "backup.b64").write_text(
                self.base64.b64encode(bytes(range(32))).decode())
            self.assertTrue(self.errors(base))
            self.assertTrue(
                static_checks.hotupdate_dist_errors(base))


class SyncConstantTests(unittest.TestCase):
    """P1-12：同步常數單邊漂移必須紅（合成文本，不依賴現行值）。"""

    def setUp(self):
        import base64
        self.pub = base64.b64encode(bytes(range(32))).decode()
        self.test_pub_hex = bytes(range(32, 64)).hex()
        self.url = ("https://raw.githubusercontent.com/example/"
                    "repo/main/hotupdate-dist/manifest.json")
        self.swift = f'''
    static let publicKeyBase64 = "{self.pub}"
    static let defaultManifestURLString =
        "{self.url}"
    static let minimumPackVersion = "2026.12.20-1"
    static let allowedExtensions: Set<String> = [
        "zip", "json",
    ]
    static let uiResourcePaths: Set<String> = [
        "index.html", "style.css", "bridge.js",
    ]
    static let parameterBounds: [String: ClosedRange<Double>] = [
        "vehicleNightThreshold": 0.45...0.70,
        "personThreshold": 0.35...0.60,
        "dangerTtcSeconds": 1.5...2.2,
        "cautionTtcSeconds": 2.4...3.8,
        "roadQueryRadiusM": 24...36,
        "roadEnterM": 8...10,
        "roadExitM": 9...11.5,
        "roadHoldS": 0...5,
        "roadQueryMinIntervalS": 8...30,
    ]
    static let minimumRoadExitEnterGapM = 0.5
    static let minimumCautionDangerGapSeconds = 0.8
    static let minimumCautionDangerRatio = 1.4
    static let parameterDefaults: [String: Double] = [
        "vehicleNightThreshold": 0.55,
        "personThreshold": 0.45,
        "dangerTtcSeconds": 1.8,
        "cautionTtcSeconds": 3.0,
        "roadQueryRadiusM": 30,
        "roadEnterM": 9.5,
        "roadExitM": 10.5,
        "roadHoldS": 3,
        "roadQueryMinIntervalS": 12,
    ]
'''
        self.py = f'''
PARAMETER_BOUNDS = {{"vehicleNightThreshold": (0.45, 0.70),
                    "personThreshold": (0.35, 0.60),
                    "dangerTtcSeconds": (1.5, 2.2),
                    "cautionTtcSeconds": (2.4, 3.8),
                    "roadQueryRadiusM": (24, 36),
                    "roadEnterM": (8, 10),
                    "roadExitM": (9, 11.5),
                    "roadHoldS": (0, 5),
                    "roadQueryMinIntervalS": (8, 30)}}
MIN_ROAD_EXIT_ENTER_GAP_M = 0.5
MIN_TTC_GAP_SECONDS = 0.8
MIN_CAUTION_DANGER_RATIO = 1.4
PARAMETER_DEFAULTS = {{"vehicleNightThreshold": 0.55,
                      "personThreshold": 0.45,
                      "dangerTtcSeconds": 1.8,
                      "cautionTtcSeconds": 3.0,
                      "roadQueryRadiusM": 30,
                      "roadEnterM": 9.5,
                      "roadExitM": 10.5,
                      "roadHoldS": 3,
                      "roadQueryMinIntervalS": 12}}
ALLOWED_EXTENSIONS = {{".zip", ".json"}}
UI_RESOURCE_PATHS = {{"index.html", "style.css", "bridge.js"}}
CURRENT_SHELL_VERSION = "0.1.0"
MINIMUM_PACK_VERSION = "2026.12.20-1"
BUNDLED_PACK_VERSION = "2026.12.19-1"
TEST_PUBLIC_KEYS = {{bytes.fromhex("{self.test_pub_hex}")}}
'''
        self.project = '    MARKETING_VERSION: "0.1.0"\n'
        self.readme = f"MARKETING_VERSION 0.1.0 {self.url}"
        self.hu_readme = (f"{self.url} vehicleNightThreshold "
                          "personThreshold dangerTtcSeconds "
                          "cautionTtcSeconds roadQueryRadiusM "
                          "roadEnterM roadExitM roadHoldS "
                          "roadQueryMinIntervalS")
        # RoadAhead.swift 第三副本（Parameters 五預設 +
        # 衍生常數 + HotParameters 接線/公式，形狀同真檔）。
        self.road_ahead = '''
enum RoadAhead {
    enum Parameters {
        static let queryRadiusM = 30.0
        static let displayRoadM = 10.0
        static let queryMoveTriggerM = 15.0
        static let queryMoveTriggerMaxM = 18.0
        static let queryMinIntervalS = 12.0
        static let queryMinIntervalFloorS = 8.0
        static let stationaryMoveTriggerM = 25.0
        static let roadEnterM = 9.5
        static let roadExitM = 10.5
        static let roadHoldS = 3.0
        static let freshnessWindowS = 6.0
        static let cacheValidRadiusM = 20.0
        static let cacheValidEnterRadiusM = 18.0
        static let keepRadiusM = 60.0
    }
    struct HotParameters {
        var queryRadiusM: Double = Parameters.queryRadiusM
        var roadEnterM: Double = Parameters.roadEnterM
        var roadExitM: Double = Parameters.roadExitM
        var roadHoldS: Double = Parameters.roadHoldS
        var queryMinIntervalS: Double =
            Parameters.queryMinIntervalS
        var cacheValidRadiusM: Double {
            queryRadiusM - Parameters.displayRoadM
        }
        var cacheValidEnterRadiusM: Double {
            cacheValidRadiusM - 2
        }
        var queryMoveTriggerM: Double {
            min(Parameters.queryMoveTriggerM,
                cacheValidRadiusM - 5)
        }
        var queryMoveTriggerMaxM: Double {
            cacheValidRadiusM - 2
        }
        var stationaryMoveTriggerM: Double {
            cacheValidRadiusM + 5
        }
        var keepRadiusM: Double { queryRadiusM * 2 }
    }
}
'''

    def run_sync(self, **overrides):
        args = dict(swift_text=self.swift, py_text=self.py,
                    project_text=self.project,
                    readme_text=self.readme,
                    hotupdate_readme_text=self.hu_readme,
                    bundled_version="2026.12.19-1",
                    road_ahead_text=self.road_ahead)
        args.update(overrides)
        errs, _ = static_checks.sync_constant_errors(**args)
        return errs

    def test_consistent_constants_pass(self):
        self.assertEqual(self.run_sync(), [])

    def test_shell_version_drift_fails(self):
        self.assertTrue(self.run_sync(
            py_text=self.py.replace('"0.1.0"', '"0.2.0"')))

    def test_bounds_drift_fails(self):
        self.assertTrue(self.run_sync(
            py_text=self.py.replace("(0.45, 0.70)", "(0.40, 0.70)")))

    def test_ttc_gap_drift_and_absence_fail(self):
        # 值不同、一邊缺、兩邊缺都紅。
        self.assertTrue(any(
            "TTC gap" in e for e in self.run_sync(
                py_text=self.py.replace(
                    "MIN_TTC_GAP_SECONDS = 0.8",
                    "MIN_TTC_GAP_SECONDS = 0.5"))))
        self.assertTrue(any(
            "TTC gap" in e for e in self.run_sync(
                swift_text=self.swift.replace(
                    "    static let minimumCautionDangerGapSeconds"
                    " = 0.8\n", ""))))
        self.assertTrue(any(
            "TTC gap" in e for e in self.run_sync(
                py_text=self.py.replace(
                    "MIN_TTC_GAP_SECONDS = 0.8\n", ""))))
        self.assertTrue(any(
            "TTC gap" in e for e in self.run_sync(
                swift_text=self.swift.replace(
                    "    static let minimumCautionDangerGapSeconds"
                    " = 0.8\n", ""),
                py_text=self.py.replace(
                    "MIN_TTC_GAP_SECONDS = 0.8\n", ""))))

    def test_ttc_ratio_drift_and_absence_fail(self):
        # ratio 規則：一邊有一邊沒有要紅，值不同要紅，兩邊
        # 都沒有也要紅（缺席 = 沒人在擋 2.2/3.0 這種組合）。
        self.assertTrue(any(
            "TTC ratio" in e for e in self.run_sync(
                py_text=self.py.replace(
                    "MIN_CAUTION_DANGER_RATIO = 1.4",
                    "MIN_CAUTION_DANGER_RATIO = 1.3"))))
        self.assertTrue(any(
            "TTC ratio" in e for e in self.run_sync(
                swift_text=self.swift.replace(
                    "    static let minimumCautionDangerRatio"
                    " = 1.4\n", ""))))
        self.assertTrue(any(
            "TTC ratio" in e for e in self.run_sync(
                py_text=self.py.replace(
                    "MIN_CAUTION_DANGER_RATIO = 1.4\n", ""))))
        self.assertTrue(any(
            "TTC ratio" in e for e in self.run_sync(
                swift_text=self.swift.replace(
                    "    static let minimumCautionDangerRatio"
                    " = 1.4\n", ""),
                py_text=self.py.replace(
                    "MIN_CAUTION_DANGER_RATIO = 1.4\n", ""))))

    def test_road_gap_drift_and_absence_fail(self):
        # road gap：單邊改值、刪 Swift、刪 py、雙邊刪都紅
        # （同 TTC gap/ratio 規則，缺常數 = 該端沒在擋
        # road 遲滯帶塌陷，不准靜默綠）。
        self.assertTrue(any(
            "road gap" in e for e in self.run_sync(
                py_text=self.py.replace(
                    "MIN_ROAD_EXIT_ENTER_GAP_M = 0.5",
                    "MIN_ROAD_EXIT_ENTER_GAP_M = 0.2"))))
        self.assertTrue(any(
            "road gap" in e for e in self.run_sync(
                swift_text=self.swift.replace(
                    "    static let minimumRoadExitEnterGapM"
                    " = 0.5\n", ""))))
        self.assertTrue(any(
            "road gap" in e for e in self.run_sync(
                py_text=self.py.replace(
                    "MIN_ROAD_EXIT_ENTER_GAP_M = 0.5\n", ""))))
        self.assertTrue(any(
            "road gap" in e for e in self.run_sync(
                swift_text=self.swift.replace(
                    "    static let minimumRoadExitEnterGapM"
                    " = 0.5\n", ""),
                py_text=self.py.replace(
                    "MIN_ROAD_EXIT_ENTER_GAP_M = 0.5\n", ""))))

    def test_road_ahead_third_copy_drift_fails(self):
        # RoadAhead.Parameters 五預設第三副本任一漂移/缺席/
        # 全文缺席都紅；HotParameters 改字面值繞過接線亦紅。
        for mutated in (
                self.road_ahead.replace(
                    "static let queryRadiusM = 30.0",
                    "static let queryRadiusM = 28.0"),
                self.road_ahead.replace(
                    "static let roadEnterM = 9.5",
                    "static let roadEnterM = 9.0"),
                self.road_ahead.replace(
                    "        static let roadHoldS = 3.0\n", ""),
                self.road_ahead.replace(
                    "var roadExitM: Double = Parameters.roadExitM",
                    "var roadExitM: Double = 10.5"),
                # 註解裡的同值不算證據（真宣告刪掉只留註解）
                self.road_ahead.replace(
                    "        static let queryMinIntervalS"
                    " = 12.0\n",
                    "        // static let queryMinIntervalS"
                    " = 12.0\n")):
            self.assertNotEqual(mutated, self.road_ahead)
            self.assertTrue(self.run_sync(
                road_ahead_text=mutated), mutated)
        self.assertTrue(any(
            "third copy" in e for e in self.run_sync(
                road_ahead_text=None)))

    def test_road_default_band_collapse_fails(self):
        # 兩端預設一起改到帶寬 0.2（bounds 內、第三副本
        # 同步跟上）：只剩預設帶寬檢查能擋，必須紅。
        swift = self.swift.replace(
            '"roadEnterM": 9.5,', '"roadEnterM": 10,').replace(
            '"roadExitM": 10.5,', '"roadExitM": 10.2,')
        py = self.py.replace(
            '"roadEnterM": 9.5,', '"roadEnterM": 10,').replace(
            '"roadExitM": 10.5,', '"roadExitM": 10.2,')
        road = self.road_ahead.replace(
            "static let roadEnterM = 9.5",
            "static let roadEnterM = 10.0").replace(
            "static let roadExitM = 10.5",
            "static let roadExitM = 10.2")
        errs = self.run_sync(swift_text=swift, py_text=py,
                             road_ahead_text=road)
        self.assertTrue(any(
            "default road hysteresis band" in e
            for e in errs), errs)

    def test_road_derived_relations_fail(self):
        # 衍生關係：靜態衍生副本漂移、HotParameters 公式
        # 改寫、bounds 兩端一起改壞覆蓋/新鮮度/防 429 前提
        # 都紅。
        for mutated in (
                self.road_ahead.replace(
                    "static let cacheValidRadiusM = 20.0",
                    "static let cacheValidRadiusM = 19.0"),
                self.road_ahead.replace(
                    "static let keepRadiusM = 60.0",
                    "static let keepRadiusM = 50.0"),
                self.road_ahead.replace(
                    "queryRadiusM - Parameters.displayRoadM",
                    "queryRadiusM"),
                self.road_ahead.replace(
                    "static let displayRoadM = 10.0",
                    "static let displayRoadM = 11.0")):
            self.assertNotEqual(mutated, self.road_ahead)
            self.assertTrue(self.run_sync(
                road_ahead_text=mutated), mutated)
        # 半徑下限兩端一起降到 20：20-10=10 < 14，紅。
        errs = self.run_sync(
            swift_text=self.swift.replace(
                '"roadQueryRadiusM": 24...36',
                '"roadQueryRadiusM": 20...36'),
            py_text=self.py.replace(
                '"roadQueryRadiusM": (24, 36)',
                '"roadQueryRadiusM": (20, 36)'))
        self.assertTrue(any(
            "spatial valid radius" in e for e in errs), errs)
        # hold 上限兩端一起升到 6：不 < freshnessWindowS 6，紅。
        errs = self.run_sync(
            swift_text=self.swift.replace(
                '"roadHoldS": 0...5', '"roadHoldS": 0...6'),
            py_text=self.py.replace(
                '"roadHoldS": (0, 5)', '"roadHoldS": (0, 6)'))
        self.assertTrue(any(
            "freshnessWindowS" in e for e in errs), errs)
        # 查詢間隔下限兩端一起降到 5：< floor 8，紅。
        errs = self.run_sync(
            swift_text=self.swift.replace(
                '"roadQueryMinIntervalS": 8...30',
                '"roadQueryMinIntervalS": 5...30'),
            py_text=self.py.replace(
                '"roadQueryMinIntervalS": (8, 30)',
                '"roadQueryMinIntervalS": (5, 30)'))
        self.assertTrue(any(
            "queryMinIntervalFloorS" in e for e in errs), errs)

    def test_url_drift_fails(self):
        self.assertTrue(self.run_sync(
            readme_text=self.readme.replace("example", "other")))

    def test_minimum_version_drift_fails(self):
        # P0-11：py 下限 != Swift minimumPackVersion 必須紅
        # （任一邊單獨改版都紅）
        self.assertTrue(any(
            "minimum pack version drift" in e
            for e in self.run_sync(
                py_text=self.py.replace(
                    'MINIMUM_PACK_VERSION = "2026.12.20-1"',
                    'MINIMUM_PACK_VERSION = "2026.12.20-2"'))))
        self.assertTrue(any(
            "minimum pack version drift" in e
            for e in self.run_sync(
                swift_text=self.swift.replace(
                    'minimumPackVersion = "2026.12.20-1"',
                    'minimumPackVersion = "2026.12.20-2"'))))

    def test_bundled_version_drift_fails(self):
        # py bundled != WebUI/version.json 必須紅；標記
        # 缺席（bundled_version=None）fail-closed 同樣紅
        self.assertTrue(any(
            "bundled version drift" in e
            for e in self.run_sync(
                bundled_version="2026.12.20-21")))
        self.assertTrue(any(
            "bundled version drift" in e
            for e in self.run_sync(
                py_text=self.py.replace(
                    'BUNDLED_PACK_VERSION = "2026.12.19-1"',
                    'BUNDLED_PACK_VERSION = "2026.12.18-1"'))))
        self.assertTrue(any(
            "unverifiable" in e
            for e in self.run_sync(bundled_version=None)))

    def test_version_constants_runtime_read_shape_passes(self):
        # 常數改執行期讀取（bundled 讀 WebUI/version.json、
        # minimum 解析 Swift 錨點）：值由來源決定，通過
        py = self.py.replace(
            'MINIMUM_PACK_VERSION = "2026.12.20-1"\n'
            'BUNDLED_PACK_VERSION = "2026.12.19-1"\n',
            'MINIMUM_PACK_VERSION = _parse_swift_constant('
            '"minimumPackVersion")\n'
            'BUNDLED_PACK_VERSION = json.loads((REPO_DIR / '
            '"WebUI" / "version.json").read_text())'
            '["version"]\n')
        self.assertEqual(self.run_sync(py_text=py), [])

    def test_version_constants_deleted_without_reader_fails(self):
        # 常數被刪又沒接上讀取（下限/標記檢查被靜默拿掉）
        # 必須紅；註解/保留名單裡的 version.json 不算證據
        py = self.py.replace(
            'MINIMUM_PACK_VERSION = "2026.12.20-1"\n', "")
        self.assertTrue(any(
            "MINIMUM_PACK_VERSION" in e
            for e in self.run_sync(py_text=py)))
        py = self.py.replace(
            'BUNDLED_PACK_VERSION = "2026.12.19-1"\n',
            'RESERVED = {"version.json"}\n')
        self.assertTrue(any(
            "BUNDLED_PACK_VERSION" in e
            for e in self.run_sync(py_text=py)))

    def test_test_public_key_as_shell_key_fails(self):
        import base64
        test_pub_b64 = base64.b64encode(
            bytes(range(32, 64))).decode()
        self.assertTrue(self.run_sync(
            swift_text=self.swift.replace(self.pub, test_pub_b64)))


class DistWebuiSyncTests(unittest.TestCase):
    """dist↔WebUI 同步（阻斷修復A）：舊包 2026.12.20-2
    （900ms/416）落後 WebUI（1200ms/768）曾 CI 全綠。
    三檔 hash 漂移必紅、兩邊一起退回舊契約值亦紅、真實
    repo 現況必須通過（防誤殺）。"""

    TRIO = {
        "index.html": "深度 768×768 輸入".encode("utf-8"),
        "style.css": b"css{}",
        "bridge.js": (b"var STALE_STATE_MS = 1200;\n"
                      b"return live <= 1200;\n"),
    }
    VERSION = "2026.12.20-3"

    def build(self, base, webui_trio=None, dist_trio=None):
        webui = base / "WebUI"
        dist = base / "hotupdate-dist"
        pack = dist / "packs" / self.VERSION
        webui.mkdir(parents=True)
        pack.mkdir(parents=True)
        for name, data in (webui_trio or self.TRIO).items():
            (webui / name).write_bytes(data)
        for name, data in (dist_trio or self.TRIO).items():
            (dist / name).write_bytes(data)
            (pack / name).write_bytes(data)
        (dist / "manifest.json").write_text(
            json.dumps({"version": self.VERSION}))
        return dist, webui

    def test_synced_trio_passes(self):
        with tempfile.TemporaryDirectory() as td:
            dist, webui = self.build(Path(td))
            self.assertEqual(
                static_checks.dist_webui_sync_errors(dist, webui),
                [])

    def test_stale_dist_bridge_900_fails(self):
        # 歷史案例形狀：dist bridge 還在 900、WebUI 已 1200
        stale = dict(self.TRIO)
        stale["bridge.js"] = (b"var STALE_STATE_MS = 900;\n"
                              b"return live <= 900;\n")
        with tempfile.TemporaryDirectory() as td:
            dist, webui = self.build(Path(td), dist_trio=stale)
            errs = static_checks.dist_webui_sync_errors(dist, webui)
            self.assertTrue(any("bridge.js" in e and "sha256" in e
                                for e in errs), errs)
            self.assertTrue(any("1200" in e for e in errs), errs)

    def test_stale_dist_index_416_fails(self):
        stale = dict(self.TRIO)
        stale["index.html"] = "深度 416×416 輸入".encode("utf-8")
        with tempfile.TemporaryDirectory() as td:
            dist, webui = self.build(Path(td), dist_trio=stale)
            errs = static_checks.dist_webui_sync_errors(dist, webui)
            self.assertTrue(any("index.html" in e and "sha256" in e
                                for e in errs), errs)
            self.assertTrue(any("640" in e for e in errs), errs)

    def test_any_trio_drift_fails(self):
        # style.css 無契約字串，純 hash 漂移也要紅
        drifted = dict(self.TRIO)
        drifted["style.css"] = b"css{color:red}"
        with tempfile.TemporaryDirectory() as td:
            dist, webui = self.build(Path(td), dist_trio=drifted)
            errs = static_checks.dist_webui_sync_errors(dist, webui)
            self.assertTrue(any("style.css" in e for e in errs),
                            errs)

    def test_both_sides_regressed_contract_fails(self):
        # 兩邊一起退回 900/416：hash 相等，契約斷言仍須紅
        old = {
            "index.html": "深度 416×416 輸入".encode("utf-8"),
            "style.css": b"css{}",
            "bridge.js": (b"var STALE_STATE_MS = 900;\n"
                          b"return live <= 900;\n"),
        }
        with tempfile.TemporaryDirectory() as td:
            dist, webui = self.build(Path(td), webui_trio=old,
                                     dist_trio=old)
            errs = static_checks.dist_webui_sync_errors(dist, webui)
            self.assertTrue(errs)
            self.assertFalse(any("sha256" in e for e in errs), errs)

    def test_missing_dist_is_an_error(self):
        # 已宣告部署：dist 缺席與 dist_layout_errors 同語意，
        # 直接紅（不再是未發布 warning）
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            self.assertTrue(
                static_checks.dist_webui_sync_errors(
                    base / "hotupdate-dist", base / "WebUI"))
            self.assertTrue(static_checks.dist_layout_errors(
                base / "hotupdate-dist", {}))

    def test_real_repo_dist_matches_webui(self):
        # 現行 dist（版號以 manifest 為準）必須與現行 WebUI 同步；
        # 日後改 WebUI 未重打包，這條與 static_checks 一起紅
        self.assertEqual(
            static_checks.dist_webui_sync_errors(
                ROOT / "hotupdate-dist", ROOT / "WebUI"), [])


class VerifyDistRepoTests(unittest.TestCase):
    """P0-12：公開 dist repo 定位 + 逐 byte 比對（合成樹，
    不跑 verify-dist 子程序——簽章驗證由 DistLayoutTests 與
    hotupdate 測試覆蓋）。"""

    def build(self, base, files):
        for rel, data in files.items():
            path = base / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        return base

    TRIO = {"manifest.json": b"{}",
            "index.html": b"<html/>",
            "packs/2026.12.20-1/manifest.json": b"{}"}

    def test_resolve_repo_root_and_dist_dir(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            self.build(repo / "hotupdate-dist", self.TRIO)
            (repo / "README.md").write_text("dist")
            served, err = verify_dist_repo.resolve_served_dist(
                repo)
            self.assertIsNone(err)
            self.assertEqual(served, repo / "hotupdate-dist")
            served, err = verify_dist_repo.resolve_served_dist(
                repo / "hotupdate-dist")
            self.assertIsNone(err)
            self.assertEqual(served, repo / "hotupdate-dist")

    def test_resolve_ambiguous_and_wrong_path_fail(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            self.build(repo / "hotupdate-dist", self.TRIO)
            (repo / "manifest.json").write_text("{}")
            served, err = verify_dist_repo.resolve_served_dist(
                repo)
            self.assertIsNone(served)
            self.assertTrue(err)
        with tempfile.TemporaryDirectory() as td:
            served, err = verify_dist_repo.resolve_served_dist(
                Path(td) / "nope")
            self.assertIsNone(served)
            self.assertTrue(err)
            served, err = verify_dist_repo.resolve_served_dist(
                Path(td))
            self.assertIsNone(served)
            self.assertTrue(err)

    def test_identical_trees_pass(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            served = self.build(base / "served", self.TRIO)
            local = self.build(base / "local", self.TRIO)
            self.assertEqual(
                verify_dist_repo.compare_trees(served, local),
                [])

    def test_version_drift_names_both_versions(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            served = self.build(base / "served", {
                "manifest.json":
                    b'{"version": "2026.12.20-23"}'})
            local = self.build(base / "local", {
                "manifest.json":
                    b'{"version": "2026.12.20-25"}'})
            errs = verify_dist_repo.version_drift_errors(
                served, local)
            self.assertTrue(any("2026.12.20-23" in e
                                and "2026.12.20-25" in e
                                for e in errs), errs)
            self.assertEqual(
                verify_dist_repo.version_drift_errors(
                    local, local), [])

    def test_byte_diff_missing_extra_fail(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            served = self.build(base / "served", self.TRIO)
            local = self.build(base / "local", self.TRIO)
            (served / "index.html").write_bytes(b"<html>old")
            errs = verify_dist_repo.compare_trees(served, local)
            self.assertTrue(any("index.html" in e
                                and "byte" in e for e in errs),
                            errs)
            (served / "index.html").write_bytes(b"<html/>")
            (served / "packs/2026.12.20-1/manifest.json") \
                .unlink()
            errs = verify_dist_repo.compare_trees(served, local)
            self.assertTrue(any("missing" in e for e in errs),
                            errs)
            (served / "stale.txt").write_text("old")
            errs = verify_dist_repo.compare_trees(served, local)
            self.assertTrue(any("extra" in e for e in errs),
                            errs)

    def test_symlink_and_absent_local_fail(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            served = self.build(base / "served", self.TRIO)
            local = self.build(base / "local", self.TRIO)
            try:
                (served / "link.html").symlink_to(
                    served / "index.html")
            except OSError:
                self.skipTest("symlink unsupported")
            self.assertTrue(
                verify_dist_repo.compare_trees(served, local))
            self.assertTrue(verify_dist_repo.compare_trees(
                served, base / "absent-local"))

    def test_run_verify_dist_is_post_publish(self):
        # 已服務 dist 稽核必須走 --post-publish（等於發布
        # 紀錄），不是 candidate 的嚴格大於關係。
        captured = {}

        class Proc:
            returncode = 0
            stdout = ""
            stderr = ""

        def fake_run(argv, **_kwargs):
            captured["argv"] = argv
            return Proc()

        orig = verify_dist_repo.subprocess.run
        verify_dist_repo.subprocess.run = fake_run
        try:
            self.assertEqual(
                verify_dist_repo.run_verify_dist(Path("/tmp/dist")),
                [])
        finally:
            verify_dist_repo.subprocess.run = orig
        self.assertIn("--post-publish", captured["argv"])


class ReleaseRecordTests(unittest.TestCase):
    """發布紀錄同步：缺席放行、落後放行、相等雜湊符放行；
    超前/相等雜湊不符/格式壞必紅。"""

    def build(self, base, record_text):
        dist = base / "hotupdate-dist"
        dist.mkdir(parents=True)
        manifest = b'{"version": "2026.12.21-58"}'
        (dist / "manifest.json").write_bytes(manifest)
        record = base / "last-published.json"
        if record_text is not None:
            record.write_text(record_text)
        return record, dist, hashlib.sha256(manifest).hexdigest()

    def errors(self, record_text):
        with tempfile.TemporaryDirectory() as td:
            record, dist, digest = self.build(
                Path(td), record_text)
            if record_text == "EQUAL_OK":
                record.write_text(json.dumps(
                    {"version": "2026.12.21-58",
                     "manifestSha256": digest}))
            return static_checks.release_record_errors(
                record, dist, "2026.12.21-58")

    def test_absent_record_fails_and_lagging_passes(self):
        self.assertTrue(self.errors(None))
        self.assertEqual(self.errors(json.dumps(
            {"version": "2026.12.21-57",
             "manifestSha256": "0" * 64})), [])

    def test_equal_record_hash_must_match(self):
        self.assertEqual(self.errors("EQUAL_OK"), [])
        self.assertTrue(self.errors(json.dumps(
            {"version": "2026.12.21-58",
             "manifestSha256": "0" * 64})))

    def test_ahead_and_malformed_record_fail(self):
        self.assertTrue(self.errors(json.dumps(
            {"version": "2026.12.21-59",
             "manifestSha256": "0" * 64})))
        self.assertTrue(self.errors('{"version": "2026.12.21-58"}'))
        self.assertTrue(self.errors("not json"))



class DiscoveryGateTests(unittest.TestCase):
    """A 寄生 discovery：刪檔/空集合/平台/遞迴旗標。"""

    def test_full_manifest_runs_sorted_on_linux(self):
        run, errs = static_checks.discovery_plan(
            list(reversed(static_checks.TEST_MANIFEST)),
            "Linux", "",
            hotupdate_names=list(reversed(
                static_checks.HOTUPDATE_TEST_MANIFEST)))
        self.assertEqual(errs, [])
        self.assertEqual(
            run,
            [("ci", n) for n in
             sorted(static_checks.TEST_MANIFEST)]
            + [("hotupdate", n) for n in sorted(
                static_checks.HOTUPDATE_TEST_MANIFEST)])
        self.assertGreaterEqual(
            len(run), static_checks.MIN_TOTAL_TESTS)

    def test_deleted_test_file_fails(self):
        names = [n for n in static_checks.TEST_MANIFEST
                 if n != "test_shared_location.py"]
        _run, errs = static_checks.discovery_plan(
            names, "Linux", "")
        self.assertTrue(errs)

    def test_empty_and_unlisted_fail(self):
        self.assertTrue(static_checks.discovery_plan(
            [], "Linux", "")[1])
        names = static_checks.TEST_MANIFEST + ["test_new.py"]
        self.assertTrue(static_checks.discovery_plan(
            names, "Linux", "")[1])

    def test_darwin_skips_and_child_flag_prevents_recursion(
            self):
        # 平台寫死程式：Darwin 跳過避免雙跑；遞迴旗標只
        # 防子程序再 discovery，不是 env 繞過開關（Linux
        # 無旗標必跑，上一案已證）。
        self.assertEqual(static_checks.discovery_plan(
            static_checks.TEST_MANIFEST, "Darwin", ""),
            ([], []))
        self.assertEqual(static_checks.discovery_plan(
            static_checks.TEST_MANIFEST, "Linux", "1"),
            ([], []))

    def test_manifest_matches_disk(self):
        names = sorted(
            p.name for p in (ROOT / "ci").glob("test_*.py"))
        self.assertEqual(
            names, sorted(static_checks.TEST_MANIFEST))
        hot = sorted(p.name for p in
                     (ROOT / "hotupdate").glob("test_*.py"))
        self.assertEqual(
            hot, sorted(static_checks.HOTUPDATE_TEST_MANIFEST))

    def test_hotupdate_deleted_and_unlisted_fail(self):
        _run, errs = static_checks.discovery_plan(
            static_checks.TEST_MANIFEST, "Linux", "",
            hotupdate_names=["test_hotupdate.py"])
        self.assertTrue(errs)
        _run, errs = static_checks.discovery_plan(
            static_checks.TEST_MANIFEST, "Linux", "",
            hotupdate_names=(
                static_checks.HOTUPDATE_TEST_MANIFEST
                + ["test_extra.py"]))
        self.assertTrue(errs)
        self.assertGreater(
            static_checks.DISCOVERY_TIMEOUT_SECONDS, 0)



class WorkflowAnchorTests(unittest.TestCase):
    """Q8：numpy/node 錨點順序與繞過形狀 mutation。"""

    @classmethod
    def setUpClass(cls):
        cls.yml = (ROOT / ".github/workflows/ios.yml") \
            .read_text()
        cls.req = (ROOT / "ci/requirements-coreml.txt") \
            .read_text()

    def errors(self, yml):
        return static_checks.workflow_anchor_errors(
            yml, self.req)

    def test_real_workflow_anchors_pass(self):
        self.assertEqual(self.errors(self.yml), [])

    def test_numpy_after_static_fails(self):
        # 把 numpy 安裝行搬到 static_checks 之後（舊 P0 形狀）
        line = next(
            ln for ln in self.yml.splitlines()
            if "pip install" in ln and "numpy==" in ln)
        mutated = self.yml.replace(line + "\n", "", 1)
        mutated = mutated.replace(
            "          python3 ci/static_checks.py\n",
            "          python3 ci/static_checks.py\n"
            + line + "\n", 1)
        self.assertTrue(self.errors(mutated))

    def test_setup_node_removed_or_floating_fails(self):
        mutated = self.yml.replace(
            "actions/setup-node@", "actions/setup-node-x@", 1)
        self.assertTrue(self.errors(mutated))
        mutated = self.yml.replace(
            'node-version: "22.14.0"', 'node-version: "22"', 1)
        self.assertTrue(self.errors(mutated))

    def test_require_node_indirection_fails(self):
        for mutated in (
                self.yml.replace(
                    'REQUIRE_NODE: "1"',
                    "REQUIRE_NODE: ${{ vars.REQUIRE_NODE }}", 1),
                self.yml.replace(
                    '  REQUIRE_NODE: "1"\n', "", 1)):
            self.assertTrue(self.errors(mutated))

    def test_numpy_env_indirection_and_or_true_fail(self):
        for mutated in (
                self.yml.replace(
                    '"numpy==2.3.5"', '"numpy==$NUMPY_VERSION"', 1),
                self.yml.replace(
                    '"numpy==2.3.5"\n',
                    '"numpy==2.3.5" || true\n', 1),
                self.yml.replace(
                    '"numpy==2.3.5"', '"numpy==1.26.4"', 1)):
            self.assertTrue(self.errors(mutated))

    def test_heredoc_gate_fails(self):
        mutated = self.yml.replace(
            "          python3 ci/static_checks.py\n",
            "          python3 <<'PY'\n"
            "          import subprocess\n"
            "          PY\n"
            "          python3 ci/static_checks.py\n", 1)
        self.assertTrue(self.errors(mutated))


class VerifyFalseGreenTests(unittest.TestCase):
    """Q8：verify_models IO 語意 + verify_ipa 廉價子集。"""

    def test_io_errors_fatal_matrix(self):
        missing = ["coremltools not installed; not verified"]
        bad = ["Models/X: output shape mismatch"]
        self.assertFalse(
            verify_models.io_errors_are_fatal(set(), missing))
        self.assertTrue(verify_models.io_errors_are_fatal(
            {"--skip-hash"}, missing))
        self.assertTrue(
            verify_models.io_errors_are_fatal(set(), bad))
        self.assertTrue(verify_models.io_errors_are_fatal(
            {"--require-io"}, missing))
        self.assertFalse(
            verify_models.io_errors_are_fatal(set(), []))

    def test_mlmodelc_extra_file_fails(self):
        prefix = "Payload/Pedestrian.app/"
        names = [prefix + "YOLO26n.mlmodelc/model.mil",
                 prefix + "YOLO26n.mlmodelc/weights/weight.bin",
                 prefix + "YOLO26n.mlmodelc/evil.sh"]
        errs = verify_ipa.mlmodelc_extra_errors(names, prefix)
        self.assertEqual(len(errs), 1)
        self.assertIn("evil.sh", errs[0])
        self.assertEqual(verify_ipa.mlmodelc_extra_errors(
            names[:2], prefix), [])

    def test_dist_minshell_guard(self):
        bridge = "openNativeControl"
        self.assertTrue(static_checks.dist_minshell_errors(
            {"version": "2026.12.21-48",
             "minShellVersion": "0.1.3"},
            "2026.12.21-47", "0.1.4", bridge))
        self.assertEqual(static_checks.dist_minshell_errors(
            {"version": "2026.12.21-48",
             "minShellVersion": "0.1.4"},
            "2026.12.21-47", "0.1.4", bridge), [])
        # 等於標記（v1.42 同步常態）不觸發
        self.assertEqual(static_checks.dist_minshell_errors(
            {"version": "2026.12.21-47",
             "minShellVersion": "0.1.3"},
            "2026.12.21-47", "0.1.4", bridge), [])

    def test_marker_dist_sync(self):
        # 同步相等通過；標記落後/超前/缺失皆紅（v1.42）
        self.assertEqual(
            static_checks.marker_dist_sync_errors(
                "2026.12.21-48", "2026.12.21-48"), [])
        self.assertTrue(
            static_checks.marker_dist_sync_errors(
                "2026.12.21-47", "2026.12.21-48"))
        # 參數包必須 > 標記：帶 parameters 時落後一版通過
        self.assertEqual(
            static_checks.marker_dist_sync_errors(
                "2026.12.21-47", "2026.12.21-48",
                dist_has_parameters=True), [])
        self.assertTrue(
            static_checks.marker_dist_sync_errors(
                "2026.12.21-49", "2026.12.21-48"))
        self.assertTrue(
            static_checks.marker_dist_sync_errors(
                None, "2026.12.21-48"))
        self.assertTrue(
            static_checks.marker_dist_sync_errors(
                "2026.12.21-48", None))


class WorkflowBypassShapeTests(unittest.TestCase):
    """B targeted：! / & / trigger / shell_changed 映射。"""

    @classmethod
    def setUpClass(cls):
        cls.yml = (ROOT / ".github/workflows/ios.yml") \
            .read_text()

    def test_bang_and_background_gate_fail(self):
        for mutated in (
                self.yml.replace(
                    "          python3 ci/static_checks.py\n",
                    "          ! python3 ci/static_checks.py\n",
                    1),
                self.yml.replace(
                    "          python3 ci/static_checks.py\n",
                    "          python3 ci/static_checks.py &\n",
                    1)):
            self.assertNotEqual(mutated, self.yml)
            self.assertTrue(
                static_checks.workflow_required_errors(mutated))
        self.assertFalse(static_checks.line_executes_needle(
            "! python3 ci/static_checks.py",
            "python3 ci/static_checks.py"))
        self.assertFalse(static_checks.line_executes_needle(
            "python3 ci/static_checks.py &",
            "python3 ci/static_checks.py"))
        # 2>&1 不誤傷
        self.assertTrue(static_checks.line_executes_needle(
            "python3 ci/static_checks.py 2>&1",
            "python3 ci/static_checks.py"))

    def test_trigger_shape_mutations_fail(self):
        for mutated in (
                self.yml.replace(
                    "  push:\n    branches: [main]",
                    "  push:\n    branches: [dev]", 1),
                self.yml.replace(
                    "  pull_request:\n    branches: [main]",
                    "  pull_request:\n"
                    "    branches-ignore: [main]", 1)):
            self.assertNotEqual(mutated, self.yml)
            self.assertTrue(
                static_checks.workflow_required_errors(mutated))

    def test_shell_changed_mapping_mutation_fails(self):
        mutated = self.yml.replace(
            "      shell_changed: ${{ steps.changes.outputs."
            "shell_changed }}",
            "      shell_changed: 'false'", 1)
        self.assertNotEqual(mutated, self.yml)
        self.assertTrue(
            static_checks.workflow_required_errors(mutated))


class RawStringNeedleTests(unittest.TestCase):
    """Swift raw string 內的 needle 不算實作。"""

    def test_raw_string_fakes_fail(self):
        for text in ('let x = #"needleCode()"#',
                     'let x = ##"a "# needleCode()"##',
                     'let x = #"""\nneedleCode()\n"""#'):
            self.assertFalse(static_checks.needle_in_code(
                text, "needleCode()"), text)

    def test_raw_interpolation_and_available_pass(self):
        self.assertTrue(static_checks.needle_in_code(
            r'let x = #"a \#(needleCode()) b"#',
            "needleCode()"))
        self.assertTrue(static_checks.needle_in_code(
            "#available(iOS 18, *)\nneedleCode()",
            "needleCode()"))


class MirrorConstantTests(unittest.TestCase):
    """鏡像安全常數：改值/改名/刪常數必紅。"""

    @classmethod
    def setUpClass(cls):
        cls.texts = {rel: (ROOT / rel).read_text()
                     for rel in (
                         "Sources/RoadAhead.swift",
                         "Sources/HotUpdate.swift",
                         "Sources/DepthEstimator.swift")}

    def test_real_sources_pass(self):
        self.assertEqual(
            static_checks.mirror_constant_errors(self.texts),
            [])

    def test_changed_value_fails(self):
        texts = dict(self.texts)
        texts["Sources/RoadAhead.swift"] = texts[
            "Sources/RoadAhead.swift"].replace(
                "static let roadExitM = 10.5",
                "static let roadExitM = 11.5", 1)
        self.assertTrue(
            static_checks.mirror_constant_errors(texts))

    def test_renamed_or_deleted_fails(self):
        for old, new in (
                ("static let roadEnterM = 9.5",
                 "static let roadEnterMeters = 9.5"),
                ('"warningTriggerFrames": 3',
                 '"warningTriggerFrames": 4')):
            texts = dict(self.texts)
            for rel in texts:
                if old in texts[rel]:
                    texts[rel] = texts[rel].replace(old, new, 1)
                    break
            else:
                self.fail(f"anchor {old!r} not found")
            self.assertTrue(
                static_checks.mirror_constant_errors(texts),
                old)


class DisclosureContractTests(unittest.TestCase):
    """揭露：座標例外在場、無條件不上傳宣稱必紅。"""

    def test_real_index_passes(self):
        index = (ROOT / "WebUI/index.html").read_text()
        self.assertEqual(
            static_checks.disclosure_errors(index), [])

    def test_unconditional_claim_and_missing_exception_fail(
            self):
        index = (ROOT / "WebUI/index.html").read_text()
        self.assertTrue(static_checks.disclosure_errors(
            index + "<p>座標永不上傳</p>"))
        self.assertTrue(static_checks.disclosure_errors(
            index.replace("Overpass", "地圖服務")))


if __name__ == "__main__":
    unittest.main(verbosity=2)
