import Foundation
import CoreGraphics

/// YOLO 框追蹤三層（Howard 規格，10 代理討論定案）：
/// 1. IoU 配對 + Kalman 追蹤，消失 predictMissFrames 幀內以預測框撐著；
/// 2. 警告遲滯：連續 warningTriggerFrames 幀才觸發、消失
///    warningCancelFrames 幀才取消（danger/貼臉/裁切/極近豁免立即觸發，
///    障礙存在本身首幀即進清單擋車道/擋綠，只延遲聲震等級）；
/// 3. 距離：框內深度前景中位數（DepthEstimator）+ 移動平均
///    （DistanceMovingAverage，接近方向走既有快速通道繞過 MA 防遲到）。
/// 三數字為熱更新可調參數（predictMissFrames / warningTriggerFrames /
/// warningCancelFrames，殼預設見 HotUpdater.parameterDefaults），
/// 不動模型本身。
/// 幀數之外另有時間上限（coastSeconds）：過熱降載 fps 變低時
/// 不讓「5 幀」變成更久的鬼影；取消只能靠連續淨空幀證據，
/// 停滯不自動取消（watchdog 降級處理）。

/// 單維常速 Kalman（位置+速度），四維（cx/cy/logW/logH）各自獨立。
/// log 尺寸使接近時框的乘性成長變線性，預測框不縮成負值。
struct KalmanAxis {
    var pos: Double
    var vel: Double = 0
    /// 共變異數 [[p00,p01],[p10,p11]]，對稱存三元。
    var p00: Double
    var p01: Double = 0
    var p11: Double
    /// 程序噪聲（加速度 PSD）：位置維與 log 尺寸維不同尺度，由呼叫端給。
    var processNoise: Double
    /// 量測噪聲變異數（正規化座標）。
    var measurementNoise: Double

    init(pos: Double, processNoise: Double, measurementNoise: Double) {
        self.pos = pos
        self.processNoise = processNoise
        self.measurementNoise = measurementNoise
        // 初速未知：速度變異數給大，首幾幀快速學到速度。
        self.p00 = measurementNoise
        self.p11 = 0.25
    }

    mutating func predict(dt: Double) {
        let dt = min(max(dt, 0), 0.5)
        guard dt > 0 else { return }
        pos += vel * dt
        // P = F P F^T + Q，F=[[1,dt],[0,1]]，
        // Q = q * [[dt^4/4, dt^3/2],[dt^3/2, dt^2]]（連續白噪加速度）。
        let q = processNoise
        let dt2 = dt * dt
        let n00 = p00 + 2 * dt * p01 + dt2 * p11 + q * dt2 * dt2 / 4
        let n01 = p01 + dt * p11 + q * dt2 * dt / 2
        let n11 = p11 + q * dt2
        p00 = n00; p01 = n01; p11 = n11
    }

    mutating func update(measurement: Double) {
        let s = p00 + measurementNoise
        guard s > 0, s.isFinite else { return }
        let k0 = p00 / s
        let k1 = p01 / s
        let innov = measurement - pos
        pos += k0 * innov
        vel += k1 * innov
        // Joseph 形式簡化版（H=[1,0]）：P = (I-KH)P，保持對稱正定。
        let n00 = (1 - k0) * p00
        let n01 = (1 - k0) * p01
        let n11 = p11 - k1 * p01
        p00 = max(n00, 1e-9); p01 = n01; p11 = max(n11, 1e-9)
        vel = min(max(vel, -2), 2)
    }
}

/// 框 Kalman：中心 + log 尺寸，各帶速度。
/// 取代舊 velX/velY/scaleRate 固定 α=0.5 EMA（與 dt 無關、
/// 無不確定性）；預測框供 IoU 關聯與消失期間撐框。
struct BoxKalmanFilter {
    private var cx: KalmanAxis
    private var cy: KalmanAxis
    private var logW: KalmanAxis
    private var logH: KalmanAxis
    /// 上次 predict/update 的時刻（單調秒）；預測以 dt 外推不改狀態，
    /// update 時先 predict 到量測時刻再融合，避免重複外推。
    private(set) var lastT: TimeInterval

    init(bbox: CGRect, t: TimeInterval) {
        // 中心程序噪聲：手持抖動+物體橫移；量測噪聲約 (0.01)^2。
        cx = KalmanAxis(pos: Double(bbox.midX),
                        processNoise: 0.02, measurementNoise: 0.0004)
        cy = KalmanAxis(pos: Double(bbox.midY),
                        processNoise: 0.02, measurementNoise: 0.0004)
        // log 尺寸：接近成長率變化較慢，量測噪聲較大（框緣抖）。
        logW = KalmanAxis(pos: log(max(Double(bbox.width), 1e-4)),
                          processNoise: 0.05, measurementNoise: 0.0025)
        logH = KalmanAxis(pos: log(max(Double(bbox.height), 1e-4)),
                          processNoise: 0.05, measurementNoise: 0.0025)
        lastT = t
    }

