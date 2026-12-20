import ARKit
import Foundation
import simd

/// ARKit 垂直平面牆面偵測（無 LiDAR、最小可跑版）。
///
/// 定位（10 代理討論共識）：與現有 AVCapture+YOLO 互斥的
/// 實驗模式。ARSession 與 AVCaptureSession 不能同時持有同一
/// 顆後鏡頭，故開啟本模式時引擎不啟動 AVCapture，YOLO/深度/
/// PiP 暫停並明示；關閉（預設）維持原管線不變。
///
/// 誠實邊界：無 LiDAR 時垂直平面靠特徵點+運動視差擬合，
/// 素面白牆/玻璃/鏡面/暗處/突然面牆可能建不出平面。
/// 「未偵測到平面 ≠ 前方無牆」：本層只有正證據（命中→警告），
/// 永不支撐 clear/綠燈。planeDetection 不需 LiDAR
/// （LiDAR 只關 sceneDepth/mesh，本檔不開）。
@MainActor
final class ARKitWallDetector: NSObject, ARSessionDelegate {
    struct Reading {
        /// 走廊內牆面最小 forward 距離（公尺）；nil = 未找到
        /// 前方牆面（不代表無牆）。
        var forwardM: Double?
        var latM: Double = 0
        var widthM: Double = 0
        /// ARPlaneAnchor.planeExtent 實測大小（公尺）：雷達牆面
        /// 薄板寬/高直接用此值（同空間比例），不是走廊裁切寬。
        /// 0 = 無牆面資料。
        var planeWidthM: Double = 0
        var planeHeightM: Double = 0
        /// planeExtent 中心的橫向位置（公尺，左負右正）：雷達
        /// 薄板以此為中心，寬度才對得上實際牆面位置。
        var centerLatM: Double = 0
        var trackingNormal: Bool = false
        /// 是否來自 ARFrame 逐幀評估（新鮮度證據）；start() 的
        /// 初始化佔位讀數為 false，不可冒充新鮮結果解除遮罩。
        var isFrameReading: Bool = false
        var statusText: String = "牆面：初始化中，尚無牆面資料"
    }

    var onReading: ((Reading) -> Void)?
    private let session = ARSession()
    private var anchors: [UUID: ARPlaneAnchor] = [:]
    private var lastEvalUptime: TimeInterval = 0
    private(set) var isRunning = false

    static var isSupported: Bool {
        ARWorldTrackingConfiguration.isSupported
    }

