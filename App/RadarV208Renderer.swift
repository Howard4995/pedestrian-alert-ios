import SwiftUI
import simd

/// 主執行緒從 WarningEngine 拷出的雷達畫面值。Canvas
/// 繪圖閉包是 nonisolated，只能讀這份快照，不可再碰引擎。
struct RadarV208Snapshot {
    var isRunning: Bool
    var state: WarningState
    var phoneHeightM: Double
    var longEdgeFovDeg: Double
    var tiltBiasDeg: Double
    var geometryCalibrated: Bool
    var geometryCalibrationRecord: GeometryCalibration?
    var currentFovKnowledge: FOVKnowledge
    var tiltDeg: Double
    var rollDeg: Double
    var degradedReasons: [String]
    var warnTargetId: String?
    var nearestId: String?
    var obstacles: [Obstacle]
    var sideWalls: SideWallDetector.Pair
    var memoryGrid: Data?
    var memoryW: Int
    var memoryH: Int
    var memoryCellM: Double
    var memoryVersion: Int
    var memoryHeightGrid: Data?
    var memorySeq: Int64
    var memoryStaticMask: Data?

    @MainActor
    init(engine: WarningEngine, includeMemory: Bool = true) {
        isRunning = engine.isRunning
        state = engine.state
        phoneHeightM = engine.phoneHeightM
        longEdgeFovDeg = engine.longEdgeFovDeg
        tiltBiasDeg = engine.tiltBiasDeg
        geometryCalibrated = engine.geometryCalibrated
        geometryCalibrationRecord = engine.geometryCalibrationRecord
        currentFovKnowledge = engine.currentFovKnowledge
        tiltDeg = engine.tiltDeg
        rollDeg = engine.rollDeg
        degradedReasons = engine.degradedReasons
        warnTargetId = engine.warnTargetId
        nearestId = engine.nearestId
        obstacles = engine.obstacles
        sideWalls = engine.sideWalls
        // Canvas 走路舞台改由 Metal 畫記憶；full／overlay
        // 後備路徑才拷柵格。
        if includeMemory {
            let cloud = CloudGaussianClient.shared.displaySnapshot()
            memoryGrid = cloud.memoryData
            memoryW = cloud.memoryW
            memoryH = cloud.memoryH
            memoryCellM = cloud.memoryCellM
            memoryVersion = cloud.memoryVersion
            memoryHeightGrid = cloud.memoryHeightData
            memorySeq = cloud.memorySeq
            memoryStaticMask = cloud.memoryStaticMask
        } else {
            memoryGrid = nil
            memoryW = 0
            memoryH = 0
            memoryCellM = 0.1
            memoryVersion = 0
            memoryHeightGrid = nil
            memorySeq = 0
            memoryStaticMask = nil
        }
    }
}

enum RadarV208Pass {
    case full
    case base
    case overlay
    case overlayPeople
    case overlayChrome
}

/// v2.08 `drawBev3D` 雷達內部：同一套相機、錨定、距離圈、
/// 行人模型、雲端點雲與距離／未知距離標籤。顯示 only。
/// 全部靜態方法只讀 `RadarV208Snapshot`，可在 Canvas 閉包呼叫。
enum RadarV208 {
    static let rangeM: Double = 8
    static let corridorHalf: Double = 0.3

    struct Camera {
        var mvp: [Double]
        var width: Double
        var height: Double

        func project(_ x: Double, _ y: Double, _ z: Double) -> CGPoint? {
            let cx = mvp[0] * x + mvp[4] * y + mvp[8] * z + mvp[12]
            let cy = mvp[1] * x + mvp[5] * y + mvp[9] * z + mvp[13]
            let cw = mvp[3] * x + mvp[7] * y + mvp[11] * z + mvp[15]
            guard cw > 0 else { return nil }
            return CGPoint(
                x: (cx / cw * 0.5 + 0.5) * width,
                y: (0.5 - cy / cw * 0.5) * height)
        }
    }

    static func radarRefH(w: Double, h: Double) -> Double {
        h > w ? w * 0.97 : h
    }

    static func radarTopOffset(w: Double, h: Double) -> Double {
        h > w ? max(0, h - w * 1.173) : 0
    }

    static func makeCamera(width: Double, height: Double) -> Camera {
        let w = max(width, 1)
        let h = max(height, 1)
        let href = radarRefH(w: w, h: h)
        var mvp = matMul(
            matPerspective(fovY: 50 * .pi / 180,
                           aspect: w / max(1, href),
                           near: 0.1, far: 60),
            matLookAt(eye: [0, 3.6, 3.2],
                      center: [0, 0, -2.4],
                      up: [0, 1, 0]))
        let anchorA = href / h
        let anchorB = 1 - anchorA - 2 * radarTopOffset(w: w, h: h) / h
        for mc in 0..<4 {
            mvp[mc * 4 + 1] = anchorA * mvp[mc * 4 + 1]
                + anchorB * mvp[mc * 4 + 3]
        }
        // v2.25 雷達區向後擴張到整個底邊：直式整體上移
        // （必要時等比縮小），視角比例不改變——前後同
        // 透視、同格距，鏡像 -10m 恰落底邊。橫式 PiP 不動。
        if h > w {
            let cam0 = Camera(mvp: mvp, width: w, height: h)
            if let origin = cam0.project(0, 0, 0),
               let front10 = cam0.project(0, 0, -10) {
                let rear10Y = 2 * origin.y - front10.y
                let a = min(1, (h - 18) / max(1, rear10Y - front10.y))
                let b = (h - 10) - a * rear10Y
                for mc in 0..<4 {
                    mvp[mc * 4] *= a
                    mvp[mc * 4 + 1] = a * mvp[mc * 4 + 1]
                        + ((1 - a) - 2 * b / h) * mvp[mc * 4 + 3]
                }
            }
        }
        return Camera(mvp: mvp, width: w, height: h)
    }

    static func matMul(_ a: [Double], _ b: [Double]) -> [Double] {
        var o = Array(repeating: 0.0, count: 16)
        for c in 0..<4 {
            for r in 0..<4 {
                var s = 0.0
                for k in 0..<4 { s += a[k * 4 + r] * b[c * 4 + k] }
                o[c * 4 + r] = s
            }
        }
        return o
    }

    static func matPerspective(fovY: Double, aspect: Double,
                               near: Double, far: Double) -> [Double] {
        let f = 1 / tan(fovY / 2)
        let nf = 1 / (near - far)
        return [f / aspect, 0, 0, 0,
                0, f, 0, 0,
                0, 0, (far + near) * nf, -1,
                0, 0, 2 * far * near * nf, 0]
    }

