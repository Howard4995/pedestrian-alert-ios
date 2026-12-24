import Foundation
import CoreLocation
import MapKit
import UIKit

/// Apple 地圖貼雷達（顯示 only，絕不進警告/綠燈/方向決策）：
/// MKMapSnapshotter 北向俯視快照（20×20m、512pt×2=1024px、
/// mutedStandard、POI 全關、關 traffic、鎖 light）→ JPEG
/// 經獨立 eval 送 JS，WebGL 地面 quad 與點雲共用雷達 MVP
/// （eye 3.6 / center -2.4 / fov 50，見 bridge.js）。
/// GPS 中心點釘雷達原點 (0,0)，地圖 1 公尺＝雷達 1 公尺，
/// 可見直徑 16m（半徑 8m 與雷達同尺寸），多出的 2m 邊是
/// 捲動餘裕。不 snap-to-road、不 Kalman 拉正、不手動校準：
/// 之後 fix 與錨點的 EN 差只做地圖捲動（藍點留原點、地圖
/// 在腳下移），重產圖以最新 fix 重新釘原點，GPS 跳動照實
/// 顯示。座標不進 JS（payload 只帶雷達座標四角/精度/年齡/
/// 狀態）、不進 log、不上雲；圖只留記憶體 current+pending
/// 兩張、不寫磁碟快取、不預抓/批量下載/抽道路幾何。
/// PiP 第一期不放地圖（本類不接 PiPController）。
@MainActor
final class MapOverlayController {
    /// payload 小欄位（WebBridge 組包時讀，座標不在其中）。
    struct Fields {
        var seq: Int64?
        var corners: [[Double]]?   // NW/NE/SE/SW 雷達座標 [x, dist]
        var spanM: Double?
        var accuracyM: Double?
        var ageMs: Int?
        var status: String
        /// 效能守衛凍結中：顯示層地圖 alpha 上限 0.12
        /// （JS displayHz<26 同義，原生以 perfTier 為準，
        /// Metal 不必再猜 displayHz）。
        var perfFrozen: Bool = false
    }

    struct ImageToSend {
        var seq: Int64
        var base64: String
    }

    private struct StoredImage {
        var seq: Int64
        var base64: String
        var anchor: CLLocation
        var centerEN: (e: Double, n: Double)  // 圖中心相對錨點 EN
        var spanM: Double
        var generatedAt: TimeInterval         // systemUptime
    }

    var onStatus: ((String) -> Void)?
    /// 警告等級提供者（引擎 state.level）：報警中禁產圖/
    /// 編碼/傳送/換圖，只犧牲地圖、永不降警告/點雲/雲端。
    var alarmLevelProvider: (() -> WarningLevel)?

    private let hub: LocationHub
    private(set) var enabled = false
    private var running = false
    private var foreground = true

    private var latestFix: CLLocation?
    private var current: StoredImage?    // 已送 JS 顯示中
    private var pending: StoredImage?    // 已產圖待送（報警延後）
    private var nextSeq: Int64 = 0

    // Heading：trueHeading 為主（accuracy 0–25° 採用，圓形
    // 低通 tau 0.25s 只平滑抖動）；無效且 speed≥1m/s、
    // courseAccuracy≤25° 才用 course，hysteresis 防跳變。
    // 不用磁北、不用 IMU yaw、不彈校準畫面；heading 從未
    // 取得就不顯示地圖，不假裝北向。
    private var headingDeg: Double?
    private var headingVec: (x: Double, y: Double)?
    private var headingUpdatedAt: TimeInterval = 0
    private var headingSource: String?   // "true" / "course"
    private var trueValidStreak = 0
    private var trueInvalidStreak = 0
    private var lastTrueValidAt: TimeInterval = -.infinity
    private var lastCourseValidAt: TimeInterval = -.infinity

    private var snapshotter: MKMapSnapshotter?
    private var generation = 0
    private var lastAttemptAt: TimeInterval = -.infinity
    private var backoffUntil: TimeInterval = 0
    private var failureStreak = 0
    private var forceRegen = false

