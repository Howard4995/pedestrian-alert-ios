import Foundation
import CoreLocation

/// Overpass 前方車行路面（階段0：只查、只畫、視覺提醒膠囊）。
/// 安全紅線：本層 display-only，永不影響警告等級/方向/綠燈，
/// 永不壓制視覺警告；6–10m 為未偵測區，空白≠安全。
/// 開關預設關；開啟且偵測中才定位與連網，座標四捨五入
/// 小數5位（約1.1m）送 Overpass，不附帳號/裝置ID，不存軌跡。
enum RoadAhead {
    enum Parameters {
        static let queryRadiusM = 30.0
        static let displayRoadM = 10.0
        static let visionRangeM = 6.0
        static let queryMoveTriggerM = 12.0
        static let queryMinIntervalS = 8.0
        static let roadEnterM = 9.5
        static let roadExitM = 10.5
        static let corridorHalfM = 0.9
        static let parallelMaxDeg = 35.0
        static let crossMinDeg = 55.0
        static let gpsExtendMaxAccuracyM = 10.0
        static let gpsQueryMaxAccuracyM = 20.0
        static let cacheTTLNoRoadS = 120.0
        static let staleLimitS = 60.0
        static let maxSegments = 24
    }

    struct Pt: Equatable { var lat: Double; var fwd: Double }
    struct Segment: Equatable {
        var polygon: [Pt]      // lat右正、fwd前（公尺）
        var nearestM: Double
    }
    struct State: Equatable {
        var status: String = "off"   // off/waiting/ok/noRoad/poorGPS/headingUnknown/error
        var displayRangeM: Double = Parameters.visionRangeM
        var segments: [Segment] = []
        var nearestRoadM: Double? = nil
        var accuracyM: Double? = nil
        var statusText: String = "前方車路：關閉"
        static let off = State()
    }

    struct Way {
        var id: Int64
        var highway: String
        var widthM: Double
        var enu: [(e: Double, n: Double)]  // 相對查詢中心公尺
    }

    static let carHighways: Set<String> = [
        "motorway","motorway_link","trunk","trunk_link","primary",
        "primary_link","secondary","secondary_link","tertiary",
        "tertiary_link","unclassified","residential"]

    static func widthEstimate(tags: [String: String]) -> Double {
        if let w = tags["width"].flatMap(Double.init), w.isFinite {
            return min(max(w, 3), 25)
        }
        if let lanes = tags["lanes"].flatMap(Double.init),
           lanes.isFinite, lanes > 0 {
            return min(max(lanes * 3.2, 3), 25)
        }
        switch tags["highway"] ?? "" {
        case "motorway","trunk","primary": return 10
        case "secondary": return 8
        case "tertiary": return 7
        default: return 6
        }
    }

    static func accept(tags: [String: String]) -> Bool {
        guard let h = tags["highway"], carHighways.contains(h)
        else { return false }
        if tags["tunnel"] == "yes" || tags["covered"] == "yes"
            || tags["bridge"] == "yes" { return false }
        if let layer = tags["layer"].flatMap(Double.init),
           layer != 0 { return false }
        if tags["access"] == "no" || tags["access"] == "private"
            || tags["motor_vehicle"] == "no" { return false }
        return true
    }

    /// ENU（相對使用者）→ lat/fwd，headingDeg 北=0 順時針。
    static func toUser(e: Double, n: Double,
                       headingDeg: Double) -> Pt {
        let h = headingDeg * .pi / 180
        // 前向單位向量 (sin h, cos h)；右向 (cos h, -sin h)
        return Pt(lat: e * cos(h) - n * sin(h),
                  fwd: e * sin(h) + n * cos(h))
    }