    static func matLookAt(eye: [Double], center: [Double],
                          up: [Double]) -> [Double] {
        func sub(_ a: [Double], _ b: [Double]) -> [Double] {
            [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
        }
        func cross(_ a: [Double], _ b: [Double]) -> [Double] {
            [a[1] * b[2] - a[2] * b[1],
             a[2] * b[0] - a[0] * b[2],
             a[0] * b[1] - a[1] * b[0]]
        }
        func norm(_ a: [Double]) -> [Double] {
            let l = hypot(a[0], hypot(a[1], a[2]))
            let d = l == 0 ? 1 : l
            return [a[0] / d, a[1] / d, a[2] / d]
        }
        let z = norm(sub(eye, center))
        let x = norm(cross(up, z))
        let y = cross(z, x)
        return [x[0], y[0], z[0], 0,
                x[1], y[1], z[1], 0,
                x[2], y[2], z[2], 0,
                -(x[0] * eye[0] + x[1] * eye[1] + x[2] * eye[2]),
                -(y[0] * eye[0] + y[1] * eye[1] + y[2] * eye[2]),
                -(z[0] * eye[0] + z[1] * eye[1] + z[2] * eye[2]), 1]
    }

    struct ThinBox {
        var w: Double
        var h: Double
        var d: Double
        var safetyHalf: Double?
    }

    static func thinBoxDims(_ o: Obstacle) -> ThinBox {
        let safetyHalf = min(max(o.halfWidth, 0), 3.4)
        if let heightM = o.heightM {
            return ThinBox(w: min(max(o.widthM ?? 0.3, 0.15), 8),
                           h: min(max(heightM, 0.15), 3),
                           d: 0.15, safetyHalf: safetyHalf)
        }
        var measured = o.widthM
        if o.superClass == .unknown, let m = measured {
            measured = min(max(m * 0.35, 0.15), 0.6)
        }
        switch o.superClass {
        case .vehicle:
            return ThinBox(w: min(max(measured ?? 0.45, 0.15), 4),
                           h: 1.55, d: 0.55, safetyHalf: safetyHalf)
        case .person:
            return ThinBox(w: min(max(measured ?? 0.45, 0.15), 0.6),
                           h: 1.7, d: 0.30, safetyHalf: safetyHalf)
        case .static:
            let sw = min(max(measured ?? 0.45, 0.15), 4)
            return ThinBox(w: sw, h: min(max(sw, 0.15), 1.9),
                           d: 0.30, safetyHalf: safetyHalf)
        case .unknown:
            return ThinBox(
                w: measured == nil ? 0.45 : min(max(measured!, 0.15), 4),
                h: 1.25, d: 0.30, safetyHalf: safetyHalf)
        }
    }

    static func place(_ o: Obstacle, latOverride: Double?,
                      distOverride: Double?) -> (lat: Double, dist: Double) {
        if o.heightM != nil, let d = distOverride ?? o.dist {
            return (min(max(latOverride ?? o.lat ?? 0, -3.4), 3.4),
                    min(max(d, 0.3), rangeM))
        }
        if o.tooClose {
            let br = min(max(o.bearing, -60), 60) * .pi / 180
            return (sin(br) * 0.9, cos(br) * 0.9)
        }
        if distOverride == nil && o.dist == nil {
            let a2 = min(max(o.bearing * .pi / 180, -1.05), 1.05)
            return (sin(a2) * rangeM, cos(a2) * rangeM)
        }
        let dist = min(distOverride ?? o.dist ?? rangeM, rangeM)
        var lat = latOverride ?? o.lat
            ?? sin(min(max(o.bearing, -60), 60) * .pi / 180) * dist
        lat = min(max(lat, -3.4), 3.4)
        return (lat, dist)
    }

    static func personColor(_ o: Obstacle, gateReady: Bool,
                            green: Bool) -> Color {
        if !gateReady { return Color(hex: 0xBFC6CD) }
        switch o.level {
        case .danger: return Color(hex: 0xC2452D)
        case .caution: return Color(hex: 0xD99A2B)
        default: return green ? Color(hex: 0x2E9E57) : Color(hex: 0x8A939E)
        }
    }

    private static let ringLock = NSLock()
    private static var ringCacheKey = ""
    private static var ringCache: [[Double]]?
    private static var ringCacheValid = false

    static func visibleRing(snapshot: RadarV208Snapshot) -> [[Double]]? {
        let key = ringCacheKey(for: snapshot)
        ringLock.lock()
        if ringCacheValid, ringCacheKey == key {
            let cached = ringCache
            ringLock.unlock()
            return cached
        }
        ringLock.unlock()
        let built = buildVisibleRing(snapshot: snapshot)
        ringLock.lock()
        ringCacheKey = key
        ringCache = built
        ringCacheValid = true
        ringLock.unlock()
        return built
    }

    private static func ringCacheKey(for snapshot: RadarV208Snapshot)
        -> String {
        let cal = snapshot.geometryCalibrationRecord
        return [
            snapshot.isRunning ? "1" : "0",
            snapshot.state.gateReady ? "1" : "0",
            String(format: "%.3f", snapshot.phoneHeightM),
            String(format: "%.3f", snapshot.longEdgeFovDeg),
            String(format: "%.3f", snapshot.tiltBiasDeg),
            snapshot.geometryCalibrated ? "1" : "0",
            String(describing: snapshot.currentFovKnowledge),
            String(format: "%.2f", snapshot.tiltDeg),
            String(format: "%.2f", snapshot.rollDeg),
            String(format: "%.3f", cal?.tiltBiasDeg ?? -999),
            String(format: "%.3f", cal?.longEdgeFovDeg ?? -999),
            String(format: "%.3f", cal?.phoneHeightM ?? -999),
            cal?.isVerified == true ? "1" : "0"
        ].joined(separator: "|")
    }

    private static func buildVisibleRing(snapshot: RadarV208Snapshot)
        -> [[Double]]? {
        guard snapshot.isRunning, snapshot.state.gateReady else { return nil }
        func fin3(_ x: Double) -> Double {
            x.isFinite ? (x * 1000).rounded() / 1000 : 0
        }
        var geo = GroundGeometry(config: GeometryConfig(
            phoneHeightM: snapshot.phoneHeightM,
            longEdgeFovDeg: snapshot.longEdgeFovDeg,
            tiltBiasDeg: snapshot.tiltBiasDeg,
            calibrated: snapshot.geometryCalibrated,
            calibration: snapshot.geometryCalibrationRecord,
            fovKnowledge: snapshot.currentFovKnowledge))
        geo.streamWidth = 720
        geo.streamHeight = 1280
        var left: [[Double]] = []
        var right: [[Double]] = []
        var d = 0.2
        while d <= rangeM + 0.001 {
            let dist = min(d, rangeM)
            guard let range = geo.visibleLatRangeM(
                atForwardM: dist, tiltDeg: snapshot.tiltDeg,
                rollDeg: snapshot.rollDeg) else {
                if left.isEmpty { d += 0.2; continue }
                break
            }
            let inset = max(0.05, (range.right - range.left) * 0.03)
            guard range.right - range.left > inset * 2 else {
                if left.isEmpty { d += 0.2; continue }
                break
            }
            left.append([fin3(range.left + inset), fin3(dist)])
            right.append([fin3(range.right - inset), fin3(dist)])
            d += 0.2
        }
        guard left.count >= 2 else { return nil }
        return left + right.reversed()
    }
}

private extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: alpha)
    }
}

