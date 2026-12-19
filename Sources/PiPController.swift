// PiP 先不做：FEATURE_PIP 預設關，程式碼保留。啟用需同時加 voip 背景模式。
#if FEATURE_PIP
import AVKit
import QuartzCore
import UIKit

/// 視訊通話型 PiP：切出 App 時自動浮起，相機不斷線（搭配 voip 背景模式
/// + isMultitaskingCameraAccessEnabled，見 CameraSession.swift）。
///
/// 施工要點：
/// - controller 必須強引用存 property；local 變數出 scope 直接停。
/// - PiP 窗不接收觸控，窗內只放預覽（可疊警告色邊框，但點不到）。
/// - 使用者收起 PiP 窗 = 相機可能中斷 → delegate 回報，WarningEngine 降級。
/// - 非通話 App 用此配方上架審核高風險；自用（p12/Ad Hoc/TestFlight 內部）無審核。
final class PiPController: NSObject {
    private var pip: AVPictureInPictureController?
    private var callVC: AVPictureInPictureVideoCallViewController?

    /// PiP 啟停回呼（主執行緒）。false = 窗已收起/失敗，警告必須降級。
    var onPiPActive: ((_ active: Bool) -> Void)?

    /// 在預覽 view 已上畫面、session 已 start 後呼叫。
    /// - Parameter previewView: 正在顯示相機預覽的 view（activeVideoCallSourceView）。
    /// - Parameter previewLayer: 同一個預覽 layer，PiP 窗內共用顯示。
    func setup(previewView: UIView, previewLayer: CALayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            onPiPActive?(false)
            return
        }

        let callVC = AVPictureInPictureVideoCallViewController()
        callVC.preferredContentSize = CGSize(width: 1080, height: 1920)
        // 把預覽 layer 放進 callVC.view（施工：用 AutoLayout/frame 跟隨 bounds，
        // 或複製一個 AVCaptureVideoPreviewLayer 掛同一 session）。
        previewLayer.frame = callVC.view.bounds
        callVC.view.layer.addSublayer(previewLayer)
        self.callVC = callVC

        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: previewView,
            contentViewController: callVC)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = true
        self.pip = pip   // 強引用，不可只存 local
    }

    func startManually() {
        guard let pip, !pip.isPictureInPictureActive else { return }
        pip.startPictureInPicture()
    }

    func stop() {
        pip?.stopPictureInPicture()
    }
}

extension PiPController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(
        _ controller: AVPictureInPictureController) {
        onPiPActive?(true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController) {
        // 窗被收起：相機可能已被系統停掉，誠實降級，不可繼續宣稱保護中。
        onPiPActive?(false)
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        onPiPActive?(false)
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
        completionHandler: @escaping (Bool) -> Void) {
        // 使用者點 PiP 窗回 App：還原介面後回 true。
        completionHandler(true)
    }
}

#endif
