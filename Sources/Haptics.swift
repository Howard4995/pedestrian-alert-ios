import CoreHaptics
import Foundation

/// CoreHaptics 方向震動：iPhone 網頁沒有震動 API，這是原生版補上的
/// 主要警告通道（靜音開關會吃掉聲音，震動不會）。
///
/// 方向編碼（節奏而非空間位置，單一震動馬達做不到真方向）：
/// - 往左閃避：兩下短震（・ ・）
/// - 往右閃避：一下長震（——）
/// - 請停下（正前方）：三下急震（・・・）
/// - caution：強度 0.5；danger：強度 1.0 且節奏加快。
/// 施工時需真機驗證使用者能否分辨，並提供設定內教學/測試鈕。
final class Haptics {
    private var engine: CHHapticEngine?
    private var lastWarnAt: Date = .distantPast

    var isSupported: Bool {
        CHHapticEngine.capabilitiesForHardware().supportsHaptics
    }

    func prepare() {
        guard isSupported else { return }
        do {
            engine = try CHHapticEngine()
            // 背景/PiP 期間 engine 可能被系統停掉，reset 後重啟。
            engine?.resetHandler = { [weak self] in
                try? self?.engine?.start()
            }
            engine?.stoppedHandler = { _ in }
            try engine?.start()
        } catch {
            engine = nil   // 無震動時警告只剩聲音/畫面，gate 應降級提示
        }
    }

    /// 警告震動。同等級最小間隔 0.8 秒，避免警告疲勞（靜止障礙不無限重震，
    /// 由 WarningEngine 的冷卻/距離桶邏輯再把關）。
    func warn(level: WarningLevel, direction: String?) {
        guard let engine, level >= .caution else { return }
        let now = Date()
        guard now.timeIntervalSince(lastWarnAt) >= 0.8 else { return }
        lastWarnAt = now

        let intensity: Float = level == .danger ? 1.0 : 0.5
        let events: [CHHapticEvent]
        switch direction {
        case "left":   // 兩下短
            events = [transient(at: 0, intensity: intensity),
                      transient(at: 0.18, intensity: intensity)]
        case "right":  // 一下長
            events = [CHHapticEvent(
                eventType: .hapticContinuous,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5),
                ],
                relativeTime: 0, duration: 0.35)]
        default:       // 停下：三下急
            events = [transient(at: 0, intensity: intensity),
                      transient(at: 0.12, intensity: intensity),
                      transient(at: 0.24, intensity: intensity)]
        }

        do {
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makePlayer(with: pattern)
            try engine.start()
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            // 震動失敗不 crash；施工：回報 WarningEngine 降級（聲音為唯一通道時提示）
        }
    }

    private func transient(at time: TimeInterval, intensity: Float) -> CHHapticEvent {
        CHHapticEvent(
            eventType: .hapticTransient,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.7),
            ],
            relativeTime: time)
    }
}