    /// 外推到 t 的預測框（不改內部狀態，可重複呼叫）。
    func predictedBox(at t: TimeInterval) -> CGRect {
        var a = self
        a.predict(to: t)
        return a.box
    }

    var box: CGRect {
        let w = exp(min(max(logW.pos, -7), 0.7))
        let h = exp(min(max(logH.pos, -7), 0.7))
        return CGRect(x: cx.pos - w / 2, y: cy.pos - h / 2,
                      width: w, height: h)
    }

    /// 中心速度（正規化座標/秒）與線性尺寸變化率（/秒），
    /// 供既有 cold 成長判定沿用，不再另維護 EMA。
    var velX: Double { cx.vel }
    var velY: Double { cy.vel }
    var scaleRate: Double { (logW.vel + logH.vel) / 2 }

    mutating func predict(to t: TimeInterval) {
        let dt = t - lastT
        guard dt > 0 else { return }
        cx.predict(dt: dt); cy.predict(dt: dt)
        logW.predict(dt: dt); logH.predict(dt: dt)
        lastT = t
    }

    mutating func update(bbox: CGRect, t: TimeInterval) {
        predict(to: t)
        cx.update(measurement: Double(bbox.midX))
        cy.update(measurement: Double(bbox.midY))
        logW.update(measurement: log(max(Double(bbox.width), 1e-4)))
        logH.update(measurement: log(max(Double(bbox.height), 1e-4)))
        lastT = t
    }
}

/// 警告遲滯狀態機（per-track）。
/// seen：連續命中計數，達 triggerFrames 啟動；immediate 豁免
/// （danger/貼臉/裁切/極近/短 TTC）首幀啟動，不讓遲滯遲到危險。
/// missed：連續消失計數，超過 cancelFrames 才取消——消失期間
/// 由 Kalman 預測框撐著（coast），警告不閃爍；取消後連續計數歸零，
/// 重現須重新連續 triggerFrames（或豁免）才再觸發。
struct WarningHysteresis {
    private(set) var consecutiveSeen: Int = 0
    private(set) var missedFrames: Int = 0
    private(set) var active: Bool = false
    private var lastSeenCaptureT: TimeInterval?
    private var generation: Int = 0

    /// 本幀有偵測到。回傳警告是否啟動。
    @discardableResult
    mutating func observeSeen(triggerFrames: Int,
                              immediate: Bool) -> Bool {
        missedFrames = 0
        consecutiveSeen += 1
        if immediate || consecutiveSeen >= max(1, triggerFrames) {
            active = true
        }
        return active
    }

    /// distinct captureT 版：同圖重送不增連續計數；
    /// generation 切換（模型/backend/path）重置狀態，
    /// 舊確認不沿用到新模型。
    @discardableResult
    mutating func observeSeen(triggerFrames: Int,
                              immediate: Bool,
                              captureT: TimeInterval,
                              generation: Int) -> Bool {
        if generation != self.generation {
            reset(generation: generation)
        }
        guard captureT.isFinite,
              lastSeenCaptureT.map({ captureT > $0 }) ?? true
        else { return active }
        lastSeenCaptureT = captureT
        return observeSeen(triggerFrames: triggerFrames,
                           immediate: immediate)
    }

    mutating func reset(generation: Int) {
        self.generation = generation
        consecutiveSeen = 0
        missedFrames = 0
        active = false
        lastSeenCaptureT = nil
    }

    /// 本幀未偵測到（evaluable 幀才呼叫；不可評估幀不增不減）。
    /// 回傳警告是否仍啟動（預測撐框期間 true）。
    @discardableResult
    mutating func observeMissed(cancelFrames: Int) -> Bool {
        consecutiveSeen = 0
        missedFrames += 1
        if missedFrames > max(1, cancelFrames) {
            active = false
        }
        return active
    }
}

/// 距離移動平均（per-track 環形窗）。
/// 只用在遠離/靜止方向平滑（取代舊 EMA）；接近方向由
/// WarningEngine 既有快速通道（物理限幅+pendingNear 確認）處理，
/// MA 不拖慢 danger。窗長可調（TrackingConfig.distanceMAWindow）。
struct DistanceMovingAverage {
    private(set) var window: [Double] = []
    var capacity: Int

    init(capacity: Int = 5) {
        self.capacity = max(1, capacity)
    }

    @discardableResult
    mutating func push(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return average ?? value }
        window.append(value)
        if window.count > capacity {
            window.removeFirst(window.count - capacity)
        }
        return average ?? value
    }

    var average: Double? {
        guard !window.isEmpty else { return nil }
        return window.reduce(0, +) / Double(window.count)
    }

    mutating func reset() { window.removeAll() }
}

