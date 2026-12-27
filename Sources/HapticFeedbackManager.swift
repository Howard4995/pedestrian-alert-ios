import CoreHaptics
import Foundation
import UIKit

/// 走路 HUD 按鈕的分層觸覺。與警告通道 `Haptics` 分開，
/// 不搶警告震動引擎。模擬器或不支援 CoreHaptics 時退回
/// UIKit generator，任何失敗都吞掉，不讓按鈕當機。
final class HapticFeedbackManager {
    static let shared = HapticFeedbackManager()

    enum Signature {
        case start
        case stop
        case sound
        case settings
        case generic
    }

    private let lock = NSLock()
    private var engine: CHHapticEngine?
    private var engineFailed = false

    private init() {}

    func prepare() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics
        else { return }
        lock.lock()
        defer { lock.unlock() }
        if engine != nil, !engineFailed { return }
        do {
            let created = try CHHapticEngine()
            created.isAutoShutdownEnabled = true
            created.stoppedHandler = { [weak self] _ in
                self?.markFailed()
            }
            created.resetHandler = { [weak self] in
                self?.restartAfterReset()
            }
            try created.start()
            engine = created
            engineFailed = false
        } catch {
            engine = nil
            engineFailed = true
        }
    }

    func touchDown(_ signature: Signature = .generic) {
        playTransient(intensity: 0.55, sharpness: 0.75,
                      fallback: .rigid)
        _ = signature
    }

    func release(_ signature: Signature) {
        switch signature {
        case .start:
            playTransient(intensity: 0.85, sharpness: 0.65,
                          fallback: .medium)
        case .stop:
            playTransient(intensity: 0.92, sharpness: 0.48,
                          fallback: .heavy)
        case .sound:
            playTransient(intensity: 0.70, sharpness: 0.82,
                          fallback: .light)
        case .settings:
            playTransient(intensity: 0.62, sharpness: 0.40,
                          fallback: .soft)
        case .generic:
            playTransient(intensity: 0.85, sharpness: 0.65,
                          fallback: .medium)
        }
    }

    func danger() {
        if playPattern([
            transient(0, intensity: 0.9, sharpness: 0.85),
            transient(0.09, intensity: 0.75, sharpness: 0.7)
        ]) { return }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    private func playTransient(intensity: Float, sharpness: Float,
                               fallback: UIImpactFeedbackGenerator.FeedbackStyle) {
        if playPattern([transient(0, intensity: intensity,
                                  sharpness: sharpness)]) {
            return
        }
        let gen = UIImpactFeedbackGenerator(style: fallback)
        gen.prepare()
        gen.impactOccurred()
    }

    private func transient(_ time: TimeInterval, intensity: Float,
                           sharpness: Float) -> CHHapticEvent {
        CHHapticEvent(
            eventType: .hapticTransient,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity,
                                       value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness,
                                       value: sharpness)
            ],
            relativeTime: time)
    }

    private func playPattern(_ events: [CHHapticEvent]) -> Bool {
        prepare()
        lock.lock()
        let current = engine
        let failed = engineFailed
        lock.unlock()
        guard let current, !failed else { return false }
        do {
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try current.makePlayer(with: pattern)
            try player.start(atTime: 0)
            return true
        } catch {
            markFailed()
            return false
        }
    }

    private func markFailed() {
        lock.lock()
        engineFailed = true
        engine = nil
        lock.unlock()
    }

    private func restartAfterReset() {
        lock.lock()
        let current = engine
        lock.unlock()
        do {
            try current?.start()
            lock.lock()
            engineFailed = false
            lock.unlock()
        } catch {
            markFailed()
        }
    }
}
