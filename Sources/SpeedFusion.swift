import Foundation
import CoreLocation
import CoreMotion

/// GPS（Doppler 速度）＋ IMU 步態（CMPedometer pace/cadence）
/// 融合使用者步速。只取速度數值在本機計算：不儲存、不上傳
/// 座標或軌跡，座標不進診斷 log。
///
/// 安全語意（8 代理共識）：融合速度只能讓警告提前、不能延後。
/// 本類輸出量測速度供顯示；引擎取
/// effWalk = clamp(max(設定步速, warningSpeed), 0.6, 2.6)，
/// 低估/凍結/室內失效只會回到設定步速，永不壓低警告。
/// 靜止只作顯示，不抑制任何警告（對向接近靠實測 closing）。
@MainActor
final class SpeedFusionProvider: NSObject, CLLocationManagerDelegate {
    struct Estimate {
        var speedMps: Double          // 融合量測速度（可為 0）
        var warningSpeedMps: Double   // 峰值保持＋不確定加成（警告用）
        var source: String            // gps / pedometer / stationary
        var accuracyMps: Double?
        var updatedUptime: TimeInterval
    }

    var onEstimate: ((Estimate?) -> Void)?
    var onStatus: ((String) -> Void)?

    private var locationManager: CLLocationManager?
    private let pedometer = CMPedometer()
    private var running = false
    private var generation = 0

    // 融合狀態
    private var vHat: Double?
    private var lastFusionUptime: TimeInterval = 0
    private var lastGPSUptime: TimeInterval = -1e9
    private var lastPedUptime: TimeInterval = -1e9
    private var lastStepCount: Int?
    private var lastStepChangeUptime: TimeInterval = 0
    private var gpsRejectStreak = 0
    private var peakSpeed = 0.0
    private var peakAtUptime: TimeInterval = 0
    private var strideM = 0.72

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    var authorizationStatus: CLAuthorizationStatus {
        locationManager?.authorizationStatus ?? .notDetermined
    }

    /// 唯一權限請求點：使用者把開關關→開的明確手勢。
    func requestAuthorizationIfNeeded() {
        let manager = ensureManager()
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        emitStatus()
    }

    private func ensureManager() -> CLLocationManager {
        if let locationManager { return locationManager }
        let manager = CLLocationManager()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.activityType = .fitness
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
        locationManager = manager
        return manager
    }

