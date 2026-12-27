import Foundation
import Combine
import CoreLocation
import MapKit
import AVFoundation

/// 步行導航（v1.83 核心）：MapKit 搜尋建議＋步行路線＋
/// 自建狀態機。導航只做提示（膠囊＋語音），絕不進警告/
/// 綠燈/閃避決策，警告邏輯零改。座標、目的地與路線只留
/// 記憶體：不存磁碟、不上雲（搜尋/路線請求本身送 Apple，
/// 見定位授權文案）、不進 JS、不進 log。目的地不儲存，
/// 結束/失敗/關 sheet 即清除殘留。語音播前查警告狀態
/// （注入 closure），caution/danger 中直接丟棄不補播；
/// 播音期間輪詢警告狀態，警告出現立即 stopSpeaking
/// 搶斷（警告邏輯零改）。不碰 AVAudioSession，警告音
/// 的 session 由 WarningSound 獨佔管理。不需要 heading
/// （箭頭由路線幾何算），不訂閱 heading observer。
@MainActor
final class NavigationManager: NSObject, ObservableObject,
    MKLocalSearchCompleterDelegate {

    enum State: Equatable {
        case idle
        case searching
        case routing
        case navigating
        case arrived
        case failed(String)
    }

    struct Suggestion: Identifiable, Equatable {
        var id: Int
        var title: String
        var subtitle: String
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var suggestions: [Suggestion] = []
    @Published private(set) var destinationName = ""
    @Published private(set) var instructionText = ""
    @Published private(set) var arrowText = "↑"
    @Published private(set) var distanceToTurnM: Double?
    @Published private(set) var remainingDistanceM: Double?
    @Published private(set) var remainingTimeSec: Double?
    @Published private(set) var statusText = ""
    @Published private(set) var rerouting = false
    /// 顯示用路線點（記憶體 only，結束導航即清）。地圖畫面讀這份，
    /// 不另存座標。
    @Published private(set) var displayRoute: [CLLocationCoordinate2D] = []
    /// 雷達路線投影用的最新定位與朝向。只留記憶體。
    @Published private(set) var userLatitude: Double?
    @Published private(set) var userLongitude: Double?
    @Published private(set) var userHeadingDeg: Double = 0
    /// 定位授權/精度狀態（sheet 橫幅用）：授權變更即
    /// 回流，不再停在舊文案讓人以為 GPS 沒調用。
    @Published private(set) var gpsStatusText = ""
    @Published private(set) var gpsNeedsSettings = false
    /// 語音轉彎提示（預設開，只持久化開關本身，
    /// 不存目的地/路線/座標）。
    @Published var voiceEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(voiceEnabled,
                                      forKey: "navVoiceEnabled")
            if !voiceEnabled {
                synthesizer.stopSpeaking(at: .immediate)
                stopSpeechWatch()
            }
        }
    }

    /// 警告優先閘：WarningEngine 注入，播前查
    /// caution/danger，警告中丟棄不補播。
    var warningActiveProvider: (() -> Bool)?

    var isNavigating: Bool { state == .navigating }
    var isActive: Bool {
        switch state {
        case .routing, .navigating, .arrived: return true
        case .idle, .searching, .failed: return false
        }
    }

    private let hub: LocationHub
    private let completer = MKLocalSearchCompleter()
    /// v2.00：usesApplicationAudioSession=false，語音用系統
    /// 獨立 session，不共用/啟用 App session 打斷 YouTube PiP
    /// （預設 true 會在 category 未設前以 soloAmbient 啟用）。
    private let synthesizer: AVSpeechSynthesizer = {
        let synth = AVSpeechSynthesizer()
        synth.usesApplicationAudioSession = false
        return synth
    }()
    private var completions: [MKLocalSearchCompletion] = []
    private var searchSessionOpen = false
    private var sessionActive = false
    private var latestFix: CLLocation?
    private var regionCenter: CLLocationCoordinate2D?

    private var destinationItem: MKMapItem?
    /// 等首筆新鮮 fix 才規劃（保留目的地，fix 到自動
    /// 續跑；逾時明示，不靠 forCurrentLocation 硬闖）。
    private var pendingRouteGen: Int?
    private var pendingRouteDeadline: DispatchWorkItem?
    private var pendingRouteExtensions = 0
    private var activeSearch: MKLocalSearch?
    private var activeDirections: MKDirections?
    private var generation = 0
    private var deadlineWork: DispatchWorkItem?

    // 路線模型（記憶體 only）：polyline 點＋累積長度＋
    // step 邊界（以 polyline 總長比例縮放 step 距離）。
    private struct RouteStep {
        var instruction: String
        var cumEnd: Double
    }
    private var routePoints: [CLLocationCoordinate2D] = []
    private var routeCum: [Double] = []
    private var routeSteps: [RouteStep] = []
    private var routeTotalM: Double = 0
    private var routeExpectedSec: Double = 0
    private var progressM: Double = 0
    private var currentStepIndex = 0
    private var announcedKeys: Set<String> = []
    private var lastProgressAt: TimeInterval = 0

    // 偏離證據累積：單筆 GPS 不觸發重規劃。
    private var deviationCount = 0
    private var deviationFirstAt: TimeInterval = 0
    private var lastRerouteAt: TimeInterval = -.infinity
    private var staleTimer: Timer?

    // 到達連續確認：單筆 fix 不觸發到達。
    private var arrivalCandidateCount = 0

    // 語音搶斷輪詢（僅播音期間，警告出現即停播）。
    private var speechWatchTimer: Timer?
    private var speechWatchTicks = 0
    private var speechWatchSawSpeaking = false

    private var now: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    init(hub: LocationHub) {
        self.hub = hub
        super.init()
        voiceEnabled = UserDefaults.standard
            .object(forKey: "navVoiceEnabled") as? Bool ?? true
        completer.delegate = self
        completer.resultTypes = [.pointOfInterest, .address]
        hub.addLocationObserver { [weak self] loc in
            self?.handleFix(loc)
        }
        hub.addAuthorizationObserver { [weak self] _ in
            guard let self else { return }
            self.refreshGPSStatus()
            if self.state == .searching {
                self.statusText = self.hub.isAuthorized
                    ? "輸入目的地，選建議開始步行導航"
                    : "定位未授權，導航需要定位"
            }
            self.tryPendingRoute()
        }
        hub.addErrorObserver { [weak self] code in
            self?.handleLocationError(code)
        }
    }

    /// GPS 狀態文案分開：未授權等待/已拒絕（給設定
    /// 入口）/受限制/定位服務關閉/約略定位/等待首筆。
    func refreshGPSStatus() {
        var text = ""
        var needs = false
        if !hub.locationServicesEnabled {
            text = "系統定位服務已關閉，請到設定開啟"
            needs = true
        } else {
            switch hub.authorizationStatus {
            case .notDetermined:
                text = "等待定位授權，請允許使用定位"
            case .denied:
                text = "定位已被拒絕，導航需要定位"
                needs = true
            case .restricted:
                text = "定位受系統限制，無法導航"
                needs = true
            case .authorizedWhenInUse, .authorizedAlways:
                if hub.accuracyAuthorization != .fullAccuracy {
                    text = "目前是約略定位，導航需要精確位置"
                    needs = true
                } else if let fix = latestFix,
                          isFresh(fix, within: 30),
                          fix.horizontalAccuracy >= 0,
                          fix.horizontalAccuracy <= 65 {
                    text = ""
                } else {
                    text = "GPS 定位中，等待可用位置…"
                }
            @unknown default:
                text = "定位狀態未知"
                needs = true
            }
        }
        if text != gpsStatusText { gpsStatusText = text }
        if needs != gpsNeedsSettings {
            gpsNeedsSettings = needs
        }
    }

    private func handleLocationError(_ code: CLError.Code) {
        guard sessionActive else { return }
        if code == .denied {
            refreshGPSStatus()
            if gpsStatusText.isEmpty {
                gpsStatusText = "定位不可用，請檢查定位設定"
                gpsNeedsSettings = true
            }
        } else if latestFix == nil {
            gpsStatusText = "GPS 訊號不足，定位中…"
        }
    }

    /// 有新鮮且精度可用 fix 才規劃；否則保留目的地
    /// 等待，20 秒逾時明示失敗（不吞、不假裝）。
    private func tryPendingRoute() {
        guard let gen = pendingRouteGen,
              generation == gen else { return }
        refreshGPSStatus()
        guard hub.isAuthorized,
              hub.accuracyAuthorization == .fullAccuracy,
              let fix = latestFix, isFresh(fix, within: 30),
              fix.horizontalAccuracy >= 0,
              fix.horizontalAccuracy <= 65 else { return }
        pendingRouteGen = nil
        pendingRouteDeadline?.cancel()
        pendingRouteDeadline = nil
        planRoute(gen: gen, isReroute: false)
    }

    private func waitForFixThenRoute(gen: Int) {
        if pendingRouteGen != gen {
            pendingRouteExtensions = 0
        }
        pendingRouteGen = gen
        state = .routing
        statusText = "等待 GPS 定位…"
        refreshGPSStatus()
        pendingRouteDeadline?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pendingRouteGen == gen,
                      self.generation == gen else { return }
                self.refreshGPSStatus()
                // 使用者在授權窗/系統設定處理中：不判逾時，
                // 回來後再給 20 秒（目的地保留）。
                if (self.hub.authorizationRequestPending
                    || self.gpsNeedsSettings),
                   self.pendingRouteExtensions < 6 {
                    self.pendingRouteExtensions += 1
                    self.waitForFixThenRoute(gen: gen)
                    return
                }
                self.pendingRouteGen = nil
                self.refreshGPSStatus()
                self.fail(self.gpsStatusText.isEmpty
                    ? "GPS 定位逾時，請到戶外空曠處再試"
                    : self.gpsStatusText)
            }
        }
        pendingRouteDeadline = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 20, execute: work)
        tryPendingRoute()
    }

    // MARK: - 搜尋 session（使用者手勢開啟 sheet）

    /// 開啟搜尋：使用者明確手勢才請求定位授權，
    /// 啟動 navigation consumer 收定位（搜尋偏置＋
    /// 路線起點＋導航進度共用）。
    func beginSearchSession() {
        searchSessionOpen = true
        hub.requestAuthorizationIfNeeded()
        sessionActive = true
        hub.startConsumer(.navigation)
        refreshGPSStatus()
        if state == .idle || isFailed {
            state = .searching
            statusText = hub.isAuthorized
                ? "輸入目的地，選建議開始步行導航"
                : "定位未授權，導航需要定位"
        }
    }

    /// 關閉搜尋 sheet：導航/規劃中保留 consumer，
    /// 其餘停止定位並清建議（目的地不儲存）。
    /// .searching 關 sheet 必須取消在途搜尋＋deadline
    /// 並 generation++，遲到 callback 不得復活成
    /// 無定位 consumer 的導航。
    func endSearchSession() {
        searchSessionOpen = false
        guard !isActive else { return }
        cancelInFlight()
        synthesizer.stopSpeaking(at: .immediate)
        stopSpeechWatch()
        clearRoute()
        clearSessionResidues(clearDestination: true)
        sessionActive = false
        hub.stopConsumer(.navigation)
        completer.queryFragment = ""
        suggestions = []
        completions = []
        rerouting = false
        if state == .searching || isFailed {
            state = .idle
            statusText = ""
        }
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    func updateQuery(_ query: String) {
        let q = query.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            completer.queryFragment = ""
            suggestions = []
            completions = []
            return
        }
        if state == .idle || isFailed { state = .searching }
        completer.queryFragment = q
    }

    nonisolated func completerDidUpdateResults(
        _ completer: MKLocalSearchCompleter
    ) {
        let results = completer.results
        Task { @MainActor [weak self] in
            guard let self, self.searchSessionOpen else { return }
            self.completions = results
            self.suggestions = results.enumerated().map { i, c in
                Suggestion(id: i, title: c.title,
                           subtitle: c.subtitle)
            }
        }
    }

    nonisolated func completer(
        _ completer: MKLocalSearchCompleter,
        didFailWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            guard let self, self.searchSessionOpen else { return }
            self.suggestions = []
            self.completions = []
            self.statusText = "搜尋失敗，請檢查網路後再試"
        }
    }

    // MARK: - 解析目的地＋規劃路線

    func selectSuggestion(id: Int) {
        guard completions.indices.contains(id) else { return }
        let completion = completions[id]
        let request = MKLocalSearch.Request(completion: completion)
        resolveAndRoute(request: request,
                        fallbackName: completion.title)
    }

    func searchAndStart(query: String) {
        let q = query.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = q
        request.resultTypes = [.pointOfInterest, .address]
        // 搜尋偏置只用新鮮 fix（≤30s），舊座標不外送。
        if let fix = latestFix, isFresh(fix, within: 30) {
            request.region = MKCoordinateRegion(
                center: fix.coordinate,
                latitudinalMeters: 20000,
                longitudinalMeters: 20000)
        }
        resolveAndRoute(request: request, fallbackName: q)
    }

    private func resolveAndRoute(request: MKLocalSearch.Request,
                                 fallbackName: String) {
        guard hub.authorizationStatus != .denied,
              hub.authorizationStatus != .restricted else {
            fail("定位未授權，請到系統設定開啟定位後再導航")
            return
        }
        hub.requestAuthorizationIfNeeded()
        sessionActive = true
        hub.startConsumer(.navigation)
        generation += 1
        let gen = generation
        state = .searching
        statusText = "搜尋目的地中…"
        activeSearch?.cancel()
        let search = MKLocalSearch(request: request)
        activeSearch = search
        armDeadline(gen: gen, seconds: 15) { [weak self] in
            self?.activeSearch?.cancel()
            self?.fail("搜尋逾時，請檢查網路後再試")
        }
        search.start { [weak self] response, error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else {
                    return
                }
                self.deadlineWork?.cancel()
                self.activeSearch = nil
                guard let item = response?.mapItems.first else {
                    self.fail(error == nil
                        ? "找不到目的地，請換個關鍵字"
                        : "搜尋失敗，請檢查網路後再試")
                    return
                }
                self.destinationItem = item
                self.destinationName = item.name ?? fallbackName
                // 不等 fix 就規劃是 v1.83「GPS 無法調用」
                // 主因：先等首筆新鮮 fix 再送路線請求。
                self.waitForFixThenRoute(gen: gen)
            }
        }
    }

    private func planRoute(gen: Int, isReroute: Bool) {
        guard let destinationItem else { return }
        if !isReroute {
            state = .routing
            statusText = "規劃步行路線中…"
        }
        let request = MKDirections.Request()
        guard let fix = latestFix, isFresh(fix, within: 30),
              fix.horizontalAccuracy >= 0,
              fix.horizontalAccuracy <= 65 else {
            if isReroute {
                rerouting = false
                statusText = "GPS 訊號不足，沿用原路線"
            } else {
                waitForFixThenRoute(gen: gen)
            }
            return
        }
        request.source = MKMapItem(placemark: MKPlacemark(
            coordinate: fix.coordinate))
        request.destination = destinationItem
        request.transportType = .walking
        request.requestsAlternateRoutes = false
        activeDirections?.cancel()
        let directions = MKDirections(request: request)
        activeDirections = directions
        armDeadline(gen: gen, seconds: 20) { [weak self] in
            guard let self else { return }
            self.activeDirections?.cancel()
            if isReroute {
                self.rerouting = false
                self.statusText = "重新規劃逾時，沿用原路線"
            } else {
                self.fail("路線規劃逾時，請檢查網路後再試")
            }
        }
        directions.calculate { [weak self] response, error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else {
                    return
                }
                self.deadlineWork?.cancel()
                self.activeDirections = nil
                guard let route = response?.routes.first,
                      self.adopt(route: route) else {
                    if isReroute {
                        // 失敗保留舊路線，不中斷導航。
                        self.rerouting = false
                        self.statusText =
                            "重新規劃失敗，沿用原路線"
                    } else if let mk = error as? MKError,
                              mk.code == .loadingThrottled
                                || mk.code == .serverFailure {
                        self.fail("路線服務忙碌或網路問題，請稍後再試")
                    } else {
                        self.fail("無法規劃步行路線"
                                  + "（可能太遠或無步行路徑）")
                    }
                    return
                }
                let wasReroute = isReroute
                self.rerouting = false
                self.state = .navigating
                self.startStaleTimer()
                // adopt 後 force 進度也查 fix 年齡（≤10s），
                // 舊 fix 不得觸發到達/偏離。
                if let fix = self.latestFix,
                   self.isFresh(fix, within: 10) {
                    self.updateProgress(fix: fix, force: true)
                }
                if wasReroute {
                    self.speak("已重新規劃路線")
                } else if let first = self.routeSteps.first {
                    self.speak("開始步行導航，"
                               + "全程\(Self.distanceText(self.routeTotalM))。"
                               + first.instruction)
                }
            }
        }
    }

    /// 路線入模：polyline 點＋累積長度＋step 邊界。
    /// 回 false 表示路線不可用（無 step/點太少）。
    private func adopt(route: MKRoute) -> Bool {
        let polyline = route.polyline
        let count = polyline.pointCount
        guard count >= 2, !route.steps.isEmpty,
              route.distance.isFinite, route.distance > 0 else { return false }
        let mapPoints = polyline.points()
        var points: [CLLocationCoordinate2D] = []
        points.reserveCapacity(count)
        for i in 0..<count {
            let coordinate = mapPoints[i].coordinate
            guard coordinate.latitude.isFinite,
                  coordinate.longitude.isFinite,
                  CLLocationCoordinate2DIsValid(coordinate) else { continue }
            points.append(coordinate)
        }
        guard points.count >= 2 else { return false }
        var cum: [Double] = [0]
        for i in 1..<points.count {
            let step = Self.distanceM(from: points[i - 1], to: points[i])
            guard step.isFinite else { return false }
            cum.append(cum[i - 1] + step)
        }
        guard let total = cum.last, total.isFinite, total > 0 else { return false }
        let scale = total / route.distance
        guard scale.isFinite else { return false }
        var steps: [RouteStep] = []
        var acc: Double = 0
        for step in route.steps {
            let piece = step.distance * scale
            guard piece.isFinite else { return false }
            acc += piece
            guard acc.isFinite else { return false }
            steps.append(RouteStep(
                instruction: step.instructions,
                cumEnd: min(acc, total)))
        }
        if let last = steps.last, last.cumEnd < total {
            steps[steps.count - 1].cumEnd = total
        }
        routePoints = points
        displayRoute = points
        routeCum = cum
        routeSteps = steps
        routeTotalM = total
        let expected = route.expectedTravelTime
        routeExpectedSec = (expected.isFinite && expected >= 0) ? expected : 0
        progressM = 0
        currentStepIndex = 0
        announcedKeys = []
        deviationCount = 0
        arrivalCandidateCount = 0
        remainingDistanceM = total
        remainingTimeSec = routeExpectedSec
        refreshInstruction()
        return true
    }

    // MARK: - 結束/失敗

    func endNavigation() {
        cancelInFlight()
        synthesizer.stopSpeaking(at: .immediate)
        stopSpeechWatch()
        clearRoute()
        clearSessionResidues(clearDestination: true)
        suggestions = []
        completions = []
        completer.queryFragment = ""
        rerouting = false
        state = .idle
        statusText = ""
        sessionActive = false
        searchSessionOpen = false
        hub.stopConsumer(.navigation)
        stopStaleTimer()
    }

    private func fail(_ message: String) {
        // 失敗即取消在途請求＋清路線/目的地/定位殘留，
        // 遲到 callback 不得復活；sheet 開著時 consumer
        // 保留供重試，新 fix 會重新填 latestFix。
        cancelInFlight()
        synthesizer.stopSpeaking(at: .immediate)
        stopSpeechWatch()
        clearRoute()
        clearSessionResidues(clearDestination: true)
        state = .failed(message)
        statusText = message
        rerouting = false
        if !searchSessionOpen {
            sessionActive = false
            hub.stopConsumer(.navigation)
        }
    }

    /// 取消在途搜尋/路線/deadline 並 generation++，
    /// 所有遲到 callback 以 generation 不符丟棄。
    private func cancelInFlight() {
        pendingRouteGen = nil
        pendingRouteDeadline?.cancel()
        pendingRouteDeadline = nil
        generation += 1
        deadlineWork?.cancel()
        deadlineWork = nil
        activeSearch?.cancel()
        activeDirections?.cancel()
        activeSearch = nil
        activeDirections = nil
    }

    /// 清定位/搜尋偏置殘留；clearDestination 時連
    /// 目的地一併清（到達顯示期間保留目的地名稱）。
    /// completer.region 為 non-optional struct，重置為
    /// 無效 region（0,0/span 0）即無偏置。
    private func clearSessionResidues(clearDestination: Bool) {
        latestFix = nil
        regionCenter = nil
        completer.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(
                latitude: 0, longitude: 0),
            span: MKCoordinateSpan(
                latitudeDelta: 0, longitudeDelta: 0))
        if clearDestination {
            destinationItem = nil
            destinationName = ""
        }
    }

    /// fix 新鮮度：年齡 ≤ seconds 且時間戳不在未來
    /// 5 秒以上（未來時間戳視為不可信）。
    private func isFresh(_ fix: CLLocation,
                         within seconds: TimeInterval) -> Bool {
        let age = Date().timeIntervalSince(fix.timestamp)
        return age >= -5 && age <= seconds
    }

    private func clearRoute() {
        routePoints = []
        displayRoute = []
        routeCum = []
        routeSteps = []
        routeTotalM = 0
        routeExpectedSec = 0
        progressM = 0
        currentStepIndex = 0
        announcedKeys = []
        deviationCount = 0
        arrivalCandidateCount = 0
        instructionText = ""
        distanceToTurnM = nil
        remainingDistanceM = nil
        remainingTimeSec = nil
    }

    private func armDeadline(gen: Int, seconds: TimeInterval,
                             action: @escaping () -> Void) {
        deadlineWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else {
                    return
                }
                self.generation += 1
                action()
            }
        }
        deadlineWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + seconds, execute: work)
    }

    // MARK: - 定位進度

    private func handleFix(_ loc: CLLocation) {
        guard sessionActive else { return }
        latestFix = loc
        let lat = loc.coordinate.latitude
        let lon = loc.coordinate.longitude
        if lat.isFinite, lon.isFinite,
           CLLocationCoordinate2DIsValid(loc.coordinate) {
            userLatitude = lat
            userLongitude = lon
        }
        if loc.course.isFinite, loc.course >= 0 {
            userHeadingDeg = loc.course
        }
        if !gpsStatusText.isEmpty || pendingRouteGen != nil {
            refreshGPSStatus()
        }
        tryPendingRoute()
        // 搜尋偏置區域（移動 >1km 才更新，避免連打）。
        if searchSessionOpen {
            let moved = regionCenter.map {
                Self.distanceM(from: $0, to: loc.coordinate)
            } ?? .infinity
            if moved > 1000 {
                regionCenter = loc.coordinate
                completer.region = MKCoordinateRegion(
                    center: loc.coordinate,
                    latitudinalMeters: 20000,
                    longitudinalMeters: 20000)
            }
        }
        guard state == .navigating else { return }
        updateProgress(fix: loc, force: false)
    }

    private func updateProgress(fix: CLLocation, force: Bool) {
        guard routePoints.count >= 2 else { return }
        // 過期（>10s）/未來時間戳 fix 整筆丟：不更新
        // 進度、不觸發到達/偏離，防單筆舊/跳點誤觸。
        guard isFresh(fix, within: 10) else {
            arrivalCandidateCount = 0
            if !rerouting {
                statusText = "GPS 訊號過期，導航提示可能不準"
            }
            return
        }
        if !force, now - lastProgressAt < 0.4 { return }
        lastProgressAt = now
        guard let proj = project(fix: fix) else { return }
        progressM = proj.progress
        let remaining = max(0, routeTotalM - progressM)
        remainingDistanceM = remaining
        if routeTotalM > 0, routeExpectedSec.isFinite, remaining.isFinite {
            let eta = routeExpectedSec * remaining / routeTotalM
            remainingTimeSec = eta.isFinite ? max(0, eta) : 0
        } else {
            remainingTimeSec = 0
        }

        // 到達判定：距目的地近、精度可信、進度已接近
        // 終點（防環形路線起點就靠近目的地誤觸），且
        // 連續 2 筆新鮮 fix 確認，單筆跳點不算到達。
        let destDist = destinationItem.map {
            Self.distanceM(from: fix.coordinate,
                           to: $0.placemark.coordinate)
        } ?? remaining
        let nearDestination = destDist <= 20 || remaining <= 15
        let progressGuard =
            remaining <= max(60, routeTotalM * 0.15)
        if nearDestination, progressGuard,
           fix.horizontalAccuracy >= 0,
           fix.horizontalAccuracy <= 30 {
            arrivalCandidateCount += 1
            if arrivalCandidateCount >= 2 {
                arrive()
                return
            }
        } else {
            arrivalCandidateCount = 0
        }

        // 目前 step：第一個邊界在進度之後者。
        var idx = routeSteps.count - 1
        for (i, step) in routeSteps.enumerated()
        where step.cumEnd > progressM + 2 {
            idx = i
            break
        }
        if idx != currentStepIndex {
            currentStepIndex = idx
            if idx > 0 {
                speak(routeSteps[idx].instruction)
            }
        }
        refreshInstruction()
        announceUpcomingIfNeeded()
        updateDeviation(fix: fix, perpM: proj.perp)
        refreshStatus(fix: fix)
    }

    private func refreshInstruction() {
        guard routeSteps.indices.contains(currentStepIndex)
        else { return }
        let step = routeSteps[currentStepIndex]
        distanceToTurnM = max(0, step.cumEnd - progressM)
        if currentStepIndex + 1 < routeSteps.count {
            let next = routeSteps[currentStepIndex + 1]
            instructionText = next.instruction
            arrowText = turnArrow(atCum: step.cumEnd)
        } else {
            instructionText = destinationName.isEmpty
                ? "即將到達目的地"
                : "即將到達\(destinationName)"
            arrowText = "◎"
        }
    }

    private func announceUpcomingIfNeeded() {
        guard let dist = distanceToTurnM,
              currentStepIndex + 1 < routeSteps.count,
              dist <= 80, dist > 20 else { return }
        let key = "pre-\(currentStepIndex)"
        guard !announcedKeys.contains(key) else { return }
        announcedKeys.insert(key)
        let next = routeSteps[currentStepIndex + 1]
        speak("前方\(Self.distanceText(dist))，"
              + next.instruction)
    }

    /// 偏離證據累積＋hAcc 分級：精度越差門檻越高，
    /// hAcc>50 不累積；連續 3 筆且跨 ≥8 秒才
    /// single-flight 重規劃，冷卻 30 秒，失敗保留舊路線。
    private func updateDeviation(fix: CLLocation, perpM: Double) {
        guard !rerouting else { return }
        let hAcc = fix.horizontalAccuracy
        guard hAcc >= 0, hAcc <= 50 else { return }
        let threshold: Double = hAcc <= 10 ? 25
            : (hAcc <= 25 ? 35 : 50)
        if perpM <= threshold * 0.7 {
            deviationCount = 0
            return
        }
        guard perpM > threshold else { return }
        if deviationCount == 0 { deviationFirstAt = now }
        deviationCount += 1
        guard deviationCount >= 3,
              now - deviationFirstAt >= 8,
              now - lastRerouteAt >= 30 else { return }
        deviationCount = 0
        lastRerouteAt = now
        rerouting = true
        statusText = "偏離路線，重新規劃中…"
        generation += 1
        planRoute(gen: generation, isReroute: true)
    }

    private func arrive() {
        // 取消在途 reroute/deadline 並 generation++，
        // 遲到路線 callback 不得把 arrived 打回
        // navigating。目的地名稱保留供到達顯示，
        // 定位殘留先清，結束導航再清目的地。
        cancelInFlight()
        rerouting = false
        arrivalCandidateCount = 0
        state = .arrived
        instructionText = destinationName.isEmpty
            ? "已到達目的地" : "已到達\(destinationName)"
        arrowText = "◎"
        distanceToTurnM = 0
        remainingDistanceM = 0
        remainingTimeSec = 0
        statusText = "已到達目的地，點結束關閉導航"
        clearSessionResidues(clearDestination: false)
        sessionActive = false
        hub.stopConsumer(.navigation)
        stopStaleTimer()
        speak("已到達目的地")
    }

    private func refreshStatus(fix: CLLocation) {
        if rerouting { return }
        let age = Date().timeIntervalSince(fix.timestamp)
        if age > 10 {
            statusText = "GPS 訊號過期，導航提示可能不準"
        } else if fix.horizontalAccuracy > 50
                    || fix.horizontalAccuracy < 0 {
            statusText = "GPS 精度不足，導航提示僅供參考"
        } else {
            statusText = "步行導航中（只提示，不判別障礙）"
        }
    }

    private func startStaleTimer() {
        stopStaleTimer()
        let t = Timer(timeInterval: 1, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .navigating,
                      !self.rerouting,
                      let fix = self.latestFix else { return }
                if Date().timeIntervalSince(fix.timestamp) > 10 {
                    self.statusText =
                        "GPS 訊號過期，導航提示可能不準"
                }
            }
        }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        staleTimer = t
    }

    private func stopStaleTimer() {
        staleTimer?.invalidate()
        staleTimer = nil
    }

    // MARK: - 幾何（本地 EN，公尺）

    /// 點到路線 polyline 投影：先在進度窗內找，
    /// 窗內太遠（偏離/重規劃後）才全域找。
    private func project(
        fix: CLLocation
    ) -> (progress: Double, perp: Double)? {
        func scan(windowed: Bool)
            -> (progress: Double, perp: Double)? {
            var best: (progress: Double, perp: Double)?
            for i in 0..<(routePoints.count - 1) {
                if windowed,
                   routeCum[i + 1] < progressM - 40
                    || routeCum[i] > progressM + 400 {
                    continue
                }
                let a = Self.enOffset(from: fix.coordinate,
                                      to: routePoints[i])
                let b = Self.enOffset(from: fix.coordinate,
                                      to: routePoints[i + 1])
                let dx = b.e - a.e, dy = b.n - a.n
                let len2 = dx * dx + dy * dy
                let t = len2 > 0
                    ? min(1, max(0, -(a.e * dx + a.n * dy) / len2))
                    : 0
                let px = a.e + t * dx, py = a.n + t * dy
                let perp = hypot(px, py)
                if best == nil || perp < best!.perp {
                    best = (routeCum[i]
                            + t * (routeCum[i + 1] - routeCum[i]),
                            perp)
                }
            }
            return best
        }
        if let windowed = scan(windowed: true),
           windowed.perp <= 80 {
            return windowed
        }
        return scan(windowed: false)
    }

    /// 轉彎箭頭：邊界前後各 15m 的 polyline 方位角差。
    private func turnArrow(atCum boundary: Double) -> String {
        guard let before = pointAt(cum: max(0, boundary - 15)),
              let at = pointAt(cum: boundary),
              let after = pointAt(
                cum: min(routeTotalM, boundary + 15))
        else { return "↑" }
        let inBearing = Self.bearing(from: before, to: at)
        let outBearing = Self.bearing(from: at, to: after)
        var delta = outBearing - inBearing
        while delta > 180 { delta -= 360 }
        while delta < -180 { delta += 360 }
        let a = abs(delta)
        if a < 25 { return "↑" }
        if a > 160 { return "↩" }
        if delta > 0 {
            return a < 60 ? "↗" : (a < 120 ? "→" : "↘")
        }
        return a < 60 ? "↖" : (a < 120 ? "←" : "↙")
    }

    private func pointAt(cum target: Double)
        -> CLLocationCoordinate2D? {
        guard routePoints.count >= 2 else { return nil }
        if target <= 0 { return routePoints.first }
        if target >= routeTotalM { return routePoints.last }
        for i in 0..<(routePoints.count - 1)
        where routeCum[i + 1] >= target {
            let seg = routeCum[i + 1] - routeCum[i]
            let t = seg > 0 ? (target - routeCum[i]) / seg : 0
            let a = routePoints[i], b = routePoints[i + 1]
            return CLLocationCoordinate2D(
                latitude: a.latitude
                    + t * (b.latitude - a.latitude),
                longitude: a.longitude
                    + t * (b.longitude - a.longitude))
        }
        return routePoints.last
    }

    private nonisolated static func enOffset(
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D
    ) -> (e: Double, n: Double) {
        let earthR = 6_371_000.0
        let dLat = (to.latitude - from.latitude) * Double.pi / 180
        var dLon = (to.longitude - from.longitude)
            * Double.pi / 180
        if dLon > Double.pi { dLon -= 2 * Double.pi }
        if dLon < -Double.pi { dLon += 2 * Double.pi }
        return (dLon * earthR
                * cos(from.latitude * Double.pi / 180),
                dLat * earthR)
    }

    private nonisolated static func distanceM(
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D
    ) -> Double {
        let en = enOffset(from: from, to: to)
        return hypot(en.e, en.n)
    }

    private nonisolated static func bearing(
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D
    ) -> Double {
        let en = enOffset(from: from, to: to)
        var deg = atan2(en.e, en.n) * 180 / Double.pi
        if deg < 0 { deg += 360 }
        return deg
    }

    static func distanceText(_ meters: Double) -> String {
        guard meters.isFinite, meters >= 0 else { return "—" }
        if meters < 1000 {
            let rounded = (meters / 10).rounded() * 10
            guard rounded.isFinite, rounded < Double(Int.max) else { return "—" }
            return "\(Int(rounded)) 公尺"
        }
        return String(format: "%.1f 公里", meters / 1000)
    }

    var remainingText: String {
        guard let dist = remainingDistanceM, dist.isFinite else { return "" }
        var text = "剩\(Self.distanceText(dist))"
        if let sec = remainingTimeSec, sec.isFinite, sec >= 0 {
            let minutes = (sec / 60).rounded()
            if minutes.isFinite, minutes < Double(Int.max) {
                text += " · 約 \(max(1, Int(minutes))) 分鐘"
            }
        }
        return text
    }

    // MARK: - 語音（警告優先，丟棄不補播＋播中搶斷）

    private func speak(_ text: String) {
        guard voiceEnabled, !text.isEmpty else { return }
        // 警告中（caution/danger）直接丟棄，不排隊不補播，
        // 不與警告音搶聲道；不碰 AVAudioSession。
        if warningActiveProvider?() == true { return }
        if synthesizer.isSpeaking { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(
            language: "zh-TW")
        utterance.rate = 0.52
        synthesizer.speak(utterance)
        startSpeechWatch()
    }

    /// 播音期間每 0.25s 輪詢警告狀態（只讀注入的
    /// provider，警告邏輯零改）：警告出現立即
    /// stopSpeaking 搶斷，不與警告音重疊。播完自停，
    /// 上限 80 tick（20s）防合成器未啟動時常駐輪詢。
    private func startSpeechWatch() {
        stopSpeechWatch()
        speechWatchTicks = 0
        speechWatchSawSpeaking = false
        let t = Timer(timeInterval: 0.25, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.speechWatchTicks += 1
                if self.warningActiveProvider?() == true {
                    self.synthesizer.stopSpeaking(at: .immediate)
                    self.stopSpeechWatch()
                    return
                }
                if self.synthesizer.isSpeaking {
                    self.speechWatchSawSpeaking = true
                } else if self.speechWatchSawSpeaking
                            || self.speechWatchTicks >= 80 {
                    self.stopSpeechWatch()
                }
            }
        }
        t.tolerance = 0.05
        RunLoop.main.add(t, forMode: .common)
        speechWatchTimer = t
    }

    private func stopSpeechWatch() {
        speechWatchTimer?.invalidate()
        speechWatchTimer = nil
    }
}
