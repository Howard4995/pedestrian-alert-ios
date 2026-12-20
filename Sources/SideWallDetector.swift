import CoreGraphics
import Foundation

/// 左右側牆偵測（深度點雲 RANSAC）。
///
/// 規格（Howard 2026-12-20）：
/// 1. 深度圖反投影成 3D 點雲（相機座標系 X 右/Y 下/Z 光軸，
///    再轉世界座標 forward 前、lat 右正左負、height 離地高）。
///    深度值為光軸 z（與 DepthEstimator 同定義），焦距單一
///    來源在 GroundGeometry，不另算一套。
/// 2. 先濾地板：擬合地面平面，移除離地面 < 0.15m 的點。
/// 3. 左、右各取一條垂直窄帶，兩邊獨立處理，不假設兩牆平行
///    （各自 RANSAC、各自判定、各自平滑；一側有牆不會推論另一側）。
/// 4. 每條窄帶 RANSAC 擬合近似垂直平面（法向量接近水平）。
/// 5. 判定有牆須同時：內點夠多、內點沿前進方向延伸 >= 0.8m、
///    法向量與前進方向夾角在合理範圍（側牆法向應近乎橫向，
///    前牆法向近平行前進方向，須被排除）。
/// 6. 牆距 = 內點橫向距離絕對值的中位數，不用最近點。
/// 7. 內點不足/延伸不夠 → 無牆，不補假牆。無牆 ≠ 該側安全
///    （FOV 盲區/素面/玻璃都可能漏），結果不支撐綠燈與閃避方向。
/// 8. 時間平滑：5 幀中位數（距離）＋多數決（有/無牆），防閃爍。
///
/// IMU 姿態修正（2026-12-20 規格）：點雲先在相機座標系
/// （Geometry.cameraPoint），以 AttitudeCorrection 的
/// pitch/roll 旋轉矩陣轉到重力世界座標（Y 上）再濾地板/
/// 切窄帶/RANSAC；yaw 不修正。不可與 backProject 疊加
/// （backProject 已含同一旋轉，疊加即重複修正）。
/// 先不處理：玻璃/反光磚深度跳動。
/// 距離一律參考值（深度尺度未捲尺校準時偏差可達 46%）。
enum SideWallDetector {

