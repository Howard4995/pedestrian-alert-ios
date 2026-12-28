import SwiftUI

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
    var cloudGrid: Data?
    var cloudHeight: Data?
    var cloudGridW: Int
    var cloudGridH: Int
    var cloudCellM: Double
    var memoryGrid: Data?
    var memoryW: Int
    var memoryH: Int
    var memoryCellM: Double
    var memoryVersion: Int
    var memoryHeightGrid: Data?

    @MainActor
    init(engine: WarningEngine) {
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
        let cloud = CloudGaussianClient.shared.snapshot()
        cloudGrid = cloud.gridData
        cloudHeight = cloud.heightData
        cloudGridW = cloud.gridW
        cloudGridH = cloud.gridH
        cloudCellM = cloud.cellM
        memoryGrid = cloud.memoryData
        memoryW = cloud.memoryW
        memoryH = cloud.memoryH
        memoryCellM = cloud.memoryCellM
        memoryVersion = cloud.memoryVersion
        memoryHeightGrid = cloud.memoryHeightData
    }
}

enum RadarV208Pass {
    case full
    case base
    case overlay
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

    static func visibleRing(snapshot: RadarV208Snapshot) -> [[Double]]? {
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
        pass: RadarV208Pass = .full
    ) {
        let cam = makeCamera(width: size.width, height: size.height)
        let ring = visibleRing(snapshot: snapshot)
        var coverM = rangeM
        if let ring {
            coverM = min(ring.map { $0[1] }.max() ?? 0, rangeM)
        }
        let green = snapshot.isRunning && !stale
            && snapshot.state.level == .clear
            && snapshot.state.gateReady
            && snapshot.degradedReasons.isEmpty

        if pass != .overlay {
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
                drawGrid(context: context, cam: cam, coverM: coverM)
            }
            drawRings(context: context, cam: cam, coverM: ring == nil ? 0 : coverM)
            if ring != nil {
                drawRearGround(context: context, cam: cam)
            }
        }

        if pass == .base { return }

