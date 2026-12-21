import Foundation
import CoreLocation

/// GPS 座標平滑（Kalman 濾波，位置-only 隨機漫步模型）。
///
/// 用法：每筆 CLLocation 丟進 `process(_:)`，回傳平滑後
/// 的 CLLocation；被前置過濾拒絕時回傳 nil（呼叫端保留
/// 上一筆、靠既有新鮮度過期降級，不要清掉舊值）。
/// 斷訊、停止追蹤、重新開始時呼叫 `reset()`。
///
/// 參數怎麼調：
/// - `timeUncertainty`（公尺/秒）：兩次定位之間預期可能
///   移動的距離。越大越不信上一個估計、越跟手但越抖；
///   越小越平滑但等速行走時落後越多。行人步行預設 4.0：
///   1Hz、accuracy 5m 時增益約 0.54，穩態落後約 1.2m
///   （1.4m/s 步速）；靜止抖動 RMS 約降為原始的六成。
///   若覺得轉彎/入路反應慢，調大；覺得站著還漂，調小。
/// - `maxAccuracyM`（預設 50）：horizontalAccuracy 超過
///   就丟。調小更嚴格（騎樓/室內可能整段無定位），
///   調大接受粗定位但平滑權重自動變低。
/// - `maxAgeS`（預設 10）：時間戳比現在舊超過就丟，
///   防快取舊 fix 冒充即時。App 內整合另有 5s 過期
///   閘門，實際生效取較嚴者。
/// - `maxJumpSpeedMps`（預設 70）：與上一筆接受座標的
///   距離除以 dt 超過就丟，擋 gross teleport。連續
///   `reseedAfterRejects` 筆彼此一致的跳變視為真的
///   移動（過隧道重定位），自動 reset 重新播種，
///   不會永久卡死。
///
/// 量測噪聲用 horizontalAccuracy：精度越差，新座標
/// 權重（Kalman gain）越低。不確定度（variance）隨
/// dt 增加：`P += (timeUncertainty * dt)^2`，斷訊越久
/// 越不信舊估計、恢復時越快跟上新座標。
///
/// 輸出座標為平滑值，但 horizontalAccuracy 保留原始
/// 值：√P 是模型自信、不是 GPS 真精度，拿它冒充會
/// 讓下游精確門檻（≤5m）假 precise。speed/course/
/// altitude/timestamp 等欄位原樣保留原始量測。
final class LocationKalmanFilter {
    struct Parameters {
        /// 公尺/秒，見檔頭說明。
        var timeUncertainty: Double = 4.0
        /// 前置過濾：accuracy 上限（公尺）。
        var maxAccuracyM: Double = 50
        /// 前置過濾：時間戳最大年齡（秒）。
        var maxAgeS: TimeInterval = 10
        /// 前置過濾：跳變速度上限（公尺/秒）。
        var maxJumpSpeedMps: Double = 70
        /// 連續跳變拒絕幾筆後重新播種。
        var reseedAfterRejects: Int = 3
    }

    var parameters: Parameters

    // 本地切平面（ENU 公尺）狀態：以首筆座標為原點，
    // 經度乘 cos(lat) 換公尺，不直接對經緯度濾波
    // （經度一度公尺數隨緯度變）。
    private var origin: CLLocationCoordinate2D?
    private var estimateX: Double = 0  // 東向公尺
    private var estimateY: Double = 0  // 北向公尺
    private var variance: Double = 0   // 公尺²
    private var lastTimestamp: Date?
    // 上一筆「接受」的原始座標（跳變檢查基準）。
    private var lastAccepted: CLLocation?
    // 跳變拒絕的連續一致候選（重新播種逃生）。
    private var jumpCandidate: CLLocation?
    private var jumpCandidateCount: Int = 0

    init(parameters: Parameters = Parameters()) {
        self.parameters = parameters
    }

    /// 清除狀態：下一筆有效定位原樣播種。
    func reset() {
        origin = nil
        estimateX = 0
        estimateY = 0
        variance = 0
        lastTimestamp = nil
        lastAccepted = nil
        jumpCandidate = nil
        jumpCandidateCount = 0
    }

    /// 處理一筆定位。回傳平滑後 CLLocation；
    /// 前置過濾拒絕回傳 nil。
    /// - Parameter now: 年齡檢查基準（預設現在；
    ///   測試可注入）。
    func process(_ location: CLLocation,
                 now: Date = Date()) -> CLLocation? {
        // --- 前置過濾 ---
        let accuracy = location.horizontalAccuracy
        guard accuracy.isFinite, accuracy >= 0,
              accuracy <= parameters.maxAccuracyM,
              CLLocationCoordinate2DIsValid(
                location.coordinate)
        else { return nil }
        let age = now.timeIntervalSince(location.timestamp)
        guard age <= parameters.maxAgeS else { return nil }

        // 跳變檢查：與上一筆接受座標比速度。
        if let last = lastAccepted {
            let dt = location.timestamp
                .timeIntervalSince(last.timestamp)
            let dist = location.distance(from: last)
            // 距離下限 30m：dt 很小時一般抖動不誤殺。
            if dt > 0, dist > 30,
               dist / dt > parameters.maxJumpSpeedMps {
                return noteJumpReject(location)
            }
            if dt <= 0, dist > max(accuracy, 1) {
                // 同時刻/亂序又跳開：不可信，丟。
                return nil
            }
        }
        jumpCandidate = nil
        jumpCandidateCount = 0
        return update(location)
    }

