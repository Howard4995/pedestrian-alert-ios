#!/usr/bin/env python3
"""IMU 姿態修正側牆合成測試（Python 鏡像，Linux 可跑）。

鏡像 Sources/IMUAttitude.swift 旋轉/配對公式與
SideWallDetector 判定門檻（RANSAC 以確定性 PCA 平面擬合
近似，門檻同 Parameters）。只鎖幾何/姿態路徑內部一致性；
真機 IMU 符號與深度品質不在此宣稱。

案例（Howard 規格）：
 a. pitch 20°（tilt 70）牆距與平放（tilt 90）差 <= 0.03m
 b. roll 15° 窄帶垂直牆不誤判斜牆（|n.height| <= 0.05）
 c. 左無牆、右有牆，修正後不判左右夾牆
另：配對內插/延遲未修正、landscape 軸向、傾斜>45 不穩。
"""
import math
import unittest

import numpy as np

PHONE_H = 1.10
FOV = 60.0
STREAM_W, STREAM_H = 720.0, 1280.0
FOCAL = 1280.0 / 2 / math.tan(math.radians(FOV) / 2)


def rotate_camera(x, y, z, pitch_deg, roll_deg):
    th, ph = math.radians(pitch_deg), math.radians(roll_deg)
    cT, sT, cP, sP = math.cos(th), math.sin(th), math.cos(ph), math.sin(ph)
    return (cP * x - sP * y,                       # lat
            -cT * sP * x - cT * cP * y - sT * z,   # heightRel
            -sT * sP * x - sT * cP * y + cT * z)   # forward


def gravity_for(pitch_deg, roll_deg):
    """由 pitch/roll 反推裝置 gravity（canonical portrait）。"""
    tilt = math.radians(90 - pitch_deg)
    roll = math.radians(roll_deg)
    # g_c=(gx,-gy,-gz)=(cos tc sinφ, cos tc cosφ, sin tc), tc=pitch
    tc = math.radians(pitch_deg)
    gx = math.cos(tc) * math.sin(roll)
    gy = -math.cos(tc) * math.cos(roll)
    gz = -math.sin(tc)
    assert abs(math.degrees(math.atan2(math.hypot(gx, gy), -gz))
               - math.degrees(tilt)) < 1e-9
    return gx, gy, gz


def pitch_roll_from_gravity(gx, gy, gz, orientation="portrait"):
    if orientation == "landscapeTopRight":
        gx, gy = gy, -gx
    elif orientation == "landscapeTopLeft":
        gx, gy = -gy, gx
    tilt = math.degrees(math.atan2(math.hypot(gx, gy), -gz))
    roll = math.degrees(math.atan2(gx, -gy))
    return 90 - tilt, roll


def pair(samples, pts, max_pairing=0.10, max_bracket=0.15,
         max_tilt=45.0):
    """鏡像 AttitudeCorrection.pair。samples=[(t,gx,gy,gz)]。"""
    if not samples:
        return None
    nearest = min(samples, key=lambda s: abs(s[0] - pts))
    delta = abs(nearest[0] - pts)
    g = nearest[1:4]
    interpolated = False
    lo = [s for s in samples if s[0] <= pts]
    hi = [s for s in samples if s[0] >= pts]
    if lo and hi and hi[0][0] > lo[-1][0] \
            and hi[0][0] - lo[-1][0] <= max_bracket:
        f = (pts - lo[-1][0]) / (hi[0][0] - lo[-1][0])
        g = tuple(lo[-1][i] + (hi[0][i] - lo[-1][i]) * f
                  for i in (1, 2, 3))
        interpolated = True
    pitch, roll = pitch_roll_from_gravity(*g)
    inclination = math.hypot(pitch, roll)
    unstable = inclination > max_tilt
    lagging = not interpolated and delta > max_pairing
    status = "uncorrected" if lagging else (
        "unstable" if unstable else "corrected")
    scale = (0.5 if unstable else 1.0) * (0.6 if lagging else 1.0)
    return pitch, roll, status, delta, interpolated, scale


