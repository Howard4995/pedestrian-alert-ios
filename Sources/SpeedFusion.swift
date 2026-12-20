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
/// 授權/精度/暫停與 RoadAhead 共用 SharedLocation
/// 語意（第21項後半）：授權狀態讀共用中心、精度走
/// 同一降載表、critical 停 GPS（pedometer 不需定位
/// 授權、繼續量測，文案明示來源）。
@MainActor
final class SpeedFusionProvider: NSObject, CLLocationManagerDelegate {
    struct Estimate {
        var speedMps: Double          // 融合量測速度（可為 0）
        var warningSpeedMps: Double   // 峰值保持＋不確定加成（警告用）
        var source: String            // gps / pedometer / stationary
        var accuracyMps: Double?
        var updatedUptime: TimeInterval
        /// publish 接收 continuous 錨點（睡眠不洗白
        /// 估計年齡；擷取時刻 updatedUptime 不改）。
        var updatedContinuous: TimeInterval = 0
        /// 估計年齡取 uptime 與 continuous 較大者。
        func ageSeconds(nowUptime: TimeInterval,
                        nowContinuous: TimeInterval) -> Double {
            max(nowUptime - updatedUptime,
                nowContinuous - updatedContinuous)
        }
    }

    var onEstimate: ((Estimate?) -> Void)?
    var onStatus: ((String) -> Void)?
    /// 步態授權/錯誤狀態變化通知 Engine 重推導
    /// guidance（probe 完成、pedometer error）。
    var onMotionStateChange: (() -> Void)?
    /// motion probe 完成/錯誤回報協調者（退回 pending
    /// 恢復按鈕）；Engine 接線至
    /// coordinator.noteMotionProbeFinished。
    var onMotionProbeFinished: (() -> Void)?
    /// 步態問題（拒絕/不支援/量測錯誤），進
    /// guidance 與 status 文案，不吞 error。
    private(set) var motionIssue: String?

    private var locationManager: CLLocationManager?
    // 已套用到 manager 的共用降載參數（中心廣播更新）。
    private var appliedLoad: RoadAhead.LoadParams?
    /// CMPedometer lazy 建立（黑屏 P0）：init/註冊共用
    /// 廣播不觸碰 CoreMotion 實例，首次 probe/啟動步態
    /// 量測才建；App.init 與 shell-gate activate 建構
    /// engine 皆不碰 CMPedometer/CLLocationManager
    /// （共用中心 manager 亦 lazy，見 SharedLocation）。
    private lazy var pedometer = CMPedometer()
    private var running = false
    private var generation = 0
    /// 設定版本：start/stop/授權/降載變化遞增，尾隨
    /// timer 捕捉版本＋lifecycle epoch，喚醒後舊
    /// timer 不套舊設定/舊估計（Q7-5）。
    private var settingsVersion = 0
    private var pedometerRunning = false

    // 融合狀態
    private var vHat: Double?
    private var lastFusionUptime: TimeInterval = 0
    private var lastFusionContinuous: TimeInterval = 0
    private var lastGPSUptime: TimeInterval = -1e9
    private var lastPedUptime: TimeInterval = -1e9
    private var lastStepCount: Int?
    private var lastStepChangeUptime: TimeInterval = 0
    private var gpsRejectStreak = 0
    private var peakSpeed = 0.0
    private var peakAtUptime: TimeInterval = 0
    private var strideM = 0.72

    // 發布節流（不合併回呼數學，融合每筆照算）：
    // warningSpeed 上升 >0.05 立即發布（警告只能
    // 提前、不得延遲速度上升），其餘估計發布合併
    // 約 5Hz（尾隨補送最新筆）；status 文案 1Hz
    // 且量化後相同不發。nil 估計（停止/撤銷）立即。
    private var lastPublishedWarningMps: Double?
    private var lastEstimatePublishUptime: TimeInterval = -1e9
    private var pendingEstimate: Estimate?
    private var estimateTrailing: Task<Void, Never>?
    private var lastStatusText: String?
    private var lastStatusPublishUptime: TimeInterval = -1e9
    private var statusTrailing: Task<Void, Never>?

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var nowContinuous: TimeInterval {
        ContinuousClock.now()
    }
    /// 融合年齡：uptime 與 continuous 較大者（睡眠
    /// 後舊估計不得冒充新鮮）。
    private var fusionAgeS: Double {
        max(now - lastFusionUptime,
            nowContinuous - lastFusionContinuous)
    }

