#!/usr/bin/env python3
"""v1.80 P0-4 ring 距離 bin 逐像素比對 + P0 原始碼契約。

bin 演算法鏡像 Sources/MetalRadar.swift ringBins 與
WebUI/bridge.js ringBins（80 個 0.1m bin、保守左右邊界、
內縮 0.5mm、bin 未完全落在 [near, far] 即空）。以原
fragment point-in-polygon 為參照逐像素比對隨機配對列
ring：bin 判 inside 必為 PIP inside（邊界只往更未知
偏，alpha 上限 0.28 語意不變），且誤判未知比例有界。
另斷言 P0-1/2/3 關鍵接線存在、守衛凍結未回加。
"""
import math
import random
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def ring_bins(ring):
    if ring is None:
        return None
    empty = [(1e9, -1e9)] * 80
    if len(ring) < 4 or len(ring) % 2:
        return empty
    rows = len(ring) // 2
    dists, lefts, rights = [], [], []
    for i in range(rows):
        lp, rp = ring[i], ring[len(ring) - 1 - i]
        if (len(lp) != 2 or len(rp) != 2
                or abs(rp[1] - lp[1]) > 0.01
                or not lp[0] < rp[0]
                or (dists and not lp[1] > dists[-1])):
            return empty
        dists.append(lp[1]); lefts.append(lp[0])
        rights.append(rp[0])

    def interp(values, d):
        if d <= dists[0]:
            return values[0]
        if d >= dists[-1]:
            return values[-1]
        lo, hi = 0, rows - 1
        while hi - lo > 1:
            mid = (lo + hi) // 2
            if dists[mid] <= d:
                lo = mid
            else:
                hi = mid
        t = (d - dists[lo]) / (dists[hi] - dists[lo])
        return values[lo] + t * (values[hi] - values[lo])

    bins = []
    for b in range(80):
        d0, d1 = b * 0.1, b * 0.1 + 0.1
        if not (d0 >= dists[0] and d1 <= dists[-1]):
            bins.append((1e9, -1e9))
            continue
        samples = [d0, d1] + [d for d in dists if d0 < d < d1]
        left = max(interp(lefts, d) for d in samples) + 0.0005
        right = min(interp(rights, d) for d in samples) - 0.0005
        bins.append((left, right) if left < right
                    else (1e9, -1e9))
    return bins


def bin_inside(bins, x, d):
    if not (0.0 <= d < 8.0):
        return False
    left, right = bins[int(d * 10.0)]
    return left < x < right


def quantized_bins(bins):
    """鏡像 bridge.js encodeRingBins + shader 解碼：
    [-8,8]m RGBA8、左界進位、右界捨去。"""
    out = []
    for left, right in bins:
        lc = max(0, min(255, math.ceil((left + 8) / 16 * 255)))
        rc = max(0, min(255, math.floor((right + 8) / 16 * 255)))
        out.append((lc / 255 * 16 - 8, rc / 255 * 16 - 8))
    return out


def pip_inside(ring, x, y):
    inside = False
    j = len(ring) - 1
    for i in range(len(ring)):
        xi, yi = ring[i]
        xj, yj = ring[j]
        if ((yi > y) != (yj > y)
                and x < (xj - xi) * (y - yi) / (yj - yi) + xi):
            inside = not inside
        j = i
    return inside


def random_ring(rng):
    near = rng.choice([0.2, 0.4, 0.6, 0.8, 1.0, 1.2])
    far = rng.choice([4.0, 5.6, 6.8, 8.0])
    shift = rng.uniform(-1.2, 1.2)      # roll 側偏
    half0 = rng.uniform(0.3, 0.8)
    slope = rng.uniform(0.15, 0.55)     # hfov 展開
    wobble_l = rng.uniform(0, 6.28)
    wobble_r = rng.uniform(0, 6.28)
    left, right = [], []
    d = near
    while d <= far + 0.001:
        dist = min(round(d, 3), 8.0)
        center = shift * dist / 8.0
        half = half0 + slope * dist
        l = center - half + 0.05 * math.sin(wobble_l + dist)
        r = center + half + 0.05 * math.sin(wobble_r + dist * 1.3)
        if r - l < 0.2:
            r = l + 0.2
        left.append([round(l, 3), dist])
        right.append([round(r, 3), dist])
        d += 0.2
    return left + right[::-1]