extension RadarV208 {
    static func draw(
        context: GraphicsContext,
        size: CGSize,
        snapshot: RadarV208Snapshot,
        stale: Bool,
        marks: [String: WalkingRadarMark],
        showsMapGround: Bool = false,
        pass: RadarV208Pass = .full,
        ring precomputedRing: [[Double]]? = nil
    ) {
        let cam = makeCamera(width: size.width, height: size.height)
        let ring = precomputedRing ?? visibleRing(snapshot: snapshot)
        var coverM = rangeM
        if let ring {
            coverM = min(ring.map { $0[1] }.max() ?? 0, rangeM)
        }
        let green = snapshot.isRunning && !stale
            && snapshot.state.level == .clear
            && snapshot.state.gateReady
            && snapshot.degradedReasons.isEmpty

        if pass == .full || pass == .base {
            if !showsMapGround {
                context.fill(Path(CGRect(origin: .zero, size: size)),
                             with: .color(Color(hex: 0x1d1d1f)))
            }
            if !showsMapGround {
                fillGround(context: context, cam: cam)
            }
            if let ring, ring.count >= 3, !showsMapGround {
                fillVisible(context: context, cam: cam, ring: ring)
            }
            if ring != nil {
                fillCorridor(context: context, cam: cam, coverM: coverM)
            }
            drawRings(context: context, cam: cam, coverM: ring == nil ? 0 : coverM)
            if ring != nil {
                drawRearGround(context: context, cam: cam)
            }
        }

        if pass == .base { return }

        if pass != .overlayChrome, snapshot.isRunning, !stale {
            let targetId = snapshot.warnTargetId ?? snapshot.nearestId
            let ordered = snapshot.obstacles.sorted {
                ($0.dist ?? 99) > ($1.dist ?? 99)
            }
            for obstacle in ordered where obstacle.superClass == .person {
                let mark = marks[obstacle.id]
                drawPerson(context: context, cam: cam, obstacle: obstacle,
                           lat: mark?.lat, dist: mark?.dist,
                           gateReady: snapshot.state.gateReady,
                           green: green,
                           isTarget: obstacle.id == targetId)
            }
        }

        if pass == .overlayPeople { return }

        // overlay／full 仍走 Canvas 記憶，走路舞台改由 Metal 畫。
        if pass != .overlayChrome {
            drawMemory(context: context, cam: cam, snapshot: snapshot)
        }
        drawEgo(context: context, cam: cam)
        drawLabels(context: context, cam: cam, snapshot: snapshot,
                   stale: stale, ring: ring, coverM: coverM,
                   marks: marks, green: green)
    }

    private static func fillGround(context: GraphicsContext,
                                   cam: Camera) {
        fillQuad(context, cam,
                 [-14, 0, 3], [14, 0, 3], [80, 0, -120], [-80, 0, -120],
                 Color(hex: 0x1d1d1f))
    }

    private static func fillVisible(context: GraphicsContext,
                                    cam: Camera, ring: [[Double]]) {
        guard ring.count >= 3 else { return }
        var path = Path()
        guard let first = cam.project(ring[0][0], 0.012, -ring[0][1])
        else { return }
        path.move(to: first)
        for pt in ring.dropFirst() {
            guard let p = cam.project(pt[0], 0.012, -pt[1]) else { continue }
            path.addLine(to: p)
        }
        path.closeSubpath()
        context.fill(path, with: .color(Color(hex: 0x3A3A3C)))
    }

    private static func fillCorridor(context: GraphicsContext,
                                     cam: Camera, coverM: Double) {
        fillQuad(context, cam,
                 [-corridorHalf, 0.025, 0], [corridorHalf, 0.025, 0],
                 [corridorHalf, 0.025, -coverM],
                 [-corridorHalf, 0.025, -coverM],
                 Color(hex: 0x9CC4E8, alpha: 0.55))
    }

    // v2.30 Howard：灰色條紋取消（前方）

    private static func drawRings(context: GraphicsContext,
                                  cam: Camera, coverM: Double) {
        for d in 1...8 {
            if Double(d) > rangeM { continue }
            if coverM > 0, Double(d) > coverM { continue }
            var path = Path()
            var started = false
            var a = -70.0
            while a <= 70 {
                let rad = a * .pi / 180
                let x = sin(rad) * Double(d)
                let z = -cos(rad) * Double(d)
                if let pt = cam.project(x, 0.03, z) {
                    if started { path.addLine(to: pt) }
                    else { path.move(to: pt); started = true }
                }
                a += 5
            }
            context.stroke(path,
                           with: .color(Color.white.opacity(0.16)),
                           lineWidth: 1.2)
        }
    }

    /// v2.27 前後同平面（Howard：從上而下延伸的直線，
    /// 他們在同個平面）：後方不再正射/鏡像，地面、格線、
    /// 走廊、記憶柱全部用與前方完全相同的 cam.project
    /// 投影同一地面平面向後延伸（z>0）。縱向牆線因此是
    /// 一條從前方連續延伸到後方的直線，交界不折、不跳。
    /// 相機 eye 在原點後 3.2m，後方畫到 fwd -3m
    /// （顯示多少不重要，直線重要），自然填滿底邊。
    static var rearPlaneM: Double { 3.0 }