    /// 可調參數集中處（門檻全在此，禁止散落寫死）。
    struct Parameters {
        /// 離地高度門檻：離擬合地面 < 此值視為地板移除。
        var groundClearanceM: Double = 0.15
        /// 地面擬合候選點的離地高上限（先驗高度座標系）。
        var groundCandidateMaxHeightM: Double = 0.35
        /// 地面擬合內點殘差門檻。
        var groundFitInlierM: Double = 0.08
        /// 地面擬合最少候選點，不足退回 z=0 先驗平面。
        var groundFitMinPoints: Int = 200
        /// 窄帶橫向範圍（絕對值）：太靠近走廊中心的是前方障礙
        /// 領地，太遠超出可信深度；左右各取 [min, max]。
        var bandLatMinM: Double = 0.25
        var bandLatMaxM: Double = 2.0
        /// 窄帶點的前進距離範圍。
        var bandForwardMinM: Double = 0.2
        var bandForwardMaxM: Double = 6.0
        /// 點離地高上限（天花板/高處雜點不進牆面擬合）。
        var maxHeightM: Double = 2.2
        /// RANSAC 迭代次數（每側）。
        var ransacIterations: Int = 220
        /// RANSAC 內點容許誤差（點到平面距離）。
        var ransacInlierM: Double = 0.06
        /// 有牆最少內點數（降採樣後點數基準）。
        var minInliers: Int = 100
        /// 有牆最少內點比例（占該側窄帶點數）。
        var minInlierRatio: Double = 0.22
        /// 內點沿前進方向延伸下限（p95-p5，抗離群）。
        var minForwardExtentM: Double = 0.8
        /// 法向量接近水平：|n.height| 上限（sin 20° ≈ 0.34）。
        var maxNormalHeightComponent: Double = 0.34
        /// 法向量與前進方向夾角合理範圍：|n.forward| 上限
        /// （夾角 60°–120°，前牆 ≈0°/180° 被排除）。
        var maxNormalForwardComponent: Double = 0.5
        /// 牆距合理範圍（中位數）。
        var wallDistanceMinM: Double = 0.25
        var wallDistanceMaxM: Double = 2.0
        /// 深度圖降採樣步距（像素）。
        var sampleStep: Int = 4
        /// 深度值合理範圍（光軸 z，公尺）。
        var depthMinM: Double = 0.3
        var depthMaxM: Double = 8.0
        /// 時間平滑窗（幀）。
        var smoothingWindow: Int = 5
        /// 內點高度延伸下限（p95-p5）：單一高度層板邊緣
        /// 不可冒充垂直牆面。
        var minHeightExtentM: Double = 0.25
        // MARK: IMU 姿態修正參數（集中於此，禁止散落寫死）
        /// CoreMotion 更新率（Hz，規格 >= 30）。
        var imuUpdateHz: Double = 30
        /// 傾斜上限（度）：傾斜量 sqrt(pitch²+roll²) 超過
        /// 回報「姿態不穩」並壓低信心。
        var imuMaxTiltDeg: Double = 45
        /// IMU 配對容許誤差（秒）：最近樣本距幀 PTS 超過
        /// 此值退回未修正（未內插）模式並標註。
        var imuMaxPairingSec: Double = 0.10
        /// 時間內插容許的樣本間隔上限（秒）。
        var imuMaxInterpolationBracketSec: Double = 0.15
        /// 姿態不穩信心乘數。
        var imuUnstableConfidenceScale: Double = 0.5
        /// 未修正（IMU 延遲）信心乘數。
        var imuUncorrectedConfidenceScale: Double = 0.6
        /// 相機/IMU 軸向轉換（現行擷取固定 portrait）。
        var captureOrientation: CaptureOrientation = .portrait

        var imuPairingParameters: IMUPairingParameters {
            IMUPairingParameters(
                maxPairingSec: imuMaxPairingSec,
                maxInterpolationBracketSec:
                    imuMaxInterpolationBracketSec,
                maxTiltDeg: imuMaxTiltDeg,
                unstableConfidenceScale:
                    imuUnstableConfidenceScale,
                uncorrectedConfidenceScale:
                    imuUncorrectedConfidenceScale,
                orientation: captureOrientation)
        }
    }

    static let parameters = Parameters()

    /// 反投影後點（相機座標系，公尺）。
    struct Point3 {
        var forward: Double
        var lat: Double
        /// 離地高（先驗地面 z=0；地面擬合後以相對高度判定）。
        var height: Double
    }

    /// 單側結果。distanceM/confidence 只在 hasWall 時有意義；
    /// 無牆時 distanceM = nil、confidence = 0，不補假值。
    struct SideResult: Equatable {
        var hasWall: Bool = false
        var distanceM: Double? = nil
        var confidence: Double = 0
        /// 診斷：內點數/延伸（無牆時為最佳候選值，供 log/測試）。
        var inlierCount: Int = 0
        var forwardExtentM: Double = 0
        /// 診斷：採用平面法向量分量（世界座標；垂直牆
        /// height 分量應近 0、forward 分量近 0）。無牆 nil。
        var normalForwardComponent: Double? = nil
        var normalHeightComponent: Double? = nil
    }

    struct Pair: Equatable {
        var left = SideResult()
        var right = SideResult()
        /// IMU 姿態狀態標註（預設 missing：重置/無資料時
        /// 誠實標未確認，不可預設 corrected）。
        var attitudeStatus: AttitudeStatus = .missing
        /// IMU 配對延遲（毫秒，nil = 無樣本）。
        var imuDelayMs: Int? = nil
    }

    // MARK: - 深度圖 → 點雲

