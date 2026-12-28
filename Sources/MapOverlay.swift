import Foundation
import CoreLocation
import MapKit
import UIKit

/// Apple 地圖貼雷達（顯示 only，絕不進警告/綠燈/方向決策）：
/// MKMapSnapshotter 北向俯視快照（34×34m、640pt×2=1280px、
/// standard（v1.81：muted 與雷達地面同色系、alpha 下
/// 不可見，Howard 實機回報）、POI 全關、鎖 dark：
/// Howard 2026-12-24 路面調成 Apple Maps 深灰色）→ JPEG
/// 經獨立 eval 送 JS，WebGL 地面 quad 與點雲共用雷達 MVP
/// （eye 3.6 / center -2.4 / fov 50，見 bridge.js）。
/// GPS 中心點釘雷達原點 (0,0)，地圖 1 公尺＝雷達 1 公尺，
/// 可見半徑 14m（v1.93 Howard），多出的 3m 邊是
/// 捲動餘裕。不 snap-to-road、不 Kalman 拉正、不手動校準：
/// 之後 fix 與錨點的 EN 差只做地圖捲動（藍點留原點、地圖
/// 在腳下移），重產圖以最新 fix 重新釘原點，GPS 跳動照實
/// 顯示。座標不進 JS（payload 只帶雷達座標四角/精度/年齡/
/// 狀態）、不進 log、不上雲；圖只留記憶體 current+pending
/// 兩張、不寫磁碟快取、不預抓/批量下載/抽道路幾何。
/// v2.03 PiP 雷達同貼此底圖（引擎取 fields+currentImage
/// 送 PiPController）：PiP 武裝/浮起期間 pipActive 放行
/// 背景產圖與顯示（前景閘改 foreground||pipActive），
/// GPS 新鮮度門檻不變，過期不顯示；heading 靜止過期
/// 以最後方向續顯（v2.17 Howard）；JS 傳輸仍前景限定（imageToSend 不變）。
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
    }

    struct ImageToSend {
        var seq: Int64
        var base64: String
    }

    private struct StoredImage {
        var seq: Int64
        // v1.80 P0-2：存 JPEG Data + snapshot CGImage，
        // base64 只在送 JS 時產生（imageToSend），Metal
        // 直接以 CGImage 非同步建紋理，draw 幀零解碼。
        var jpeg: Data
        var cgImage: CGImage?
        var anchor: CLLocation
        var centerEN: (e: Double, n: Double)  // 圖中心相對錨點 EN
        var spanM: Double
        var generatedAt: TimeInterval         // systemUptime
    }

    var onStatus: ((String) -> Void)?

    private let hub: LocationHub
    private(set) var enabled = false
    private var running = false
    private var foreground = true
    /// PiP 武裝/浮起中（引擎同步）：背景 PiP 時底圖
    /// 繼續產圖/捲動/顯示；收窗/停偵測/關地圖即清。
    private var pipActive = false
    private var displayAllowed: Bool { foreground || pipActive }

    private var latestFix: CLLocation?
    private var current: StoredImage?    // 已送 JS 顯示中
    private var pending: StoredImage?    // 已產圖待送 JS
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
    private var snapshotDeadline: DispatchWorkItem?
    private var generation = 0
    private var lastAttemptAt: TimeInterval = -.infinity
    private var backoffUntil: TimeInterval = 0
    private var failureStreak = 0
    private var forceRegen = false
    // v1.88 Howard 真機「等待產圖」無地圖：snapshot 失敗
    // 原本把 error 丟棄、只退避，狀態永遠只寫等待產圖，
    // 無從分辨卡在哪。改為記錄失敗原因進狀態文案，並
    // 依序降級重試產圖規格（34m/640pt → 34m/512pt →
    // 28m/512pt，皆 1m=1m、深灰樣式不變）；成功規格
    // 黏住，之後重產直接用成功的那組，不反覆撞失敗規格。
    private var snapshotVariant = 0
    private var lastFailureText: String?

    // v1.79（Howard）：無效能守衛凍結——fps/ack/報警/過熱/
    // 雲端幀齡都不擋產圖、傳送、換圖，地圖照常顯示。
    // 只保留產圖最小間隔 5s 與失敗退避，避免連打 snapshotter。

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
            pipActive = false
            cancelInFlight()
            hub.stopConsumer(.map)
            stopTimer()
            current = nil
            pending = nil
            latestFix = nil
            resetHeading()
            setStatus("雷達地圖：關閉")
        }
    }

    /// 偵測啟動（engine.start，開關開時呼叫）。
    func start() {
        running = true
        lastFailureText = nil
        guard enabled else { return }
        // 開關持久化 ON 但授權被重置（換版重簽/只允許
        // 一次）時，啟動偵測是使用者手勢：補請求授權，
        // 不讓「開關開著但 GPS 永不啟動」成為死路。
        hub.requestAuthorizationIfNeeded()
        hub.startConsumer(.map)
        startTimer()
        evaluate()
    }

    /// 停偵測：cancel 產圖、清圖（重啟不拿舊錨點冒充新位置）。
    func stop() {
        running = false
        pipActive = false
        cancelInFlight()
        hub.stopConsumer(.map)
        stopTimer()
        current = nil
        pending = nil
        latestFix = nil
        resetHeading()
        evaluate()
    }

    /// 切背景：PiP 未武裝 cancel 產圖；PiP 武裝/浮起中
    /// 保留產圖與底圖供 PiP 雷達（v2.03）。回前景重新
    /// 評估（圖齡/位移觸發重產）。
    func setForeground(_ active: Bool) {
        foreground = active
        if !active {
            if !pipActive { cancelInFlight() }
        } else {
            evaluate()
        }
    }

    /// PiP 武裝/浮起狀態同步（引擎 updatePiPWarningBanner
    /// 送 true、disarm/forceClear 送 false）：背景 PiP
    /// 期間放行產圖/顯示，收窗且在背景即 cancel 不留
    /// 背景產圖。地圖開關關閉時 fields 恆 off，PiP 無圖。
    func setPiPActive(_ active: Bool) {
        guard active != pipActive else { return }
        pipActive = active
        if active {
            evaluate()
        } else if !foreground {
            cancelInFlight()
        }
    }

    // MARK: - payload / 傳輸

    /// 目前可顯示圖：pending 產出即供顯示（Metal 不等 JS
    /// eval ack 才換圖，與 JS 傳輸解耦；JS 仍走
    /// imageToSend/markImageSent 供 WebGL fallback）。
    private func displayImage() -> StoredImage? {
        return pending ?? current
    }

    /// heading 過期：最後有效 heading 年齡 >5s 且 course
    /// 亦無新值（>5s）。v2.17 起不擋顯示，以最後方向續顯
    ///（狀態文案揭露），僅供 status 判定。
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
        guard running, displayAllowed,
              hub.accuracyAuthorization == .fullAccuracy,
              let image = displayImage(),
              let fix = latestFix,
              fix.horizontalAccuracy >= 0,
              fix.horizontalAccuracy <= 50,
              Date().timeIntervalSince(fix.timestamp) <= 10,
              let heading = headingDeg else {
            return Fields(seq: nil, corners: nil, spanM: nil,
                          accuracyM: latestFixAccuracy(),
                          ageMs: currentAgeMs(), status: status)
        }
        return Fields(
            seq: image.seq,
            corners: corners(image: image, fix: fix,
                             headingDeg: heading),
            spanM: image.spanM,
            accuracyM: latestFixAccuracy(),
            ageMs: max(0, Int((now - image.generatedAt) * 1000)),
            status: status)
    }

    /// 待送圖（bridge 獨立 eval 用，WebGL fallback 才送）；
    /// base64 在此才由 JPEG Data 產生，且只在 seq 未送過
    /// 時產生。JS reload 時 bridge 清 lastSentSeq，current
    /// 因 seq 不同即重送；Metal 失敗轉換時 bridge 立
    /// resendCurrent，current 同樣以未送 seq 補送，不空窗。
    func imageToSend(lastSentSeq: Int64?,
                     resendCurrent: Bool) -> ImageToSend? {
        guard enabled, running, foreground else { return nil }
        if let pending, pending.seq != lastSentSeq {
            return ImageToSend(
                seq: pending.seq,
                base64: pending.jpeg.base64EncodedString())
        }
        if let current, current.seq != lastSentSeq,
           resendCurrent || pending == nil {
            return ImageToSend(
                seq: current.seq,
                base64: current.jpeg.base64EncodedString())
        }
        return nil
    }

    /// Metal 雷達層取目前顯示圖 CGImage（非同步建紋理，
    /// seq 快取由呼叫端把關）；與 fields() 同走
    /// displayImage()，pending 產出即供 Metal、不等 JS
    /// ack。座標不外洩。
    func currentImage() -> (seq: Int64, cgImage: CGImage)? {
        guard let image = displayImage(),
              let cgImage = image.cgImage else { return nil }
        return (image.seq, cgImage)
    }

    /// v1.80 P0-1：pending→current 不靠 JS ack。Metal
    /// 健康時 bridge 停送 JS 圖並呼叫此推進，pending 不
    /// 卡住重產；之後 Metal 失敗，current 以未送 seq
    /// 經 imageToSend 補送 JS（mapResendNeeded）。
    func promotePendingWithoutAck() {
        guard let pending else { return }
        current = pending
        self.pending = nil
        evaluate()
    }

    func markImageSent(seq: Int64) {
        if let pending, pending.seq == seq {
            current = pending
            self.pending = nil
            evaluate()
        }
    }

    /// eval 失敗：pending 丟棄、強制下次重產；已推進的
    /// current 送 JS 失敗同樣強制重產換新 seq，舊圖保留
    /// 顯示，不擋警告。
    func markImageSendFailed(seq: Int64) {
        if pending?.seq == seq {
            pending = nil
            forceRegen = true
            evaluate()
        } else if current?.seq == seq {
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
        // foreground 旗標自癒：回前景通知若因 applicationState
        // 時序漏接，旗標會卡 false 使 evaluate 永不產圖、
        // 狀態卻只寫等待產圖。App 實際 active 即視為前景。
        if !foreground,
           UIApplication.shared.applicationState == .active {
            foreground = true
        }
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
        setStatus(currentStatusText())
        guard enabled, running, displayAllowed,
              snapshotter == nil,
              hub.isAuthorized,
              hub.accuracyAuthorization == .fullAccuracy,
              let fix = qualifiedFix() else { return }
        // v1.80 P0-3：pending 丟棄門檻與重產脫鉤。產圖
        // 期間位移 3–9m 的新圖先顯示（推進 current）同時
        // 排重產，不因慢產圖完成即被清掉零顯示；位移
        // >9m 圖已偏離雷達範圍才丟棄。過齡 pending 同樣
        // 推進顯示並靠圖齡觸發重產，不卡死 ack。
        if let pending {
            let pendingDisp = fix.distance(from: pending.anchor)
            if pendingDisp > 9.0 {
                self.pending = nil
                forceRegen = true
            } else if pendingDisp >= 3.0
                        || now - pending.generatedAt > 15 {
                current = pending
                self.pending = nil
                forceRegen = true
            }
        }
        guard pending == nil else { return }
        // 觸發：首圖 / 位移離錨點 ≥3m / 圖齡 >15s / 強制重產。
        let anchor = current?.anchor
        let displaced = anchor.map {
            fix.distance(from: $0) >= 3.0
        } ?? false
        // 圖齡重產 15s→45s：地圖會隨 fix 在腳下捲動，
        // 不需頻繁重產；每 15s 打一次 snapshotter 易觸
        // Apple loadingThrottled，失敗後連首圖都出不來。
        // 位移 ≥3m 觸發不變，顯示不凍結。
        let aged = current.map { now - $0.generatedAt > 45 }
            ?? false
        guard current == nil || displaced || aged || forceRegen
        else { return }
        let interval: TimeInterval = 5
        guard now - lastAttemptAt >= interval,
              now >= backoffUntil else { return }
        generate(anchor: fix)
    }

    private func qualifiedFix() -> CLLocation? {
        guard let fix = latestFix,
              fix.horizontalAccuracy >= 0,
              fix.horizontalAccuracy <= 50,
              // 與 fields()/狀態文案的 10s 門檻一致：原本
              // 產圖 5s、顯示 10s，fix 更新稍慢時狀態顯示
              // GPS 正常卻永不產圖（等待產圖卡死）。
              Date().timeIntervalSince(fix.timestamp) <= 10,
              Date().timeIntervalSince(fix.timestamp) >= -1
        else { return nil }
        return fix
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
        // v1.93 地圖半徑 14m：span 26→34m（半徑 17m，
        // 14m 全顯示＋3m 捲動餘裕，1m=1m 不變）。
        // size 不變最小修改；失敗降級退 512pt、再退
        // span 28m（半徑剛好 14m），先有地圖再說。
        let variants: [(spanM: Double, sidePt: Double)] = [
            (34, 640), (34, 512), (28, 512),
        ]
        let variant = variants[min(snapshotVariant,
                                   variants.count - 1)]
        let sidePoints = variant.spanM * pointsPerMeter
        options.mapRect = MKMapRect(
            x: center.x - sidePoints / 2,
            y: center.y - sidePoints / 2,
            width: sidePoints, height: sidePoints)
        options.size = CGSize(width: variant.sidePt,
                              height: variant.sidePt)
        options.scale = 2
        // Apple 文檔：preferredConfiguration 為現行配置
        // API（mapType/showsBuildings/pointOfInterestFilter
        // 已 soft-deprecated）。standard 預設 emphasis
        // （非 muted，muted 設計上是淡化背景、與雷達地面
        // #D6DADE 同色系，v1.80 實機看不到地圖）、flat
        // elevation 防 3D 建築擠出位移、POI 全關。
        let config = MKStandardMapConfiguration(
            elevationStyle: .flat, emphasisStyle: .default)
        config.pointOfInterestFilter = .excludingAll
        options.preferredConfiguration = config
        // traitCollection 合併而非取代（保留 options 原有
        // traits 如 displayScale），鎖 dark（Howard：
        // 路面調成 Apple Maps 地圖的深灰色；深色地圖
        // 道路深灰、建築藍灰、路名淺字，與雷達淺灰底
        // 對比最大）。
        options.traitCollection = UITraitCollection(traitsFrom: [
            options.traitCollection,
            UITraitCollection(userInterfaceStyle: .dark)])
        let snapshotter = MKMapSnapshotter(options: options)
        self.snapshotter = snapshotter
        let anchorCoord = fix.coordinate
        // v1.80 P0-3：snapshotter 9s deadline。掛住（弱網
        // 圖磚不回）即 cancel + 失敗退避，generation 遞增
        // 使遲到 completion 被丟棄，不永久停產。
        snapshotDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen,
                      self.snapshotter != nil else { return }
                self.generation += 1
                self.snapshotter?.cancel()
                self.snapshotter = nil
                self.snapshotDeadline = nil
                self.handleSnapshotFailure(reason: "逾時9s")
                self.evaluate()
            }
        }
        snapshotDeadline = deadline
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 9, execute: deadline)
        let queue = DispatchQueue.global(qos: .userInitiated)
        snapshotter.start(with: queue) {
            [weak self] snapshot, error in
            // 產圖/編碼全離主執行緒低優先級，
            // 不與報警共用 lock。
            var result: (jpeg: Data, cgImage: CGImage?,
                         centerEN: (Double, Double),
                         spanM: Double)?
            if let snapshot {
                result = Self.encode(snapshot: snapshot,
                                     anchor: anchorCoord)
            }
            // 失敗原因不再丟棄：snapshot error code 與
            // encode 失敗分開，進狀態文案供真機判讀。
            let failureReason: String? = result != nil ? nil
                : (error.map {
                    "Apple產圖錯誤\($0._code)"
                  } ?? "編碼失敗")
            // MKError.loadingThrottled=3：Apple 限流，降規格
            // 重打只會更撞牆，改長退避等限流解除。
            let throttled = error?._code == 3
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else {
                    return
                }
                self.snapshotDeadline?.cancel()
                self.snapshotDeadline = nil
                self.snapshotter = nil
                guard self.enabled, self.running,
                      self.displayAllowed else { return }
                if let result {
                    self.failureStreak = 0
                    self.lastFailureText = nil
                    self.nextSeq += 1
                    self.pending = StoredImage(
                        seq: self.nextSeq,
                        jpeg: result.jpeg,
                        cgImage: result.cgImage,
                        anchor: fix,
                        centerEN: result.centerEN,
                        spanM: result.spanM,
                        generatedAt: self.now)
                } else {
                    self.handleSnapshotFailure(
                        reason: failureReason ?? "產圖失敗",
                        throttled: throttled)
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
    ) -> (jpeg: Data, cgImage: CGImage?,
          centerEN: (Double, Double), spanM: Double)? {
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
        // span 接受 8–60m（同 JS mapFieldsValid 上限）：
        // MapKit clamp mapRect 時實測 span 可能偏離請求值，
        // corners 由實測 spanM 反推、1m=1m 不變，不整圖丟棄。
        guard spanM >= 8, spanM <= 60 else { return nil }

        // v1.81：snapshot 原生 CGImage 的 alpha 通道不可
        // 信任（紋理 shader 曾乘 c.a，alpha 異常即整圖
        // 消失且無 fallback）。重繪進 opaque renderer，
        // 保證 alpha=1，JPEG 與 Metal 紋理同源。
        let opaqueFormat = UIGraphicsImageRendererFormat()
        opaqueFormat.scale = snapshot.image.scale
        opaqueFormat.opaque = true
        let opaqueRenderer = UIGraphicsImageRenderer(
            size: size, format: opaqueFormat)
        let opaqueImage = opaqueRenderer.image { _ in
            snapshot.image.draw(in: CGRect(origin: .zero,
                                           size: size))
        }
        let maxBytes = 150 * 1024
        var image = opaqueImage
        for quality in [0.72, 0.6, 0.5, 0.4] {
            if let data = image.jpegData(
                compressionQuality: CGFloat(quality)),
               data.count <= maxBytes {
                return (data, image.cgImage, centerEN, spanM)
            }
        }
        // 仍超限：縮到 768/512px 再編（顯示 quad 不變，
        // span/UV 不受像素尺寸影響，1:1 維持）。
        for side in [768.0, 512.0, 384.0] {
            let target = CGSize(width: side, height: side)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(
                size: target, format: format)
            image = renderer.image { _ in
                opaqueImage.draw(
                    in: CGRect(origin: .zero, size: target))
            }
            if let data = image.jpegData(compressionQuality: 0.6),
               data.count <= maxBytes {
                return (data, image.cgImage, centerEN, spanM)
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

    /// 產圖失敗：記錄原因、降一級規格 1s 後重試；三級
    /// 都失敗才走退避並回到第一級下一輪再試。舊圖保留
    /// 顯示，永不擋警告。首圖未出時退避較短，不讓
    /// 「等待產圖」拖滿 30s。
    private func handleSnapshotFailure(reason: String,
                                       throttled: Bool = false) {
        lastFailureText = reason
        if throttled {
            backoffUntil = now + 60
            failureStreak += 1
        } else if snapshotVariant < 2 {
            snapshotVariant += 1
            backoffUntil = now + 1
            // evaluate 的 5s 最小間隔同步放行降級重試。
            lastAttemptAt = now - 4
        } else {
            snapshotVariant = 0
            applyFailureBackoff()
        }
    }

    /// 失敗退避（產圖失敗與 deadline 共用），舊圖保留，
    /// 永不擋警告。無圖可顯示時 2/5/10s，有圖時 5/15/30s。
    private func applyFailureBackoff() {
        let backoffs: [TimeInterval] = displayImage() == nil
            ? [2, 5, 10] : [5, 15, 30]
        let idx = min(failureStreak, backoffs.count - 1)
        backoffUntil = now + backoffs[idx]
        failureStreak += 1
    }

    private func cancelInFlight() {
        generation += 1
        snapshotDeadline?.cancel()
        snapshotDeadline = nil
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
            return "雷達地圖：方向過期，以最後方向續顯"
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
        if displayImage() == nil {
            if snapshotter != nil {
                return "雷達地圖：載入中（Apple 地圖）"
            }
            if let lastFailureText {
                return "雷達地圖：產圖失敗（\(lastFailureText)）"
                    + "，重試中"
            }
            return "雷達地圖：等待產圖（Apple 地圖）"
        }
        return "雷達地圖：顯示中（只顯示不判別）"
    }

    private func setStatus(_ text: String) {
        guard text != statusText else { return }
        statusText = text
        onStatus?(text)
    }
}