    private static func drawRearGround(context: GraphicsContext,
                                       cam: Camera) {
        // 同平面地面向後延伸到整個底邊
        // v2.31 Howard：下面區塊顏色與上方地面/背景統一
        // （0x1d1d1f），不再是獨立灰色區塊。
        fillQuad(context, cam,
                 [-2.5, 0.02, 0], [2.5, 0.02, 0],
                 [2.5, 0.02, rearPlaneM], [-2.5, 0.02, rearPlaneM],
                 Color(hex: 0x1d1d1f))
        fillQuad(context, cam,
                 [-corridorHalf, 0.025, 0], [corridorHalf, 0.025, 0],
                 [corridorHalf, 0.025, rearPlaneM],
                 [-corridorHalf, 0.025, rearPlaneM],
                 Color(hex: 0x9CC4E8, alpha: 0.55))
        // v2.30 後方同樣無灰色條紋
    }

    private static func drawPerson(
        context: GraphicsContext, cam: Camera, obstacle: Obstacle,
        lat: Double?, dist: Double?, gateReady: Bool, green: Bool,
        isTarget: Bool
    ) {
        let dims = thinBoxDims(obstacle)
        let placed = place(obstacle, latOverride: lat, distOverride: dist)
        let color = personColor(obstacle, gateReady: gateReady, green: green)
        let bandHalf = dims.safetyHalf ?? dims.w / 2
        fillQuad(context, cam,
                 [placed.lat - bandHalf, 0.035, -placed.dist],
                 [placed.lat + bandHalf, 0.035, -placed.dist],
                 [placed.lat + bandHalf, 0.035, -placed.dist - dims.d],
                 [placed.lat - bandHalf, 0.035, -placed.dist - dims.d],
                 Color(hex: 0x3A4652,
                       alpha: obstacle.widthTruncated ? 0.14 : 0.28))
        let centerDist = placed.dist + dims.d / 2
        if obstacle.heightM != nil {
            drawBox(context, cam, cx: placed.lat, y0: 0, cz: -centerDist,
                    w: dims.w, h: dims.h, d: dims.d, color: color)
        } else {
            let pw = dims.w
            drawBox(context, cam, cx: placed.lat - pw * 0.24, y0: 0,
                    cz: -centerDist, w: pw * 0.33, h: 0.8, d: 0.18,
                    color: color)
            drawBox(context, cam, cx: placed.lat + pw * 0.24, y0: 0,
                    cz: -centerDist, w: pw * 0.33, h: 0.8, d: 0.18,
                    color: color)
            drawBox(context, cam, cx: placed.lat, y0: 0.8,
                    cz: -centerDist, w: pw, h: 0.6, d: 0.24,
                    color: color)
            drawBox(context, cam, cx: placed.lat, y0: 1.42,
                    cz: -centerDist, w: 0.26, h: 0.28, d: 0.26,
                    color: color)
        }
        if isTarget, gateReady {
            let e = dims.w / 2 + 0.03
            strokeLine(context, cam,
                       [placed.lat - e, dims.h + 0.04, -centerDist],
                       [placed.lat + e, dims.h + 0.04, -centerDist],
                       Color(hex: 0x111113), width: 1.6)
        }
    }

    /// v2.19 記憶幽靈（CGM1 v3 世界座標3D重建，前後10m）：實心圓點（與點陣同形狀），
    /// v2.23 顏色與即時高斯點陣同一套高度色階（見 memoryColor），
    /// display-only，不判綠不告警。前方 fwd[0,10] 沿主雷達
    /// 透視；身後 fwd[-3,0) 同平面同投影向後延伸
    /// （v2.27），不動原點/眼高/比例。
    /// v1 舊後端（200x200 fwd[0,10)）照舊幾何。
    /// v2.24 前/後各 1500 點額度（舊版共用額度，身後
    /// 被前方吃光只剩幾點）。
    /// v2.25 後方不再是獨立條帶：原雷達梯形向後鏡像
    /// 擴張（drawRearGround），身後點落同一地面、同
    /// v2.26 後方無距離標籤；v2.27 前後同平面同投影，
    /// 牆從上而下是一條連續直線延伸。
    private struct MemoryPaint {
        var seq: Int64
        var live: Bool
        var width: Int
        var height: Int
        var strokes: [(Path, Color)]
        var fills: [(Path, Color)]
    }

    private static let memoryLock = NSLock()
    private static var memoryPaint: MemoryPaint?

    private static func drawMemory(context: GraphicsContext,
                                   cam: Camera,
                                   snapshot: RadarV208Snapshot) {
        let live = snapshot.isRunning && snapshot.memoryGrid != nil
            && snapshot.memoryW > 0 && snapshot.memoryH > 0
        let width = Int(cam.width.rounded())
        let height = Int(cam.height.rounded())
        memoryLock.lock()
        if !live {
            memoryPaint = nil
            memoryLock.unlock()
            return
        }
        if let cached = memoryPaint,
           cached.seq == snapshot.memorySeq,
           cached.live,
           cached.width == width,
           cached.height == height {
            memoryLock.unlock()
            paintMemory(context: context, paint: cached)
            return
        }
        memoryLock.unlock()
        let built = buildMemoryPaint(cam: cam, snapshot: snapshot,
                                     width: width, height: height)
        memoryLock.lock()
        memoryPaint = built
        memoryLock.unlock()
        if let built {
            paintMemory(context: context, paint: built)
        }
    }

    private static func paintMemory(context: GraphicsContext,
                                    paint: MemoryPaint) {
        for (path, color) in paint.strokes {
            context.stroke(path, with: .color(color), lineWidth: 1.2)
        }
        for (path, color) in paint.fills {
            context.fill(path, with: .color(color))
        }
    }