    /// 依朝向即時重算：轉身只重投影快取幾何，不重查網路。
    static func evaluate(ways: [Way], userE: Double, userN: Double,
                         headingDeg: Double)
        -> (segments: [Segment], nearest: Double?) {
        var out: [Segment] = []
        var nearest: Double? = nil
        for way in ways {
            guard way.enu.count >= 2 else { continue }
            for i in 0..<(way.enu.count - 1) {
                let a = toUser(e: way.enu[i].e - userE,
                               n: way.enu[i].n - userN,
                               headingDeg: headingDeg)
                let b = toUser(e: way.enu[i + 1].e - userE,
                               n: way.enu[i + 1].n - userN,
                               headingDeg: headingDeg)
                let dx = b.lat - a.lat, dy = b.fwd - a.fwd
                let len = hypot(dx, dy)
                guard len > 0.01 else { continue }
                // 夾角：切線 vs 前向，0=平行、90=橫切
                let angle = atan2(abs(dx), abs(dy)) * 180 / .pi
                let half = way.widthM / 2
                let nx = -dy / len * half, ny = dx / len * half
                let poly = [Pt(lat: a.lat + nx, fwd: a.fwd + ny),
                            Pt(lat: b.lat + nx, fwd: b.fwd + ny),
                            Pt(lat: b.lat - nx, fwd: b.fwd - ny),
                            Pt(lat: a.lat - nx, fwd: a.fwd - ny)]
                // 前方走廊相交：多邊形 lat 跨 ±0.9 且 fwd 落 0–10.5
                let lats = poly.map(\.lat), fwds = poly.map(\.fwd)
                guard let latLo = lats.min(), let latHi = lats.max(),
                      let fwdLo = fwds.min(), let fwdHi = fwds.max(),
                      latLo <= Parameters.corridorHalfM,
                      latHi >= -Parameters.corridorHalfM,
                      fwdHi >= 0, fwdLo <= Parameters.roadExitM
                else { continue }
                // 平行道路（沿路走）不觸發；斜交須橫跨走廊
                if angle < Parameters.parallelMaxDeg { continue }
                if angle < Parameters.crossMinDeg,
                   !(latLo < -Parameters.corridorHalfM
                     && latHi > Parameters.corridorHalfM) { continue }
                let near = max(0, fwdLo)
                nearest = min(nearest ?? .infinity, near)
                // 裁剪顯示範圍 |lat|<=10、fwd -0.5–10
                let clipped = poly.map {
                    Pt(lat: min(max($0.lat, -10), 10),
                       fwd: min(max($0.fwd, -0.5),
                                Parameters.displayRoadM))
                }
                out.append(Segment(polygon: clipped, nearestM: near))
                if out.count >= Parameters.maxSegments {
                    return (out, nearest)
                }
            }
        }
        return (out, nearest)
    }
}