    // 效能守衛（只犧牲地圖）：display fps（bridge ack Hz，
    // 30 目標）≥28.5 產圖間隔 5s；26–28.5 改 10s（JS 取消
    // crossfade）；<26 持續 2s 或 ack p95>50ms 凍結產圖換圖
    // （JS 地圖淡至 0.12）；恢復 fps≥29 持續 5s 才升一級。
    // thermal serious/critical 停產圖，Low Power 間隔 ≥15s，
    // 雲端 frame age p95>800ms 延後產圖。
    private enum PerfTier { case normal, degraded, frozen }
    private var perfTier: PerfTier = .normal
    private var displayHz: Double?
    private var ackP95Ms: Double?
    private var metricsAt: TimeInterval = -.infinity
    private var lowFpsSince: TimeInterval?
    private var recoverSince: TimeInterval?
    private var cloudAgeSamples: [Int] = []

    private var alarmActive = false
    private var alarmEndedAt: TimeInterval = -.infinity

    private var timer: Timer?
    private var statusText = "雷達地圖：關閉"
    private var now: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    init(hub: LocationHub) {
        self.hub = hub
        hub.addLocationObserver { [weak self] loc in
            self?.handleFix(loc)
        }
        hub.addHeadingObserver { [weak self] trueHeading, accuracy in
            self?.handleHeading(trueHeading: trueHeading,
                                 accuracy: accuracy)
        }
        hub.addAuthorizationObserver { [weak self] _ in
            self?.evaluate()
        }
    }

    // MARK: - 開關/生命週期

    /// 開關手勢（engine didSet）開啟才請求授權；
    /// init 同步持久化狀態時 requestAuthorization=false，
    /// 不在啟動彈窗（未授權誠實顯示待授權）。
    func setEnabled(_ on: Bool, requestAuthorization: Bool = true) {
        guard on != enabled else { return }
        enabled = on
        if on {
            if requestAuthorization {
                hub.requestAuthorizationIfNeeded()
            }
            if running { start() }
            evaluate()
        } else {
            cancelInFlight()
            hub.stopConsumer(.map)
            stopTimer()
            current = nil
            pending = nil
            latestFix = nil
            resetHeading()
            resetMetrics()
            setStatus("雷達地圖：關閉")
        }
    }

    /// 偵測啟動（engine.start，開關開時呼叫）。
    func start() {
        running = true
        guard enabled else { return }
        hub.startConsumer(.map)
        startTimer()
        evaluate()
    }

    /// 停偵測：cancel 產圖、清圖（重啟不拿舊錨點冒充新位置）。
    func stop() {
        running = false
        cancelInFlight()
        hub.stopConsumer(.map)
        stopTimer()
        current = nil
        pending = nil
        latestFix = nil
        resetHeading()
        resetMetrics()
        evaluate()
    }

    /// 切背景 cancel 產圖（PiP 背景續跑亦然，地圖不進 PiP）；
    /// 回前景重新評估（圖齡/位移觸發重產）。
    func setForeground(_ active: Bool) {
        foreground = active
        if !active {
            cancelInFlight()
        } else {
            evaluate()
        }
    }

    /// bridge 量測回饋（display ack Hz / ack p95 / 雲端圖齡）：
    /// 只供地圖效能守衛，不進警告判定。
    func noteDisplayMetrics(hz: Double?, ackP95Ms: Double?,
                            cloudAgeMs: Int?) {
        if let hz, hz.isFinite, hz > 0 { displayHz = hz }
        if let ackP95Ms, ackP95Ms.isFinite { self.ackP95Ms = ackP95Ms }
        if displayHz != nil || ackP95Ms != nil { metricsAt = now }
        if let cloudAgeMs {
            cloudAgeSamples.append(cloudAgeMs)
            if cloudAgeSamples.count > 60 {
                cloudAgeSamples.removeFirst(
                    cloudAgeSamples.count - 60)
            }
        } else {
            // 雲端無圖齡 = unknown，清 samples 不拿舊 p95 延後。
            cloudAgeSamples = []
        }
    }

    // MARK: - payload / 傳輸

