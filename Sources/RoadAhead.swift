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
        // 精度門檻與幾何尺度匹配：走廊半寬0.9m、顯示10m，
        // GPS誤差>5m或朝向誤差>15°時多邊形位置不可信，
        // 只給方向性提示、不畫精確多邊形、不報整數公尺。
        static let gpsExtendMaxAccuracyM = 5.0
        static let headingExtendMaxAccuracyDeg = 15.0
        static let gpsQueryMaxAccuracyM = 20.0
        static let locExpiryS = 5.0
        static let headingExpiryS = 5.0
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
        var headingDeg: Double? = nil
        var headingAccuracyDeg: Double? = nil
        var queryStatus: String = "idle"
        var updatedUptime: TimeInterval = 0
        var statusText: String = "前方車路：關閉"
        static let off = State()
    }

    struct Way {
        var id: Int64
        var highway: String
        var widthM: Double
        var enu: [(e: Double, n: Double)]  // 相對查詢中心公尺
        var isArea: Bool = false  // area:highway 路面多邊形真寬度
    }

    /// 無標籤時的等級預設寬：原預設與法規下限推估取最大值
    /// （Howard 定案）。法規下限：trunk 13（2車道×2向×3.25）、
    /// primary 12（4×3.0）、secondary 10（(3.0+2.0)×2）、
    /// tertiary/unclassified/service 5.6（2×2.8）、
    /// residential/living_street 3.5–4。_link 是匝道非主線，
    /// 取所屬等級半寬、下限 4.5m，避免主線全寬高估。
    static func defaultWidth(highway: String) -> Double {
        switch highway {
        case "trunk": return 13
        case "primary": return 12
        case "secondary": return 10
        case "tertiary": return 7
        case "unclassified", "service": return 5.6
        case "residential": return 4.5
        case "living_street": return 4
        case "trunk_link": return 6.5
        case "primary_link": return 6
        case "secondary_link": return 5
        case "tertiary_link": return 4.5
        default: return 4.5
        }
    }

    /// 法規車道寬下限：快速 3.25m、主要/次要 3.0m、
    /// 服務 2.8m；未明定等級（tertiary 以下）取 2.8m。
    static func laneWidth(highway: String) -> Double {
        switch highway {
        case "trunk", "trunk_link": return 3.25
        case "primary", "primary_link",
             "secondary", "secondary_link",
             "tertiary", "tertiary_link": return 3.0
        default: return 2.8
        }
    }

    /// 路寬：優先 OSM 實測標籤 width/est_width（可帶 "m"，真值
    /// 不與預設取大）；次 lanes × 法規車道寬，與等級預設取
    /// 較大者避免低估（lanes 常只標快車道）；都沒有才依等級
    /// 預設。預設值是估計，文案/log 誠實標示。
    static func widthEstimate(tags: [String: String]) -> Double {
        func num(_ v: String?) -> Double? {
            guard let v else { return nil }
            let t = v.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "m", with: "")
                .trimmingCharacters(in: .whitespaces)
            return Double(t)
        }
        for key in ["width:carriageway", "width", "est_width"] {
            if let w = num(tags[key]), w.isFinite, w > 0 {
                return min(max(w, 2), 25)
            }
        }
        let highway = tags["highway"] ?? tags["area:highway"] ?? ""
        let fallback = defaultWidth(highway: highway)
        var lanes = num(tags["lanes"]) ?? 0
        if lanes <= 0 {
            lanes = (num(tags["lanes:forward"]) ?? 0)
                + (num(tags["lanes:backward"]) ?? 0)
                + (num(tags["lanes:both_ways"]) ?? 0)
        }
        if lanes > 0, lanes.isFinite {
            let byLanes = lanes * laneWidth(highway: highway)
            return min(max(max(byLanes, fallback), 2.5), 25)
        }
        return fallback
    }

    // 機車可走的車行道路；高速公路與行人專用道不顯示。
    static let carHighways: Set<String> = [
        "trunk","trunk_link","primary",
        "primary_link","secondary","secondary_link","tertiary",
        "tertiary_link","unclassified","residential",
        "living_street","service"]

    static func accept(tags: [String: String]) -> Bool {
        let h = tags["highway"] ?? tags["area:highway"] ?? ""
        guard carHighways.contains(h) else { return false }
        // 雙標籤任一為排除類即拒（area 路面不得繞過）
        if let area = tags["area:highway"], !carHighways.contains(area) {
            return false
        }
        // service 只收一般巷道/社區道路，停車場內部不顯示
        if ["parking_aisle", "driveway", "emergency_access",
            "drive-through"].contains(tags["service"] ?? "") {
            return false
        }
        if tags["amenity"] == "parking" { return false }
        if tags["tunnel"] == "yes" || tags["covered"] == "yes"
            || tags["bridge"] == "yes" { return false }
        if let layer = tags["layer"].flatMap(Double.init),
           layer != 0 { return false }
        func val(_ k: String) -> String {
            (tags[k] ?? "").trimmingCharacters(in: .whitespaces)
                .lowercased()
        }
        if val("access") == "no" || val("access") == "private"
            || val("motor_vehicle") == "no"
            || val("vehicle") == "no" { return false }
        // 機車禁行/受限不顯示（含公車專用：不為 bus=yes 開例外）。
        if ["no", "private", "destination", "permit", "customers"]
            .contains(val("motorcycle")) { return false }
        if val("motorroad") == "yes" || val("motorroad") == "true"
            || val("expressway") == "yes" { return false }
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

    /// Sutherland–Hodgman：多邊形裁剪到 lat ∈ [lo, hi]。
    static func clipLat(_ poly: [Pt], lo: Double, hi: Double) -> [Pt] {
        func clip(_ pts: [Pt], keepLE: Bool, bound: Double) -> [Pt] {
            guard !pts.isEmpty else { return [] }
            var out: [Pt] = []
            for i in pts.indices {
                let cur = pts[i], prev = pts[(i + pts.count - 1) % pts.count]
                let curIn = keepLE ? cur.lat <= bound : cur.lat >= bound
                let prevIn = keepLE ? prev.lat <= bound : prev.lat >= bound
                if curIn != prevIn {
                    let t = (bound - prev.lat) / (cur.lat - prev.lat)
                    out.append(Pt(lat: bound,
                                  fwd: prev.fwd + t * (cur.fwd - prev.fwd)))
                }
                if curIn { out.append(cur) }
            }
            return out
        }
        return clip(clip(poly, keepLE: false, bound: lo),
                    keepLE: true, bound: hi)
    }

    /// 依朝向即時重算：轉身只重投影快取幾何，不重查網路。
    static func evaluate(ways: [Way], userE: Double, userN: Double,
                         headingDeg: Double)
        -> (segments: [Segment], nearest: Double?) {
        var out: [Segment] = []
        var nearest: Double? = nil
        // area:highway 路面多邊形優先：真寬度/最近邊，
        // 有多邊形命中就不用中心線估計寬度重複畫。
        for way in ways where way.isArea {
            let poly = way.enu.map {
                toUser(e: $0.e - userE, n: $0.n - userN,
                       headingDeg: headingDeg)
            }
            let clippedCorridor = Self.clipLat(
                poly, lo: -Parameters.corridorHalfM,
                hi: Parameters.corridorHalfM)
            guard let nearFwd = clippedCorridor.map(\.fwd).min(),
                  clippedCorridor.map(\.fwd).max() ?? -1 >= 0
            else { continue }
            let near = max(0, nearFwd)
            guard near <= Parameters.displayRoadM else { continue }
            nearest = min(nearest ?? .infinity, near)
            if out.count < Parameters.maxSegments {
                // JS 契約每段 ≤8 點：多邊形均勻抽稀，
                // 超限會整包驗證失敗打死警告顯示。
                let step = max(1, Int(ceil(Double(poly.count) / 8.0)))
                let sampled = stride(from: 0, to: poly.count,
                                     by: step).map { poly[$0] }
                out.append(Segment(
                    polygon: sampled.map {
                        Pt(lat: min(max($0.lat, -10), 10),
                           fwd: min(max($0.fwd, -0.5),
                                    Parameters.displayRoadM))
                    }, nearestM: near))
            }
        }
        if nearest != nil { return (out, nearest) }
        for way in ways where !way.isArea {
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
                // 平行道路（沿路走）不觸發；斜交須橫跨走廊
                let lats = poly.map(\.lat)
                guard let latLo = lats.min(), let latHi = lats.max()
                else { continue }
                if angle < Parameters.parallelMaxDeg { continue }
                if angle < Parameters.crossMinDeg,
                   !(latLo < -Parameters.corridorHalfM
                     && latHi > Parameters.corridorHalfM) { continue }
                // 最近邊：多邊形裁剪到前方走廊 ±0.9m，
                // 取裁剪後最小 fwd（離使用者最近的路面邊），
                // 不用包圍盒/全域最近點（斜交會誤報）。
                let clippedCorridor = Self.clipLat(
                    poly, lo: -Parameters.corridorHalfM,
                    hi: Parameters.corridorHalfM)
                guard let nearFwd = clippedCorridor.map(\.fwd).min(),
                      clippedCorridor.map(\.fwd).max() ?? -1 >= 0
                else { continue }
                let near = max(0, nearFwd)
                guard near <= Parameters.displayRoadM else { continue }
                nearest = min(nearest ?? .infinity, near)
                // 裁剪顯示範圍 |lat|<=10、fwd -0.5–10
                let clipped = poly.map {
                    Pt(lat: min(max($0.lat, -10), 10),
                       fwd: min(max($0.fwd, -0.5),
                                Parameters.displayRoadM))
                }
                // 顯示段數封頂，但 nearest 須掃完全部路段
                if out.count < Parameters.maxSegments {
                    out.append(Segment(polygon: clipped, nearestM: near))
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
    private var lastLocAt: TimeInterval = -1e9
    private var headingDeg: Double?
    private var headingAccuracyDeg: Double?
    private var headingAt: TimeInterval = -1e9
    private var useCourse = false
    private var expiryTimer: Timer?
    private var pendingState: RoadAhead.State?
    private var queryStatus = "idle"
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
        m.distanceFilter = kCLDistanceFilterNone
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
        // 過期計時器：靜止/GPS斷訊/羅盤停更/背景PiP時
        // 道路層過期縮回6m，不凍結冒充即時。
        expiryTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.running else { return }
                self.flushPending()
                self.recompute()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        expiryTimer = t
    }
    func stop() {
        guard running else {
            state = .off; onState?(state); return
        }
        running = false; generation += 1
        expiryTimer?.invalidate(); expiryTimer = nil
        pendingState = nil
        task?.cancel(); task = nil
        lastQueryAt = -1e9; lastSuccessAt = -1e9
        lastQueryCoord = nil; backoffUntil = 0; failStreak = 0
        queryStatus = "idle"
        manager?.stopUpdatingLocation()
        manager?.stopUpdatingHeading()
        ways = []; queryCenter = nil; lastLoc = nil
        lastLocAt = -1e9; headingDeg = nil
        headingAccuracyDeg = nil; headingAt = -1e9
        useCourse = false
        extendedSince = nil; absentSince = nil
        state = .off; onState?(state)
    }

    nonisolated func locationManager(
        _ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let loc = locs.last else { return }
        Task { @MainActor [weak self] in
            guard let self, self.running else { return }
            self.lastLoc = loc
            self.lastLocAt = self.now
            self.maybeQuery(loc)
            self.recompute()
        }
    }
    nonisolated func locationManager(
        _ m: CLLocationManager, didUpdateHeading h: CLHeading) {
        let deg = h.trueHeading >= 0 ? h.trueHeading : h.magneticHeading
        let acc = h.headingAccuracy
        Task { @MainActor [weak self] in
            guard let self, self.running, deg >= 0, acc >= 0
            else { return }
            // 羅盤精度一併記錄（延伸門檻15°，recompute把關）；
            // 轉身即時重投影，不重查。
            self.headingDeg = deg
            self.headingAccuracyDeg = acc
            self.headingAt = self.now
            self.recompute()
        }
    }
    nonisolated func locationManager(
        _ m: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.running else { return }
            self.queryStatus = "locationError"
            self.emit(status: "poorGPS",
                      text: "前方車路：定位失敗，道路層已縮回 6 公尺")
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
        queryStatus = "querying"
        lastQueryCoord = loc.coordinate
        let lat = (loc.coordinate.latitude * 1e5).rounded() / 1e5
        let lon = (loc.coordinate.longitude * 1e5).rounded() / 1e5
        let q = """
        [out:json][timeout:5][maxsize:2097152];\
        (way(around:30,\(lat),\(lon))\
        ["highway"~"^(trunk|trunk_link|primary|primary_link|secondary|secondary_link|tertiary|tertiary_link|unclassified|residential|living_street|service)$"];\
        way(around:30,\(lat),\(lon))\
        ["area:highway"~"^(trunk|trunk_link|primary|primary_link|secondary|secondary_link|tertiary|tertiary_link|unclassified|residential|living_street|service)$"];);\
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
                    self.queryStatus = "error\(code)"
                    self.backoffUntil = self.now + wait
                    // 舊資料沿用上限60s，逾限 recompute 縮回6m
                    self.recompute()
                    return
                }
                self.failStreak = 0
                self.queryStatus = "ok ways=\(parsed.count)"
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
                highway: tags["highway"] ?? tags["area:highway"] ?? "",
                widthM: RoadAhead.widthEstimate(tags: tags),
                enu: enu,
                isArea: tags["area:highway"] != nil))
        }
        return out
    }

    private func recompute() {
        guard running else { return }
        guard let loc = lastLoc else {
            emit(status: "waiting", text: "前方車路：定位中…")
            return
        }
        let acc = loc.horizontalAccuracy
        // 過期：定位回呼停更>5s（靜止/GPS斷/背景）縮回6m
        guard acc >= 0, now - lastLocAt <= RoadAhead.Parameters.locExpiryS
        else {
            extendedSince = nil; absentSince = nil
            emit(status: "poorGPS",
                 text: "前方車路：定位過期，道路層已縮回 6 公尺",
                 accuracy: acc >= 0 ? acc : nil)
            return
        }
        // 朝向：course↔羅盤遲滯（進1.2/退0.7 m/s），
        // 羅盤舊值>5s過期不用。
        if loc.speed >= 1.2 { useCourse = true }
        if loc.speed < 0.7 { useCourse = false }
        var heading: Double? = nil
        var headingAcc: Double? = nil
        if useCourse, loc.course >= 0, loc.courseAccuracy >= 0 {
            heading = loc.course; headingAcc = loc.courseAccuracy
        } else if now - headingAt <= RoadAhead.Parameters.headingExpiryS {
            heading = headingDeg; headingAcc = headingAccuracyDeg
        }
        guard let heading else {
            extendedSince = nil; absentSince = nil
            emit(status: "headingUnknown",
                 text: "前方車路：朝向不明或過期，不畫道路",
                 accuracy: acc)
            return
        }
        guard let center = queryCenter,
              now - lastSuccessAt <= RoadAhead.Parameters.staleLimitS
        else {
            extendedSince = nil; absentSince = nil
            emit(status: "waiting",
                 text: "前方車路：地圖資料過期或查詢中，維持 6 公尺",
                 accuracy: acc, heading: heading,
                 headingAcc: headingAcc)
            return
        }
        let cosLat = cos(center.latitude * .pi / 180)
        let userE = (loc.coordinate.longitude - center.longitude)
            * 111320 * cosLat
        let userN = (loc.coordinate.latitude - center.latitude) * 110540
        let (segs, nearest) = RoadAhead.evaluate(
            ways: ways, userE: userE, userN: userN,
            headingDeg: heading)
        // 顯示條件：最近邊 ≤10m（Howard 定案）
        let hasRoad = nearest != nil
            && nearest! <= RoadAhead.Parameters.displayRoadM
        // 精度分級：GPS≤5m且朝向誤差≤15°才畫精確多邊形
        // 並報最近邊距離；誤差大只提示附近有車路。
        let precise = acc <= RoadAhead.Parameters.gpsExtendMaxAccuracyM
            && (headingAcc ?? .infinity)
                <= RoadAhead.Parameters.headingExtendMaxAccuracyDeg
        if hasRoad && precise {
            absentSince = nil
            if extendedSince == nil { extendedSince = now }
        } else if extendedSince != nil {
            if absentSince == nil { absentSince = now }
            if !precise || now - (absentSince ?? now) >= 3
                || (nearest ?? .infinity)
                    > RoadAhead.Parameters.roadExitM {
                extendedSince = nil; absentSince = nil
            }
        }
        let extended = extendedSince != nil && precise && hasRoad
        var s = RoadAhead.State()
        s.status = hasRoad ? (precise ? "ok" : "poorGPS") : "noRoad"
        s.displayRangeM = extended
            ? RoadAhead.Parameters.displayRoadM
            : RoadAhead.Parameters.visionRangeM
        s.segments = extended ? segs : []
        s.nearestRoadM = precise ? nearest : nil
        s.accuracyM = acc
        s.headingDeg = heading
        s.headingAccuracyDeg = headingAcc
        s.queryStatus = queryStatus
        s.statusText = hasRoad
            ? (precise
                ? String(format:
                    "前方車路最近邊約 %.1f 公尺，請留意",
                    max(nearest ?? 0, 0))
                : "附近有車路（定位或朝向誤差較大，距離僅供參考）")
            : "前方車路：未提示不代表無路口"
        publish(s)
    }

    private func emit(status: String, text: String,
                      accuracy: Double? = nil,
                      heading: Double? = nil,
                      headingAcc: Double? = nil) {
        var s = RoadAhead.State()
        s.status = status; s.statusText = text
        s.accuracyM = accuracy
        s.headingDeg = heading
        s.headingAccuracyDeg = headingAcc
        s.queryStatus = queryStatus
        publish(s, force: true)
    }
    private func flushPending() {
        guard let pendingState else { return }
        self.pendingState = nil
        lastEmitAt = now
        var s = pendingState; s.updatedUptime = now
        state = s; onState?(s)
    }
    private func publish(_ s: RoadAhead.State, force: Bool = false) {
        // 節流發布（朝向更新頻繁），狀態變化即時
        if !force, s == state { return }
        if !force, now - lastEmitAt < 0.2,
           s.displayRangeM == state.displayRangeM,
           s.status == state.status {
            // 節流不吞最後一筆：存 pending，計時器補送
            pendingState = s; return
        }
        pendingState = nil
        lastEmitAt = now
        var out = s; out.updatedUptime = now
        state = out
        onState?(out)
    }
}