    func start() {
        guard !running else { return }
        running = true
        generation += 1
        vHat = nil
        gpsRejectStreak = 0
        peakSpeed = 0
        lastStepCount = nil
        lastStepChangeUptime = now
        let manager = ensureManager()
        if manager.authorizationStatus == .authorizedWhenInUse
            || manager.authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
        }
        if CMPedometer.isStepCountingAvailable() {
            let gen = generation
            pedometer.startUpdates(from: Date()) { [weak self] data, _ in
                guard let data else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.running,
                          self.generation == gen else { return }
                    self.handlePedometer(data)
                }
            }
        }
        emitStatus()
    }

    func stop() {
        guard running else { return }
        running = false
        generation += 1
        locationManager?.stopUpdatingLocation()
        pedometer.stopUpdates()
        vHat = nil
        peakSpeed = 0
        onEstimate?(nil)
        emitStatus()
    }

    // MARK: - GPS

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
        guard let loc = locations.last else { return }
        let speed = loc.speed
        let speedAcc = loc.speedAccuracy
        let hAcc = loc.horizontalAccuracy
        let age = Date().timeIntervalSince(loc.timestamp)
        Task { @MainActor [weak self] in
            guard let self, self.running else { return }
            self.handleGPS(speed: speed, speedAcc: speedAcc,
                           hAcc: hAcc, age: age)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(
        _ manager: CLLocationManager
    ) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.running,
               status == .authorizedWhenInUse
                || status == .authorizedAlways {
                self.locationManager?.startUpdatingLocation()
            }
            if status == .denied || status == .restricted {
                self.locationManager?.stopUpdatingLocation()
                self.onEstimate?(nil)
            }
            self.emitStatus()
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager, didFailWithError error: Error
    ) {
        // locationUnknown 為暫時性：靠新鮮度過期自然回退，不處理。
    }

    private func handleGPS(speed: Double, speedAcc: Double,
                           hAcc: Double, age: Double) {
        // 新鮮度/精度閘門（fail-closed）：快取舊 fix、室內粗定位、
        // 無效哨兵一律丟棄，融合值過期回設定步速。
        guard speed.isFinite, speed >= 0, speed <= 6.0,
              speedAcc >= 0, speedAcc <= 1.0,
              hAcc >= 0, hAcc <= 65,
              age >= -1.0, age <= 4.0 else { return }
        // 跳變閘門：單筆尖峰擋下，連續 3 筆一致才接受（真起跑）。
        if let v = vHat, abs(speed - v) > 1.5 {
            gpsRejectStreak += 1
            if gpsRejectStreak < 3 { return }
        } else {
            gpsRejectStreak = 0
        }
        let tau = 1.5 + 2.5 * min(max(speedAcc / 0.8, 0), 1)
        fuse(measured: speed, tau: tau, source: "gps",
             accuracy: max(speedAcc, 0.1))
        lastGPSUptime = now
        learnStride(gpsSpeed: speed, speedAcc: speedAcc, hAcc: hAcc)
    }

    // MARK: - 步態（IMU 協同處理器）

    private func handlePedometer(_ data: CMPedometerData) {
        let steps = data.numberOfSteps.intValue
        if let last = lastStepCount, steps != last {
            lastStepChangeUptime = now
        }
        lastStepCount = steps
        var pedSpeed: Double?
        if let pace = data.currentPace?.doubleValue,
           pace.isFinite, pace > 0.2, pace < 5.0 {
            pedSpeed = 1.0 / pace
        } else if let cadence = data.currentCadence?.doubleValue,
                  cadence.isFinite, cadence > 0.3, cadence < 3.5 {
            pedSpeed = cadence * strideM
        }
        guard let v = pedSpeed, v <= 6.0 else { return }
        // 步態本身已平滑；上升快、下降慢（低估比高估危險）。
        let tau = (vHat.map { v > $0 } ?? true) ? 0.6 : 2.0
        fuse(measured: v, tau: tau, source: "pedometer",
             accuracy: 0.3)
        lastPedUptime = now
    }

    private func learnStride(gpsSpeed: Double, speedAcc: Double,
                             hAcc: Double) {
        // 步長學習只在 GPS 可信時慢速進行，供 cadence 備援。
        guard speedAcc <= 0.35, hAcc <= 10,
              (0.5...3.0).contains(gpsSpeed) else { return }
        // 以典型步頻 1.9 步/秒粗估，不追噪聲。
        let observed = min(max(gpsSpeed / 1.9, 0.45), 0.95)
        strideM += 0.02 * (observed - strideM)
    }

    // MARK: - 融合

    private func fuse(measured: Double, tau: Double, source: String,
                      accuracy: Double) {
        let t = now
        if let v = vHat {
            let dt = min(max(t - lastFusionUptime, 0), 3.0)
            let k = 1 - exp(-dt / tau)
            vHat = v + k * (measured - v)
        } else {
            // 首筆不全信：與量測各半起步，數秒內收斂。
            vHat = measured
        }
        lastFusionUptime = t
        guard let v = vHat else { return }
        let clamped = min(max(v, 0), 6.0)
        // 峰值保持：警告用速度上升即時、下降緩慢衰減，
        // 停步後短暫早警可接受，起步晚警不可接受。
        if clamped >= peakSpeed {
            peakSpeed = clamped
            peakAtUptime = t
        } else {
            let decayed = peakSpeed
                - 0.2 * max(0, t - peakAtUptime - 3.0)
            peakSpeed = max(clamped, decayed)
            if peakSpeed == clamped { peakAtUptime = t }
        }
        let stationary = clamped < 0.2
            && (source == "gps"
                || t - lastStepChangeUptime > 2.0)
        onEstimate?(Estimate(
            speedMps: clamped,
            warningSpeedMps: min(peakSpeed + 0.5 * accuracy, 2.6),
            source: stationary ? "stationary" : source,
            accuracyMps: accuracy,
            updatedUptime: t))
        emitStatus()
    }

    private func emitStatus() {
        let text: String
        switch authorizationStatus {
        case .denied, .restricted:
            text = "自動步速：定位未授權，使用設定步速"
        case .notDetermined:
            text = "自動步速：待授權定位"
        default:
            if !running {
                text = "自動步速：偵測啟動後量測（GPS＋步態）"
            } else if let v = vHat, now - lastFusionUptime <= 4.0 {
                let src = now - lastGPSUptime <= 4.0 ? "GPS" : "步態"
                text = String(
                    format: "自動步速：%.1f 公尺/秒（%@）", v, src)
            } else {
                text = "自動步速：訊號不足，使用設定步速"
            }
        }
        onStatus?(text)
    }
}