    /// 診斷 log 欄位（Q7-6）。
    var diagnosticText: String {
        "speed running=\(running) gen=\(generation)"
            + " settingsVersion=\(settingsVersion)"
            + " fusionAgeCont="
            + String(format: "%.1f", fusionAgeS)
            + " motion=\(motionAuthorizationState)"
            + " pedometerRunning=\(pedometerRunning)"
            + " " + AppLifecycleEpoch.shared.diagnosticText
    }

    override init() {
        super.init()
        // 共用授權/降載廣播：另一開關取得/失去授權、
        // 熱/低電量變化時本消費者同步反應（第21項後半）。
        SharedLocationAuthorization.shared
            .registerAuthorizationHandler { [weak self] state in
                self?.handleAuthorization(state)
            }
        SharedLocationAuthorization.shared
            .registerLoadHandler { [weak self] load in
                self?.handleLoad(load)
            }
    }

    /// 共用授權狀態（中心現值）：manager 未建立也
    /// 不假報 notDetermined。
    var authorizationStatus: CLAuthorizationStatus {
        SharedLocationAuthorization.shared.state.status
    }

    /// 步態授權狀態（CMPedometer 現值）：協調者
    /// guidance 推導與 start 閘門共用。不支援步數
    /// 計量回 unavailable，不假報 notDetermined。
    var motionAuthorizationState: MotionAuthorizationState {
        guard CMPedometer.isStepCountingAvailable() else {
            return .unavailable
        }
        switch CMPedometer.authorizationStatus() {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorized: return .authorized
        @unknown default: return .restricted
        }
    }