def render_depth(pitch, roll, walls, noise=0.01, seed=7):
    """逐像素 raycast 世界場景 -> 640x640 深度圖（光軸 z）。
    walls: [(lat, height_max)] 垂直牆；地面 height=0 全幅。"""
    rng = np.random.default_rng(seed)
    depth = np.zeros((640, 640))
    # validRect letterbox 720x1280 -> 640x640: x 140..500
    for py in range(0, 640, 2):
        v = py / 639
        b = (v - 0.5) * STREAM_H / FOCAL
        for px in range(140, 500, 2):
            u = (px - 140) / 360
            a = (u - 0.5) * STREAM_W / FOCAL
            lat_d, up_d, fwd_d = rotate_camera(a, b, 1.0, pitch, roll)
            best = None
            if up_d < -1e-9:
                t = PHONE_H / -up_d
                if fwd_d * t > 0:
                    best = t
            for wall_lat, h_max in walls:
                if abs(lat_d) < 1e-9:
                    continue
                t = wall_lat / lat_d
                if t <= 0:
                    continue
                h = PHONE_H + up_d * t
                f = fwd_d * t
                if 0 <= h <= h_max and 0 <= f <= 8:
                    if best is None or t < best:
                        best = t
            if best is not None and 0.3 <= best <= 8.0:
                depth[py, px] = best + rng.normal(0, noise)
    return depth


def point_cloud(depth, pitch, roll):
    pts = []
    for py in range(0, 640, 4):
        v = py / 639
        b = (v - 0.5) * STREAM_H / FOCAL
        for px in range(140, 500, 4):
            z = depth[py, px]
            if not (0.3 <= z <= 8.0):
                continue
            u = (px - 140) / 360
            a = (u - 0.5) * STREAM_W / FOCAL
            lat, hrel, fwd = rotate_camera(a * z, b * z, z,
                                           pitch, roll)
            pts.append((fwd, lat, PHONE_H + hrel))
    return np.array(pts)


def detect_side(pts, side):
    """鏡像判定門檻：窄帶/濾地板/PCA 平面/內點/延伸/中位數。"""
    if len(pts) == 0:
        return False, None, 0, 0.0, None
    cand = pts[(pts[:, 2] >= -0.35) & (pts[:, 2] <= 0.35)
               & (pts[:, 0] >= 0.2) & (pts[:, 0] <= 6.0)]
    ground = np.zeros(3)
    if len(cand) >= 200:
        A = np.c_[cand[:, 1], cand[:, 0], np.ones(len(cand))]
        sol, *_ = np.linalg.lstsq(A, cand[:, 2], rcond=None)
        inl = cand[np.abs(cand[:, 2] - A @ sol) <= 0.08]
        if len(inl) >= 200:
            A2 = np.c_[inl[:, 1], inl[:, 0], np.ones(len(inl))]
            sol2, *_ = np.linalg.lstsq(A2, inl[:, 2], rcond=None)
            if np.all(np.abs(sol2) <= 0.5):
                ground = sol2
    above = pts[:, 2] - (ground[0] * pts[:, 1]
                         + ground[1] * pts[:, 0] + ground[2])
    band = pts[(np.abs(pts[:, 1]) >= 0.25) & (np.abs(pts[:, 1]) <= 2.0)
               & ((pts[:, 1] < 0) == (side < 0))
               & (pts[:, 0] >= 0.2) & (pts[:, 0] <= 6.0)
               & (above >= 0.15) & (above <= 2.2)]
    if len(band) < 100:
        return False, None, 0, 0.0, None
    # PCA 平面（RANSAC 近似）：迭代收內點兩次
    cur = band
    normal = None
    for _ in range(3):
        c = cur.mean(axis=0)
        _, _, vt = np.linalg.svd(cur - c, full_matrices=False)
        normal = vt[-1]
        dist = np.abs((band - c) @ normal)
        nxt = band[dist <= 0.06]
        if len(nxt) < 100:
            break
        cur = nxt
    inliers = cur
    if normal is None or abs(normal[2]) > 0.34 or abs(normal[0]) > 0.5:
        return False, None, len(inliers), 0.0, normal
    extent = np.percentile(inliers[:, 0], 95) \
        - np.percentile(inliers[:, 0], 5)
    hextent = np.percentile(inliers[:, 2], 95) \
        - np.percentile(inliers[:, 2], 5)
    ratio = len(inliers) / len(band)
    if len(inliers) < 100 or ratio < 0.22 or extent < 0.8 \
            or hextent < 0.25:
        return False, None, len(inliers), extent, normal
    dist_m = float(np.median(np.abs(inliers[:, 1])))
    if not (0.25 <= dist_m <= 2.0):
        return False, None, len(inliers), extent, normal
    return True, dist_m, len(inliers), float(extent), normal


