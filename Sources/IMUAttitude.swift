import Foundation

/// IMU 姿態修正（側牆點雲用，Howard 2026-12-20 規格）。
///
/// 目標：深度點雲先在相機座標系（X 右、Y 下、Z 光軸向前，
/// 深度 z 為光軸分量、點 = z·(a, b, 1)），再以 pitch/roll
/// 旋轉矩陣轉到「重力朝下」的世界座標系（X 右 lat、Y 上
/// height、Z 向後 = −forward，右手系），才做地板濾除、
/// 左右窄帶切割與 RANSAC。yaw 不修正：forward 是光軸水平
/// 投影，不是行走方向。
///
/// pitch/roll 由 CoreMotion gravity 向量算，不用
/// attitude.pitch/roll（參考系/零點不同，直立時約 ±90°，
/// 與本專案 tilt/roll 同名不同義）；attitude 只取 yaw
/// （WarningEngine 既有 heading 用途）與診斷欄位。
///   tilt = atan2(hypot(gx, gy), −gz)  直立 90°、俯視變小
///   pitch = 90 − tilt                  光軸俯角，俯視為正
///   roll  = atan2(gx, −gy)             >0 右側下沉
///
/// ⚠️ 不可與 GroundGeometry.backProject 疊加：backProject
/// 內部已套同一旋轉（ray 的 tilt/roll 補償）。側牆路徑改走
/// cameraPoint（相機系原始點）+ 本檔 rotateCameraPoint
/// 單次旋轉；其他呼叫端維持 backProject 不變。

/// 相機/IMU 軸向可設定轉換。現行 UI 鎖 portrait、相機
/// videoRotationAngle 固定 90，預設 .portrait；landscape
/// 兩值供擷取方向改變時設定（須同時改 CameraSession 旋轉
/// 角與串流尺寸，單改此處不會讓橫持變正確，見 README）。
enum CaptureOrientation: String, Equatable {
    case portrait
    case landscapeTopRight   // 機頂朝右
    case landscapeTopLeft    // 機頂朝左

    /// 裝置座標 gravity → canonical（x 右、y 朝機頂、z 出螢幕）。
    /// tilt 只用 hypot(gx, gy) 與 gz，平面內旋轉不變；
    /// 此轉換只影響 roll 的零點。
    func canonicalGravity(x: Double, y: Double, z: Double)
        -> (x: Double, y: Double, z: Double) {
        switch self {
        case .portrait:
            return (x, y, z)
        case .landscapeTopRight:
            // g=(1,0,0)（機頂朝右、重力指向裝置 +x）→ (0,−1,0)
            return (y, -x, z)
        case .landscapeTopLeft:
            // g=(−1,0,0) → (0,−1,0)
            return (-y, x, z)
        }
    }
}

/// 姿態修正狀態（輸出標註用，DTO/畫面同字串）。
enum AttitudeStatus: String, Equatable {
    /// IMU 配對合格，點雲已轉世界座標。
    case corrected
    /// 傾斜量超過上限：仍修正，但信心壓低、畫面標「姿態不穩」。
    case unstable
    /// IMU 延遲過大：退回最近樣本未內插模式，標「未修正」。
    case uncorrected
    /// IMU 缺失/無效：無點雲、無牆，標「姿態未確認」。
    case missing
}

/// 一筆 IMU 樣本（CMDeviceMotion）。t 為 data.timestamp
/// （host clock，與相機 PTS 同基準）。
struct IMUSample: Equatable {
    var t: Double
    var gravityX: Double
    var gravityY: Double
    var gravityZ: Double
    var yawDeg: Double?
    /// attitude.pitch/roll 僅診斷，不進修正計算（見檔頭）。
    var attitudePitchDeg: Double = .nan
    var attitudeRollDeg: Double = .nan
}

/// 配對/門檻參數（由 SideWallDetector.Parameters 集中提供，
/// 本檔不另寫死門檻）。
struct IMUPairingParameters {
    var maxPairingSec: Double = 0.10
    var maxInterpolationBracketSec: Double = 0.15
    var maxTiltDeg: Double = 45
    var unstableConfidenceScale: Double = 0.5
    var uncorrectedConfidenceScale: Double = 0.6
    var orientation: CaptureOrientation = .portrait
}

/// 一幀的姿態修正結果：pitch/roll + 狀態 + 配對品質。
struct AttitudeCorrection: Equatable {
    var pitchDeg: Double
    var rollDeg: Double
    var status: AttitudeStatus
    /// 最近 IMU 樣本與幀 PTS 的絕對差（秒）。
    var pairingDeltaSec: Double
    var interpolated: Bool
    /// 傾斜量 = sqrt(pitch² + roll²)（偏離直立前視的量級）。
    var inclinationDeg: Double
    /// 信心乘數（unstable/uncorrected 壓低，corrected = 1）。
    var confidenceScale: Double

    var tiltDeg: Double { 90 - pitchDeg }

