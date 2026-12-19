import CoreGraphics
import Foundation

/// 地面幾何距離：偵測器只給框，距離 = 手機高度 + 傾角 + 框底邊位置 + 視野角。
///
/// 原則（網頁版驗證過的）：
/// - 焦距單一來源：以「長邊視野角」為設定值，依串流尺寸換算有效 vfov/hfov，
///   距離、橫向位置、盲區、最遠可見、BEV 全部同源，禁止各算各的。
/// - 高度由使用者輸入並實測固定（不參與擬合）；bias（傾角零偏）與視野角
///   用捲尺 1/3/5m 擬合、2m holdout 驗證後才可宣稱校準完成。
/// - 未校準誤差約 ±15%（2–3m）、5m 外 >25%：顯示一律區間，>6m 只顯示「6公尺以上」。
struct GeometryConfig {
    var phoneHeightM: Double = 1.33        // 使用者輸入，實測固定
    var longEdgeFovDeg: Double = 60        // 長邊視野角（設定值，校準後更新）
    var tiltBiasDeg: Double = 0            // 傾角零偏（校準擬合）
    var calibrated: Bool = false
}

struct GroundGeometry {
    var config: GeometryConfig
    /// 串流尺寸（寬幅 1280×720 時 vfov_eff ≈ 36°、hfov = 60°）
    var streamWidth: Double = 1280
    var streamHeight: Double = 720

    /// 焦距（以長邊像素為單位）：f = (longEdge/2) / tan(longEdgeFov/2)
    private var focalPx: Double {
        let longEdge = max(streamWidth, streamHeight)
        return (longEdge / 2) / tan(config.longEdgeFovDeg * .pi / 360)
    }
    var vfovDeg: Double { 2 * atan((streamHeight / 2) / focalPx) * 180 / .pi }
    var hfovDeg: Double { 2 * atan((streamWidth / 2) / focalPx) * 180 / .pi }

    /// 框底邊 → 距離（公尺）。tiltDeg = 手機傾角（直立 90°、俯視變小），
    /// 有效範圍 50–90°，範圍外回 nil（警告暫停，誠實降級）。
    /// vBottom 為正規化座標（0 上、1 下）。
    func distance(vBottom: Double, tiltDeg: Double) -> Double? {
        let tilt = tiltDeg + config.tiltBiasDeg
        guard (50...90).contains(tilt) else { return nil }
        // 框底邊相對光軸的俯角：畫面中心俯角 = 90 - tilt
        let centerDepression = 90 - tilt
        let offsetDeg = (vBottom - 0.5) * vfovDeg
        let depression = centerDepression + offsetDeg
        // 俯角太小（接近地平線）幾何極端敏感：不給點值
        guard depression >= 8 else { return nil }
        return config.phoneHeightM / tan(depression * .pi / 180)
    }

    /// 橫向位置（公尺，左負右正）：由框中心 u（0–1）與距離換算。
    func lateral(uCenter: Double, distanceM: Double) -> Double {
        let angleDeg = (uCenter - 0.5) * hfovDeg
        return distanceM * tan(angleDeg * .pi / 180)
    }

    /// 盲區：畫面最下緣能看到的最近地面距離。>1.4m 必須降級提示。
    func blindZoneM(tiltDeg: Double) -> Double? {
        distance(vBottom: 1.0, tiltDeg: tiltDeg)
    }

    /// 顯示分桶：<2m 以 0.2、2–4m 以 0.5、4–6m 以 1m 為單位；
    /// 區間 ±max(0.4m, 25%)，端點桶量化。禁止 0.1m 假精確。
    func displayRange(distanceM: Double) -> String {
        if distanceM > 6 { return "6公尺以上" }
        let spread = max(0.4, distanceM * 0.25)
        let lo = max(0.2, distanceM - spread)
        let hi = min(6.0, distanceM + spread)
        return String(format: "約 %.1f–%.1f 公尺", lo, hi)
    }
}