    /// 目前可顯示圖：pending 產出即供顯示（Metal 不等 JS
    /// eval ack 才換圖，與 JS 傳輸解耦；JS 仍走
    /// imageToSend/markImageSent 供 WebGL fallback）。
    /// 報警中/結束後 1s 內與效能凍結時不換新圖，續用
    /// current（同 JS 延後換圖守衛，只犧牲地圖新鮮度）。
    private func displayImage() -> StoredImage? {
        if let pending, !alarmActive,
           now - alarmEndedAt >= 1.0,
           perfTier != .frozen {
            return pending
        }
        return current
    }

    /// heading 過期：最後有效 heading 年齡 >5s 且 course
    /// 亦無新值（>5s）就不顯示地圖，不拿舊方向假裝對齊。
    /// course 來源另有 evaluate() >2s 清除，此處主要擋
    /// trueHeading 靜止無 callback 的老化。
    private var headingStale: Bool {
        headingDeg != nil
            && now - headingUpdatedAt > 5
            && now - lastCourseValidAt > 5
    }

    func fields() -> Fields {
        guard enabled else {
            return Fields(seq: nil, corners: nil, spanM: nil,
                          accuracyM: nil, ageMs: nil, status: "off")
        }
        let status = currentStatusText()
        let frozen = perfTier == .frozen
        guard running, foreground,
              hub.accuracyAuthorization == .fullAccuracy,
              let image = displayImage(),
              let fix = latestFix,
              fix.horizontalAccuracy >= 0,
              fix.horizontalAccuracy <= 50,
              Date().timeIntervalSince(fix.timestamp) <= 10,
              !headingStale,
              let heading = headingDeg else {
            return Fields(seq: nil, corners: nil, spanM: nil,
                          accuracyM: latestFixAccuracy(),
                          ageMs: currentAgeMs(), status: status,
                          perfFrozen: frozen)
        }
        return Fields(
            seq: image.seq,
            corners: corners(image: image, fix: fix,
                             headingDeg: heading),
            spanM: image.spanM,
            accuracyM: latestFixAccuracy(),
            ageMs: max(0, Int((now - image.generatedAt) * 1000)),
            status: status,
            perfFrozen: frozen)
    }

    /// 待送圖（bridge 獨立 eval 用）：報警中及結束後 1s
    /// 延後送圖；JS reload 時 bridge 清 lastSentSeq 後以
    /// resendCurrent 取 current 重送。
    func imageToSend(lastSentSeq: Int64?,
                     resendCurrent: Bool) -> ImageToSend? {
        guard enabled, running, foreground, !alarmActive,
              perfTier != .frozen,
              now - alarmEndedAt >= 1.0 else { return nil }
        if let pending, pending.seq != lastSentSeq {
            return ImageToSend(seq: pending.seq,
                               base64: pending.base64)
        }
        if resendCurrent, let current,
           current.seq != lastSentSeq {
            return ImageToSend(seq: current.seq,
                               base64: current.base64)
        }
        return nil
    }

    /// Metal 雷達層取目前顯示圖（JPEG Data，seq 快取由
    /// 呼叫端把關不重複 decode）；與 fields() 同走
    /// displayImage()，pending 產出即供 Metal、不等 JS
    /// ack（報警/凍結延後換圖規則同 fields）。座標不外洩。
    func currentImage() -> (seq: Int64, jpeg: Data)? {
        guard let image = displayImage(),
              let data = Data(base64Encoded: image.base64)
        else { return nil }
        return (image.seq, data)
    }

    func markImageSent(seq: Int64) {
        if let pending, pending.seq == seq {
            current = pending
            self.pending = nil
            evaluate()
        }
    }

    /// eval 失敗清 seq：pending 丟棄、強制下次重產，
    /// current 舊圖保留顯示，不擋警告。
    func markImageSendFailed(seq: Int64) {
        if pending?.seq == seq {
            pending = nil
            forceRegen = true
            evaluate()
        }
    }

    // MARK: - fix / heading

