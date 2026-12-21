import AVFoundation
import Foundation

/// 焦距取得（DepthPro2-B 公制換算用）。
///
/// 統一輸出 f_px512：長邊 512 座標系的焦距像素
/// （主鏡頭 26mm 等效預期約 370–385px，僅供檢查，
/// 不是寫死值）。取得順序：
/// 1. AVCameraCalibrationData intrinsicMatrix，
///    以 intrinsicMatrixReferenceDimensions 寬（長邊）
///    縮放：f512 = fx × 512 / referenceWidth。
/// 2. 照片 EXIF FocalLengthIn35mmFilm：
///    f_px = f35 × 照片對角線像素 / 43.27，
///    再換算到長邊 512：f512 = f_px × 512 / 照片寬。
/// 3. 即時串流無照片時，以硬體 videoFieldOfView
///    換算（Geometry 單一來源，見 focalPx512IfEvaluable）。
/// 任一來源數值不合理回 nil，呼叫端誠實降級，
/// 絕不寫死焦距冒充量測。
enum FocalLength {
    /// 合理性帶（擋解析錯誤；370–385 外不硬拒其他裝置）。
    static let plausibleF512: ClosedRange<Double> = 280...520
    /// 主鏡頭預期帶（log 檢查用）。
    static let mainLensExpectedF512: ClosedRange<Double> = 370...385

    private static func validated(_ f512: Double) -> Double? {
        guard f512.isFinite, plausibleF512.contains(f512)
        else { return nil }
        return f512
    }

    /// 1. 相機校準資料（照片/深度交付時取得）。
    static func focalPx512(
        from calibration: AVCameraCalibrationData,
        targetLongEdge: Double = 512) -> Double? {
        let m = calibration.intrinsicMatrix
        let fx = Double(m.columns.0.x)
        let fy = Double(m.columns.1.y)
        let ref = calibration.intrinsicMatrixReferenceDimensions
        let refLong = Double(max(ref.width, ref.height))
        guard fx > 0, fy > 0, refLong > 0,
              abs(fx - fy) / fx <= 0.02 else { return nil }
        return validated(fx * targetLongEdge / refLong)
    }

    /// 2. EXIF 35mm 等效焦距（照片路徑）。
    /// photoPixelSize 為照片本身尺寸（對角線公式分母
    /// 43.27mm 為全幅對角線）；數位變焦 ≠1 時拒用
    /// （EXIF 焦距與串流裁切不符）。
    static func focalPx512(
        exifFocalLength35mm f35: Double,
        photoPixelSize: CGSize,
        digitalZoomRatio: Double? = nil,
        targetLongEdge: Double = 512) -> Double? {
        let w = Double(photoPixelSize.width)
        let h = Double(photoPixelSize.height)
        guard f35.isFinite, f35 > 0, w > 0, h > 0 else {
            return nil
        }
        if let zoom = digitalZoomRatio,
           !(zoom.isFinite && abs(zoom - 1) <= 0.01) {
            return nil
        }
        let diagonalPx = hypot(w, h)
        let fPxPhoto = f35 * diagonalPx / 43.27
        return validated(fPxPhoto * targetLongEdge / max(w, h))
    }

    /// 從照片 metadata 字典讀 EXIF（{Exif} 子字典，
    /// FocalLenIn35mmFilm / DigitalZoomRatio）。
    static func focalPx512(
        photoMetadata: [String: Any],
        photoPixelSize: CGSize,
        targetLongEdge: Double = 512) -> Double? {
        guard let exif = photoMetadata["{Exif}"]
                as? [String: Any],
              let f35 = (exif["FocalLenIn35mmFilm"]
                as? NSNumber)?.doubleValue
        else { return nil }
        let zoom = (exif["DigitalZoomRatio"]
            as? NSNumber)?.doubleValue
        return focalPx512(
            exifFocalLength35mm: f35,
            photoPixelSize: photoPixelSize,
            digitalZoomRatio: zoom,
            targetLongEdge: targetLongEdge)
    }

    /// 3. 硬體長邊 FOV 換算（即時串流主路徑的公式鏡像；
    /// 實際消費走 Geometry.focalPx512IfEvaluable 單一
    /// 來源，本函式供檢查/測試對照，禁止另算一份漂移）。
    static func focalPx512(
        longEdgeFovDeg fov: Double,
        targetLongEdge: Double = 512) -> Double? {
        guard fov.isFinite, (30...100).contains(fov)
        else { return nil }
        return validated(
            (targetLongEdge / 2) / tan(fov * .pi / 360))
    }
}
