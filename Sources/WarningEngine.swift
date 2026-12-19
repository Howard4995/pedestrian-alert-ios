import SwiftUI
import UIKit
import AVFoundation
import CoreMotion
import CoreVideo
import Foundation

/// 警告等級。綠色 clear 只在「全齊備」時出現（相機/模型/傾角/聲音就緒、
/// 未降級、未靜音）；任何一項缺失 → degraded 黃色，禁止假安全。
enum WarningLevel: Int, Comparable {
    case notReady = 0   // 未啟動/相機中斷/模型未載入
    case degraded = 1   // 能跑但不可靠（夜間反光、盲區過大、深度未校準…）
    case clear = 2      // 全齊備且無立即警告
    case caution = 3    // 注意
    case danger = 4     // 危險（僅 TTC<1.8s 或距離<1.2m 或 tooClose）
    static func < (a: WarningLevel, b: WarningLevel) -> Bool { a.rawValue < b.rawValue }
}

/// 單一警告狀態：橫幅、巨字、BEV、聲音、震動全部讀這一份，同幀同源。
struct WarningState {
    var level: WarningLevel = .notReady
    var bannerText: String = "尚未開始"
    var nearestTitle: String = "—"
    var nearestDistance: String = ""
    var nearestSub: String = ""

    var bannerColor: Color {
        switch level {
        case .notReady: return .gray
        case .degraded: return .orange
        case .clear: return .green
        case .caution: return .yellow
        case .danger: return .red
        }
    }
}

/// 警告引擎：相機幀 → 偵測 → 追蹤/平滑 → 幾何距離 → 單一狀態機 → 聲音/震動。
///
/// 狀態機紀律（網頁版影片教訓）：
/// - 升級快、降級慢：危險確認 2 幀、降級連續 3 幀且危險至少停留 1 秒；
///   禁止紅直跳綠，必須經過黃色過渡/冷卻。
/// - 方向鎖定：閃避方向發出後鎖 1.5 秒；lat 在 ±0.3m 內只說「請停下」，
///   不給左右指令；翻轉需連續 3 幀越過對側 ±0.45m 遲滯帶。
/// - TTC > 6 秒不顯示秒數；TTC 與等級必須一致。
/// - 深度衝突只升到 caution 並顯示距離未知，不得單獨觸發 danger、不得改方向。
/// - fail-closed：相機中斷/PiP 收起/模型失敗/傾角超範圍 → notReady/degraded，
///   永遠不顯示綠色 clear。
@MainActor
final class WarningEngine: ObservableObject {
    @Published private(set) var state = WarningState()
    @Published private(set) var isRunning = false

    let camera = CameraSession()
    #if FEATURE_PIP
    private let pip = PiPController()
    #endif
    private let detector = Detector()
    private let depth = DepthEstimator()
    private let haptics = Haptics()
    private let motion = CMMotionManager()
    private var geometry = GroundGeometry(config: GeometryConfig())

    private var tiltDeg: Double = 90
    private var cameraInterrupted = false
    private var pipActive = false
    private var mutedUntil: Date = .distantPast
    private var levelSince: Date = .distantPast
    private var lockedDirection: String?       // "left" / "right" / "stop"
    private var directionLockUntil: Date = .distantPast

    private var prepared = false

    func prepare() {
        guard !prepared else { return }   // onAppear 會重複觸發，模型只載一次
        prepared = true
        // 先設回呼再 prepare，否則 prepare 內同步回報的錯誤會被丟掉
        camera.onInterruption = { [weak self] interrupted, reason in
            Task { @MainActor in
                self?.cameraInterrupted = interrupted
                if interrupted { self?.applyNotReady(reason ?? "相機中斷") }
            }
        }
        camera.prepare()
        #if FEATURE_PIP
        pip.onPiPActive = { [weak self] active in
            Task { @MainActor in
                self?.pipActive = active
                // 在背景且 PiP 收起 → 無法保證相機還在看，誠實降級。
                if !active, UIApplication.shared.applicationState == .background {
                    self?.applyNotReady("PiP 已收起，偵測暫停")
                }
            }
        }
        #endif
        // 載入 bundle 保底模型（YOLO26n + depth），熱更新驗證通過才覆蓋。
        // 載入失敗維持 not-ready（fail-closed），不假裝安全。
        _ = detector.loadBundled()
        _ = depth.loadBundled()
        haptics.prepare()
    }

