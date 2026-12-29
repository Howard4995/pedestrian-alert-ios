import Foundation

/// 空間記憶顯示補幀（v2.37，Howard 批准）：CGM1 只有
/// 10Hz，兩包之間用本地 100Hz 陀螺儀積分轉角，把整層
/// 幽靈繞原點旋轉補到顯示率（Metal 層 30Hz 繪製）。
/// 只動顯示層，永不進警告／判綠。v2.37 追加平移補幀
/// （Howard 批准）：前進時整層幽靈沿 fwd 往身後推
/// speed × dt，速度取計步器單獨步速（GPS 慢速不準，
/// 不用 GPS／融合速度，Howard 2026-12-29 修正），假設
/// 朝手機朝向直走（側移／倒退會偏，已向 Howard 說明）。
///
/// 符號推導（座標：記憶點存 (lat, h, -fwd)，x 右、y 上、
/// z 向後；相機 MVP 由 RadarV208.makeCamera 產生，螢幕
/// 右 = +x）：
/// - `integralRad` = ∫(ω·up)dt，ω 為裝置系陀螺儀角速度，
///   up 為世界向上在裝置系的方向。右手定則拇指朝上時
///   手指逆時針（由上往下看）＝左轉，所以積分左轉為正、
///   右轉為負。
/// - 使用者右轉 Δ>0 時，前方固定牆 (0, h, -5) 在新 ego
///   座標的 lat = -5·sinΔ（牆移到左邊），fwd = 5·cosΔ。
///   存法座標 (x, z) = (lat, -fwd) 變成 (-5·sinΔ, -5·cosΔ)，
///   正是 RotY(+Δ) 作用在 (0, -5)：
///   x' = x·cosθ + z·sinθ，z' = -x·sinθ + z·cosθ。
/// - 右轉時 integralRad = -Δ，所以顯示矩陣用
///   MVP × RotY(-integralRad) = MVP × RotY(+Δ)，牆左移。
///
/// 保護：新封包到達歸零校正；封包後超過
/// `maxExtrapolateSec`（150ms）停止積分、凍結角度，
/// 不無限外推；記憶過期／VIO lost 由呼叫端 reset()。
struct MemoryYawCompensator {
    /// 封包後最多外推 150ms（10Hz 間隔 100ms，留抖動
    /// 餘裕；逾時凍結等下一包，不假裝還在轉）。
    static let maxExtrapolateSec: Double = 0.15
    /// 平移補幀封頂 0.25m：速度尖峰不把牆推飛。
    /// 正常步速 1.4m/s × 150ms = 0.21m，封頂只擋尖峰。
    static let maxTranslationM: Double = 0.25

    /// ∫(ω·up)dt（弧度，左轉正、右轉負）。lock 保護
    /// 由呼叫端（CloudGaussianClient.lock）負責。
    private(set) var integralRad: Double = 0
    /// 最近一包 CGM1 到達時刻（systemUptime 域），
    /// nil = 無基準（尚未收到／已清除），不積分。
    private var packetArrivalUptime: Double?
    /// 上一筆陀螺儀樣本時刻（host clock，與 uptime 同域）。
    private var lastGyroUptime: Double?

    /// 顯示層 RotY 角度 = -integralRad（見檔頭推導）。
    var displayRotationRad: Double { -integralRad }

    /// 新 CGM1 到達：基準歸零，之後的陀螺儀樣本才積分。
    mutating func notePacketArrival(at uptime: Double) {
        integralRad = 0
        packetArrivalUptime = uptime
        // 保留 lastGyroUptime：跨封包的那段區間在
        // integrate 內以 arrival 為起點裁切，不漏算
        // 封包後到下一筆樣本之間的轉角。
    }

    /// 記憶清除（過期／VIO lost／斷線／關閉）：補幀跟著清。
    mutating func reset() {
        integralRad = 0
        packetArrivalUptime = nil
        lastGyroUptime = nil
    }

    /// 吃一筆陀螺儀樣本積分。gyro 為裝置系 rad/s，
    /// up 為世界向上在裝置系的單位向量，t 為樣本時刻。
    /// 區間裁切到 [封包到達, 到達+150ms]，逾時凍結。
    mutating func integrate(
        gyroX: Double, gyroY: Double, gyroZ: Double,
        upX: Double, upY: Double, upZ: Double,
        at t: Double
    ) {
        defer { lastGyroUptime = t }
        guard let arrival = packetArrivalUptime,
              let last = lastGyroUptime,
              t.isFinite, last.isFinite, t > last else { return }
        let start = max(last, arrival)
        let end = min(t, arrival + Self.maxExtrapolateSec)
        guard end > start else { return }
        let omegaUp = gyroX * upX + gyroY * upY + gyroZ * upZ
        guard omegaUp.isFinite else { return }
        integralRad += omegaUp * (end - start)
    }

    /// 原始加速度（g，含重力，靜止時指向重力方向即
    /// 向下）→ 世界向上單位向量（裝置系）。模長離譜
    /// （劇烈運動／無效）回 nil，呼叫端保留舊值。
    static func upVector(accelX: Double, accelY: Double,
                         accelZ: Double)
        -> (x: Double, y: Double, z: Double)? {
        let mag = (accelX * accelX + accelY * accelY
            + accelZ * accelZ).squareRoot()
        guard mag.isFinite, mag >= 0.5, mag <= 1.5 else {
            return nil
        }
        return (-accelX / mag, -accelY / mag, -accelZ / mag)
    }

    /// 平移補幀量（公尺，往身後推的距離）：
    /// speed × min(dt, 150ms)，封頂 maxTranslationM。
    /// 速度不可用（nil）／非有限／靜止（<0.2m/s，
    /// SpeedFusion stationary 門檻同值）回 0，只補轉向。
    /// 符號：前進時固定牆 fwd 減小，存法 z=-fwd 增大，
    /// 所以顯示矩陣平移為 T(z + translationM)，矩陣順序
    /// 相機MVP × 平移 × RotY(-積分)——平移以目前 ego
    /// 朝向（手機朝向）表達，先轉向再沿目前前方往後推。
    static func translationM(speedMps: Double?,
                             elapsedSec: Double) -> Double {
        guard let speedMps, speedMps.isFinite,
              speedMps >= 0.2, elapsedSec.isFinite else {
            return 0
        }
        let dt = min(max(elapsedSec, 0), maxExtrapolateSec)
        return min(speedMps * dt, maxTranslationM)
    }

    /// RotY 作用在存法座標 (x=lat, z=-fwd)，供測試與
    /// 推導對照；Metal 端以矩陣做同一件事。
    static func rotateXZ(x: Double, z: Double, angleRad: Double)
        -> (x: Double, z: Double) {
        let c = cos(angleRad), s = sin(angleRad)
        return (x * c + z * s, -x * s + z * c)
    }
}