    private static func buildMemoryPaint(
        cam: Camera, snapshot: RadarV208Snapshot,
        width: Int, height: Int
    ) -> MemoryPaint? {
        guard snapshot.memoryGrid != nil else { return nil }
        let drawCells = Self.memoryDrawCells(
            grid: snapshot.memoryGrid,
            heightGrid: snapshot.memoryHeightGrid,
            memoryW: snapshot.memoryW,
            memoryH: snapshot.memoryH,
            memoryCellM: snapshot.memoryCellM,
            memoryVersion: snapshot.memoryVersion,
            staticMask: snapshot.memoryStaticMask)
        // v2.39 §15.3 靜態牆面（Canvas fallback，與
        // Metal 共用 memoryWallQuads 幾何）：淺灰連續
        // 面先畫，unknown/dynamic 點柱照舊畫在其上；
        // static cell 已自 drawCells 排除，不重複畫點。
        var wallPath = Path()
        for quad in Self.memoryWallQuads(
            grid: snapshot.memoryGrid,
            heightGrid: snapshot.memoryHeightGrid,
            staticMask: snapshot.memoryStaticMask,
            memoryW: snapshot.memoryW,
            memoryH: snapshot.memoryH,
            memoryCellM: snapshot.memoryCellM,
            memoryVersion: snapshot.memoryVersion) {
            guard let bl = cam.project(quad.lat0, 0.02, -quad.fwd),
                  let br = cam.project(quad.lat1, 0.02, -quad.fwd),
                  let tr = cam.project(quad.lat1, quad.h, -quad.fwd),
                  let tl = cam.project(quad.lat0, quad.h, -quad.fwd),
                  [bl, br, tr, tl].allSatisfy({
                      abs($0.x - cam.width / 2) < cam.width
                          && $0.y > -cam.height
                          && $0.y < cam.height + 50
                  }) else { continue }
            wallPath.move(to: bl)
            wallPath.addLine(to: br)
            wallPath.addLine(to: tr)
            wallPath.addLine(to: tl)
            wallPath.closeSubpath()
        }
        var segments: [(CGPoint, CGPoint, Int)] = []
        var dotList: [(CGPoint, CGFloat, Int)] = []
        var colors: [Int: Color] = [:]
        for cellPt in drawCells {
            let pt: CGPoint?
            let s: CGFloat
            // 與即時高斯同色：高度色階 + 距離淡化（柱線取
            // 即時柱身子點 yl 平均，圓點取柱頂子點 yl）。
            let dist = abs(cellPt.fwd)
            let lineC = memoryColor(code: cellPt.code,
                                    dist: dist, top: false)
            let dotC = memoryColor(code: cellPt.code,
                                   dist: dist, top: true)
            colors[lineC.key] = lineC.color
            colors[dotC.key] = dotC.color
            // v2.27 前後同平面同投影：fwd 正負都用同一
            // cam.project，牆柱從前方直線延伸到後方；
            // 後方超過 -3m 不畫（顯示多少不重要）。
            if cellPt.fwd < -Self.rearPlaneM { continue }
            pt = cam.project(cellPt.lat, cellPt.h, -cellPt.fwd)
            if cellPt.h > 0.12,
               let base = cam.project(cellPt.lat, 0.02,
                                      -cellPt.fwd),
               let top = pt,
               // 近 eye 高柱投影爆座標防 streak 長線
               abs(top.x - cam.width / 2) < cam.width,
               top.y > -cam.height, top.y < cam.height + 50,
               abs(base.x - cam.width / 2) < cam.width,
               base.y > -50, base.y < cam.height + 50 {
                segments.append((base, top, lineC.key))
            }
            s = 5
            guard let pt, pt.x > -10, pt.x < cam.width + 10,
                  pt.y > -10, pt.y < cam.height + 10
            else { continue }
            // 與即時點陣同形狀同顏色：實心圓點
            dotList.append((pt, s, dotC.key))
        }
        var linePaths: [Int: Path] = [:]
        for (a, b, key) in segments {
            var p = linePaths[key] ?? Path()
            p.move(to: a)
            p.addLine(to: b)
            linePaths[key] = p
        }
        var strokes: [(Path, Color)] = []
        for (key, p) in linePaths {
            guard let color = colors[key] else { continue }
            strokes.append((p, color))
        }
        var dotPaths: [Int: Path] = [:]
        for (pt, s, key) in dotList {
            var p = dotPaths[key] ?? Path()
            p.addEllipse(in: CGRect(x: pt.x - s / 2,
                                    y: pt.y - s / 2,
                                    width: s, height: s))
            dotPaths[key] = p
        }
        var fills: [(Path, Color)] = []
        if !wallPath.isEmpty {
            fills.append((wallPath, Self.wallColor))
        }
        for (key, p) in dotPaths {
            guard let color = colors[key] else { continue }
            fills.append((p, color))
        }
        return MemoryPaint(seq: snapshot.memorySeq,
                           live: true,
                           width: width, height: height,
                           strokes: strokes, fills: fills)
    }

    struct MemoryCell {
        var lat: Double
        var fwd: Double
        var h: Double
        var code: Int
        var index: Int = -1  // row*gw+col（牆面排除用）
    }

    /// v2.39 §15.3 牆面色：淺灰 #C8CCCF alpha 0.88，
    /// 對深色雷達底 0x1d1d1f 高對比，與走廊藍
    /// 0x9CC4E8@0.55、警告紅/綠皆可區分。Metal 與
    /// Canvas 共用此值（wallRGBA）。
    static var wallColor: Color {
        Color(hex: 0xC8CCCF, alpha: 0.88)
    }
    static var wallRGBA: SIMD4<Float> {
        SIMD4(200.0 / 255, 204.0 / 255, 207.0 / 255, 0.88)
    }

    /// 靜態牆面 quad：同一 row 連續 static 段合併，
    /// lat0..lat1 為段的左右緣、fwd 為 row 中心、
    /// h 為段內高度下限（不虛構更高牆面）。
    struct WallQuad {
        var lat0: Double
        var lat1: Double
        var fwd: Double
        var h: Double
    }