    func start() {
        // 同一使用者手勢內同步啟動：陀螺儀、相機、音訊。（PiP 先不做）
        startMotion()
        camera.start()
        isRunning = true
        #if FEATURE_PIP
        // 施工：previewView 就緒後 pip.setup(previewView:previewLayer:)，
        // canStartPictureInPictureAutomaticallyFromInline 已在 PiPController 開啟。
        #endif
    }

    func stop() {
        camera.stop()
        #if FEATURE_PIP
        pip.stop()
        #endif
        motion.stopDeviceMotionUpdates()
        isRunning = false
        state = WarningState()   // 回 notReady，不留舊警告黏著
        lockedDirection = nil
    }

    func mute(seconds: TimeInterval) {
        mutedUntil = Date().addingTimeInterval(seconds)
    }

    // MARK: - 傾角（陀螺儀修正視角；高度由使用者輸入，見 GeometryConfig）
    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let gravity = data?.gravity else { return }
            // 直立握持 gravity.y ≈ -1 → tilt 90°；前傾俯視變小。
            // queue 是 .main，用 assumeIsolated 寫 @MainActor 屬性（Swift 6 安全）。
            MainActor.assumeIsolated {
                self?.tiltDeg = atan2(-gravity.y, -gravity.z) * 180 / .pi
            }
        }
    }

    // MARK: - 幀處理（施工：接 camera.onFrame，節流至偵測 fps；
    //        追蹤 coasting 0.8–1.2s、框 EMA、距離倒數域濾波+變化率限幅、
    //        框合理性過濾、夜間品質閘門看分佈不看平均亮度）
    func processFrame(pixelBuffer: CVPixelBuffer) {
        guard isRunning, !cameraInterrupted, detector.isReady else {
            if isRunning { applyNotReady(detector.isReady ? "相機中斷" : "模型未載入") }
            return
        }
        let detections = detector.detect(pixelBuffer: pixelBuffer)
        // TODO(施工): 追蹤/平滑/最近目標選擇後，算距離與 TTC，
        // 再經 applyLevel(_:nearest:) 套遲滯與方向鎖定。
        _ = detections
    }

    // MARK: - 狀態套用（遲滯 + 方向鎖定 + 震動/聲音）
    private func applyNotReady(_ reason: String) {
        state = WarningState(level: .notReady, bannerText: reason,
                             nearestTitle: "—", nearestDistance: "", nearestSub: "")
        lockedDirection = nil
    }

    /// 施工時由 processFrame 呼叫：desired 為本幀判定等級。
    func applyLevel(_ desired: WarningLevel, banner: String,
                    title: String, distance: String, direction: String?) {
        let now = Date()
        var level = desired
        // 降級遲滯：危險至少停留 1 秒；禁止紅直跳綠。
        if state.level == .danger, desired < .danger,
           now.timeIntervalSince(levelSince) < 1.0 {
            level = .danger
        } else if state.level == .danger, desired == .clear {
            level = .caution
        }
        if level != state.level { levelSince = now }

        // 方向鎖定 1.5 秒，鎖定期內不翻轉左右指令。
        var sub = ""
        if let direction {
            if lockedDirection == nil || now > directionLockUntil
                || direction == lockedDirection {
                lockedDirection = direction
                directionLockUntil = now.addingTimeInterval(1.5)
            }
            switch lockedDirection {
            case "left": sub = "請往左閃避"
            case "right": sub = "請往右閃避"
            default: sub = "請停下"
            }
        } else {
            lockedDirection = nil
        }

        state = WarningState(level: level, bannerText: banner,
                             nearestTitle: title, nearestDistance: distance,
                             nearestSub: sub)

        if now >= mutedUntil, level >= .caution {
            haptics.warn(level: level, direction: lockedDirection)
            // 施工：語音/提示音（背景需 audio 背景模式 + AVAudioSession .playback；
            // 靜音開關會吃掉聲音，震動是主要通道）。
        }
    }
}