        if snapshot.isRunning, !stale {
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

        drawMemory(context: context, cam: cam, snapshot: snapshot)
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

    private static func drawGrid(context: GraphicsContext,
                                 cam: Camera, coverM: Double) {
        var bd = 0.0
        while bd < coverM {
            if Int((bd * 2).rounded()) % 2 != 0 {
                fillQuad(context, cam,
                         [-2.5, 0.028, -bd], [2.5, 0.028, -bd],
                         [2.5, 0.028, -min(coverM, bd + 0.5)],
                         [-2.5, 0.028, -min(coverM, bd + 0.5)],
                         Color(hex: 0x8E8E93, alpha: 0.28))
            }
            bd += 0.5
        }
        var gx = -2.0
        while gx <= 2.001 {
            let major = abs(gx.truncatingRemainder(dividingBy: 1)) < 0.01
            strokeLine(context, cam,
                       [gx, 0.032, 0], [gx, 0.032, -coverM],
                       Color(hex: major ? 0xAEAEB2 : 0x636366,
                             alpha: major ? 0.75 : 0.45),
                       width: major ? 1.4 : 1)
            gx += 0.5
        }
        var gd = 0.5
        while gd <= coverM + 0.001 {
            let major = abs(gd.truncatingRemainder(dividingBy: 1)) < 0.01
            strokeLine(context, cam,
                       [-2.5, 0.032, -gd], [2.5, 0.032, -gd],
                       Color(hex: major ? 0xAEAEB2 : 0x636366,
                             alpha: major ? 0.9 : 0.45),
                       width: major ? 1.4 : 1)
            gd += 0.5
        }
    }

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

    /// v2.25 原雷達區向後擴張：後方地面 = 前方梯形以
    /// 原點水平線鏡像延續（同 lat 比例、同格線間距），
    /// 不再是獨立條帶。視角比例不改變：鏡像 k=1 前後
    /// 完全對稱，makeCamera 直式整體上移使 -10m 落底邊。
    private static func rearScale(cam: Camera)
        -> (origin: CGPoint, k: Double)? {
        guard let origin = cam.project(0, 0, 0),
              let front10 = cam.project(0, 0, -10) else { return nil }
        guard origin.y - front10.y > 1 else { return nil }
        return (origin, 1)
    }

    /// 後方地面點：x 用前方同距離投影（左右不鏡像），
    /// y 以原點精確鏡像，視角比例與前方完全相同。
    /// dist 為身後距離 0...10。
    private static func rearPoint(cam: Camera, lat: Double,
                                  dist: Double) -> CGPoint? {
        guard let scale = rearScale(cam: cam),
              let front = cam.project(lat, 0, -dist) else { return nil }
        return CGPoint(
            x: front.x,
            y: scale.origin.y + (scale.origin.y - front.y) * scale.k)
    }

    private static func drawRearGround(context: GraphicsContext,
                                       cam: Camera) {
        func quad(_ pts: [(Double, Double)], _ color: Color) {
            var path = Path()
            for (i, pt) in pts.enumerated() {
                guard let p = rearPoint(cam: cam, lat: pt.0,
                                        dist: pt.1) else { return }
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.closeSubpath()
            context.fill(path, with: .color(color))
        }
        func line(_ a: (Double, Double), _ b: (Double, Double),
                  _ color: Color, _ width: CGFloat) {
            guard let pa = rearPoint(cam: cam, lat: a.0, dist: a.1),
                  let pb = rearPoint(cam: cam, lat: b.0, dist: b.1)
            else { return }
            var path = Path()
            path.move(to: pa)
            path.addLine(to: pb)
            context.stroke(path, with: .color(color), lineWidth: width)
        }
        // 地面向後延伸到整個底邊：-10m 處地面半寬放大到
        // 畫布左右底角（只擴地面，記憶點比例不變）
        let edgeX = Double(cam.project(2.5, 0, -10)?.x ?? CGFloat(cam.width))
        let latEdge = 2.5 * (cam.width / 2)
            / max(1, edgeX - cam.width / 2)
        func halfW(_ d: Double) -> Double {
            2.5 + (latEdge - 2.5) * min(1, max(0, d / 10))
        }
        quad([(-2.5, 0), (2.5, 0), (latEdge, 10), (-latEdge, 10)],
             Color(hex: 0x3A3A3C, alpha: 0.65))
        quad([(-corridorHalf, 0), (corridorHalf, 0),
              (corridorHalf, 10), (-corridorHalf, 10)],
             Color(hex: 0x9CC4E8, alpha: 0.32))
        var bd = 0.0
        while bd < 10 {
            if Int((bd * 2).rounded()) % 2 != 0 {
                quad([(-halfW(bd), bd), (halfW(bd), bd),
                      (halfW(min(10, bd + 0.5)), min(10, bd + 0.5)),
                      (-halfW(min(10, bd + 0.5)), min(10, bd + 0.5))],
                     Color(hex: 0x8E8E93, alpha: 0.18))
            }
            bd += 0.5
        }
        var gx = -2.0
        while gx <= 2.001 {
            let major = abs(gx.truncatingRemainder(dividingBy: 1)) < 0.01
            line((gx, 0), (gx * latEdge / 2.5, 10),
                 Color(hex: major ? 0xAEAEB2 : 0x636366,
                       alpha: major ? 0.6 : 0.35),
                 major ? 1.4 : 1)
            gx += 0.5
        }
        var gd = 0.5
        while gd <= 10.001 {
            let major = abs(gd.truncatingRemainder(dividingBy: 1)) < 0.01
            line((-halfW(gd), gd), (halfW(gd), gd),
                 Color(hex: major ? 0xAEAEB2 : 0x636366,
                       alpha: major ? 0.75 : 0.35),
                 major ? 1.4 : 1)
            gd += 0.5
        }
        for d in 1...8 {
            var path = Path()
            var started = false
            var a = -70.0
            while a <= 70 {
                let rad = a * .pi / 180
                if let pt = rearPoint(cam: cam,
                                      lat: sin(rad) * Double(d),
                                      dist: cos(rad) * Double(d)) {
                    if started { path.addLine(to: pt) }
                    else { path.move(to: pt); started = true }
                }
                a += 5
            }
            context.stroke(path,
                           with: .color(Color.white.opacity(0.13)),
                           lineWidth: 1.2)
        }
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
    /// 透視；身後 fwd[-10,0) 主相機看不到（eye 在原點後
    /// 3.2m），改畫向後擴張的同一雷達地面（鏡像梯形，
    /// 下緣=-10m），不動原點/眼高/比例。
    /// v1 舊後端（200x200 fwd[0,10)）照舊幾何。
    /// v2.24 前/後各 1500 點額度（舊版共用額度，身後
    /// 被前方吃光只剩幾點）。
    /// v2.25 後方不再是獨立條帶：原雷達梯形向後鏡像
    /// 擴張（drawRearGround），身後點落同一地面、同
    /// lat 比例，柱高用前方同距離柱像素高，標 -1...-5/-7/-10m。
    private static func drawMemory(context: GraphicsContext,
                                   cam: Camera,
                                   snapshot: RadarV208Snapshot) {
        guard snapshot.isRunning, let grid = snapshot.memoryGrid,
              snapshot.memoryW > 0, snapshot.memoryH > 0,
              grid.count == snapshot.memoryW * snapshot.memoryH
        else { return }
        let gw = snapshot.memoryW, gh = snapshot.memoryH
        let cell = snapshot.memoryCellM > 0
            ? snapshot.memoryCellM : 0.1
        let omni = snapshot.memoryVersion >= 2
        let bytes = [UInt8](grid)
        var cells: [(lat: Double, fwd: Double, h: Double,
                     code: Int)] = []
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
                if let hg = snapshot.memoryHeightGrid,
                   hg.count == gw * gh {
                    code = Int(hg[r * gw + c])
                    if code > 0 {
                        h = code == 255 ? 5.1
                            : Double(code) * 0.02
                    }
                }
                cells.append((lat, fwd, h, code))
            }
        }
        // 近優先（不去雜訊，只限繪製量）；依即時高斯同色
        // 分桶，一桶一 Path 描邊/填色。
        cells.sort { hypot($0.lat, $0.fwd) < hypot($1.lat, $1.fwd) }
        // 前/後分開額度：身後不被前方密集點吃光
        let frontCells = cells.filter { $0.fwd >= 0 }.prefix(1500)
        let rearCells = cells.filter { $0.fwd < 0 }.prefix(1500)
        let drawCells = Array(frontCells) + Array(rearCells)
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
            if cellPt.fwd >= 0 {
                // 3D重建柱：地面到世界高度 h 的柱頂圓點
                pt = cam.project(cellPt.lat, cellPt.h, -cellPt.fwd)
                if cellPt.h > 0.12,
                   let base = cam.project(cellPt.lat, 0.02,
                                          -cellPt.fwd),
                   let top = pt {
                    segments.append((base, top, lineC.key))
                }
                s = 5
            } else {
                // 同一雷達地面向後擴張：地面點鏡像，
                // 柱高 = 前方同距離柱像素高（向上）
                let d = -cellPt.fwd
                guard let base = rearPoint(cam: cam,
                                           lat: cellPt.lat, dist: d),
                      let frontBase = cam.project(cellPt.lat, 0.02, -d),
                      let frontTop = cam.project(cellPt.lat, cellPt.h, -d)
                else { continue }
                let colH = max(0, frontBase.y - frontTop.y)
                let topY = base.y - colH
                if cellPt.h > 0.12 {
                    segments.append((base,
                                     CGPoint(x: base.x, y: topY),
                                     lineC.key))
                }
                pt = CGPoint(x: base.x, y: topY)
                s = 5
            }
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
        for (key, p) in linePaths {
            guard let color = colors[key] else { continue }
            context.stroke(p, with: .color(color), lineWidth: 1.2)
        }
        var dotPaths: [Int: Path] = [:]
        for (pt, s, key) in dotList {
            var p = dotPaths[key] ?? Path()
            p.addEllipse(in: CGRect(x: pt.x - s / 2,
                                    y: pt.y - s / 2,
                                    width: s, height: s))
            dotPaths[key] = p
        }
        for (key, p) in dotPaths {
            guard let color = colors[key] else { continue }
            context.fill(p, with: .color(color))
        }
    }

    /// v2.23 記憶顏色 = 即時高斯點陣同式：與
    /// `RadarCloudMetalView.buildHeightLUT()`/`buildPoints`
    /// 相同高度色階（青→綠→黃→橙→紫）、未知高度去飽和、
    /// 距離淡化 fade/aFade 與 alpha（已知 0.78、未知 0.34）。
    /// key 為量化 RGBA，供分桶合併 Path。
    private static func memoryColor(code: Int, dist: Double,
                                    top: Bool)
        -> (key: Int, color: Color) {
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
                           opacity: alpha))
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
        if snapshot.isRunning, ring != nil {
            for d in 1...8 where Double(d) <= coverM {
                for lx in [-1.15, 1.15] {
                    guard let pt = cam.project(lx, 0, -Double(d)) else { continue }
                    let text = Text("\(d)m")
                        .font(.walking(d > 5 ? 11 : 13, weight: .semibold))
                        .foregroundColor(Color.white.opacity(0.72))
                    context.draw(text, at: pt)
                }
            }
        }
        if snapshot.isRunning, ring != nil {
            for d in [1, 2, 3, 4, 5, 7, 10] {
                for lx in [-1.15, 1.15] {
                    guard let pt = rearPoint(cam: cam, lat: lx,
                                             dist: Double(d))
                    else { continue }
                    let text = Text("-\(d)m")
                        .font(.walking(d > 5 ? 11 : 13, weight: .semibold))
                        .foregroundColor(Color.white.opacity(0.6))
                    context.draw(text, at: pt)
                }
            }
        }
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
