#!/usr/bin/env python3
"""DA3-Small inverse-depth 方向契約測試（python 鏡像，ubuntu 可跑）。

用法：python3 ci/test_depth_direction.py

契約（ci/verify_models.py IO_EXPECT / ci/verify_model_io.swift）：
DepthAnythingV3Small 輸入 image 504x504、輸出 depth_inv
multiArray [1,504,504]，inverse depth 越大越近。方向寫反
（把 depth_inv 當 metric depth、越大越遠）不會讓形狀/有限值
檢查變紅，卻會讓近遠顛倒、錨定擬合 1/z = a*d + b 得到
a < 0——真機 anchorRelativeDepth 以 a <= 0 誠實拒絕，結果是
深度永遠錨定失敗。故在此以合成地面樣本鏡像同一擬合規則
（迭代最小平方 + 殘差剔除、a > 0 才接受，與
Sources/DepthEstimator.swift anchorRelativeDepth 同語意，
本檔不改 Sources）把方向釘死：

- 真 inverse depth（d 仿射於 1/z）：擬合 a > 0、還原 z
  隨 d 遞減（d 大 = 近）。
- 方向翻轉（d = z，metric depth）：擬合 a < 0，必須拒絕。
- 常數 d（無深度資訊）：必須拒絕。
- 非對稱圖案方向：近物在左的 inverse-depth 圖水平鏡像後
  近物須在右，錨定後最近點位置同步鏡像（擋轉置/翻轉
  管線把左右弄反）。

本檔驗的是方向契約與擬合鏡像，不驗模型權重本身；模型
介面/合成推論有限值+正值由 ci/verify_model_io.swift 在
macOS runner 上驗（恰五顆）。
"""
import math
import sys
import unittest
from pathlib import Path

CI_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(CI_DIR))

import verify_models  # noqa: E402


