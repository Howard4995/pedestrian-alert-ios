import SwiftUI

/// 100% native SwiftUI walking HUD. WarningEngine is the only source of
/// truth; this view never hosts a WKWebView.
@MainActor
struct WalkingHUDView: View {
    @ObservedObject var engine: WarningEngine
    var stale: Bool
    var versionText: String
    var onStartStop: () -> Void
    var onToggleSound: () -> Void
    var onOpenSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lastDanger = false
    @Namespace private var heroSpace

    private var hero: WalkingHeroModel {
        WalkingHeroModel.make(engine: engine, stale: stale)
    }

    var body: some View {
        VStack(spacing: 12) {
            heroCard
            WalkingRadarCanvas(engine: engine, stale: stale)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            actionDock
        }
        .padding(.horizontal, 16)
        .padding(.top, engine.isRunning ? 8 : 44)
        .padding(.bottom, 10)
        .background(WalkingTheme.canvas.ignoresSafeArea())
        .onChange(of: engine.state.level) { _, level in
            let danger = engine.isRunning && level == .danger
            if danger && !lastDanger {
                WalkingHaptics.danger()
            }
            lastDanger = danger
        }
        .sensoryFeedback(.impact(weight: .medium),
                         trigger: engine.isRunning)
        .sensoryFeedback(.selection, trigger: engine.soundOn)
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                ExpressivePulseIndicator(
                    color: hero.accent,
                    active: engine.isRunning && hero.kind != .paused)
                Text(hero.cue)
                    .font(.walking(15, weight: .semibold))
                    .foregroundStyle(hero.accent)
                    .contentTransition(.opacity)
                    .id(hero.cue)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .top)),
                        removal: .opacity.combined(with: .move(edge: .bottom))))
                Spacer(minLength: 8)
                Text(versionText)
                    .font(.walking(12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(WalkingTheme.muted)
                    .opacity(engine.isRunning ? 1 : 0)
            }
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "location.north.fill")
                    .font(.walking(22, weight: .semibold))
                    .foregroundStyle(hero.accent)
                    .rotationEffect(.degrees(hero.bearing))
                    .animation(ExpressiveMotion.resolved(
                        ExpressiveMotion.spatial,
                        reduceMotion: reduceMotion),
                               value: hero.bearing)
                    .matchedGeometryEffect(id: "bearing", in: heroSpace)
                VStack(alignment: .leading, spacing: 2) {
                    Text(hero.obstacle)
                        .font(.walking(20, weight: .semibold))
                        .foregroundStyle(WalkingTheme.ink)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                    if let value = hero.distanceValue {
                        Text(String(format: "%.1f 公尺", value))
                            .font(.walking(34, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(hero.accent)
                            .contentTransition(
                                .numericText(countsDown: true))
                    } else {
                        Text(hero.distanceText)
                            .font(.walking(28, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(hero.accent)
                            .contentTransition(.opacity)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hero.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: hero.corner,
                                    style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: hero.corner, style: .continuous)
                .strokeBorder(WalkingTheme.hairline, lineWidth: 1)
        }
        .animation(ExpressiveMotion.resolved(
            ExpressiveMotion.hero, reduceMotion: reduceMotion),
                   value: hero)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(hero.cue)，\(hero.obstacle)，\(hero.distanceText)")
    }

    private var actionDock: some View {
        VStack(spacing: 10) {
            Button(action: onStartStop) {
                HStack(spacing: 8) {
                    Image(systemName: engine.isRunning
                          ? "stop.fill" : "camera.fill")
                        .contentTransition(.symbolEffect(.replace))
                    Text(engine.isRunning ? "停止" : "啟動鏡頭")
                        .contentTransition(.opacity)
                }
            }
            .buttonStyle(Lifted3DButtonStyle(
                fill: engine.isRunning
                    ? WalkingTheme.dangerFill : WalkingTheme.action,
                minHeight: 54,
                haptic: engine.isRunning ? .stop : .start))
            .accessibilityLabel(engine.isRunning
                                ? "停止偵測" : "啟動鏡頭開始偵測")

            HStack(spacing: 10) {
                Button(action: onToggleSound) {
                    HStack(spacing: 8) {
                        Image(systemName: engine.soundOn
                              ? "speaker.wave.2.fill"
                              : "speaker.slash.fill")
                            .contentTransition(.symbolEffect(.replace))
                            .symbolEffect(.bounce, value: engine.soundOn)
                        Text("聲音")
                    }
                    .font(.walking(16, weight: .semibold))
                    .foregroundStyle(WalkingTheme.ink)
                    .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(Lifted3DButtonStyle(
                    fill: WalkingTheme.card,
                    foreground: WalkingTheme.ink,
                    minHeight: 48,
                    hairline: true,
                    haptic: .sound))
                .accessibilityLabel(engine.soundOn
                                    ? "停用警告聲音" : "啟用警告聲音")

                Button(action: onOpenSettings) {
                    HStack(spacing: 8) {
                        Image(systemName: "gearshape.fill")
                            .rotationEffect(.degrees(
                                engine.webSettingsOpen ? 60 : 0))
                        Text("設定")
                    }
                    .font(.walking(16, weight: .semibold))
                    .foregroundStyle(WalkingTheme.ink)
                    .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(Lifted3DButtonStyle(
                    fill: WalkingTheme.card,
                    foreground: WalkingTheme.ink,
                    minHeight: 48,
                    hairline: true,
                    haptic: .settings))
                .accessibilityLabel("開啟設定")
            }
        }
        .animation(ExpressiveMotion.resolved(
            ExpressiveMotion.press, reduceMotion: reduceMotion),
                   value: engine.isRunning)
        .animation(ExpressiveMotion.resolved(
            ExpressiveMotion.effects, reduceMotion: reduceMotion),
                   value: engine.soundOn)
    }
}