    /// 深度圖反投影（降採樣）：相機座標系原始點 →
    /// AttitudeCorrection pitch/roll 旋轉 → 重力世界座標
    /// （forward 前、lat 右正、height 離地高，Y 上）。
    /// 姿態/幾何須用擷取當下者（DepthCapturePose），與
    /// 未知障礙掃描同原則。correction 為 nil（IMU 缺失）
    /// 或有效傾角出幾何接受域/|roll|>45 → 空點雲（無牆），
    /// 不以假姿態補點。tiltBias 只在此扣一次（pitch_eff =
    /// pitch_raw − bias，與 backProject 的 tilt_eff 等價）。
    static func pointCloud(from map: DepthEstimator.DepthMap,
                           geometry: GroundGeometry,
                           correction: AttitudeCorrection?,
                           params: Parameters = parameters) -> [Point3] {
        guard map.isStructurallySane, let correction else { return [] }
        var eff = correction
        eff.pitchDeg -= geometry.tiltBiasDeg
        guard GroundGeometry.acceptedTiltRangeDeg
                .contains(eff.tiltDeg),
              abs(eff.rollDeg) <= GroundGeometry.maxRollDegForRay
        else { return [] }
        let xLo = max(0, min(map.width,
                             Int(Double(map.validRect.minX)
                                 * Double(map.width))))
        let xHi = max(0, min(map.width,
                             Int(Double(map.validRect.maxX)
                                 * Double(map.width))))
        let yLo = max(0, min(map.height,
                             Int(Double(map.validRect.minY)
                                 * Double(map.height))))
        let yHi = max(0, min(map.height,
                             Int(Double(map.validRect.maxY)
                                 * Double(map.height))))
        guard xLo < xHi, yLo < yHi else { return [] }
        let rotation = eff.prepared()
        let step = max(1, params.sampleStep)
        var points: [Point3] = []
        points.reserveCapacity(((xHi - xLo) / step + 1)
                               * ((yHi - yLo) / step + 1))
        var py = yLo
        while py < yHi {
            var px = xLo
            while px < xHi {
                let z = Double(map.values[py * map.width + px])
                if z.isFinite,
                   z >= params.depthMinM, z <= params.depthMaxM {
                    let cam = map.cameraPoint(px: px, py: py)
                    if cam.u >= 0, cam.u <= 1, cam.v >= 0, cam.v <= 1,
                       let cp = geometry.cameraPoint(
                           u: cam.u, v: cam.v, depthZ: z) {
                        let w = rotation.rotate(
                            x: cp.x, y: cp.y, z: cp.z)
                        let height = geometry.phoneHeightM
                            + w.heightRel
                        if w.forward.isFinite, w.lat.isFinite,
                           height.isFinite {
                            points.append(Point3(
                                forward: w.forward, lat: w.lat,
                                height: height))
                        }
                    }
                }
                px += step
            }
            py += step
        }
        return points
    }

    // MARK: - 地面平面擬合 + 濾地板

    /// 擬合地面平面 height = a·lat + b·forward + c。
    /// 候選 = 先驗離地高在 [-0.35, groundCandidateMaxHeightM]
    /// 的點；最小二乘後以殘差門檻重擬合一次（穩健化）。
    /// 候選不足/退化 → 回先驗平面 (0,0,0)，不假裝擬合成功
    /// 以外的事情（濾地板仍以先驗高度進行）。
    static func fitGroundPlane(points: [Point3],
                               params: Parameters = parameters)
        -> (a: Double, b: Double, c: Double) {
        let candidates = points.filter {
            $0.height >= -0.35
                && $0.height <= params.groundCandidateMaxHeightM
                && $0.forward >= params.bandForwardMinM
                && $0.forward <= params.bandForwardMaxM
        }
        guard candidates.count >= params.groundFitMinPoints,
              let first = leastSquaresPlane(candidates)
        else { return (0, 0, 0) }
        let inliers = candidates.filter {
            abs($0.height - (first.a * $0.lat
                             + first.b * $0.forward + first.c))
                <= params.groundFitInlierM
        }
        guard inliers.count >= params.groundFitMinPoints,
              let refined = leastSquaresPlane(inliers),
              // 坡度離譜（>~26°）視為擬合被牆面/雜點劫持，
              // 退回先驗平面，不拿斜平面濾掉真牆下半部。
              abs(refined.a) <= 0.5, abs(refined.b) <= 0.5,
              abs(refined.c) <= 0.5
        else { return (0, 0, 0) }
        return refined
    }

