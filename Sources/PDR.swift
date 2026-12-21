import Foundation

/// 階梯一 PDR（Pedestrian Dead Reckoning）空間保留，
/// Howard 2026-12-21 定案：Weinberg 步長 + gyro 航向 +
/// 磁力計/Kalman 航向融合 + 零速更新。
///
/// 安全語意（硬性）：display-only。本檔產出的保留障礙
/// 只供雷達幽靈顯示，永不進 Obstacle[]、永不支撐
/// clear/綠燈、永不給閃避方向、永不進車道評分。
/// 警告決策仍完全由 YOLO+Depth 負責；PDR 漂移只影響
/// 幽靈位置，不拖垮核心警告。PiP 不受影響（不搶相機、
/// 純 CPU、既有 deviceMotion 串流分接）。
///
/// 座標：epoch 偽世界座標 (wx, wz)，原點 = epoch 起始
/// 使用者位置，單位公尺。yaw θ（attitude yaw，度）與
/// 既有 coast 旋轉同約定：相對座標 (lat, dist) 轉世界
///   wx = cosθ·lat + sinθ·dist
///   wz = −sinθ·lat + cosθ·dist
/// 世界轉回當下相對（Δ=θnow−θthen 時等價既有
/// yawRotated：latNow=cosΔ·lat−sinΔ·dist、
/// distNow=sinΔ·lat+cosΔ·dist，已驗算一致）。
/// 使用者每步位移沿當下航向前進 stride：
///   Δpos = stride·(sinθ, cosθ)
///
/// TTL 衰減（Howard 2026-12-21 同意之工程目標）：
/// 0–10s 全權重、10–30s 線性淡化、>30s 清除；
/// 動態類（person/vehicle）上限 3s（會自己移動，
/// 保留舊位置是假資訊）。epoch 重置（停止/重啟/
/// IMU 斷裂）作廢全部舊座標，永不跨 epoch 合併。

struct PDRParameters {
    /// Weinberg 步長係數：stride = K·(amax−amin)^¼，
    /// a 為 userAcceleration 模長（g）。典型步行
    /// amax−amin≈0.4g → 0.4^¼≈0.795，K=0.9 → 0.72m。
    /// 未經 17e 實測校準，屬估算；stride 夾 0.40–0.95m。
    var weinbergK: Double = 0.9
    var minStrideM: Double = 0.40
    var maxStrideM: Double = 0.95
    /// 步頻合理窗（步/秒）：間隔 0.29–1.25s。
    var minStepIntervalS: Double = 0.29
    var maxStepIntervalS: Double = 1.25
    /// 步偵測峰值門檻（g，userAcceleration 模長）：
    /// 高於此視為步峰，低於 valleyThreshold 視為谷。
    var peakThresholdG: Double = 0.12
    var valleyThresholdG: Double = 0.04
    /// 零速更新：加速度模長與角速度同時低於門檻
    /// 持續 stationaryHoldS → 靜止，凍結位移、
    /// 學習 gyro bias、航向只信磁力計慢修正。
    var stationaryAccelG: Double = 0.03
    var stationaryGyroRadS: Double = 0.05
    var stationaryHoldS: Double = 0.5
    /// 航向 Kalman：狀態 θ，gyro 積分預測（Q 隨 dt
    /// 成長），磁力計/attitude yaw 量測更新（R）。
    /// 磁場受干擾時量測噪聲放大（magAccuracy 差 →
    /// R 大 → 幾乎只信 gyro，短窗正確行為）。
    var headingProcessNoiseDeg2PerS: Double = 0.5
    var headingMeasureNoiseDeg2: Double = 25.0  // σ=5°
    /// 保留 TTL（秒）與淡化窗。
    var fullWeightSeconds: Double = 10
    var maxRetainSeconds: Double = 30
    var dynamicMaxRetainSeconds: Double = 3
    var maxRetained: Int = 32
    /// 幽靈顯示範圍：前方 ≤6m（雷達偵測上限）、
    /// 身後只給 chevron 旗標不畫盒。
    var displayRangeM: Double = 6
}

/// 一筆保留障礙（display-only，獨立型別，
/// 型別上不可能混進 Obstacle[] 警告管線）。
struct RetainedObstacle: Equatable {
    var id: String
    var label: String
    var superClassRaw: String
    var worldX: Double
    var worldZ: Double
    var widthM: Double?
    var confidence: Double
    var firstSeenUptime: Double
    var lastSeenUptime: Double
    var observations: Int
    var epoch: Int
    var isDynamic: Bool
}