@MainActor
final class RoadAheadService: NSObject, CLLocationManagerDelegate {
    var onState: ((RoadAhead.State) -> Void)?
    private(set) var state = RoadAhead.State.off
    private var manager: CLLocationManager?
    private var running = false
    private var generation = 0
    private var ways: [RoadAhead.Way] = []
    private var queryCenter: CLLocationCoordinate2D?
    private var lastQueryAt: TimeInterval = -1e9
    private var lastSuccessAt: TimeInterval = -1e9
    private var lastQueryCoord: CLLocationCoordinate2D?
    private var backoffUntil: TimeInterval = 0
    private var failStreak = 0
    private var task: URLSessionDataTask?
    private var lastLoc: CLLocation?
    private var headingDeg: Double?
    private var extendedSince: TimeInterval?
    private var absentSince: TimeInterval?
    private var lastEmitAt: TimeInterval = 0
    private var now: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    func requestAuthorizationIfNeeded() {
        let m = ensureManager()
        if m.authorizationStatus == .notDetermined {
            m.requestWhenInUseAuthorization()
        }
    }
    private func ensureManager() -> CLLocationManager {
        if let manager { return manager }
        let m = CLLocationManager()
        m.delegate = self
        m.desiredAccuracy = kCLLocationAccuracyBest
        m.distanceFilter = 2
        m.headingFilter = 3
        m.pausesLocationUpdatesAutomatically = false
        m.allowsBackgroundLocationUpdates = false
        manager = m
        return m
    }
    func start() {
        guard !running else { return }
        running = true; generation += 1
        let m = ensureManager()
        if m.authorizationStatus == .authorizedWhenInUse
            || m.authorizationStatus == .authorizedAlways {
            m.startUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                m.startUpdatingHeading()
            }
        }
        emit(status: "waiting", text: "前方車路：定位中…")
    }
    func stop() {
        guard running else {
            state = .off; onState?(state); return
        }
        running = false; generation += 1
        task?.cancel(); task = nil
        manager?.stopUpdatingLocation()
        manager?.stopUpdatingHeading()
        ways = []; queryCenter = nil; lastLoc = nil
        headingDeg = nil; extendedSince = nil; absentSince = nil
        state = .off; onState?(state)
    }

    nonisolated func locationManager(
        _ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let loc = locs.last else { return }
        Task { @MainActor [weak self] in
            guard let self, self.running else { return }
            self.lastLoc = loc
            self.maybeQuery(loc)
            self.recompute()
        }
    }
    nonisolated func locationManager(
        _ m: CLLocationManager, didUpdateHeading h: CLHeading) {
        let deg = h.trueHeading >= 0 ? h.trueHeading : h.magneticHeading
        let acc = h.headingAccuracy
        Task { @MainActor [weak self] in
            guard let self, self.running, deg >= 0, acc >= 0,
                  acc <= 35 else { return }
            // 行走中 course 優先（recompute 內判斷），羅盤備援；
            // 轉身即時重投影，不重查。
            self.headingDeg = deg
            self.recompute()
        }
    }
    nonisolated func locationManagerDidChangeAuthorization(
        _ m: CLLocationManager) {
        let s = m.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self, self.running else { return }
            if s == .authorizedWhenInUse || s == .authorizedAlways {
                self.manager?.startUpdatingLocation()
                if CLLocationManager.headingAvailable() {
                    self.manager?.startUpdatingHeading()
                }
            } else if s == .denied || s == .restricted {
                self.emit(status: "error",
                          text: "前方車路：定位未授權")
            }
        }
    }

    private func maybeQuery(_ loc: CLLocation) {
        let acc = loc.horizontalAccuracy
        guard acc >= 0, acc <= RoadAhead.Parameters.gpsQueryMaxAccuracyM,
              now >= backoffUntil, task == nil,
              now - lastQueryAt >= RoadAhead.Parameters.queryMinIntervalS
        else { return }
        if let last = lastQueryCoord {
            let d = loc.distance(from: CLLocation(
                latitude: last.latitude, longitude: last.longitude))
            if d < RoadAhead.Parameters.queryMoveTriggerM,
               now - lastQueryAt < RoadAhead.Parameters.cacheTTLNoRoadS {
                return
            }
        }
        lastQueryAt = now
        lastQueryCoord = loc.coordinate
        let lat = (loc.coordinate.latitude * 1e5).rounded() / 1e5
        let lon = (loc.coordinate.longitude * 1e5).rounded() / 1e5
        let q = """
        [out:json][timeout:5][maxsize:2097152];\
        (way(around:30,\(lat),\(lon))\
        ["highway"~"^(motorway|motorway_link|trunk|trunk_link|primary|primary_link|secondary|secondary_link|tertiary|tertiary_link|unclassified|residential)$"];);\
        out geom qt;
        """
        var req = URLRequest(
            url: URL(string:
                "https://overpass-api.de/api/interpreter")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/x-www-form-urlencoded",
                     forHTTPHeaderField: "Content-Type")
        req.setValue("PedestrianAlert/0.1.2 (personal)",
                     forHTTPHeaderField: "User-Agent")
        req.httpBody = ("data=" + (q.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? ""))
            .data(using: .utf8)
        let gen = generation
        let center = CLLocationCoordinate2D(latitude: lat,
                                            longitude: lon)
        task = URLSession.shared.dataTask(with: req) {
            [weak self] data, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let retry = (resp as? HTTPURLResponse)?
                .value(forHTTPHeaderField: "Retry-After")
                .flatMap(Double.init)
            Task { @MainActor [weak self] in
                guard let self, self.running,
                      self.generation == gen else { return }
                self.task = nil
                guard code == 200, let data,
                      let parsed = Self.parse(data, center: center)
                else {
                    self.failStreak += 1
                    let wait = code == 429
                        ? max(retry ?? 60, 60)
                        : [5.0, 15, 30][min(self.failStreak - 1, 2)]
                    self.backoffUntil = self.now + wait
                    // 舊資料沿用上限60s，逾限 recompute 縮回6m
                    self.recompute()
                    return
                }
                self.failStreak = 0
                self.lastSuccessAt = self.now
                self.ways = parsed
                self.queryCenter = center
                self.recompute()
            }
        }
        task?.resume()
    }

    private static func parse(_ data: Data,
                              center: CLLocationCoordinate2D)
        -> [RoadAhead.Way]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              obj["remark"] == nil,
              let elements = obj["elements"] as? [[String: Any]]
        else { return nil }
        let cosLat = cos(center.latitude * .pi / 180)
        var out: [RoadAhead.Way] = []
        for el in elements {
            guard el["type"] as? String == "way",
                  let tags = el["tags"] as? [String: String],
                  RoadAhead.accept(tags: tags),
                  let geom = el["geometry"] as? [[String: Any]]
            else { continue }
            let enu: [(e: Double, n: Double)] = geom.compactMap {
                guard let la = $0["lat"] as? Double,
                      let lo = $0["lon"] as? Double else { return nil }
                return (e: (lo - center.longitude) * 111320 * cosLat,
                        n: (la - center.latitude) * 110540)
            }
            guard enu.count >= 2 else { continue }
            out.append(.init(
                id: (el["id"] as? NSNumber)?.int64Value ?? 0,
                highway: tags["highway"] ?? "",
                widthM: RoadAhead.widthEstimate(tags: tags),
                enu: enu))
        }
        return out
    }

    private func recompute() {
        guard running, let loc = lastLoc else { return }
        let acc = loc.horizontalAccuracy
        let age = Date().timeIntervalSince(loc.timestamp)
        // 朝向：行走 course 優先，否則羅盤
        var heading: Double? = headingDeg
        if loc.speed >= 1.0, loc.course >= 0,
           loc.courseAccuracy >= 0, loc.courseAccuracy <= 35 {
            heading = loc.course
        }
        guard acc >= 0, age <= 5 else {
            emit(status: "poorGPS", text: "前方車路：定位不佳",
                 accuracy: acc >= 0 ? acc : nil)
            return
        }
        guard let heading else {
            emit(status: "headingUnknown",
                 text: "前方車路：朝向不明，不畫道路",
                 accuracy: acc)
            return
        }
        guard let center = queryCenter,
              now - lastSuccessAt <= RoadAhead.Parameters.staleLimitS
        else {
            emit(status: "waiting", text: "前方車路：查詢中…",
                 accuracy: acc)
            return
        }
        let cosLat = cos(center.latitude * .pi / 180)
        let userE = (loc.coordinate.longitude - center.longitude)
            * 111320 * cosLat
        let userN = (loc.coordinate.latitude - center.latitude) * 110540
        let (segs, nearest) = RoadAhead.evaluate(
            ways: ways, userE: userE, userN: userN,
            headingDeg: heading)
        let hasRoad = nearest != nil
            && nearest! <= RoadAhead.Parameters.roadEnterM
        // 遲滯：進入9.5、退出10.5且消失3秒；精度>10不延伸
        let canExtend = acc <= RoadAhead.Parameters.gpsExtendMaxAccuracyM
        if hasRoad && canExtend {
            absentSince = nil
            if extendedSince == nil { extendedSince = now }
        } else if extendedSince != nil {
            if absentSince == nil { absentSince = now }
            if !canExtend || now - (absentSince ?? now) >= 3
                || (nearest ?? .infinity)
                    > RoadAhead.Parameters.roadExitM {
                extendedSince = nil; absentSince = nil
            }
        }
        let extended = extendedSince != nil
        var s = RoadAhead.State()
        s.status = hasRoad ? "ok" : "noRoad"
        s.displayRangeM = extended
            ? RoadAhead.Parameters.displayRoadM
            : RoadAhead.Parameters.visionRangeM
        s.segments = extended ? segs : []
        s.nearestRoadM = nearest
        s.accuracyM = acc
        s.statusText = hasRoad
            ? String(format: "前方約 %.0f 公尺有車道，請留意",
                     max(nearest ?? 0, 0))
            : "前方車路：未提示不代表無路口"
        if !canExtend && hasRoad {
            s.status = "poorGPS"
            s.statusText = "附近可能有車道（定位精度不足）"
            s.segments = []
            s.displayRangeM = RoadAhead.Parameters.visionRangeM
        }
        publish(s)
    }

    private func emit(status: String, text: String,
                      accuracy: Double? = nil) {
        var s = RoadAhead.State()
        s.status = status; s.statusText = text
        s.accuracyM = accuracy
        publish(s, force: true)
    }
    private func publish(_ s: RoadAhead.State, force: Bool = false) {
        // 節流發布（朝向更新頻繁），狀態變化即時
        if !force, s == state { return }
        if !force, now - lastEmitAt < 0.2,
           s.displayRangeM == state.displayRangeM,
           s.status == state.status { state = s; return }
        lastEmitAt = now
        state = s
        onState?(s)
    }
}
