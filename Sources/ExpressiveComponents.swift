import SwiftUI
import UIKit

/// Shape-morphing press: pill at rest, tighter corners and
/// `scaleEffect(0.94)` while held, then a high-tension press spring.
struct ExpressivePressStyle: ButtonStyle {
    var restRadius: CGFloat = 999
    var pressedRadius: CGFloat = 16
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .scaleEffect(pressed ? 0.94 : 1)
            .clipShape(RoundedRectangle(
                cornerRadius: pressed ? pressedRadius : restRadius,
                style: .continuous))
            .animation(ExpressiveMotion.resolved(
                ExpressiveMotion.press, reduceMotion: reduceMotion),
                       value: pressed)
    }
}

struct ExpressivePillButtonStyle: ButtonStyle {
    var fill: Color
    var foreground: Color = .white
    var minHeight: CGFloat = 50
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .font(.system(size: 17, weight: .semibold, design: .rounded))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .background(fill.opacity(isEnabled ? 1 : 0.45))
            .clipShape(RoundedRectangle(
                cornerRadius: pressed ? 16 : 999,
                style: .continuous))
            .scaleEffect(pressed ? 0.94 : 1)
            .animation(ExpressiveMotion.resolved(
                ExpressiveMotion.press, reduceMotion: reduceMotion),
                       value: pressed)
            .animation(ExpressiveMotion.resolved(
                ExpressiveMotion.effects, reduceMotion: reduceMotion),
                       value: fill)
    }
}

/// Compact morphing pulse used while the detector is warming up.
struct ExpressivePulseIndicator: View {
    var color: Color
    var active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 / 12.0
                                : 1.0 / 60.0,
                                paused: !active && reduceMotion)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let wave = active
                ? 0.55 + 0.45 * ExpressiveSpringSolver.easeOut(
                    0.5 + 0.5 * sin(t * 3.1))
                : 0.35
            Circle()
                .fill(color.opacity(wave))
                .frame(width: 10, height: 10)
                .overlay {
                    Circle()
                        .stroke(color.opacity(active ? 0.35 : 0.15),
                                lineWidth: 2)
                        .scaleEffect(active ? 1.0 + 0.28 * CGFloat(
                            ExpressiveSpringSolver.easeOut(
                                0.5 + 0.5 * sin(t * 3.1))) : 1)
                }
        }
        .accessibilityHidden(true)
    }
}

/// Minimalist 3D lift: press-and-hold raises the control in place,
/// release snaps back with the Linear high-tension spring.
struct Lifted3DButtonStyle: ButtonStyle {
    var fill: Color
    var foreground: Color = .white
    var minHeight: CGFloat = 50
    var hairline: Bool = false
    var haptic: HapticFeedbackManager.Signature = .generic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .font(.system(size: 17, weight: .semibold, design: .rounded))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .background(fill.opacity(isEnabled ? 1 : 0.45))
            .clipShape(RoundedRectangle(cornerRadius: 999, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 999, style: .continuous)
                    .strokeBorder(
                        hairline
                        ? AnyShapeStyle(WalkingSafeHairline.color)
                        : AnyShapeStyle(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(pressed ? 0.55 : 0.18),
                                    Color.white.opacity(0.04)
                                ],
                                startPoint: .top,
                                endPoint: .bottom)),
                        lineWidth: pressed ? 1.2 : 1)
            }
            .shadow(color: Color.black.opacity(pressed ? 0.22 : 0.08),
                    radius: pressed ? 2 : 1, y: pressed ? 1 : 0.5)
            .shadow(color: Color.black.opacity(pressed ? 0.28 : 0.10),
                    radius: pressed ? 16 : 6, y: pressed ? 10 : 3)
            .scaleEffect(pressed ? 1.035 : 1)
            .offset(y: pressed ? -4.5 : 0)
            .rotation3DEffect(
                .degrees(pressed ? 4 : 0),
                axis: (x: 1, y: 0, z: 0),
                perspective: 0.55)
            .animation(ExpressiveMotion.resolved(
                ExpressiveMotion.lift, reduceMotion: reduceMotion),
                       value: pressed)
            .onChange(of: pressed) { _, isPressed in
                if isPressed {
                    HapticFeedbackManager.shared.touchDown(haptic)
                } else {
                    HapticFeedbackManager.shared.release(haptic)
                }
            }
    }
}

private enum WalkingSafeHairline {
    static let color = Color(red: 0.878, green: 0.878, blue: 0.878)
}

enum WalkingHaptics {
    static func startStop() {
        HapticFeedbackManager.shared.release(.start)
    }

    static func toggle() {
        HapticFeedbackManager.shared.release(.sound)
    }

    static func settings() {
        HapticFeedbackManager.shared.release(.settings)
    }

    static func danger() {
        HapticFeedbackManager.shared.danger()
    }
}

extension Font {
    static func walking(_ size: CGFloat,
                        weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}
