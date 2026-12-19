import AVFoundation
import CoreVideo

/// 相機管線：後鏡頭 → AVCaptureVideoDataOutput → 偵測器。
///
/// PiP/多工相機先不做（FEATURE_PIP 預設關，前景定位；切出 App 偵測暫停並誠實降級）。
/// 日後啟用多工相機（切出 App 不斷線）的三個條件，缺一不可：
/// 1. Info.plist `UIBackgroundModes` 含 `voip`（iOS 18+ 免申請 entitlement；
///    iOS 16–17 需向 Apple 申請 multitasking-camera-access entitlement）
/// 2. `isMultitaskingCameraAccessEnabled = true`，且必須在 `startRunning()` 之前設定
/// 3. PiP 視訊通話窗浮起（見 PiPController.swift）
///
/// 中斷處理：收起 PiP、其他 App 搶鏡頭、來電都會中斷 session。
/// 中斷期間必須回報 not-ready 給 WarningEngine 誠實降級，禁止假裝還在看。
final class CameraSession: NSObject {
    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "camera.frames", qos: .userInitiated)

    /// 每幀回呼（背景 queue）。實作端自行節流，不要在這裡阻塞。
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// session 中斷/恢復回呼（主執行緒），供 safetyGate 降級。
    var onInterruption: ((_ interrupted: Bool, _ reason: String?) -> Void)?

    private var configured = false

    func prepare() {
        guard !configured else { return }
        configured = true

        session.beginConfiguration()
        session.sessionPreset = .hd1280x720   // 寬幅原生 preset；幾何以焦距換算（Geometry.swift）

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera,
                                                   for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            onInterruption?(true, "找不到後鏡頭")
            return
        }
        session.addInput(input)

        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }

        // 直立握持：連接方向跟隨裝置方向，避免緩衝側躺。
        if let connection = output.connection(with: .video),
           connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        session.commitConfiguration()

        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionInterrupted(_:)),
            name: .AVCaptureSessionWasInterrupted, object: session)
        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionInterruptionEnded(_:)),
            name: .AVCaptureSessionInterruptionEnded, object: session)
        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionRuntimeError(_:)),
            name: .AVCaptureSessionRuntimeError, object: session)
    }

    func start() {
        // 相機授權：未決定先請求（骨架舊版從未請求，首次啟動會黑畫面）；
        // 被拒絕誠實回報 not-ready，不假裝在看。
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startRunning()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted {
                    self?.startRunning()
                } else {
                    DispatchQueue.main.async {
                        self?.onInterruption?(true, "相機授權被拒絕，請到設定開啟")
                    }
                }
            }
        default:
            onInterruption?(true, "相機授權被拒絕，請到設定開啟")
        }
    }

    private func startRunning() {
        #if FEATURE_PIP
        // 關鍵順序：先開多工權限，再 startRunning。
        if session.isMultitaskingCameraAccessSupported {
            session.isMultitaskingCameraAccessEnabled = true
        }
        #endif
        queue.async { [session] in
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    // MARK: - 中斷通知（fail-closed：中斷 = 不可宣稱安全）
    @objc private func sessionInterrupted(_ note: Notification) {
        let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int)
            .flatMap { AVCaptureSession.InterruptionReason(rawValue: $0) }
        DispatchQueue.main.async { [weak self] in
            self?.onInterruption?(true, "相機中斷（\(String(describing: reason))）")
        }
    }

    @objc private func sessionInterruptionEnded(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.onInterruption?(false, nil)
        }
    }

    @objc private func sessionRuntimeError(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.onInterruption?(true, "相機錯誤")
        }
        // 施工：嘗試重啟 session，失敗維持 not-ready，不要靜默假裝恢復。
    }
}

extension CameraSession: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(buffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}