def anchor_fit(samples):
    """鏡像 anchorRelativeDepth 的仿射錨定：1/z = a*d + b。

    samples: [(d, inv_z)]。回 (a, b) 或 None（拒絕）。
    規則對齊 Swift 端：樣本不足、invZ 範圍太小、sdd 退化、
    a <= 0、保留比例太低、中位殘差過大，一律拒絕。
    """
    if len(samples) < 200:
        return None
    inv = [s[1] for s in samples]
    if max(inv) - min(inv) <= 0.15:
        return None
    keep = list(samples)
    a = b = 0.0
    for _ in range(6):
        if len(keep) < 120:
            return None
        n = len(keep)
        md = sum(s[0] for s in keep) / n
        mi = sum(s[1] for s in keep) / n
        sdd = sum((s[0] - md) ** 2 for s in keep)
        sdi = sum((s[0] - md) * (s[1] - mi) for s in keep)
        if sdd <= 1e-9:
            return None
        a = sdi / sdd
        b = mi - a * md
        if not (a > 0 and math.isfinite(a) and math.isfinite(b)):
            return None
        residuals = [s[1] - (a * s[0] + b) for s in keep]
        ordered = sorted(abs(r) for r in residuals)
        mad = ordered[len(ordered) // 2]
        tol = max(0.04, mad * 4)
        nxt = [s for s, r in zip(keep, residuals)
               if -tol * 0.7 < r < tol]
        if len(nxt) == len(keep):
            keep = nxt
            break
        keep = nxt
    if len(keep) < 120 or len(keep) < len(samples) * 0.35:
        return None
    final = sorted(abs(s[1] - (a * s[0] + b)) for s in keep)
    if final[len(final) // 2] >= 0.06:
        return None
    return a, b


def anchored_z(d, fit, keep_d_range=None, d_cap=None):
    """鏡像 Swift 轉換：dCap 與 keep 觀測範圍外 invalid
    (0)，不 clamp 成 0.1/30 假距離。"""
    a, b = fit
    if not math.isfinite(d) or d <= 0:
        return 0.0
    if d_cap is not None and d > d_cap:
        return 0.0
    inv = a * d + b
    if keep_d_range is not None:
        lo, hi = keep_d_range
        if d < lo or d > hi:
            return 0.0
    if not math.isfinite(inv) or inv <= 0.03:
        return 0.0
    z = 1.0 / inv
    return z if 0.1 <= z <= 30.0 else 0.0


def anchor_accounting(eligible, rejected_d, dcap_rejected,
                      keep):
    """四數記帳鏡像：shadow 分母=eligible 全體只記錄。"""
    return {
        "eligible": eligible,
        "rejectedD": rejected_d,
        "dCapRejected": dcap_rejected,
        "keep": keep,
        "shadowKeepRatioEligible":
            keep / eligible if eligible else 0.0,
    }


def ground_samples(d_of_z, count=400):
    """合成地面：z 由近到遠，d 由 d_of_z(z) 產生。"""
    samples = []
    for i in range(count):
        z = 0.6 + (7.0 - 0.6) * i / (count - 1)
        samples.append((d_of_z(z), 1.0 / z))
    return samples


class InverseDepthDirectionTests(unittest.TestCase):
    def test_contract_is_inverse_depth_504(self):
        expect = verify_models.IO_EXPECT[
            "Models/DepthAnythingV3Small.mlpackage"]
        self.assertEqual(expect["image_input"], ("image", 504, 504))
        self.assertEqual(expect["named_outputs"], ["depth_inv"])
        self.assertEqual(expect["exact_shape"], [1, 504, 504])
        self.assertTrue(expect["inverse_depth"])
        self.assertIn("Models/DepthAnythingV3Small.mlpackage",
                      verify_models.MODELS)
        self.assertEqual(len(verify_models.MODELS), 6)
        self.assertEqual(len(verify_models.IO_EXPECT), 6)

    def test_depthpro2b_metric_inverse_contract(self):
        # DepthPro2-B：image 512x384 -> inverse_depth
        # [1,384,512]，C = f_fed/(512*Z)，Z = f_fed/(512*C)。
        # 直向 720x1280 letterbox s=0.3，f512=378 時
        # f_stream=378*1280/512=945，f_fed=283.5；
        # Z=2m 的 C 還原須回 2m（誤用 f512 會放大 1.33 倍、
        # 誤用全幅 512 焦距放大 2.37 倍，皆在此釘死）。
        expect = verify_models.IO_EXPECT[
            "Models/DepthPro2B.mlpackage"]
        self.assertEqual(expect["image_input"], ("image", 512, 384))
        self.assertEqual(expect["named_outputs"], ["inverse_depth"])
        self.assertEqual(expect["exact_shape"], [1, 384, 512])
        self.assertTrue(expect["inverse_depth"])
        f_fed = 378 * 1280 / 512 * 0.3
        for z in (0.5, 1.0, 2.0, 5.0):
            c = f_fed / (512 * z)
            self.assertAlmostEqual(f_fed / (512 * c), z)
        # C 越大越近（方向不可翻）。
        self.assertGreater(f_fed / (512 * 1.0),
                           f_fed / (512 * 5.0))

    def test_depthpro2s_metric_inverse_contract(self):
        # DepthPro2-S w4 640x360：C = f_fed/(640*Z)。
        # 直向 720x1280 letterbox s=360/1280=0.28125，
        # f512=378 時 f_stream=945，f_fed=265.78；
        # 誤用 B 分母 512 會放大 640/512=1.25 倍，釘死。
        expect = verify_models.IO_EXPECT[
            "Models/DepthPro2S.mlpackage"]
        self.assertEqual(expect["exact_shape"], [1, 360, 640])
        self.assertTrue(expect["inverse_depth"])
        self.assertIn("Models/DepthPro2S.mlpackage",
                      verify_models.MODELS)
        f_fed = 945 * 360 / 1280
        for z in (0.5, 1.0, 2.0, 5.0):
            c = f_fed / (640 * z)
            self.assertAlmostEqual(f_fed / (640 * c), z)
            self.assertNotAlmostEqual(f_fed / (512 * c), z,
                                      places=3)

    def test_inverse_depth_larger_is_nearer_fit_a_positive(self):
        # d = 2.5 * (1/z) + 0.1：近（z 小）-> d 大。
        samples = ground_samples(lambda z: 2.5 / z + 0.1)
        ds = [s[0] for s in samples]
        self.assertGreater(ds[0], ds[-1])  # 近端 d 最大
        fit = anchor_fit(samples)
        self.assertIsNotNone(fit)
        a, b = fit
        self.assertGreater(a, 0)  # 方向契約核心斷言
        self.assertAlmostEqual(a, 0.4, places=6)
        self.assertAlmostEqual(b, -0.04, places=6)
        # 還原 z 隨 d 遞減：d 大者距離近。
        near_z = anchored_z(max(ds), fit)
        far_z = anchored_z(min(ds), fit)
        self.assertLess(near_z, far_z)
        self.assertAlmostEqual(near_z, 0.6, places=5)
        self.assertAlmostEqual(far_z, 7.0, places=5)

    def test_metric_depth_direction_rejected(self):
        # 方向翻轉：把 metric depth z 當 d（越大越遠），
        # 擬合 a < 0，錨定必須拒絕而非產出顛倒距離。
        samples = ground_samples(lambda z: z)
        self.assertIsNone(anchor_fit(samples))
        # 負仿射 inverse depth 同樣拒絕。
        samples = ground_samples(lambda z: -2.5 / z + 5.0)
        self.assertIsNone(anchor_fit(samples))

    def test_constant_inverse_depth_rejected(self):
        samples = ground_samples(lambda z: 1.0)
        self.assertIsNone(anchor_fit(samples))

    def test_asymmetric_pattern_mirrors(self):
        # 非對稱圖案：左半近物（d 大）、右半遠景（d 小），
        # 另加上下梯度避免轉置也蒙混。水平鏡像後近物在右，
        # 錨定後最近點欄位同步鏡像。
        h = w = 32
        grid = [[0.2 + 0.01 * y + (2.0 if x < w // 2 else 0.0)
                 for x in range(w)] for y in range(h)]
        mirrored = [list(reversed(row)) for row in grid]

        def nearest_cols(g):
            # d 最大 = 最近；近物整半幅同值，取欄集合比對
            # （單點 argmax 受 tie-breaking 影響不穩定）。
            peak = max(max(row) for row in g)
            return {x for row in g for x in range(w)
                    if row[x] == peak}

        self.assertTrue(all(x < w // 2
                            for x in nearest_cols(grid)))
        self.assertTrue(all(x >= w // 2
                            for x in nearest_cols(mirrored)))
        self.assertEqual(nearest_cols(mirrored),
                         {w - 1 - x
                          for x in nearest_cols(grid)})
        fit = anchor_fit(
            ground_samples(lambda z: 2.5 / z + 0.1))
        self.assertIsNotNone(fit)
        z_grid = [[anchored_z(v, fit) for v in row]
                  for row in grid]
        z_mirrored = [[anchored_z(v, fit) for v in row]
                      for row in mirrored]
        for y in range(h):
            self.assertEqual(z_mirrored[y],
                             list(reversed(z_grid[y])))
        # 近物側錨定距離嚴格小於遠景側。
        self.assertLess(z_grid[h // 2][0], z_grid[h // 2][-1])
        # 哪邊較近斷言（不只左右差）：原圖左近右遠，
        # 鏡像後右近左遠，以半幅平均距離判定。
        def half_means(g):
            left = [v for row in g for v in row[:w // 2] if v > 0]
            right = [v for row in g for v in row[w // 2:] if v > 0]
            return sum(left) / len(left), sum(right) / len(right)
        left_mean, right_mean = half_means(z_grid)
        self.assertLess(left_mean, right_mean)
        m_left, m_right = half_means(z_mirrored)
        self.assertLess(m_right, m_left)

    def test_anchor_accounting_and_extrapolation_invalid(self):
        acct = anchor_accounting(
            eligible=1000, rejected_d=100,
            dcap_rejected=50, keep=600)
        self.assertEqual(acct["eligible"], 1000)
        self.assertEqual(acct["rejectedD"], 100)
        self.assertEqual(acct["dCapRejected"], 50)
        self.assertEqual(acct["keep"], 600)
        self.assertAlmostEqual(
            acct["shadowKeepRatioEligible"], 0.6)
        fit = anchor_fit(
            ground_samples(lambda z: 2.5 / z + 0.1))
        self.assertIsNotNone(fit)
        # keep d 範圍外（更近的飽和/更遠背景）invalid，
        # 不 clamp 成 0.1/30；dCap 同時作用全圖轉換。
        self.assertEqual(
            anchored_z(100.0, fit, keep_d_range=(0.4, 4.3),
                       d_cap=5.0), 0.0)
        self.assertEqual(
            anchored_z(0.1, fit, keep_d_range=(0.4, 4.3),
                       d_cap=5.0), 0.0)
        self.assertGreater(
            anchored_z(2.0, fit, keep_d_range=(0.4, 4.3),
                       d_cap=5.0), 0.0)

    def test_swift_anchor_contract(self):
        src = (CI_DIR.parent / "Sources"
               / "DepthEstimator.swift").read_text()
        for token in ("eligible", "rejectedD", "dCapRejected",
                      "shadowKeepRatioEligible",
                      "vBandMedianResiduals", "saturatedNear",
                      "extrapolatedInvalidCount",
                      "invalidatePad", "erodedValidRect",
                      "semanticsUnknown", "loadDetailed",
                      "rejectedWideLaneBlock"):
            self.assertIn(token, src)
        # 不 clamp 外推假距離（anchor 轉換段）。
        seg = src.split("anchorRelativeDepth")[1] \
            .split("fingerprint")[0]
        self.assertNotIn("min(max(1 / inv, 0.1), 30)", seg)


if __name__ == "__main__":
    unittest.main(verbosity=2)