    /// v2.39 §15.3 牆面幾何（Metal/Canvas 共用）：
    /// static cell（mask bit=1 且 CGM1 grid>0）逐 row
    /// 合併連續段；段間縫隙 <=3 cells 補齊（高度取
    /// 兩側較小值），>3（含門洞）永不跨越；高度以
    /// 0.1m 分桶切段、quad 高取段內最小值；後方
    /// fwd < -3m 不畫（rearPlaneM 同平面規則）；
    /// quad 上限 2000、近優先（hypot 升冪取捨，
    /// 回傳遠到近供 alpha 繪序）。mask 缺席/尺寸
    /// 不符回空陣列，呼叫端退回點狀渲染。
    /// covered 回傳被牆面覆蓋（含補縫）的 cell 索引，
    /// 供 memoryDrawCells 排除 static 點柱。
    static func memoryWall(
        grid: Data?, heightGrid: Data?,
        staticMask: Data?,
        memoryW: Int, memoryH: Int,
        memoryCellM: Double, memoryVersion: Int
    ) -> (quads: [WallQuad], covered: Set<Int>) {
        guard let grid, let staticMask,
              memoryVersion >= 3,
              memoryW == 400, memoryH == 400,
              grid.count == 160_000,
              staticMask.count == 20_000
        else { return ([], []) }
        let gw = memoryW, gh = memoryH
        let cell = memoryCellM > 0 ? memoryCellM : 0.05
        let hasHeight = heightGrid?.count == gw * gh
        var quads: [WallQuad] = []
        var covered = Set<Int>()
        grid.withUnsafeBytes { gRaw in
            let g = gRaw.bindMemory(to: UInt8.self)
            staticMask.withUnsafeBytes { mRaw in
                let m = mRaw.bindMemory(to: UInt8.self)
                func isStatic(_ idx: Int) -> Bool {
                    g[idx] > 0
                        && ((m[idx >> 3] >> UInt8(idx & 7)) & 1) == 1
                }
                func heightAt(_ idx: Int) -> Double {
                    guard hasHeight, let heightGrid else {
                        return 0.06
                    }
                    let code = heightGrid[idx]
                    if code == 0 { return 0.06 }
                    return code == 255 ? 5.1
                        : Double(code) * 0.02
                }
                for r in 0..<gh {
                    let fwd = Double(gh) * cell / 2
                        - (Double(r) + 0.5) * cell
                    if fwd < -rearPlaneM { continue }
                    // 本 row 的 (col, height, isGapFill)
                    // 序列：static 段 + <=3 補縫。
                    var seq: [(col: Int, h: Double)] = []
                    var c = 0
                    while c < gw {
                        guard isStatic(r * gw + c) else {
                            c += 1; continue
                        }
                        // 一段 static 起點，往右延伸並
                        // 嘗試跨 <=3 縫接下一段。
                        var end = c
                        while true {
                            while end + 1 < gw,
                                  isStatic(r * gw + end + 1) {
                                end += 1
                            }
                            var gap = 0
                            while gap < 4,
                                  end + 1 + gap < gw,
                                  !isStatic(
                                    r * gw + end + 1 + gap) {
                                gap += 1
                            }
                            if gap >= 1, gap <= 3,
                               end + 1 + gap < gw,
                               isStatic(r * gw + end + 1 + gap) {
                                let hFill = min(
                                    heightAt(r * gw + end),
                                    heightAt(
                                        r * gw + end + 1 + gap))
                                for gc in (end + 1)
                                    ..< (end + 1 + gap) {
                                    seq.append((gc, hFill))
                                    covered.insert(r * gw + gc)
                                }
                                end += gap
                                continue
                            }
                            break
                        }
                        for sc in c...end
                        where isStatic(r * gw + sc) {
                            seq.append(
                                (sc, heightAt(r * gw + sc)))
                            covered.insert(r * gw + sc)
                        }
                        // seq 目前未依 col 排序（補縫先
                        // 加入）：依 col 排序後以高度
                        // 0.1m 分桶切 quad。
                        seq.sort { $0.col < $1.col }
                        var segStart = 0
                        while segStart < seq.count {
                            var segEnd = segStart
                            let bucket = Int(
                                seq[segStart].h / 0.1)
                            var minH = seq[segStart].h
                            while segEnd + 1 < seq.count,
                                  seq[segEnd + 1].col
                                    == seq[segEnd].col + 1,
                                  Int(seq[segEnd + 1].h / 0.1)
                                    == bucket {
                                segEnd += 1
                                minH = min(
                                    minH, seq[segEnd].h)
                            }
                            let lat0 = -Double(gw) * cell / 2
                                + Double(seq[segStart].col)
                                    * cell
                            let lat1 = -Double(gw) * cell / 2
                                + Double(seq[segEnd].col + 1)
                                    * cell
                            if hypot(lat0, fwd) >= 0.15
                                || hypot(lat1, fwd) >= 0.15 {
                                quads.append(WallQuad(
                                    lat0: lat0, lat1: lat1,
                                    fwd: fwd,
                                    h: max(minH, 0.06)))
                            }
                            segStart = segEnd + 1
                        }
                        seq.removeAll()
                        c = end + 1
                    }
                }
            }
        }
        if quads.count > 2000 {
            quads.sort {
                hypot(($0.lat0 + $0.lat1) / 2, $0.fwd)
                    < hypot(($1.lat0 + $1.lat1) / 2, $1.fwd)
            }
            quads = Array(quads.prefix(2000))
        }
        quads.sort {
            hypot(($0.lat0 + $0.lat1) / 2, $0.fwd)
                > hypot(($1.lat0 + $1.lat1) / 2, $1.fwd)
        }
        return (quads, covered)
    }

    static func memoryWallQuads(
        grid: Data?, heightGrid: Data?,
        staticMask: Data?,
        memoryW: Int, memoryH: Int,
        memoryCellM: Double, memoryVersion: Int
    ) -> [WallQuad] {
        memoryWall(grid: grid, heightGrid: heightGrid,
                   staticMask: staticMask,
                   memoryW: memoryW, memoryH: memoryH,
                   memoryCellM: memoryCellM,
                   memoryVersion: memoryVersion).quads
    }