    private func handleFix(_ loc: CLLocation) {
        guard enabled, running else { return }
        latestFix = loc
        // course 備援 heading（trueHeading 無效時才用）。
        if loc.speed >= 1.0, loc.course >= 0,
           loc.courseAccuracy >= 0, loc.courseAccuracy <= 25 {
            lastCourseValidAt = now
            considerHeading(deg: loc.course, source: "course")
        }
        evaluate()
    }

    private func handleHeading(trueHeading: Double,
                               accuracy: Double) {
        guard enabled, running else { return }
        if trueHeading >= 0, accuracy >= 0, accuracy <= 25 {
            trueValidStreak += 1
            trueInvalidStreak = 0
            lastTrueValidAt = now
            considerHeading(deg: trueHeading, source: "true")
        } else {
            trueInvalidStreak += 1
            trueValidStreak = 0
            // true 連續無效且 course 未接手：清 heading，
            // 不拿舊方向假裝對齊（靜止無 callback 不在此
            // 誤殺，失效以實際無效 callback 為準）。
            if trueInvalidStreak >= 2,
               headingSource != "course" {
                headingDeg = nil
                headingVec = nil
                headingSource = nil
            }
        }
    }

    private func considerHeading(deg: Double, source: String) {
        // hysteresis：course→true 須連續 3 筆有效 true 才切；
        // true→course 須連續 2 筆 true 無效才切，防跳變。
        if let current = headingSource, current != source {
            if source == "true", trueValidStreak < 3 { return }
            if source == "course", trueInvalidStreak < 2,
               headingDeg != nil { return }
        }
        headingSource = source
        let rad = deg * Double.pi / 180
        let v = (x: sin(rad), y: cos(rad))
        let t = now
        if let old = headingVec, headingDeg != nil {
            let dt = min(max(t - headingUpdatedAt, 0), 1.0)
            let k = 1 - exp(-dt / 0.25)
            var x = old.x + k * (v.x - old.x)
            var y = old.y + k * (v.y - old.y)
            let len = hypot(x, y)
            if len > 1e-6 { x /= len; y /= len }
            headingVec = (x, y)
            var degOut = atan2(x, y) * 180 / Double.pi
            if degOut < 0 { degOut += 360 }
            headingDeg = degOut
        } else {
            headingVec = v
            headingDeg = deg
        }
        headingUpdatedAt = t
    }