class RingBinsPixelTest(unittest.TestCase):
    def test_bin_inside_implies_pip_inside(self):
        rng = random.Random(20261224)
        total_pip = total_bin = false_unknown = 0
        for _ in range(30):
            ring = random_ring(rng)
            bins = ring_bins(ring)
            qbins = quantized_bins(bins)
            d = -0.5
            while d <= 8.5:
                x = -6.0
                while x <= 6.0:
                    pip = pip_inside(ring, x, d)
                    b = bin_inside(bins, x, d)
                    if bin_inside(qbins, x, d):
                        self.assertTrue(
                            pip,
                            f"quantized bin inside but PIP "
                            f"outside x={x:.2f} d={d:.2f}")
                    if b:
                        self.assertTrue(
                            pip,
                            f"bin inside but PIP outside "
                            f"x={x:.2f} d={d:.2f} ring={ring}")
                        total_bin += 1
                    if pip:
                        total_pip += 1
                        if not b:
                            false_unknown += 1
                    x += 0.05
                d += 0.05
        self.assertGreater(total_pip, 0)
        ratio = false_unknown / total_pip
        # 保守邊界代價：誤判未知（alpha 被壓 0.28 的
        # 窄帶）佔真可見面積比例須有界，不得大片誤殺。
        self.assertLess(ratio, 0.10,
                        f"false-unknown ratio {ratio:.3f}")
        print(f"pip_inside={total_pip} bin_inside={total_bin} "
              f"false_unknown={false_unknown} "
              f"ratio={ratio:.4f}")

    def test_malformed_ring_all_unknown(self):
        for ring in ([[0, 0.2]], [[0, 0.2], [1, 0.2],
                                  [1, 0.4], [0, 0.2]]):
            bins = ring_bins(ring)
            self.assertTrue(all(l > r for l, r in bins))
        self.assertIsNone(ring_bins(None))


class P0SourceContractTest(unittest.TestCase):
    def read(self, rel):
        return (ROOT / rel).read_text(encoding="utf-8")

    def test_p0_wiring(self):
        overlay = self.read("Sources/MapOverlay.swift")
        bridge = self.read("Sources/WebBridge.swift")
        metal = self.read("Sources/MetalRadar.swift")
        js = self.read("WebUI/bridge.js")
        # P0-1 Metal 健康停送 JS + pending 免 ack + 補送
        self.assertIn("promotePendingWithoutAck", overlay)
        self.assertIn("promotePendingWithoutAck", bridge)
        self.assertIn("lastMetalHealthy", bridge)
        self.assertIn("mapResendNeeded = true", bridge)
        # P0-2 Data/CGImage 儲存 + 非同步紋理 + seq 競態
        self.assertIn("var jpeg: Data", overlay)
        self.assertIn("var cgImage: CGImage?", overlay)
        self.assertNotIn("var base64: String\n        var anchor",
                         overlay)
        self.assertIn("loader.newTexture(cgImage:", metal)
        self.assertIn("mapLoadingSeq", metal)
        self.assertNotIn("UIImage(data: image.jpeg)", metal)
        # P0-3 丟棄門檻脫鉤 + snapshotter deadline
        self.assertIn("pendingDisp > 9.0", overlay)
        self.assertIn("snapshotDeadline", overlay)
        self.assertIn("deadline: .now() + 9", overlay)
        # P0-4 shader bin O(1)，fragment PIP 迴圈已移除
        self.assertIn("ring[int(d * 10.0)]", metal)
        self.assertIn("texture2D(uRingBins,", js)
        self.assertNotIn("ringCount", metal)
        self.assertNotIn("uRingCount", js)
        # 守衛凍結未回加
        for needle in ("perfTier", "perfFrozen",
                       "noteDisplayMetrics", "mapAlarmUntil"):
            self.assertNotIn(needle, overlay)
            self.assertNotIn(needle, metal)
            self.assertNotIn(needle, bridge)
            self.assertNotIn(needle, js)


if __name__ == "__main__":
    unittest.main(verbosity=2)