    /// 與 Canvas 記憶同一套近優先、前 1500／後 1500 額度。
    static func memoryDrawCells(
        grid: Data?, heightGrid: Data?,
        memoryW: Int, memoryH: Int,
        memoryCellM: Double, memoryVersion: Int,
        staticMask: Data? = nil
    ) -> [MemoryCell] {
        guard let grid, memoryW > 0, memoryH > 0,
              grid.count == memoryW * memoryH
        else { return [] }
        let gw = memoryW, gh = memoryH
        let cell = memoryCellM > 0 ? memoryCellM : 0.1
        let omni = memoryVersion >= 2
        var cells: [MemoryCell] = []
        let hasHeight = heightGrid?.count == gw * gh
        grid.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            heightGrid?.withUnsafeBytes { hRaw in
                let heights = hRaw.bindMemory(to: UInt8.self)
                appendMemoryDrawCells(
                    bytes: bytes, heights: hasHeight ? heights : nil,
                    gw: gw, gh: gh, cell: cell, omni: omni,
                    cells: &cells)
            } ?? appendMemoryDrawCells(
                bytes: bytes, heights: nil,
                gw: gw, gh: gh, cell: cell, omni: omni,
                cells: &cells)
        }
        // v2.39：static cell 改畫牆面，不進點柱清單
        // （也不吃前/後 1500 額度，unknown 點照舊）。
        if staticMask != nil {
            let covered = memoryWall(
                grid: grid, heightGrid: heightGrid,
                staticMask: staticMask,
                memoryW: memoryW, memoryH: memoryH,
                memoryCellM: memoryCellM,
                memoryVersion: memoryVersion).covered
            if !covered.isEmpty {
                cells.removeAll { covered.contains($0.index) }
            }
        }
        cells.sort {
            hypot($0.lat, $0.fwd) < hypot($1.lat, $1.fwd)
        }
        let front = cells.filter { $0.fwd >= 0 }.prefix(1500)
        let rear = cells.filter { $0.fwd < 0 }.prefix(1500)
        return Array(front) + Array(rear)
    }

    static func memoryRGBA(code: Int, dist: Double, top: Bool)
        -> SIMD4<Float> {
        let painted = memoryColor(code: code, dist: dist, top: top)
        return painted.rgba
    }

    private static func appendMemoryDrawCells(
        bytes: UnsafeBufferPointer<UInt8>,
        heights: UnsafeBufferPointer<UInt8>?,
        gw: Int, gh: Int, cell: Double, omni: Bool,
        cells: inout [MemoryCell]
    ) {
        for r in 0..<gh {
            let fwd = omni
                ? Double(gh) * cell / 2 - (Double(r) + 0.5) * cell
                : Double(gh) * cell - (Double(r) + 0.5) * cell
            for c in 0..<gw where bytes[r * gw + c] > 0 {
                let lat = -Double(gw) * cell / 2
                    + (Double(c) + 0.5) * cell
                if hypot(lat, fwd) < 0.15 { continue }
                var h = 0.06
                var code = 0
                if let heights {
                    code = Int(heights[r * gw + c])
                    if code > 0 {
                        h = code == 255 ? 5.1
                            : Double(code) * 0.02
                    }
                }
                cells.append(MemoryCell(lat: lat, fwd: fwd, h: h, code: code,
                                        index: r * gw + c))
            }
        }
    }

    private static func appendMemoryCells(
        bytes: UnsafeBufferPointer<UInt8>,
        heights: UnsafeBufferPointer<UInt8>?,
        gw: Int, gh: Int, cell: Double, omni: Bool,
        cells: inout [(lat: Double, fwd: Double, h: Double, code: Int)]
    ) {
        for r in 0..<gh {
            let fwd = omni
                ? Double(gh) * cell / 2 - (Double(r) + 0.5) * cell
                : Double(gh) * cell - (Double(r) + 0.5) * cell
            for c in 0..<gw where bytes[r * gw + c] > 0 {
                let lat = -Double(gw) * cell / 2
                    + (Double(c) + 0.5) * cell
                if hypot(lat, fwd) < 0.15 { continue }
                var h = 0.06
                var code = 0
                if let heights {
                    code = Int(heights[r * gw + c])
                    if code > 0 {
                        h = code == 255 ? 5.1
                            : Double(code) * 0.02
                    }
                }
                cells.append((lat, fwd, h, code))
            }
        }
    }

    /// v2.23 記憶顏色 = 即時高斯點陣同式：與
    /// `RadarCloudMetalView.buildHeightLUT()`/`buildPoints`
    /// 相同高度色階（青→綠→黃→橙→紫）、未知高度去飽和、
    /// 距離淡化 fade/aFade 與 alpha（已知 0.78、未知 0.34）。
    /// key 為量化 RGBA，供分桶合併 Path。
    private static func memoryColor(code: Int, dist: Double,
                                    top: Bool)
        -> (key: Int, color: Color, rgba: SIMD4<Float>) {
        let ramp: [(Double, Double, Double, Double)] = [
            (0, 0.18, 0.62, 0.56), (0.5, 0.34, 0.72, 0.29),
            (1.0, 0.89, 0.79, 0.23), (1.7, 0.88, 0.47, 0.25),
            (2.5, 0.78, 0.29, 0.78)
        ]
        let known = code > 0
        let hgt = known ? (code >= 255 ? 5.1
                           : Double(code) * 0.02) : 0.3
        var cr = 0.78, cg = 0.29, cb = 0.78
        for k in 1..<ramp.count {
            if hgt <= ramp[k].0 || k == ramp.count - 1 {
                let a = ramp[k - 1], b = ramp[k]
                let t = max(0, min(1, (hgt - a.0) / (b.0 - a.0)))
                cr = a.1 + (b.1 - a.1) * t
                cg = a.2 + (b.2 - a.2) * t
                cb = a.3 + (b.3 - a.3) * t
                break
            }
        }
        if !known {
            let grey = (cr + cg + cb) / 3
            cr = cr * 0.45 + grey * 0.55
            cg = cg * 0.45 + grey * 0.55
            cb = cb * 0.45 + grey * 0.55
        }
        // yl 與即時 LUT 子點同式：y 自 0.09、步距
        // max(0.26, hgt/9)、至多 12 點；top=柱頂子點，
        // 否則柱身平均。無子點（code 1-3）記憶仍畫點，
        // yl 取 1/0.91。
        var ylTop = 1.0, ylSum = 0.0, ylN = 0
        var yy = 0.09
        let step = max(0.26, hgt / 9)
        while yy <= hgt + 0.01 && ylN < 12 {
            ylTop = 0.82 + 0.18 * min(1, yy / hgt)
            ylSum += ylTop
            ylN += 1
            yy += step
        }
        let yl = ylN > 0 ? (top ? ylTop : ylSum / Double(ylN))
            : (top ? 1 : 0.91)
        let fade = max(0.5, min(1, 1.18 - dist / 13))
        let aFade = max(0.5, min(1, 1.15 - dist / 14))
        let r = cr * fade * yl
        let g = cg * fade * yl
        let b = cb * fade * yl
        let alpha = (known ? 0.78 : 0.34) * aFade
        let key = (Int(r * 31) << 15) | (Int(g * 31) << 10)
            | (Int(b * 31) << 5) | Int(alpha * 31)
        return (key, Color(red: r, green: g, blue: b,
                           opacity: alpha),
                SIMD4(Float(r), Float(g), Float(b), Float(alpha)))
    }

    private static func drawEgo(context: GraphicsContext, cam: Camera) {
        fillDisc(context, cam, radius: 0.22, y: 0.04, color: .white)
        fillDisc(context, cam, radius: 0.15, y: 0.05,
                 color: Color(hex: 0x2B2F36))
    }

    private static func drawLabels(
        context: GraphicsContext, cam: Camera, snapshot: RadarV208Snapshot,
        stale: Bool, ring: [[Double]]?, coverM: Double,
        marks: [String: WalkingRadarMark], green: Bool
    ) {
        // v2.26 Howard：不需要距離標籤（格線保留，障礙距離藥丸保留）
        guard snapshot.isRunning, !stale else { return }
        for obstacle in snapshot.obstacles where obstacle.superClass == .person {
            let mark = marks[obstacle.id]
            let placed = place(obstacle, latOverride: mark?.lat,
                               distOverride: mark?.dist)
            let dims = thinBoxDims(obstacle)
            let centerDist = placed.dist + dims.d / 2
            guard let pt = cam.project(placed.lat, dims.h, -centerDist)
            else { continue }
            if obstacle.dist == nil {
                context.draw(Text("距離未知")
                    .font(.walking(13, weight: .bold))
                    .foregroundColor(Color(hex: 0xF2F5F8)),
                             at: CGPoint(x: pt.x, y: pt.y - 14))
            } else if let d = obstacle.dist, d > rangeM {
                context.draw(Text(">\(Int(rangeM))m ↑")
                    .font(.walking(11, weight: .bold))
                    .foregroundColor(Color(hex: 0xF2F5F8)),
                             at: CGPoint(x: pt.x, y: pt.y - 14))
            }
            if obstacle.lat == nil, obstacle.dist != nil {
                context.draw(Text("左右未知")
                    .font(.walking(11, weight: .bold))
                    .foregroundColor(Color(hex: 0xF2F5F8)),
                             at: CGPoint(x: pt.x, y: pt.y + 16))
            }
            if obstacle.depthUnknown {
                context.draw(Text("?")
                    .font(.walking(13, weight: .bold))
                    .foregroundColor(Color(hex: 0xF2F5F8)),
                             at: CGPoint(x: pt.x, y: pt.y + 16))
            }
        }
        drawSideWalls(context: context, cam: cam, snapshot: snapshot)
        if snapshot.state.gateReady, snapshot.isRunning,
           let target = snapshot.obstacles.first(where: {
               $0.id == (snapshot.warnTargetId ?? snapshot.nearestId)
           }) {
            let mark = marks[target.id]
            let placed = place(target, latOverride: mark?.lat,
                               distOverride: mark?.dist)
            let dims = thinBoxDims(target)
            if let pt = cam.project(placed.lat, dims.h,
                                    -(placed.dist + dims.d / 2)) {
                let label = target.distText.isEmpty ? "距離未知" : target.distText
                let text = Text(label)
                    .font(.walking(14, weight: .bold))
                    .foregroundColor(Color(hex: 0x0a0e13))
                let resolved = context.resolve(text)
                let tw = resolved.measure(in: CGSize(width: 240, height: 24))
                let pw = min(tw.width + 16, cam.width - 8)
                let rect = CGRect(x: min(max(pt.x - pw / 2, 4),
                                         max(4, cam.width - pw - 4)),
                                  y: min(max(pt.y - 36, 8),
                                         max(8, cam.height - 28)),
                                  width: pw, height: 24)
                context.fill(Path(roundedRect: rect, cornerRadius: 9),
                             with: .color(personColor(
                                target, gateReady: true, green: green)))
                context.draw(text, at: CGPoint(x: rect.midX, y: rect.midY))
            }
        }
    }

    private static func drawSideWalls(context: GraphicsContext,
                                      cam: Camera, snapshot: RadarV208Snapshot) {
        let walls = snapshot.sideWalls
        let dashed = walls.attitudeStatus != .corrected
        for (side, sign, name) in [
            (walls.left, -1.0, "左牆"),
            (walls.right, 1.0, "右牆")
        ] {
            guard side.hasWall, let dist = side.distanceM else { continue }
            let latW = sign * min(max(dist, 0.1), 3.4)
            guard let a = cam.project(latW, 0.03, -0.2),
                  let b = cam.project(latW, 0.03, -min(rangeM, 3.2))
            else { continue }
            var path = Path()
            path.move(to: a)
            path.addLine(to: b)
            context.stroke(path,
                           with: .color(Color(hex: 0x93C5FD, alpha: 0.95)),
                           style: StrokeStyle(lineWidth: 2,
                                              dash: dashed ? [6, 5] : []))
            if let mid = cam.project(latW, 0.03, -1.6) {
                context.draw(
                    Text("\(name) \(String(format: "%.1f", dist))m 參考")
                        .font(.walking(11.5, weight: .bold))
                        .foregroundColor(Color(hex: 0x93C5FD)),
                    at: CGPoint(x: mid.x + (sign < 0 ? -28 : 28), y: mid.y))
            }
        }
    }

    private static func fillQuad(
        _ context: GraphicsContext, _ cam: Camera,
        _ a: [Double], _ b: [Double], _ c: [Double], _ d: [Double],
        _ color: Color
    ) {
        guard let pa = cam.project(a[0], a[1], a[2]),
              let pb = cam.project(b[0], b[1], b[2]),
              let pc = cam.project(c[0], c[1], c[2]),
              let pd = cam.project(d[0], d[1], d[2]) else { return }
        var path = Path()
        path.move(to: pa)
        path.addLine(to: pb)
        path.addLine(to: pc)
        path.addLine(to: pd)
        path.closeSubpath()
        context.fill(path, with: .color(color))
    }

    private static func strokeLine(
        _ context: GraphicsContext, _ cam: Camera,
        _ a: [Double], _ b: [Double], _ color: Color, width: CGFloat
    ) {
        guard let pa = cam.project(a[0], a[1], a[2]),
              let pb = cam.project(b[0], b[1], b[2]) else { return }
        var path = Path()
        path.move(to: pa)
        path.addLine(to: pb)
        context.stroke(path, with: .color(color), lineWidth: width)
    }

    private static func drawBox(
        _ context: GraphicsContext, _ cam: Camera,
        cx: Double, y0: Double, cz: Double,
        w: Double, h: Double, d: Double, color: Color
    ) {
        let x0 = cx - w / 2, x1 = cx + w / 2
        let z0 = cz - d / 2, z1 = cz + d / 2
        let y1 = y0 + h
        fillQuad(context, cam, [x0, y1, z1], [x1, y1, z1],
                 [x1, y1, z0], [x0, y1, z0], color.opacity(0.92))
        fillQuad(context, cam, [x0, y0, z1], [x1, y0, z1],
                 [x1, y1, z1], [x0, y1, z1], color)
        fillQuad(context, cam, [x1, y0, z0], [x0, y0, z0],
                 [x0, y1, z0], [x1, y1, z0], color.opacity(0.78))
        fillQuad(context, cam, [x0, y0, z0], [x0, y0, z1],
                 [x0, y1, z1], [x0, y1, z0], color.opacity(0.70))
        fillQuad(context, cam, [x1, y0, z1], [x1, y0, z0],
                 [x1, y1, z0], [x1, y1, z1], color.opacity(0.84))
    }

    private static func fillDisc(
        _ context: GraphicsContext, _ cam: Camera,
        radius: Double, y: Double, color: Color
    ) {
        var path = Path()
        var started = false
        for k in 0...24 {
            let a = Double(k) / 24 * 2 * Double.pi
            guard let pt = cam.project(cos(a) * radius, y, sin(a) * radius)
            else { continue }
            if started { path.addLine(to: pt) }
            else { path.move(to: pt); started = true }
        }
        path.closeSubpath()
        context.fill(path, with: .color(color))
    }
}
