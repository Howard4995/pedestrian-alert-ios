import Foundation
import CoreLocation

/// 共用定位中樞（v1.78）：自動步速與雷達地圖共用同一個
/// CLLocationManager，避免兩個 manager 各自請求授權/搶
/// heading。consumer 以 refcount 概念登記（speed/map/navigation 各
/// 一個布林），任一 consumer 需要才啟動定位更新，全部
/// 停止才停；heading 只在地圖 consumer 啟用時更新
/// （導航箭頭由路線幾何算，不需要 heading）。
///
/// 授權邊界：requestAuthorizationIfNeeded 只准由使用者
/// 開關手勢呼叫（WarningEngine 的 autoSpeedEnabled /
/// radarMapEnabled didSet），init/start 不自行彈授權窗。
/// 座標只經 callback 交給同程序 consumer：不進 JS、
/// 不進 log、不上雲（地圖 consumer 只把座標用於本機
/// MKMapSnapshotter 產圖與 EN 捲動計算，見 MapOverlay）。
@MainActor
final class LocationHub: NSObject, CLLocationManagerDelegate {
    enum Consumer {
        case speed
        case map
        case navigation
    }

    private var locationManager: CLLocationManager?
    private var speedActive = false
    private var mapActive = false
    private var navigationActive = false

    private var locationObservers: [(CLLocation) -> Void] = []
    private var headingObservers:
        [((_ trueHeading: Double, _ accuracy: Double) -> Void)] = []
    private var authorizationObservers:
        [(CLAuthorizationStatus) -> Void] = []
    private var errorObservers: [(CLError.Code) -> Void] = []
    /// 授權請求已發出且待決（彈窗期間）：inactive
    /// 豁免只認這個旗標，不認 notDetermined 本身
    /// （從未請求者永久 notDetermined，不可廢掉暫停）。
    private(set) var authorizationRequestPending = false

    var authorizationStatus: CLAuthorizationStatus {
        // ensureManager 取系統真值（建立 manager 不彈窗），
        // 不以 nil 冒充 notDetermined。
        ensureManager().authorizationStatus
    }

    /// 精確/約略定位：reducedAccuracy 時地圖無法對齊，
    /// MapOverlay 據此不產圖並明示（不請求暫時精確定位）。
    var accuracyAuthorization: CLAccuracyAuthorization {
        ensureManager().accuracyAuthorization
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorizedWhenInUse
            || authorizationStatus == .authorizedAlways
    }

    func addLocationObserver(_ observer: @escaping (CLLocation) -> Void) {
        locationObservers.append(observer)
    }

    func addHeadingObserver(
        _ observer: @escaping (_ trueHeading: Double,
                               _ accuracy: Double) -> Void) {
        headingObservers.append(observer)
    }

    func addAuthorizationObserver(
        _ observer: @escaping (CLAuthorizationStatus) -> Void) {
        authorizationObservers.append(observer)
    }

    /// 定位錯誤只傳 CLError.Code（不傳座標）：consumer
    /// 據此明示定位服務關閉/訊號不足，不再沉默吞錯。
    func addErrorObserver(
        _ observer: @escaping (CLError.Code) -> Void) {
        errorObservers.append(observer)
    }

    /// 快取值：locationServicesEnabled() 主執行緒同步
    /// IPC 可能卡 UI，只在授權請求/變更時更新。
    private(set) var locationServicesEnabled =
        CLLocationManager.locationServicesEnabled()
    func refreshLocationServicesEnabled() {
        locationServicesEnabled =
            CLLocationManager.locationServicesEnabled()
    }

    /// 唯一權限請求點：使用者把開關關→開的明確手勢。
    /// denied/restricted 不重複彈窗（系統也不會再彈），
    /// 狀態文案由 consumer 誠實顯示。
    func requestAuthorizationIfNeeded() {
        refreshLocationServicesEnabled()
        let manager = ensureManager()
        if manager.authorizationStatus == .notDetermined {
            authorizationRequestPending = true
            manager.requestWhenInUseAuthorization()
        }
        notifyAuthorization()
    }

    func startConsumer(_ consumer: Consumer) {
        switch consumer {
        case .speed: speedActive = true
        case .map: mapActive = true
        case .navigation: navigationActive = true
        }
        updateManagerState()
    }

    func stopConsumer(_ consumer: Consumer) {
        switch consumer {
        case .speed: speedActive = false
        case .map: mapActive = false
        case .navigation: navigationActive = false
        }
        updateManagerState()
    }

    private func ensureManager() -> CLLocationManager {
        if let locationManager { return locationManager }
        let manager = CLLocationManager()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.activityType = .fitness
        manager.distanceFilter = kCLDistanceFilterNone
        manager.headingFilter = 1
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
        locationManager = manager
        return manager
    }

    private func updateManagerState() {
        guard speedActive || mapActive || navigationActive else {
            locationManager?.allowsBackgroundLocationUpdates = false
            locationManager?.showsBackgroundLocationIndicator = false
            locationManager?.stopUpdatingLocation()
            locationManager?.stopUpdatingHeading()
            return
        }
        let manager = ensureManager()
        // v2.03 PiP 地圖底圖：地圖 consumer 啟用（開關開
        // 且偵測中）才允許背景定位/heading 續送，供 PiP
        // 背景捲圖與重產；地圖關/停偵測即關。需 Info.plist
        // UIBackgroundModes 含 location，否則設定即 crash。
        // 背景指示器明示（WhenInUse 背景定位誠實揭露）。
        manager.allowsBackgroundLocationUpdates = mapActive
        manager.showsBackgroundLocationIndicator = mapActive
        if isAuthorized {
            manager.startUpdatingLocation()
            if mapActive, CLLocationManager.headingAvailable() {
                manager.startUpdatingHeading()
            } else {
                manager.stopUpdatingHeading()
            }
        } else {
            manager.stopUpdatingLocation()
            manager.stopUpdatingHeading()
        }
    }

    private func notifyAuthorization() {
        let status = authorizationStatus
        for observer in authorizationObservers { observer(status) }
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
        guard let loc = locations.last else { return }
        Task { @MainActor [weak self] in
            guard let self, self.speedActive || self.mapActive || self.navigationActive
            else { return }
            for observer in self.locationObservers { observer(loc) }
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateHeading newHeading: CLHeading
    ) {
        let trueHeading = newHeading.trueHeading
        let accuracy = newHeading.headingAccuracy
        Task { @MainActor [weak self] in
            guard let self, self.mapActive else { return }
            for observer in self.headingObservers {
                observer(trueHeading, accuracy)
            }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(
        _ manager: CLLocationManager
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.authorizationStatus != .notDetermined {
                self.authorizationRequestPending = false
            }
            self.refreshLocationServicesEnabled()
            self.updateManagerState()
            self.notifyAuthorization()
        }
    }

    /// 不彈系統 heading 校準畫面（定案）：方向不足就
    /// 不顯示地圖，不打斷使用者。
    nonisolated func locationManagerShouldDisplayHeadingCalibration(
        _ manager: CLLocationManager
    ) -> Bool { false }

    nonisolated func locationManager(
        _ manager: CLLocationManager, didFailWithError error: Error
    ) {
        // 只傳錯誤碼給 consumer 明示（定位服務關閉/
        // 訊號不足），不寫 log、不傳座標。
        let code = (error as? CLError)?.code ?? .locationUnknown
        Task { @MainActor [weak self] in
            guard let self else { return }
            for observer in self.errorObservers { observer(code) }
        }
    }
}