/// 幽靈輸出（相對當下使用者，雷達座標）。
struct RetainedGhost: Equatable {
    var id: String
    var label: String
    var superClassRaw: String
    /// 前方距離（公尺，身後為負）。
    var distM: Double
    var latM: Double
    var widthM: Double?
    /// 0–1 顯示權重（TTL 衰減 × 信心）。
    var weight: Double
    var ageSeconds: Double
    var behind: Bool
}

/// PDR 引擎：步偵測 + Weinberg 步長 + 航向 Kalman +
/// 零速更新 + 保留障礙存儲。純值邏輯、無感測器依賴，
/// 呼叫端餵 deviceMotion 樣本（30Hz 既有串流）。
/// 非執行緒安全：呼叫端以 lock 序列化（motion queue）。
struct PDREngine {
    var params = PDRParameters()
    private(set) var epoch: Int = 0
    /// 使用者偽世界座標（公尺）。
    private(set) var posX: Double = 0
    private(set) var posZ: Double = 0
    /// Kalman 航向（度，與 attitude yaw 同約定）。
    private(set) var headingDeg: Double?
    private var headingVarianceDeg2: Double = 100
    private var gyroBiasRadS: Double = 0
    private(set) var isStationary: Bool = false
    private(set) var stepCount: Int = 0
    private(set) var lastStrideM: Double?

    private var lastSampleT: Double?
    private var stationarySince: Double?
    // 步偵測狀態：峰谷追蹤。
    private var inPeak = false
    private var peakAccelG: Double = 0
    private var valleyAccelG: Double = .infinity
    private var lastStepT: Double?
    private var retained: [RetainedObstacle] = []

    /// epoch 重置：座標系作廢，全部保留清除。
    mutating func resetEpoch() {
        epoch += 1
        posX = 0; posZ = 0
        headingDeg = nil
        headingVarianceDeg2 = 100
        gyroBiasRadS = 0
        isStationary = false
        stepCount = 0
        lastStrideM = nil
        lastSampleT = nil
        stationarySince = nil
        inPeak = false
        peakAccelG = 0
        valleyAccelG = .infinity
        lastStepT = nil
        retained.removeAll()
    }

    static func wrapDeg(_ d: Double) -> Double {
        var x = d.truncatingRemainder(dividingBy: 360)
        if x > 180 { x -= 360 }
        if x < -180 { x += 360 }
        return x
    }