    // MARK: - 產圖評估

    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        t.tolerance = 0.05
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func evaluate() {
        // course 來源失效 >2s（speed<1/courseAcc 無效使
        // lastCourseValidAt 不再更新）且無有效 true 接手：
        // 清 heading 不假裝方向。
        if headingSource == "course",
           now - lastCourseValidAt > 2,
           now - lastTrueValidAt > 2 {
            headingDeg = nil
            headingVec = nil
            headingSource = nil
        }
        updateAlarmState()
        updatePerfTier()
        setStatus(currentStatusText())
        guard enabled, running, foreground,
              snapshotter == nil,
              hub.isAuthorized,
              hub.accuracyAuthorization == .fullAccuracy,
              let fix = qualifiedFix() else { return }
        // pending 卡死防護：JS 停送時 pending 永不被 ack，
        // 過齡/位移即清掉允許重產（Metal 顯示不凍結舊錨點）。
        if let pending,
           now - pending.generatedAt > 15 ||
           fix.distance(from: pending.anchor) >= 3.0 {
            self.pending = nil
        }
        guard pending == nil else { return }
        // 觸發：首圖 / 位移離錨點 ≥3m / 圖齡 >15s / 強制重產。
        let anchor = current?.anchor
        let displaced = anchor.map {
            fix.distance(from: $0) >= 3.0
        } ?? false
        let aged = current.map { now - $0.generatedAt > 15 }
            ?? false
        guard current == nil || displaced || aged || forceRegen
        else { return }
        // 效能守衛：只犧牲地圖。
        guard perfTier != .frozen,
              ProcessInfo.processInfo.thermalState != .serious,
              ProcessInfo.processInfo.thermalState != .critical,
              !alarmActive, now - alarmEndedAt >= 1.5,
              cloudAgeP95Ms() <= 800 else { return }
        var interval: TimeInterval = perfTier == .degraded ? 10 : 5
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            interval = max(interval, 15)
        }
        guard now - lastAttemptAt >= interval,
              now >= backoffUntil else { return }
        generate(anchor: fix)
    }

    private func qualifiedFix() -> CLLocation? {
        guard let fix = latestFix,
              fix.horizontalAccuracy >= 0,
              fix.horizontalAccuracy <= 50,
              Date().timeIntervalSince(fix.timestamp) <= 5,
              Date().timeIntervalSince(fix.timestamp) >= -1
        else { return nil }
        return fix
    }

    private func updateAlarmState() {
        let level = alarmLevelProvider?() ?? .notReady
        let active = level == .caution || level == .danger
        if !alarmActive, active {
            // 報警開始即 cancel 在途產圖，不與報警搶資源。
            cancelInFlight()
        }
        if alarmActive, !active { alarmEndedAt = now }
        alarmActive = active
    }

    private func updatePerfTier() {
        let t = now
        // metrics 過期 >3s = unknown：清量測與守衛等級，
        // 不拿舊 fps 永久凍結地圖（警告本就不受影響）。
        if t - metricsAt > 3, displayHz != nil || ackP95Ms != nil {
            displayHz = nil
            ackP95Ms = nil
            perfTier = .normal
            lowFpsSince = nil
            recoverSince = nil
        }
        let p95Bad = (ackP95Ms ?? 0) > 50
        if p95Bad {
            perfTier = .frozen
            recoverSince = nil
            return
        }
        guard let hz = displayHz else { return }
        if hz < 26 {
            if lowFpsSince == nil { lowFpsSince = t }
            if let since = lowFpsSince, t - since >= 2 {
                perfTier = .frozen
            }
            recoverSince = nil
        } else {
            lowFpsSince = nil
            if perfTier == .frozen || perfTier == .degraded {
                if hz >= 29 {
                    if recoverSince == nil { recoverSince = t }
                    if let since = recoverSince, t - since >= 5 {
                        // 恢復持續 5s 才升一級。
                        perfTier = perfTier == .frozen
                            ? .degraded : .normal
                        recoverSince = nil
                    }
                } else {
                    recoverSince = nil
                    if perfTier != .frozen, hz < 28.5 {
                        perfTier = .degraded
                    }
                }
            } else if hz < 28.5 {
                perfTier = .degraded
            }
        }
    }

    private func cloudAgeP95Ms() -> Int {
        guard cloudAgeSamples.count >= 10 else { return 0 }
        let sorted = cloudAgeSamples.sorted()
        return sorted[min(sorted.count - 1,
                          Int(Double(sorted.count) * 0.95))]
    }

    private func generate(anchor fix: CLLocation) {
        generation += 1
        let gen = generation
        lastAttemptAt = now
        forceRegen = false
        let options = MKMapSnapshotter.Options()
        let center = MKMapPoint(fix.coordinate)
        let pointsPerMeter = MKMapPointsPerMeterAtLatitude(
            fix.coordinate.latitude)
        let sidePoints = 20.0 * pointsPerMeter
        options.mapRect = MKMapRect(
            x: center.x - sidePoints / 2,
            y: center.y - sidePoints / 2,
            width: sidePoints, height: sidePoints)
        options.size = CGSize(width: 512, height: 512)
        options.scale = 2
        options.mapType = .mutedStandard
        options.pointOfInterestFilter = .excludingAll
        // snapshot Options 無 showsTraffic（交通層不進快照）
        options.traitCollection = UITraitCollection(
            userInterfaceStyle: .light)
        let snapshotter = MKMapSnapshotter(options: options)
        self.snapshotter = snapshotter
        let anchorCoord = fix.coordinate
        let queue = DispatchQueue.global(qos: .utility)
        snapshotter.start(with: queue) { [weak self] snapshot, _ in
            // 產圖/編碼/base64 全離主執行緒低優先級，
            // 不與報警共用 lock。
            var result: (base64: String, centerEN: (Double, Double),
                         spanM: Double)?
            if let snapshot {
                result = Self.encode(snapshot: snapshot,
                                     anchor: anchorCoord)
            }
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else {
                    return
                }
                self.snapshotter = nil
                guard self.enabled, self.running,
                      self.foreground else { return }
                if let result {
                    self.failureStreak = 0
                    self.nextSeq += 1
                    self.pending = StoredImage(
                        seq: self.nextSeq,
                        base64: result.base64,
                        anchor: fix,
                        centerEN: result.centerEN,
                        spanM: result.spanM,
                        generatedAt: self.now)
                } else {
                    // 失敗退避 5/15/30s，舊圖保留，永不擋警告。
                    let backoffs: [TimeInterval] = [5, 15, 30]
                    let idx = min(self.failureStreak,
                                  backoffs.count - 1)
                    self.backoffUntil = self.now + backoffs[idx]
                    self.failureStreak += 1
                }
                self.evaluate()
            }
        }
    }

    /// snapshot 驗實際 span（point(for:) 比例驗證，非 GPS
    /// 校準）＋ JPEG 編碼（q0.72，硬上限 150KB，超限降
    /// 品質/尺寸重編，仍超限回 nil 走退避）。
    private nonisolated static func encode(
        snapshot: MKMapSnapshotter.Snapshot,
        anchor: CLLocationCoordinate2D
    ) -> (base64: String, centerEN: (Double, Double),
          spanM: Double)? {
        let size = snapshot.image.size
        guard size.width > 0, size.height > 0 else { return nil }
        // 實際 span：錨點東/西各 10m 座標的像素距反推。
        let pointsPerMeter = MKMapPointsPerMeterAtLatitude(
            anchor.latitude)
        let centerPoint = MKMapPoint(anchor)
        let eastCoord = MKMapPoint(
            x: centerPoint.x + 10 * pointsPerMeter,
            y: centerPoint.y).coordinate
        let westCoord = MKMapPoint(
            x: centerPoint.x - 10 * pointsPerMeter,
            y: centerPoint.y).coordinate
        let pxEast = snapshot.point(for: eastCoord).x
        let pxWest = snapshot.point(for: westCoord).x
        let pxPerMeter = abs(pxEast - pxWest) / 20
        guard pxPerMeter > 1 else { return nil }
        let spanM = Double(size.width) / Double(pxPerMeter)
        // 圖中心相對錨點 EN：Snapshot 無 coordinate(for:)，
        // 以錨點像素 point(for:) 反推（中心偏差照實進四角）。
        let anchorPx = snapshot.point(for: anchor)
        let centerEN = (
            Double(size.width / 2 - anchorPx.x) / Double(pxPerMeter),
            Double(anchorPx.y - size.height / 2) / Double(pxPerMeter))
        guard spanM >= 10, spanM <= 40 else { return nil }

        let maxBytes = 150 * 1024
        var image = snapshot.image
        for quality in [0.72, 0.6, 0.5, 0.4] {
            if let data = image.jpegData(
                compressionQuality: CGFloat(quality)),
               data.count <= maxBytes {
                return (data.base64EncodedString(), centerEN, spanM)
            }
        }
        // 仍超限：縮到 768/512px 再編（顯示 quad 不變，
        // span/UV 不受像素尺寸影響，1:1 維持）。
        for side in [768.0, 512.0] {
            let target = CGSize(width: side, height: side)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(
                size: target, format: format)
            image = renderer.image { _ in
                snapshot.image.draw(
                    in: CGRect(origin: .zero, size: target))
            }
            if let data = image.jpegData(compressionQuality: 0.6),
               data.count <= maxBytes {
                return (data.base64EncodedString(), centerEN, spanM)
            }
        }
        return nil
    }

    private func resetHeading() {
        headingDeg = nil
        headingVec = nil
        headingSource = nil
        trueValidStreak = 0
        trueInvalidStreak = 0
        lastTrueValidAt = -.infinity
        lastCourseValidAt = -.infinity
    }

    private func resetMetrics() {
        displayHz = nil
        ackP95Ms = nil
        metricsAt = -.infinity
        perfTier = .normal
        lowFpsSince = nil
        recoverSince = nil
        cloudAgeSamples = []
        alarmActive = false
        alarmEndedAt = -.infinity
    }

    private func cancelInFlight() {
        generation += 1
        snapshotter?.cancel()
        snapshotter = nil
    }

    // MARK: - 幾何/狀態

    /// EN（公尺）→ 雷達座標：x=E·cosθ−N·sinθ、
    /// d=E·sinθ+N·cosθ（θ=heading，北前東右）。
    private func corners(image: StoredImage, fix: CLLocation,
                         headingDeg: Double) -> [[Double]] {
        let scroll = Self.enOffset(from: image.anchor.coordinate,
                                   to: fix.coordinate)
        let half = image.spanM / 2
        let theta = headingDeg * Double.pi / 180
        let cosT = cos(theta), sinT = sin(theta)
        // NW/NE/SE/SW（UV (0,0)/(1,0)/(1,1)/(0,1)，北向上）
        let enCorners: [(e: Double, n: Double)] = [
            (-half, half), (half, half),
            (half, -half), (-half, -half),
        ]
        return enCorners.map { corner in
            let e = image.centerEN.e + corner.e - scroll.e
            let n = image.centerEN.n + corner.n - scroll.n
            let x = e * cosT - n * sinT
            let d = e * sinT + n * cosT
            return [(x * 1000).rounded() / 1000,
                    (d * 1000).rounded() / 1000]
        }
    }

    private nonisolated static func enOffset(
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D
    ) -> (e: Double, n: Double) {
        let earthR = 6_371_000.0
        let dLat = (to.latitude - from.latitude) * Double.pi / 180
        var dLon = (to.longitude - from.longitude) * Double.pi / 180
        if dLon > Double.pi { dLon -= 2 * Double.pi }
        if dLon < -Double.pi { dLon += 2 * Double.pi }
        let n = dLat * earthR
        let e = dLon * earthR
            * cos(from.latitude * Double.pi / 180)
        return (e, n)
    }

    private func latestFixAccuracy() -> Double? {
        guard let fix = latestFix, fix.horizontalAccuracy >= 0
        else { return nil }
        return (fix.horizontalAccuracy * 10).rounded() / 10
    }

    private func currentAgeMs() -> Int? {
        guard let current else { return nil }
        return max(0, Int((now - current.generatedAt) * 1000))
    }

    private func currentStatusText() -> String {
        guard enabled else { return "雷達地圖：關閉" }
        switch hub.authorizationStatus {
        case .denied, .restricted:
            return "雷達地圖：定位未授權，不顯示地圖"
        case .notDetermined:
            return "雷達地圖：待授權定位"
        default:
            break
        }
        if hub.accuracyAuthorization != .fullAccuracy {
            return "雷達地圖：約略定位無法對齊，不顯示地圖"
        }
        guard running else {
            return "雷達地圖：偵測啟動後顯示（只顯示不判別）"
        }
        guard headingDeg != nil else {
            return "雷達地圖：等待方向（無 heading 不顯示）"
        }
        if headingStale {
            return "雷達地圖：方向過期，不顯示地圖"
        }
        guard let fix = latestFix else {
            return "雷達地圖：等待 GPS"
        }
        if Date().timeIntervalSince(fix.timestamp) > 10 {
            return "雷達地圖：GPS 過期，不顯示地圖"
        }
        if fix.horizontalAccuracy < 0
            || fix.horizontalAccuracy > 50 {
            return current == nil
                ? "雷達地圖：GPS 精度不足，不產圖"
                : "雷達地圖：GPS 精度不足，不顯示地圖"
        }
        if perfTier == .frozen {
            return "雷達地圖：效能守衛凍結產圖（警告優先）"
        }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical {
            return "雷達地圖：裝置過熱，暫停產圖"
        }
        if displayImage() == nil {
            return snapshotter != nil
                ? "雷達地圖：載入中（Apple 地圖）"
                : "雷達地圖：等待產圖（Apple 地圖）"
        }
        return "雷達地圖：顯示中（只顯示不判別）"
    }

    private func setStatus(_ text: String) {
        guard text != statusText else { return }
        statusText = text
        onStatus?(text)
    }
}