    /// 跳變拒絕累計：連續多筆彼此一致（相鄰距離在
    /// 精度範圍內）代表真的移動了，reset 後以最新
    /// 一筆重新播種，避免永久卡死。
    private func noteJumpReject(
        _ location: CLLocation) -> CLLocation? {
        if let candidate = jumpCandidate,
           location.distance(from: candidate)
            <= max(location.horizontalAccuracy,
                   candidate.horizontalAccuracy, 10) {
            jumpCandidateCount += 1
        } else {
            jumpCandidateCount = 1
        }
        jumpCandidate = location
        guard jumpCandidateCount
                >= parameters.reseedAfterRejects
        else { return nil }
        reset()
        return update(location)
    }

    private func update(
        _ location: CLLocation) -> CLLocation {
        // R 下限 1.5m：iOS accuracy 非校準 1σ，過小全信會抖。
        let accuracy = max(location.horizontalAccuracy, 1.5)
        guard let origin else {
            // 首筆播種：原樣輸出，variance=accuracy²。
            self.origin = location.coordinate
            estimateX = 0
            estimateY = 0
            variance = accuracy * accuracy
            lastTimestamp = location.timestamp
            lastAccepted = location
            return location
        }
        // 預測：不確定度隨 dt 增加。
        let dt = max(0, location.timestamp
            .timeIntervalSince(lastTimestamp
                ?? location.timestamp))
        let processNoise = parameters.timeUncertainty * dt
        variance += processNoise * processNoise
        // 更新：gain = P / (P + R)，R = accuracy²。
        // 精度越差 R 越大、gain 越小、越不信新座標。
        let gain = variance
            / (variance + accuracy * accuracy)
        let meas = enu(of: location.coordinate,
                       origin: origin)
        estimateX += gain * (meas.x - estimateX)
        estimateY += gain * (meas.y - estimateY)
        variance *= (1 - gain)
        lastTimestamp = location.timestamp
        lastAccepted = location
        // 離原點過遠（>10km）重設原點防切平面誤差：
        // 以目前估計為新原點，狀態不變。
        if hypot(estimateX, estimateY) > 10_000 {
            self.origin = coordinate(
                x: estimateX, y: estimateY, origin: origin)
            estimateX = 0
            estimateY = 0
        }
        let smoothed = coordinate(
            x: estimateX, y: estimateY,
            origin: self.origin ?? origin)
        // 回報精度保守值：不小於原始 accuracy、不小於
        // √P、不小於平滑點與原始 fix 的殘距。原始突然
        // 變準但平滑點還拖在後面時，殘距撐大回報值，
        // 擋住精確模式直到收斂，不造假精度。
        let residual = CLLocation(
            latitude: smoothed.latitude,
            longitude: smoothed.longitude)
            .distance(from: location)
        let reported = max(
            location.horizontalAccuracy,
            variance.squareRoot(), residual)
        return CLLocation(
            coordinate: smoothed,
            altitude: location.altitude,
            horizontalAccuracy: reported,
            verticalAccuracy: location.verticalAccuracy,
            course: location.course,
            courseAccuracy: location.courseAccuracy,
            speed: location.speed,
            speedAccuracy: location.speedAccuracy,
            timestamp: location.timestamp)
    }

    // MARK: - ENU 換算（本地切平面）

    private func enu(
        of coord: CLLocationCoordinate2D,
        origin: CLLocationCoordinate2D)
        -> (x: Double, y: Double) {
        let metersPerDegLat = 111_320.0
        let metersPerDegLon = 111_320.0
            * cos(origin.latitude * .pi / 180)
        return (
            x: (coord.longitude - origin.longitude)
                * metersPerDegLon,
            y: (coord.latitude - origin.latitude)
                * metersPerDegLat)
    }

    private func coordinate(
        x: Double, y: Double,
        origin: CLLocationCoordinate2D)
        -> CLLocationCoordinate2D {
        let metersPerDegLat = 111_320.0
        let metersPerDegLon = max(
            111_320.0 * cos(origin.latitude * .pi / 180),
            1)
        return CLLocationCoordinate2D(
            latitude: origin.latitude
                + y / metersPerDegLat,
            longitude: origin.longitude
                + x / metersPerDegLon)
    }
}