    /// 由 gravity 向量建修正（不含配對判定，status 先以
    /// corrected 計，配對層再依延遲/傾斜改判）。
    /// gravity 模長離譜（非 ~1g）回 nil，不假裝修正。
    static func fromGravity(x: Double, y: Double, z: Double,
                            orientation: CaptureOrientation)
        -> (pitchDeg: Double, rollDeg: Double)? {
        guard x.isFinite, y.isFinite, z.isFinite else { return nil }
        let mag = (x * x + y * y + z * z).squareRoot()
        guard mag >= 0.5, mag <= 1.5 else { return nil }
        let g = orientation.canonicalGravity(x: x, y: y, z: z)
        let tilt = atan2(hypot(g.x, g.y), -g.z) * 180 / .pi
        let roll = atan2(g.x, -g.y) * 180 / .pi
        guard tilt.isFinite, roll.isFinite else { return nil }
        return (90 - tilt, roll)
    }

    /// 深度幀 PTS 與 IMU 樣本配對：兩樣本夾住 PTS 且間隔
    /// 夠小 → gravity 線性內插（正規化由 fromGravity 模長
    /// 檢查把關）、yaw 最短弧內插；否則取最近樣本，延遲
    /// 超過 maxPairingSec 標 uncorrected（退回未內插模式）。
    /// 無樣本/gravity 無效回 nil（missing）。
    static func pair(samples: [IMUSample], atPTS pts: Double,
                     params: IMUPairingParameters)
        -> (correction: AttitudeCorrection, yawDeg: Double?)? {
        guard pts.isFinite, !samples.isEmpty else { return nil }
        let sorted = samples.sorted { $0.t < $1.t }
        guard let nearest = sorted.min(by: {
            abs($0.t - pts) < abs($1.t - pts)
        }) else { return nil }
        let delta = abs(nearest.t - pts)

        var gravity = (x: nearest.gravityX, y: nearest.gravityY,
                       z: nearest.gravityZ)
        var yaw = nearest.yawDeg
        var interpolated = false
        if let lo = sorted.last(where: { $0.t <= pts }),
           let hi = sorted.first(where: { $0.t >= pts }),
           hi.t > lo.t,
           hi.t - lo.t <= params.maxInterpolationBracketSec {
            let f = (pts - lo.t) / (hi.t - lo.t)
            gravity = (lo.gravityX + (hi.gravityX - lo.gravityX) * f,
                       lo.gravityY + (hi.gravityY - lo.gravityY) * f,
                       lo.gravityZ + (hi.gravityZ - lo.gravityZ) * f)
            if let y0 = lo.yawDeg, let y1 = hi.yawDeg,
               y0.isFinite, y1.isFinite {
                var dy = y1 - y0
                while dy > 180 { dy -= 360 }
                while dy < -180 { dy += 360 }
                yaw = y0 + dy * f
            }
            interpolated = true
        }

        guard let pr = fromGravity(x: gravity.x, y: gravity.y,
                                   z: gravity.z,
                                   orientation: params.orientation)
        else { return nil }
        let inclination = hypot(pr.pitchDeg, pr.rollDeg)
        let unstable = inclination > params.maxTiltDeg
        let lagging = !interpolated && delta > params.maxPairingSec
        let status: AttitudeStatus = lagging ? .uncorrected
            : (unstable ? .unstable : .corrected)
        var scale = 1.0
        if unstable { scale *= params.unstableConfidenceScale }
        if lagging { scale *= params.uncorrectedConfidenceScale }
        return (AttitudeCorrection(
            pitchDeg: pr.pitchDeg, rollDeg: pr.rollDeg,
            status: status, pairingDeltaSec: delta,
            interpolated: interpolated,
            inclinationDeg: inclination,
            confidenceScale: scale), yaw)
    }

    /// 相機系點（X 右、Y 下、Z 光軸向前）→ 世界系
    /// (lat 右正、heightRel 相對相機高度、forward 前正)。
    /// 旋轉矩陣 M = Rx(π−pitch) · Rz(roll)：先繞光軸 roll、
    /// 再繞世界右軸 pitch，順序不可交換。
    ///   lat       =  cosφ·x − sinφ·y
    ///   heightRel = −cosθ·sinφ·x − cosθ·cosφ·y − sinθ·z
    ///   forward   = −sinθ·sinφ·x − sinθ·cosφ·y + cosθ·z
    /// （θ = pitch 光軸俯角、φ = roll）
    func rotateCameraPoint(x: Double, y: Double, z: Double)
        -> (lat: Double, heightRel: Double, forward: Double) {
        prepared().rotate(x: x, y: y, z: z)
    }

    /// 預算三角函數的旋轉（逐點呼叫不重算 cos/sin）。
    struct PreparedRotation {
        var cT: Double, sT: Double, cP: Double, sP: Double
        func rotate(x: Double, y: Double, z: Double)
            -> (lat: Double, heightRel: Double, forward: Double) {
            (lat: cP * x - sP * y,
             heightRel: -cT * sP * x - cT * cP * y - sT * z,
             forward: -sT * sP * x - sT * cP * y + cT * z)
        }
    }

    func prepared() -> PreparedRotation {
        let th = pitchDeg * .pi / 180
        let ph = rollDeg * .pi / 180
        return PreparedRotation(cT: cos(th), sT: sin(th),
                                cP: cos(ph), sP: sin(ph))
    }
}