    private static func leastSquaresPlane(_ points: [Point3])
        -> (a: Double, b: Double, c: Double)? {
        // 正規方程 3x3（lat, forward, 1）→ height。
        var sxx = 0.0, sxy = 0.0, sx = 0.0
        var syy = 0.0, sy = 0.0, s1 = 0.0
        var sxz = 0.0, syz = 0.0, sz = 0.0
        for p in points {
            sxx += p.lat * p.lat; sxy += p.lat * p.forward
            sx += p.lat
            syy += p.forward * p.forward; sy += p.forward
            s1 += 1
            sxz += p.lat * p.height; syz += p.forward * p.height
            sz += p.height
        }
        let m = [[sxx, sxy, sx], [sxy, syy, sy], [sx, sy, s1]]
        let v = [sxz, syz, sz]
        guard let sol = solve3(m, v) else { return nil }
        return (sol[0], sol[1], sol[2])
    }

    private static func solve3(_ mIn: [[Double]], _ vIn: [Double])
        -> [Double]? {
        var m = mIn, v = vIn
        for col in 0..<3 {
            var pivot = col
            for row in col..<3 where abs(m[row][col]) > abs(m[pivot][col]) {
                pivot = row
            }
            guard abs(m[pivot][col]) > 1e-9 else { return nil }
            if pivot != col {
                m.swapAt(pivot, col); v.swapAt(pivot, col)
            }
            for row in 0..<3 where row != col {
                let f = m[row][col] / m[col][col]
                for k in col..<3 { m[row][k] -= f * m[col][k] }
                v[row] -= f * v[col]
            }
        }
        return [v[0] / m[0][0], v[1] / m[1][1], v[2] / m[2][2]]
    }

    // MARK: - 單側 RANSAC