/// IoS/IoU 關聯政策（provisional 與 track 共用判定）：
/// IoS（交集/較小框）只准同 fine label + 面積比合理 +
/// 中心接近；同 superclass 異 fine label 只看 IoU；
/// 跨類別不靠 containment 搶 track（person 嵌 bicycle
/// 框、孩童嵌成人框皆保留各自 track）。
enum TrackAssociationPolicy {
    static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0,
              inter.height > 0 else { return 0 }
        let ia = Double(inter.width * inter.height)
        let union = Double(a.width * a.height
                           + b.width * b.height) - ia
        return union > 0 ? ia / union : 0
    }
    static func ios(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0,
              inter.height > 0 else { return 0 }
        let smaller = min(Double(a.width * a.height),
                          Double(b.width * b.height))
        return smaller > 0
            ? Double(inter.width * inter.height) / smaller : 0
    }
    /// 關聯分數（nil = 不可關聯）：IoU 為主；IoS 折減
    /// 只在同 fine label、面積比 ≥0.35、中心距 ≤0.12。
    static func associationScore(
        trackBox: CGRect, trackFineLabel: String,
        trackSuperClass: SuperClass,
        detection: Detection) -> Double? {
        let areaTrack = Double(trackBox.width * trackBox.height)
        let areaDet = Double(detection.bbox.width
                             * detection.bbox.height)
        guard areaTrack > 0, areaDet > 0 else { return nil }
        let areaRatio = min(areaTrack, areaDet)
            / max(areaTrack, areaDet)
        let centerDist = hypot(
            Double(trackBox.midX - detection.bbox.midX),
            Double(trackBox.midY - detection.bbox.midY))
        let iouValue = iou(trackBox, detection.bbox)
        let sameFine = Detector.canonicalLabel(trackFineLabel)
            == Detector.canonicalLabel(detection.fineLabel)
        if sameFine {
            if iouValue > 0 { return iouValue }
            let iosValue = ios(trackBox, detection.bbox)
            if iosValue >= 0.5, areaRatio >= 0.35,
               centerDist <= 0.12 {
                return iosValue * 0.8
            }
            return nil
        }
        if trackSuperClass == detection.superClass {
            return iouValue >= 0.5 ? iouValue : nil
        }
        // 跨類別：近乎同框才可關聯（同物跨標籤），
        // containment 本身不算。
        return iouValue >= 0.85 && areaRatio >= 0.8
            && centerDist <= 0.05 ? iouValue : nil
    }
}

/// 車輛遲滯豁免政策（provisional/track 共用）：走廊內
/// + 距離/TTC 門檻 + closing/growing 證據 + 信心足夠
/// 才 immediate；停放 bicycle/car（無 closing/growing
/// 且非 tooClose）不豁免，走正常連續幀觸發。
enum VehicleHysteresisPolicy {
    static func immediate(
        fineLabel: String, superClass: SuperClass,
        inCorridor: Bool, distanceM: Double?,
        ttcSeconds: Double?, closing: Bool, growing: Bool,
        confidence: Float, enterThreshold: Float,
        tooClose: Bool, dangerDistanceM: Double = 1.2,
        dangerTTCSeconds: Double = 1.5) -> Bool {
        guard inCorridor, confidence >= enterThreshold
        else { return false }
        if tooClose { return true }
        guard superClass == .vehicle else {
            return (distanceM.map { $0 <= dangerDistanceM }
                    ?? false)
                || (ttcSeconds.map { $0 <= dangerTTCSeconds }
                    ?? false)
        }
        let near = (distanceM.map { $0 <= dangerDistanceM }
                    ?? false)
            || (ttcSeconds.map { $0 <= dangerTTCSeconds }
                ?? false)
        return near && (closing || growing)
    }
}

/// 確認只認 distinct captureT：同圖重掃/重送不灌確認
/// 計數；generation 切換重置（模型/backend/path 變更
/// 後舊確認不沿用）。
struct DistinctCaptureConfirmation {
    private(set) var count: Int = 0
    private(set) var lastCaptureT: TimeInterval?
    private(set) var generation: Int = 0
    /// 登記一張圖；回傳是否為新的 distinct captureT
    /// （同/舊時間戳回 false 不計數）。
    @discardableResult
    mutating func register(captureT: TimeInterval,
                           generation: Int) -> Bool {
        if generation != self.generation {
            self.generation = generation
            count = 0
            lastCaptureT = nil
        }
        guard captureT.isFinite,
              lastCaptureT.map({ captureT > $0 }) ?? true
        else { return false }
        lastCaptureT = captureT
        count += 1
        return true
    }
    mutating func reset(generation: Int) {
        self.generation = generation
        count = 0
        lastCaptureT = nil
    }
}