    func start() {
        guard Self.isSupported else {
            onReading?(Reading(
                statusText: "牆面：此裝置不支援 ARKit，牆面保護未啟用"))
            return
        }
        anchors.removeAll()
        session.delegate = self
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.vertical]
        config.worldAlignment = .gravity
        config.isLightEstimationEnabled = false
        // 不開 sceneDepth/frameSemantics（需 LiDAR 或耗電）。
        session.run(config, options: [.resetTracking,
                                      .removeExistingAnchors])
        isRunning = true
        onReading?(Reading())
    }

    func stop() {
        session.pause()
        session.delegate = nil
        anchors.removeAll()
        isRunning = false
    }

    // MARK: - ARSessionDelegate（anchor 集合維護）

    nonisolated func session(_ session: ARSession,
                             didAdd anchors: [ARAnchor]) {
        let planes = anchors.compactMap { $0 as? ARPlaneAnchor }
            .filter { $0.alignment == .vertical }
        Task { @MainActor in
            for p in planes { self.anchors[p.identifier] = p }
        }
    }

    nonisolated func session(_ session: ARSession,
                             didUpdate anchors: [ARAnchor]) {
        let planes = anchors.compactMap { $0 as? ARPlaneAnchor }
            .filter { $0.alignment == .vertical }
        Task { @MainActor in
            for p in planes { self.anchors[p.identifier] = p }
        }
    }

    nonisolated func session(_ session: ARSession,
                             didRemove anchors: [ARAnchor]) {
        let ids = anchors.map(\.identifier)
        Task { @MainActor in
            for id in ids { self.anchors.removeValue(forKey: id) }
        }
    }

    nonisolated func session(_ session: ARSession,
                             didUpdate frame: ARFrame) {
        // 逐幀評估（走向靜止牆時 anchor 不更新、相機在動），
        // 節流 ~10Hz。frame 不可跨執行緒長期持有：只取當下
        // transform/trackingState 值型別快照。
        let camTransform = frame.camera.transform
        let tracking = frame.camera.trackingState
        Task { @MainActor in
            self.evaluate(camTransform: camTransform,
                          tracking: tracking)
        }
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor in
            self.onReading?(Reading(
                statusText: "牆面：偵測中斷，無法確認前方是否安全"))
        }
    }

    nonisolated func session(_ session: ARSession,
                             didFailWithError error: Error) {
        let msg = error.localizedDescription
        Task { @MainActor in
            self.isRunning = false
            self.onReading?(Reading(
                statusText: "牆面：偵測失敗（\(msg)），無法確認前方是否安全"))
        }
    }

    // MARK: - 距離幾何

    private func evaluate(camTransform: simd_float4x4,
                          tracking: ARCamera.TrackingState) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastEvalUptime >= 0.1 else { return }
        lastEvalUptime = now
        guard case .normal = tracking else {
            let reason: String
            switch tracking {
            case .notAvailable: reason = "追蹤不可用"
            case .limited(.initializing): reason = "初始化中"
            case .limited(.insufficientFeatures):
                reason = "畫面特徵不足，牆面可能漏檢"
            case .limited(.excessiveMotion): reason = "移動太快"
            case .limited(.relocalizing): reason = "重新定位中"
            case .limited: reason = "追蹤受限"
            case .normal: reason = ""
            }
            onReading?(Reading(isFrameReading: true,
                statusText: "牆面：\(reason)，尚無可靠牆面資料"))
            return
        }
        let p = SIMD3<Double>(Double(camTransform.columns.3.x),
                              Double(camTransform.columns.3.y),
                              Double(camTransform.columns.3.z))
        var f = SIMD3<Double>(-Double(camTransform.columns.2.x), 0,
                              -Double(camTransform.columns.2.z))
        let fLen = simd_length(f)
        guard fLen > 0.2 else {
            onReading?(Reading(trackingNormal: true,
                isFrameReading: true,
                statusText: "牆面：手機朝向太陡，無法判定前方"))
            return
        }
        f /= fLen
        let r = simd_normalize(simd_cross(f, SIMD3<Double>(0, 1, 0)))

        var best: Reading?
        for anchor in anchors.values {
            guard let hit = Self.evaluateWall(
                anchor: anchor, camPos: p, forward: f, right: r)
            else { continue }
            if best == nil || hit.forwardM! < best!.forwardM! {
                best = hit
            }
        }
        if let best {
            onReading?(best)
        } else {
            onReading?(Reading(trackingNormal: true,
                isFrameReading: true,
                statusText: "牆面：未找到（不代表前方無牆）"))
        }
    }

    /// 牆面多邊形 ∩ 走廊（|lat|≤0.3，總寬 60cm）∩ 身體高度帶，取最小
    /// forward。不可用 anchor center 距離或無限平面垂距
    /// （側牆/身後牆會誤報）。
    private static func evaluateWall(
        anchor: ARPlaneAnchor, camPos p: SIMD3<Double>,
        forward f: SIMD3<Double>, right r: SIMD3<Double>
    ) -> Reading? {
        let a = anchor.transform
        let n = SIMD3<Double>(Double(a.columns.1.x),
                              Double(a.columns.1.y),
                              Double(a.columns.1.z))
        // 法線近水平（垂直面）且大致朝向行進方向（排除側牆）。
        guard abs(n.y) <= 0.35, abs(simd_dot(n, f)) >= 0.5
        else { return nil }
        guard anchor.planeExtent.width >= 0.3,
              anchor.planeExtent.height >= 0.3 else { return nil }

        var poly: [SIMD3<Double>]
        if anchor.geometry.boundaryVertices.count >= 3 {
            poly = anchor.geometry.boundaryVertices.map { v in
                let w = a * SIMD4<Float>(v.x, v.y, v.z, 1)
                return SIMD3<Double>(Double(w.x), Double(w.y),
                                     Double(w.z))
            }
        } else {
            let theta = Double(anchor.planeExtent.rotationOnYAxis)
            let u = SIMD3<Double>(Double(a.columns.0.x),
                                  Double(a.columns.0.y),
                                  Double(a.columns.0.z))
            let v = SIMD3<Double>(Double(a.columns.2.x),
                                  Double(a.columns.2.y),
                                  Double(a.columns.2.z))
            let up = cos(theta) * u - sin(theta) * v
            let vp = sin(theta) * u + cos(theta) * v
            let cw4 = a * SIMD4<Float>(anchor.center.x,
                                       anchor.center.y,
                                       anchor.center.z, 1)
            let cw = SIMD3<Double>(Double(cw4.x), Double(cw4.y),
                                   Double(cw4.z))
            let hw = Double(anchor.planeExtent.width) / 2
            let hh = Double(anchor.planeExtent.height) / 2
            poly = [(-hw, -hh), (hw, -hh), (hw, hh), (-hw, hh)]
                .map { cw + $0.0 * up + $0.1 * vp }
        }
        // Sutherland–Hodgman 半平面裁切：g(P) ≥ 0 保留。
        func clip(_ poly: [SIMD3<Double>],
                  _ g: (SIMD3<Double>) -> Double) -> [SIMD3<Double>] {
            guard !poly.isEmpty else { return poly }
            var out: [SIMD3<Double>] = []
            for i in poly.indices {
                let s = poly[i], e = poly[(i + 1) % poly.count]
                let gs = g(s), ge = g(e)
                if gs >= 0 { out.append(s) }
                if (gs >= 0) != (ge >= 0) {
                    out.append(s + (e - s) * (gs / (gs - ge)))
                }
            }
            return out
        }
        poly = clip(poly) { simd_dot($0 - p, f) - 0.05 }
        poly = clip(poly) { GroundGeometry.corridorHalfWidthM - simd_dot($0 - p, r) }
        poly = clip(poly) { GroundGeometry.corridorHalfWidthM + simd_dot($0 - p, r) }
        poly = clip(poly) { ($0.y - p.y) + 1.05 }
        poly = clip(poly) { 0.9 - ($0.y - p.y) }
        guard !poly.isEmpty else { return nil }
        let forwards = poly.map { simd_dot($0 - p, f) }
        let lats = poly.map { simd_dot($0 - p, r) }
        guard let minF = forwards.min(), minF.isFinite,
              minF > 0 else { return nil }
        let idx = forwards.firstIndex(of: minF) ?? 0
        let planeW = Double(anchor.planeExtent.width)
        let planeH = Double(anchor.planeExtent.height)
        let cw4 = a * SIMD4<Float>(anchor.center.x,
                                   anchor.center.y,
                                   anchor.center.z, 1)
        let cw = SIMD3<Double>(Double(cw4.x), Double(cw4.y),
                               Double(cw4.z))
        return Reading(
            forwardM: minF, latM: lats[idx],
            widthM: (lats.max() ?? 0) - (lats.min() ?? 0),
            planeWidthM: planeW, planeHeightM: planeH,
            centerLatM: simd_dot(cw - p, r),
            trackingNormal: true,
            isFrameReading: true,
            statusText: String(
                format: "牆面：前方疑似牆面約 %.1f 公尺（寬 %.1f × 高 %.1f 公尺）",
                minF, planeW, planeH))
    }
}