    /// 步態授權 probe：只有 AuthorizationCoordinator
    /// 在 idle redeem/「授權步態」按鈕時呼叫，消費者
    /// 不得自行 request。以短窗 query 觸發系統授權
    /// 框（真機未驗：query 是否必跳框需真機確認，
    /// 若不跳，guidance 按鈕仍在、可重按）；回 true
    /// 表示 probe 實際發出，協調者才清 pending。
    /// 完成/錯誤都記錄 motionIssue 並通知 Engine，
    /// 不吞 error；不啟動持續更新（偵測 start 才啟）。
    @discardableResult
    func probeMotionAuthorization() -> Bool {
        guard motionAuthorizationState == .notDetermined
        else { return false }
        let to = Date()
        pedometer.queryPedometerData(
            from: to.addingTimeInterval(-60), to: to
        ) { [weak self] _, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.motionIssue = "步態量測錯誤："
                        + error.localizedDescription
                } else if self.motionAuthorizationState
                            == .authorized {
                    self.motionIssue = nil
                    // grant 對稱：偵測中授權完成即啟步態，
                    // 不等下次 start。
                    self.startPedometerIfAuthorized()
                }
                // 完成/錯誤/仍未決皆回報協調者退回
                // pending 恢復按鈕（不卡 awaiting）。
                self.onMotionProbeFinished?()
                self.onMotionStateChange?()
                self.emitStatus()
            }
        }
        return true
    }

    /// Engine 協調動作後刷新 status 文案（節流內）。
    func refreshStatus() {
        emitStatus()
    }

    private func ensureManager() -> CLLocationManager {
        if let locationManager { return locationManager }
        let manager = CLLocationManager()
        manager.delegate = self
        // 精度/暫停/filter 與 RoadAhead 同一政策
        // （降載表），不再恆 Best 抵銷降載。
        let load = SharedLocationAuthorization.shared
            .currentLoadParams()
        appliedLoad = load
        SharedLocationPolicy.configure(manager, load: load)
        locationManager = manager
        return manager
    }

    /// 共用授權變化：可用且偵測中才啟 GPS；拒絕/受限/
    /// 精確關閉停 GPS 並清 GPS 融合狀態（舊峰值不得
    /// 在重新授權後復活），pedometer 下一筆重新融合，
    /// 警告下限恆為設定步速。notDetermined 不清步態
    /// 融合（步態不需定位授權）。
    private func handleAuthorization(
        _ state: SharedLocationAuthorizationState) {
        settingsVersion += 1
        let load = appliedLoad
            ?? SharedLocationAuthorization.shared
                .currentLoadParams()
        if SharedLocationPolicy.shouldRunLocationUpdates(
            issue: state.issue, load: load) {
            if running { ensureManager().startUpdatingLocation() }
        } else if let issue = state.issue,
                  issue != .notDetermined {
            // revocation：停 GPS、清融合與佇列估計
            // （publishEstimate(nil) 取消尾隨），舊峰值
            // /queued fix 不得在重新授權後復活。
            locationManager?.stopUpdatingLocation()
            vHat = nil
            peakSpeed = 0
            lastGPSUptime = -1e9
            publishEstimate(nil)
        }
        emitStatus()
    }

    /// 共用降載變化：套用精度/暫停；critical 停 GPS
    /// （pedometer 繼續），恢復且授權可用才重啟。
    private func handleLoad(_ load: RoadAhead.LoadParams) {
        settingsVersion += 1
        appliedLoad = load
        if let locationManager {
            SharedLocationPolicy.applyLoad(
                locationManager, load: load)
        }
        if load.suspended {
            locationManager?.stopUpdatingLocation()
        } else if running,
                  SharedLocationPolicy
                    .shouldRunLocationUpdates(
                        issue: SharedLocationAuthorization
                            .shared.state.issue,
                        load: load) {
            ensureManager().startUpdatingLocation()
        }
        emitStatus()
    }

    /// 步態啟動（authorized 才）：start 與 probe grant
    /// 共用；revoke 時 stopPedometer 對稱清除。
    private func startPedometerIfAuthorized() {
        guard running, !pedometerRunning,
              motionAuthorizationState == .authorized
        else { return }
        pedometerRunning = true
        motionIssue = nil
        let gen = generation
        pedometer.startUpdates(from: Date()) {
            [weak self] data, error in
            Task { @MainActor [weak self] in
                guard let self, self.running,
                      self.generation == gen else { return }
                // revoke 對稱：授權已撤銷的佇列回呼丟棄
                // 並停步態，不復活舊估計。
                guard self.motionAuthorizationState
                        == .authorized else {
                    self.stopPedometer()
                    self.motionIssue = "步態授權未開啟："
                        + "步態量測不可用，請至系統設定"
                        + "開啟「健身與運動」"
                    self.onMotionStateChange?()
                    self.emitStatus()
                    return
                }
                if let error {
                    self.motionIssue = "步態量測錯誤："
                        + error.localizedDescription
                    self.onMotionStateChange?()
                    self.emitStatus()
                    return
                }
                guard let data else { return }
                if self.motionIssue != nil {
                    self.motionIssue = nil
                    self.onMotionStateChange?()
                }
                self.handlePedometer(data)
            }
        }
    }

    private func stopPedometer() {
        pedometerRunning = false
        pedometer.stopUpdates()
    }

    func start() {
        guard !running else { return }
        running = true
        generation += 1
        settingsVersion += 1
        vHat = nil
        gpsRejectStreak = 0
        peakSpeed = 0
        lastStepCount = nil
        lastStepChangeUptime = now
        // 降載背靠刷新（通知遺漏時）；廣播 handler
        // 可能先啟 GPS，下方重複 start 無害。
        SharedLocationAuthorization.shared.refreshLoad()
        let manager = ensureManager()
        let load = appliedLoad
            ?? SharedLocationAuthorization.shared
                .currentLoadParams()
        if SharedLocationPolicy.shouldRunLocationUpdates(
            issue: SharedLocationAuthorization.shared
                .state.issue,
            load: load) {
            manager.startUpdatingLocation()
        }
        // 步態授權閘門：notDetermined 偵測中不
        // startUpdates 免跳授權框（pending 由協調者
        // 停止後 redeem）；denied/restricted/
        // unavailable 產生 motionIssue 進 guidance，
        // GPS 仍照常、警告下限恆為設定步速。
        switch motionAuthorizationState {
        case .authorized:
            startPedometerIfAuthorized()
        case .notDetermined:
            motionIssue = nil
        case .denied, .restricted:
            motionIssue = "步態授權未開啟：步態量測"
                + "不可用，請至系統設定開啟「健身與運動」"
        case .unavailable:
            motionIssue = "此裝置不支援步數計量："
                + "步態量測不可用"
        }
        emitStatus()
    }

    func stop() {
        guard running else { return }
        running = false
        generation += 1
        settingsVersion += 1
        locationManager?.stopUpdatingLocation()
        stopPedometer()
        vHat = nil
        peakSpeed = 0
        publishEstimate(nil)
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
        // 擷取時刻不改（CLLocation.timestamp wall）；
        // 接收記 continuous 錨點，執行時年齡＝接收
        // 年齡＋continuous 經過（睡眠/排隊不洗白）。
        let ageAtReceive = Date()
            .timeIntervalSince(loc.timestamp)
        let receivedContinuous = ContinuousClock.now()
        Task { @MainActor [weak self] in
            guard let self, self.running else { return }
            // revocation 後佇列 fix 丟棄：授權已不可用
            // 不融合、不復活 estimate。
            guard SharedLocationAuthorization.shared
                    .state.issue == nil else { return }
            let age = ageAtReceive
                + (ContinuousClock.now()
                   - receivedContinuous)
            self.handleGPS(speed: speed, speedAcc: speedAcc,
                           hAcc: hAcc, age: age)
        }
    }

    /// 羅盤校正框不在偵測中跳（Q7-4）。
    nonisolated func locationManagerShouldDisplayHeadingCalibration(
        _ manager: CLLocationManager) -> Bool {
        false
    }

    nonisolated func locationManagerDidChangeAuthorization(
        _ manager: CLLocationManager
    ) {
        // 回報共用中心去重廣播，兩消費者同步反應；
        // 本類反應在 handleAuthorization。
        Task { @MainActor in
            SharedLocationAuthorization.shared
                .noteAuthorizationChange()
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager, didFailWithError error: Error
    ) {
        // 共用失敗分類（第21項後半）：locationUnknown
        // 暫時性靠新鮮度過期回退（與 RoadAhead 同）；
        // denied 走授權路徑回報中心；其餘靠估計過期
        // 回設定步速（明示差異：RoadAhead latch 清
        // 投影，本類不 latch）。
        guard SharedLocationPolicy.failureKind(error: error)
            == .denied else { return }
        Task { @MainActor [weak self] in
            self?.locationManager?.stopUpdatingLocation()
            SharedLocationAuthorization.shared
                .noteAuthorizationChange()
        }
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
        lastFusionContinuous = nowContinuous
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
        publishEstimate(Estimate(
            speedMps: clamped,
            warningSpeedMps: min(peakSpeed + 0.5 * accuracy, 2.6),
            source: stationary ? "stationary" : source,
            accuracyMps: accuracy,
            updatedUptime: t,
            updatedContinuous: lastFusionContinuous))
        emitStatus()
    }

    /// 估計發布節流：融合每筆照算、發布合併約
    /// 5Hz；warningSpeed 較上次發布上升 >0.05
    /// 立即發布（警告只能提前，不得延遲上升）；
    /// nil 立即發布並清節流狀態。
    private func publishEstimate(_ estimate: Estimate?) {
        guard let estimate else {
            estimateTrailing?.cancel()
            estimateTrailing = nil
            pendingEstimate = nil
            lastPublishedWarningMps = nil
            lastEstimatePublishUptime = -1e9
            onEstimate?(nil)
            return
        }
        let t = now
        let rise = estimate.warningSpeedMps
            - (lastPublishedWarningMps ?? -Double.infinity)
        if rise > 0.05
            || t - lastEstimatePublishUptime >= 0.2 {
            estimateTrailing?.cancel()
            estimateTrailing = nil
            pendingEstimate = nil
            lastPublishedWarningMps =
                estimate.warningSpeedMps
            lastEstimatePublishUptime = t
            onEstimate?(estimate)
            return
        }
        pendingEstimate = estimate
        guard estimateTrailing == nil else { return }
        let delay = max(
            0, lastEstimatePublishUptime + 0.2 - t)
        let gen = generation
        let version = settingsVersion
        let lifecycle = AppLifecycleEpoch.shared.current
        estimateTrailing = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(delay * 1e9))
            guard !Task.isCancelled, let self,
                  self.generation == gen,
                  self.settingsVersion == version,
                  AppLifecycleEpoch.shared
                    .isCurrent(lifecycle),
                  let pending = self.pendingEstimate
            else {
                self?.estimateTrailing = nil
                return
            }
            self.estimateTrailing = nil
            self.pendingEstimate = nil
            self.lastPublishedWarningMps =
                pending.warningSpeedMps
            self.lastEstimatePublishUptime = self.now
            self.onEstimate?(pending)
        }
    }

    private func emitStatus(force: Bool = false) {
        // 文案與共用授權/降載/步態狀態同源：拒絕/
        // 精確關閉/過熱停 GPS/步態未授權都明示，
        // 步態量測中標明來源，不再一律「未授權，
        // 使用設定步速」掩蓋步態實際在量測（或反之）。
        // 發布節流：量化（0.1 公尺/秒）後相同不發，
        // 其餘 1Hz 合併，尾隨以當下狀態重算不送舊文。
        let state = SharedLocationAuthorization.shared.state
        let fresh = running && vHat != nil
            && fusionAgeS <= 4.0
        let freshText = fresh
            ? String(format: "%.1f 公尺/秒（%@）", vHat!,
                     now - lastGPSUptime <= 4.0
                        ? "GPS" : "步態")
            : nil
        let text: String
        switch state.issue {
        case .denied, .restricted:
            text = freshText.map {
                "自動步速：定位未授權，步態量測 \($0)"
            } ?? "自動步速：定位未授權，使用設定步速"
        case .reducedAccuracy:
            text = freshText.map {
                "自動步速：精確定位已關閉，步態量測 \($0)，"
                    + "請至系統設定開啟精確位置"
            } ?? "自動步速：精確定位已關閉，使用設定步速，"
                + "請至系統設定開啟精確位置"
        case .notDetermined:
            text = freshText.map {
                "自動步速：待授權定位，步態量測 \($0)"
            } ?? "自動步速：待授權定位"
        case nil:
            if appliedLoad?.suspended == true {
                text = freshText.map {
                    "自動步速：裝置過熱，GPS 已暫停，"
                        + "步態量測 \($0)"
                } ?? "自動步速：裝置過熱，GPS 已暫停，"
                    + "使用設定步速"
            } else if !running {
                text = "自動步速：偵測啟動後量測（GPS＋步態）"
            } else if let freshText {
                text = "自動步速：" + freshText
            } else {
                text = "自動步速：訊號不足，使用設定步速"
            }
        }
        var fullText = text
        switch motionAuthorizationState {
        case .denied, .restricted:
            fullText += "；步態未授權，請至系統設定"
                + "開啟「健身與運動」"
        case .unavailable:
            fullText += "；此裝置不支援步數計量"
        case .notDetermined:
            fullText += "；步態待授權"
        case .authorized:
            if let motionIssue {
                fullText += "；" + motionIssue
            }
        }
        guard fullText != lastStatusText else { return }
        let t = now
        if !force, t - lastStatusPublishUptime < 1.0 {
            guard statusTrailing == nil else { return }
            let delay = max(
                0, lastStatusPublishUptime + 1.0 - t)
            let version = settingsVersion
            let lifecycle = AppLifecycleEpoch.shared.current
            statusTrailing = Task { @MainActor [weak self] in
                try? await Task.sleep(
                    nanoseconds: UInt64(delay * 1e9))
                guard !Task.isCancelled, let self,
                      self.settingsVersion == version,
                      AppLifecycleEpoch.shared
                        .isCurrent(lifecycle)
                else {
                    self?.statusTrailing = nil
                    return
                }
                self.statusTrailing = nil
                self.emitStatus(force: true)
            }
            return
        }
        statusTrailing?.cancel()
        statusTrailing = nil
        lastStatusText = fullText
        lastStatusPublishUptime = t
        onStatus?(fullText)
    }
}