    /// 確定性 LCG（同輸入同輸出，測試可重現；不用系統亂數）。
    private struct RNG {
        var state: UInt64
        mutating func nextInt(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(max(1, bound)))
        }
    }

    private struct Plane {
        var nf: Double  // 法向量 forward 分量
        var nl: Double  // lat 分量
        var nh: Double  // height 分量
        var d: Double   // nf·f + nl·l + nh·h + d = 0
    }

    private static func planeThrough(_ a: Point3, _ b: Point3,
                                     _ c: Point3) -> Plane? {
        let u = (f: b.forward - a.forward, l: b.lat - a.lat,
                 h: b.height - a.height)
        let v = (f: c.forward - a.forward, l: c.lat - a.lat,
                 h: c.height - a.height)
        var nf = u.l * v.h - u.h * v.l
        var nl = u.h * v.f - u.f * v.h
        var nh = u.f * v.l - u.l * v.f
        let len = (nf * nf + nl * nl + nh * nh).squareRoot()
        // 三點近共線/太近 → 法向量不可靠，跳過此取樣。
        guard len > 1e-6 else { return nil }
        nf /= len; nl /= len; nh /= len
        return Plane(nf: nf, nl: nl, nh: nh,
                     d: -(nf * a.forward + nl * a.lat + nh * a.height))
    }

    private static func isSideWallNormal(_ p: Plane,
                                         params: Parameters) -> Bool {
        // 近似垂直平面：法向量接近水平。
        abs(p.nh) <= params.maxNormalHeightComponent
            // 法向量與前進方向夾角 60°–120°（側牆法向橫向）；
            // 前牆法向近平行前進方向，在此被排除。
            && abs(p.nf) <= params.maxNormalForwardComponent
    }

    /// 單側偵測。sideSign: -1 左、+1 右。兩側完全獨立呼叫，
    /// 不共享平面/參數狀態，不假設平行。
    static func detectSide(points: [Point3], sideSign: Double,
                           ground: (a: Double, b: Double, c: Double),
                           params: Parameters = parameters)
        -> SideResult {
        // 窄帶 + 濾地板（離擬合地面 < groundClearanceM 移除）。
        let band = points.filter { p in
            let latAbs = abs(p.lat)
            guard latAbs >= params.bandLatMinM,
                  latAbs <= params.bandLatMaxM,
                  (sideSign < 0) == (p.lat < 0),
                  p.forward >= params.bandForwardMinM,
                  p.forward <= params.bandForwardMaxM
            else { return false }
            let aboveGround = p.height
                - (ground.a * p.lat + ground.b * p.forward + ground.c)
            return aboveGround >= params.groundClearanceM
                && aboveGround <= params.maxHeightM
        }
        guard band.count >= params.minInliers else {
            return SideResult(hasWall: false, distanceM: nil,
                              confidence: 0,
                              inlierCount: 0, forwardExtentM: 0)
        }
        var rng = RNG(state: sideSign < 0
                      ? 0x9E3779B97F4A7C15 : 0xC2B2AE3D27D4EB4F)
        var best: (plane: Plane, inliers: [Point3])? = nil
        for _ in 0..<params.ransacIterations {
            let i = rng.nextInt(band.count)
            let j = rng.nextInt(band.count)
            let k = rng.nextInt(band.count)
            guard i != j, j != k, i != k,
                  let plane = planeThrough(band[i], band[j], band[k]),
                  isSideWallNormal(plane, params: params)
            else { continue }
            var inliers: [Point3] = []
            inliers.reserveCapacity(band.count / 2)
            for p in band {
                let dist = abs(plane.nf * p.forward + plane.nl * p.lat
                               + plane.nh * p.height + plane.d)
                if dist <= params.ransacInlierM { inliers.append(p) }
            }
            if best == nil || inliers.count > best!.inliers.count {
                best = (plane, inliers)
            }
        }
        guard let best else {
            return SideResult(hasWall: false, distanceM: nil,
                              confidence: 0,
                              inlierCount: 0, forwardExtentM: 0)
        }
        // 以最佳內點重擬合平面（PCA 最小特徵向量）再收一次
        // 內點，減少三點取樣噪聲；重擬合後法向仍須合格。
        var plane = best.plane
        var inliers = best.inliers
        if let refit = refitPlane(inliers),
           isSideWallNormal(refit, params: params) {
            let recollected = band.filter {
                abs(refit.nf * $0.forward + refit.nl * $0.lat
                    + refit.nh * $0.height + refit.d)
                    <= params.ransacInlierM
            }
            if recollected.count >= inliers.count / 2 {
                plane = refit
                inliers = recollected
            }
        }
        _ = plane
        let forwards = inliers.map(\.forward).sorted()
        let extent = forwards.isEmpty ? 0
            : percentile(forwards, 0.95) - percentile(forwards, 0.05)
        let heights = inliers.map(\.height).sorted()
        let heightExtent = heights.isEmpty ? 0
            : percentile(heights, 0.95) - percentile(heights, 0.05)
        let ratio = Double(inliers.count) / Double(band.count)
        guard inliers.count >= params.minInliers,
              ratio >= params.minInlierRatio,
              extent >= params.minForwardExtentM,
              heightExtent >= params.minHeightExtentM
        else {
            return SideResult(hasWall: false, distanceM: nil,
                              confidence: 0,
                              inlierCount: inliers.count,
                              forwardExtentM: extent)
        }
        // 牆距 = 內點橫向距離中位數（不用最近點，抗突出物/噪聲）。
        let distance = median(inliers.map { abs($0.lat) })
        guard distance >= params.wallDistanceMinM,
              distance <= params.wallDistanceMaxM
        else {
            return SideResult(hasWall: false, distanceM: nil,
                              confidence: 0,
                              inlierCount: inliers.count,
                              forwardExtentM: extent)
        }
        // 信心：內點比例、延伸、內點數飽和、殘差四者加權。
        let rms = (inliers.reduce(0.0) { acc, p in
            let d = plane.nf * p.forward + plane.nl * p.lat
                + plane.nh * p.height + plane.d
            return acc + d * d
        } / Double(max(1, inliers.count))).squareRoot()
        let confidence = min(1, max(0,
            0.45 * min(1, ratio / 0.6)
            + 0.25 * min(1, extent / 2.0)
            + 0.20 * min(1, Double(inliers.count) / 600)
            + 0.10 * max(0, 1 - rms / params.ransacInlierM)))
        return SideResult(hasWall: true, distanceM: distance,
                          confidence: confidence,
                          inlierCount: inliers.count,
                          forwardExtentM: extent,
                          normalForwardComponent: plane.nf,
                          normalHeightComponent: plane.nh)
    }

    /// PCA 平面重擬合：共變異矩陣最小特徵向量為法向量
    /// （Jacobi 旋轉求對稱 3x3 特徵分解）。
    private static func refitPlane(_ points: [Point3]) -> Plane? {
        guard points.count >= 10 else { return nil }
        let n = Double(points.count)
        let mf = points.reduce(0.0) { $0 + $1.forward } / n
        let ml = points.reduce(0.0) { $0 + $1.lat } / n
        let mh = points.reduce(0.0) { $0 + $1.height } / n
        var cov = [[0.0, 0.0, 0.0], [0.0, 0.0, 0.0], [0.0, 0.0, 0.0]]
        for p in points {
            let d = [p.forward - mf, p.lat - ml, p.height - mh]
            for r in 0..<3 {
                for c in 0..<3 { cov[r][c] += d[r] * d[c] / n }
            }
        }
        var vec = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
        for _ in 0..<50 {
            // 找最大非對角元素旋轉消去。
            var p = 0, q = 1
            if abs(cov[0][2]) > abs(cov[p][q]) { p = 0; q = 2 }
            if abs(cov[1][2]) > abs(cov[p][q]) { p = 1; q = 2 }
            if abs(cov[p][q]) < 1e-12 { break }
            let theta = 0.5 * atan2(2 * cov[p][q],
                                    cov[q][q] - cov[p][p])
            let c = cos(theta), s = sin(theta)
            for k in 0..<3 {
                let ckp = cov[k][p], ckq = cov[k][q]
                cov[k][p] = c * ckp - s * ckq
                cov[k][q] = s * ckp + c * ckq
            }
            for k in 0..<3 {
                let cpk = cov[p][k], cqk = cov[q][k]
                cov[p][k] = c * cpk - s * cqk
                cov[q][k] = s * cpk + c * cqk
            }
            for k in 0..<3 {
                let vkp = vec[k][p], vkq = vec[k][q]
                vec[k][p] = c * vkp - s * vkq
                vec[k][q] = s * vkp + c * vkq
            }
        }
        var smallest = 0
        for i in 1..<3 where cov[i][i] < cov[smallest][smallest] {
            smallest = i
        }
        let nf = vec[0][smallest], nl = vec[1][smallest]
        let nh = vec[2][smallest]
        let len = (nf * nf + nl * nl + nh * nh).squareRoot()
        guard len > 1e-9 else { return nil }
        return Plane(nf: nf / len, nl: nl / len, nh: nh / len,
                     d: -(nf * mf + nl * ml + nh * mh) / len)
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1
            ? sorted[mid]
            : (sorted[mid - 1] + sorted[mid]) / 2
    }

    private static func percentile(_ sorted: [Double],
                                   _ q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1,
                      max(0, Int(q * Double(sorted.count - 1))))
        return sorted[idx]
    }

    /// 完整單幀：世界座標點雲 → 地面擬合（高度 <0.15m
    /// 濾地板）→ 左右獨立窄帶 RANSAC。correction 帶入
    /// 姿態狀態標註與信心乘數（不穩/未修正壓低）。
    static func detect(points: [Point3],
                       correction: AttitudeCorrection? = nil,
                       params: Parameters = parameters) -> Pair {
        let ground = fitGroundPlane(points: points, params: params)
        var pair = Pair(
            left: detectSide(points: points, sideSign: -1,
                             ground: ground, params: params),
            right: detectSide(points: points, sideSign: 1,
                              ground: ground, params: params))
        if let correction {
            pair.attitudeStatus = correction.status
            pair.imuDelayMs = Int(
                (correction.pairingDeltaSec * 1000).rounded())
            if correction.confidenceScale < 1 {
                pair.left.confidence *= correction.confidenceScale
                pair.right.confidence *= correction.confidenceScale
            }
        }
        return pair
    }

    static func detect(map: DepthEstimator.DepthMap,
                       geometry: GroundGeometry,
                       correction: AttitudeCorrection?,
                       params: Parameters = parameters) -> Pair {
        detect(points: pointCloud(from: map, geometry: geometry,
                                  correction: correction,
                                  params: params),
               correction: correction, params: params)
    }
}