    /// 餵一筆 IMU 樣本。
    /// - accelMagG: userAcceleration 模長（g，已去重力）
    /// - gyroYawRateRadS: 繞重力軸角速度（rad/s，
    ///   符號須與 yaw 增減一致，呼叫端負責換算）
    /// - magYawDeg: 磁力計融合航向量測（attitude yaw；
    ///   nil = 不可用，只做 gyro 預測）
    /// - magAccuracyDeg: 量測精度（nil = 預設 σ5°；
    ///   大 = 受干擾，Kalman 自動少信）
    mutating func ingest(t: Double, accelMagG: Double,
                         gyroYawRateRadS: Double,
                         magYawDeg: Double?,
                         magAccuracyDeg: Double? = nil) {
        guard t.isFinite, accelMagG.isFinite,
              gyroYawRateRadS.isFinite else { return }
        let dt = lastSampleT.map { t - $0 } ?? 0
        // IMU 斷裂（>1s 無樣本）：座標不可信，epoch 重置。
        if dt > 1.0, lastSampleT != nil {
            resetEpoch()
        }
        lastSampleT = t
        guard dt > 0, dt <= 1.0 else {
            if headingDeg == nil, let m = magYawDeg, m.isFinite {
                headingDeg = Self.wrapDeg(m)
            }
            return
        }

        // 零速更新判定。
        let quiet = accelMagG < params.stationaryAccelG
            && abs(gyroYawRateRadS) < params.stationaryGyroRadS
        if quiet {
            if stationarySince == nil { stationarySince = t }
            if let since = stationarySince,
               t - since >= params.stationaryHoldS {
                isStationary = true
            }
        } else {
            stationarySince = nil
            isStationary = false
        }
        if isStationary {
            // 靜止時 gyro 讀值即 bias，慢學習。
            gyroBiasRadS += 0.02 * (gyroYawRateRadS - gyroBiasRadS)
        }

        // 航向 Kalman 預測：gyro 積分（扣 bias）。
        if var h = headingDeg {
            let rateDeg = (gyroYawRateRadS - gyroBiasRadS)
                * 180 / .pi
            h = Self.wrapDeg(h + rateDeg * dt)
            headingDeg = h
            headingVarianceDeg2 +=
                params.headingProcessNoiseDeg2PerS * dt
        } else if let m = magYawDeg, m.isFinite {
            headingDeg = Self.wrapDeg(m)
            headingVarianceDeg2 = 100
        }
        // 航向 Kalman 更新：磁力計量測。
        if let h = headingDeg, let m = magYawDeg, m.isFinite {
            let sigma = magAccuracyDeg.map {
                min(max($0, 1), 90)
            } ?? 5
            let r = max(params.headingMeasureNoiseDeg2,
                        sigma * sigma)
            let k = headingVarianceDeg2
                / (headingVarianceDeg2 + r)
            let innov = Self.wrapDeg(m - h)
            // 創新過大（磁干擾跳變）拒絕更新，只信 gyro。
            if abs(innov) <= 45 {
                headingDeg = Self.wrapDeg(h + k * innov)
                headingVarianceDeg2 *= (1 - k)
            }
        }

        // 步偵測：峰谷法。靜止時不計步。
        if isStationary {
            inPeak = false
            peakAccelG = 0
            valleyAccelG = .infinity
            return
        }
        if !inPeak {
            valleyAccelG = min(valleyAccelG, accelMagG)
            if accelMagG > params.peakThresholdG {
                inPeak = true
                peakAccelG = accelMagG
            }
        } else {
            peakAccelG = max(peakAccelG, accelMagG)
            if accelMagG < params.valleyThresholdG {
                inPeak = false
                registerStep(t: t)
                valleyAccelG = accelMagG
                peakAccelG = 0
            }
        }
    }

    private mutating func registerStep(t: Double) {
        if let last = lastStepT {
            let interval = t - last
            guard interval >= params.minStepIntervalS,
                  interval <= params.maxStepIntervalS else {
                // 間隔異常（手震/漏步）：更新錨點不位移。
                lastStepT = t
                return
            }
        }
        lastStepT = t
        let range = peakAccelG
            - (valleyAccelG.isFinite ? valleyAccelG : 0)
        guard range > 0.02 else { return }
        let stride = min(max(
            params.weinbergK * pow(range, 0.25),
            params.minStrideM), params.maxStrideM)
        lastStrideM = stride
        stepCount += 1
        guard let h = headingDeg else { return }
        let r = h * .pi / 180
        posX += stride * sin(r)
        posZ += stride * cos(r)
    }

    /// 相對座標 → 世界座標（當下航向）。
    func worldPoint(lat: Double, dist: Double)
        -> (x: Double, z: Double)? {
        guard let h = headingDeg,
              lat.isFinite, dist.isFinite else { return nil }
        let r = h * .pi / 180
        return (posX + cos(r) * lat + sin(r) * dist,
                posZ - sin(r) * lat + cos(r) * dist)
    }

    /// 世界座標 → 當下相對座標。
    func relativePoint(worldX wx: Double, worldZ wz: Double)
        -> (lat: Double, dist: Double)? {
        guard let h = headingDeg else { return nil }
        let r = h * .pi / 180
        let dx = wx - posX, dz = wz - posZ
        return (cos(r) * dx - sin(r) * dz,
                sin(r) * dx + cos(r) * dz)
    }