class TestIMUSideWall(unittest.TestCase):
    def test_rotation_known_vectors(self):
        lat, hrel, fwd = rotate_camera(0, 0, 2, 0, 0)
        self.assertAlmostEqual(fwd, 2)
        self.assertAlmostEqual(PHONE_H + hrel, PHONE_H)
        lat, hrel, fwd = rotate_camera(1, 0, 2, 0, 25)
        self.assertAlmostEqual(lat, 0.906, places=3)
        self.assertAlmostEqual(PHONE_H + hrel, 0.677, places=3)

    def test_gravity_roundtrip_and_axis(self):
        for pitch, roll in [(20, 0), (26, 15), (0, -25), (40, 10)]:
            g = gravity_for(pitch, roll)
            p2, r2 = pitch_roll_from_gravity(*g)
            self.assertAlmostEqual(p2, pitch, places=6)
            self.assertAlmostEqual(r2, roll, places=6)
        # landscapeTopRight 直立 g=(1,0,0) -> pitch0 roll0
        self.assertEqual(
            pitch_roll_from_gravity(1, 0, 0, "landscapeTopRight"),
            (0.0, 0.0))
        self.assertEqual(
            pitch_roll_from_gravity(-1, 0, 0, "landscapeTopLeft"),
            (0.0, 0.0))

    def test_pairing(self):
        g0 = gravity_for(20, 0)
        g1 = gravity_for(22, 2)
        samples = [(0.0, *g0), (1 / 30, *g1)]
        r = pair(samples, 1 / 60)
        self.assertTrue(r[4])            # interpolated
        self.assertEqual(r[2], "corrected")
        self.assertAlmostEqual(r[0], 21, delta=0.2)
        r = pair([(0.0, *g0)], 0.5)     # lagging
        self.assertEqual(r[2], "uncorrected")
        self.assertAlmostEqual(r[5], 0.6)
        self.assertIsNone(pair([], 0.0))
        r = pair([(0.0, *gravity_for(40, 25))], 0.0)
        self.assertEqual(r[2], "unstable")   # hypot(40,25)>45
        self.assertAlmostEqual(r[5], 0.5)

    def test_a_pitch20(self):
        walls = [(0.60, 2.6), (-0.90, 2.6)]
        level = point_cloud(render_depth(0, 0, walls), 0, 0)
        pitched = point_cloud(render_depth(20, 0, walls), 20, 0)
        for side, truth in [(1, 0.60), (-1, 0.90)]:
            ok_l, d_l, *_ = detect_side(level, side)
            ok_p, d_p, *_ = detect_side(pitched, side)
            self.assertTrue(ok_l and ok_p, (side, d_l, d_p))
            self.assertLessEqual(abs(d_p - truth), 0.03)
            self.assertLessEqual(abs(d_p - d_l), 0.03)

    def test_b_roll15(self):
        depth = render_depth(20, 15, [(0.60, 2.0)])
        ok, d, n_in, ext, normal = detect_side(
            point_cloud(depth, 20, 15), 1)
        self.assertTrue(ok, (d, n_in, ext))
        self.assertLessEqual(abs(normal[2]), 0.05)
        self.assertLessEqual(abs(d - 0.60), 0.02)
        # 未修正對照：誤判斜牆（法向 height 分量大）或距離偏
        ok_u, d_u, _, _, n_u = detect_side(
            point_cloud(depth, 20, 0), 1)
        self.assertTrue(
            (not ok_u) or abs(n_u[2]) > 0.15 or abs(d_u - 0.60) > 0.05,
            (ok_u, d_u, n_u))
        # 符號翻轉：等效誤差 30 度，應無牆或距離/法向明顯偏
        # （子集擬合可能找到斜子平面通過門檻，但距離必偏）
        ok_f, d_f, _, _, n_f = detect_side(
            point_cloud(depth, 20, -15), 1)
        self.assertTrue(
            (not ok_f) or abs(n_f[2]) > 0.15
            or abs(d_f - 0.60) > 0.05, (ok_f, d_f, n_f))

    def test_c_left_open_right_wall(self):
        for pitch, roll in [(20, 15), (20, -15), (35, 12), (0, 0)]:
            depth = render_depth(pitch, roll, [(0.60, 2.4)])
            pts = point_cloud(depth, pitch, roll)
            ok_l, d_l, *_ = detect_side(pts, -1)
            ok_r, d_r, *_ = detect_side(pts, 1)
            self.assertFalse(ok_l, (pitch, roll, d_l))
            self.assertFalse(ok_l and ok_r)
            self.assertTrue(ok_r, (pitch, roll))
            self.assertLessEqual(abs(d_r - 0.60), 0.06)


if __name__ == "__main__":
    unittest.main(verbosity=2)