/// 時間平滑（5 幀中位數）：左右各自歷史，互不影響。
/// 有牆判定 = 窗內多數幀有牆；距離 = 有牆幀距離中位數；
/// 信心 = 有牆幀信心中位數。窗未滿時以現有幀多數決，
/// 避免啟動後硬等 5 幀才顯示；停止/換版時 reset。
struct SideWallTracker {
    private var leftHistory: [SideWallDetector.SideResult] = []
    private var rightHistory: [SideWallDetector.SideResult] = []
    var params = SideWallDetector.parameters

    mutating func reset() {
        leftHistory = []
        rightHistory = []
    }

    mutating func update(_ raw: SideWallDetector.Pair)
        -> SideWallDetector.Pair {
        leftHistory.append(raw.left)
        rightHistory.append(raw.right)
        let window = max(1, params.smoothingWindow)
        if leftHistory.count > window {
            leftHistory.removeFirst(leftHistory.count - window)
        }
        if rightHistory.count > window {
            rightHistory.removeFirst(rightHistory.count - window)
        }
        var pair = SideWallDetector.Pair(
            left: Self.smooth(leftHistory),
            right: Self.smooth(rightHistory))
        // 狀態標註以最新幀為準（姿態是當下量，不取歷史中位）。
        pair.attitudeStatus = raw.attitudeStatus
        pair.imuDelayMs = raw.imuDelayMs
        return pair
    }