    /// 記錄/更新一筆實測障礙（publish 路徑呼叫，
    /// 只讀取警告結果，不回寫任何決策）。
    mutating func observe(id: String, label: String,
                          superClassRaw: String,
                          lat: Double, dist: Double,
                          widthM: Double?,
                          confidence: Double, t: Double) {
        guard dist > 0.2, dist <= 10,
              confidence.isFinite else { return }
        guard let w = worldPoint(lat: lat, dist: dist)
        else { return }
        let dynamic = superClassRaw == "person"
            || superClassRaw == "vehicle"
        // 關聯：同 id 優先，否則世界距離 <0.8m 同類。
        var idx = retained.firstIndex { $0.id == id }
        if idx == nil {
            idx = retained.indices.min(by: {
                hypot(retained[$0].worldX - w.x,
                      retained[$0].worldZ - w.z)
                    < hypot(retained[$1].worldX - w.x,
                            retained[$1].worldZ - w.z)
            }).flatMap { i in
                hypot(retained[i].worldX - w.x,
                      retained[i].worldZ - w.z) < 0.8
                    && retained[i].superClassRaw == superClassRaw
                    ? i : nil
            }
        }
        if let i = idx {
            // 位置加權更新：新觀測權重隨距離衰減
            // （近處量測可信），不讓遠距噪聲拉走錨點。
            let alpha = dist < 2 ? 0.6 : dist < 4 ? 0.35 : 0.15
            retained[i].worldX += alpha * (w.x - retained[i].worldX)
            retained[i].worldZ += alpha * (w.z - retained[i].worldZ)
            retained[i].lastSeenUptime = t
            retained[i].observations += 1
            retained[i].confidence = max(
                retained[i].confidence * 0.9,
                min(max(confidence, 0), 1))
            if let widthM { retained[i].widthM = widthM }
        } else {
            retained.append(RetainedObstacle(
                id: id, label: label,
                superClassRaw: superClassRaw,
                worldX: w.x, worldZ: w.z, widthM: widthM,
                confidence: min(max(confidence, 0), 1),
                firstSeenUptime: t, lastSeenUptime: t,
                observations: 1, epoch: epoch,
                isDynamic: dynamic))
            if retained.count > params.maxRetained {
                retained.removeFirst(
                    retained.count - params.maxRetained)
            }
        }
    }

    /// TTL 權重：0–10s 全權重、10–30s 線性淡化至 0、
    /// >30s 清除；動態類 3s 上限（最後 1s 淡化）。
    func ttlWeight(age: Double, isDynamic: Bool) -> Double {
        if isDynamic {
            let cap = params.dynamicMaxRetainSeconds
            if age >= cap { return 0 }
            if age <= cap - 1 { return 1 }
            return cap - age
        }
        if age <= params.fullWeightSeconds { return 1 }
        if age >= params.maxRetainSeconds { return 0 }
        return 1 - (age - params.fullWeightSeconds)
            / (params.maxRetainSeconds
               - params.fullWeightSeconds)
    }

    /// 幽靈清單：離開視野（不在 visibleIDs）且未過期者，
    /// 轉回當下相對座標。visibleIDs 為本幀實測障礙 id，
    /// 避免幽靈與實體重疊雙畫。
    mutating func ghosts(t: Double,
                         visibleIDs: Set<String>)
        -> [RetainedGhost] {
        let currentEpoch = epoch
        let snapshot = self
        retained.removeAll {
            snapshot.ttlWeight(age: t - $0.lastSeenUptime,
                               isDynamic: $0.isDynamic) <= 0
                || $0.epoch != currentEpoch
        }
        var out: [RetainedGhost] = []
        for o in retained where !visibleIDs.contains(o.id) {
            let age = t - o.lastSeenUptime
            // 剛消失 <0.9s 由既有 coast 顯示，幽靈不重疊。
            guard age > 0.9 else { continue }
            guard let rel = relativePoint(
                worldX: o.worldX, worldZ: o.worldZ)
            else { continue }
            // 空間淘汰：距離 >10m 刪（走遠了不留鬼影）。
            if hypot(rel.lat, rel.dist) > 10 { continue }
            let behind = rel.dist < -0.3
            guard behind
                    || (rel.dist >= -0.3
                        && rel.dist <= params.displayRangeM
                        && abs(rel.lat) <= 4)
            else { continue }
            let w = ttlWeight(age: age, isDynamic: o.isDynamic)
                * o.confidence
            guard w > 0.02 else { continue }
            out.append(RetainedGhost(
                id: o.id, label: o.label,
                superClassRaw: o.superClassRaw,
                distM: rel.dist, latM: rel.lat,
                widthM: o.widthM, weight: w,
                ageSeconds: age, behind: behind))
        }
        return out.sorted { $0.weight > $1.weight }
            .prefix(16).map { $0 }
    }

    var retainedCount: Int { retained.count }

    var diagnosticText: String {
        let h = headingDeg.map {
            String(format: "%.0f", $0)
        } ?? "nil"
        return "pdr epoch=\(epoch) steps=\(stepCount)"
            + " pos=(\(String(format: "%.1f", posX)),"
            + "\(String(format: "%.1f", posZ)))"
            + " heading=\(h) stationary=\(isStationary)"
            + " retained=\(retained.count)"
    }
}