    private static func smooth(
        _ history: [SideWallDetector.SideResult])
        -> SideWallDetector.SideResult {
        let walls = history.filter(\.hasWall)
        // 多數決：有牆幀須嚴格過半，單幀噪聲不閃現、
        // 單幀漏檢不消失；窗內全無牆 → 無牆。
        guard walls.count * 2 > history.count,
              let last = walls.last
        else {
            return SideWallDetector.SideResult(
                hasWall: false, distanceM: nil, confidence: 0,
                inlierCount: history.last?.inlierCount ?? 0,
                forwardExtentM: history.last?.forwardExtentM ?? 0)
        }
        let distances = walls.compactMap(\.distanceM).sorted()
        let confidences = walls.map(\.confidence).sorted()
        func med(_ sorted: [Double]) -> Double {
            guard !sorted.isEmpty else { return 0 }
            let mid = sorted.count / 2
            return sorted.count % 2 == 1
                ? sorted[mid]
                : (sorted[mid - 1] + sorted[mid]) / 2
        }
        return SideWallDetector.SideResult(
            hasWall: true,
            distanceM: distances.isEmpty ? last.distanceM
                : med(distances),
            confidence: med(confidences),
            inlierCount: last.inlierCount,
            forwardExtentM: last.forwardExtentM)
    }
}
