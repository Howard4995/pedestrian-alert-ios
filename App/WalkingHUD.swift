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

    @State private var popoutOpen = false
    @State private var stopPressed = false
    @State private var holdArmed = false
    @State private var dragChoice: PopoutChoice?
    @State private var pressStartedAt: Date?
    @State private var holdWork: DispatchWorkItem?
    @State private var soundFrame: CGRect = .zero
    @State private var settingsFrame: CGRect = .zero

    private enum PopoutChoice { case sound, settings }

    private var hero: WalkingHeroModel {
        WalkingHeroModel.make(engine: engine, stale: stale)
    }

    private var running: Bool { engine.isRunning }

    /// 導航中只在狀態卡放一行抵達時間，不另加轉彎卡或底部摘要。
    private var navigationETA: String? {
        guard engine.navigation.isNavigating,
              let sec = engine.navigation.remainingTimeSec,
              sec.isFinite, sec >= 0 else { return nil }
        let arrival = Date().addingTimeInterval(sec)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.dateFormat = "H:mm"
        return "抵達 \(formatter.string(from: arrival))"
    }

    var body: some View {
        ZStack {
            WalkingTheme.canvas.ignoresSafeArea()
            radarBackdrop
            VStack(spacing: 12) {
                heroCard
                WalkingRadarCanvas(engine: engine,
                                   navigation: engine.navigation,
                                   stale: stale)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(running ? 1 : 1)
                actionDock
            }
            .padding(.horizontal, 16)
            .padding(.top, running ? 8 : 44)
            .padding(.bottom, 10)
        }
        .animation(ExpressiveMotion.resolved(
            ExpressiveMotion.effects, reduceMotion: reduceMotion),
                   value: running)
        .onChange(of: engine.state.level) { _, level in
            let danger = engine.isRunning && level == .danger
            if danger && !lastDanger {
                WalkingHaptics.danger()
            }
            lastDanger = danger
        }
        .onChange(of: engine.isRunning) { _, isRunning in
            if !isRunning { collapsePopout() }
        }
        .sensoryFeedback(.impact(weight: .medium),
                         trigger: engine.isRunning)
        .sensoryFeedback(.selection, trigger: engine.soundOn)
    }

    /// 開始後把雷達同色深底擴到全螢幕；停止後收回圓角卡片。
    private var radarBackdrop: some View {
        GeometryReader { geo in
            let expanded = running
            RoundedRectangle(cornerRadius: expanded ? 0 : 24,
                             style: .continuous)
                .fill(WalkingTheme.obsidian)
                .frame(
                    width: expanded ? geo.size.width : max(0, geo.size.width - 32),
                    height: expanded ? geo.size.height : max(180, geo.size.height * 0.52))
                .position(
                    x: geo.size.width / 2,
                    y: expanded ? geo.size.height / 2 : geo.size.height * 0.46)
                .animation(ExpressiveMotion.resolved(
                    ExpressiveMotion.effects, reduceMotion: reduceMotion),
                           value: expanded)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var heroCard: some View {
        let dark = running
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                ExpressivePulseIndicator(
                    color: dark ? Color.white : hero.accent,
                    active: engine.isRunning && hero.kind != .paused)
                Text(hero.cue)
                    .font(.walking(15, weight: .semibold))
                    .foregroundStyle(dark ? Color.white : hero.accent)
                    .contentTransition(.opacity)
                Spacer(minLength: 8)
                if let eta = navigationETA {
                    Text(eta)
                        .font(.walking(13, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(dark ? Color.white.opacity(0.86)
                                         : WalkingTheme.action)
                        .contentTransition(.numericText(countsDown: true))
                }
            }
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "location.north.fill")
                    .font(.walking(22, weight: .semibold))
                    .foregroundStyle(dark ? Color.white : hero.accent)
                    .rotationEffect(.degrees(hero.bearing))
                    .animation(ExpressiveMotion.resolved(
                        ExpressiveMotion.spatial,
                        reduceMotion: reduceMotion),
                               value: hero.bearing)
                    .matchedGeometryEffect(id: "bearing", in: heroSpace)
                VStack(alignment: .leading, spacing: 2) {
                    Text(hero.obstacle)
                        .font(.walking(20, weight: .semibold))
                        .foregroundStyle(dark ? Color.white : WalkingTheme.ink)
                        .lineLimit(1)
                    if let value = hero.distanceValue {
                        Text(String(format: "%.1f 公尺", value))
                            .font(.walking(34, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(dark ? Color.white : hero.accent)
                            .contentTransition(.numericText(countsDown: true))
                    } else {
                        Text(hero.distanceText)
                            .font(.walking(28, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(dark ? Color.white : hero.accent)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(dark ? Color.white.opacity(0.12) : hero.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: hero.corner, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: hero.corner, style: .continuous)
                .strokeBorder(dark ? Color.white.opacity(0.18) : WalkingTheme.hairline,
                              lineWidth: 1)
        }
        .animation(ExpressiveMotion.resolved(
            ExpressiveMotion.hero, reduceMotion: reduceMotion),
                   value: hero)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(hero.cue)，\(hero.obstacle)，\(hero.distanceText)")
    }

    private var actionDock: some View {
        VStack(spacing: 10) {
            if running && popoutOpen {
                popoutRow
                    .transition(.opacity.combined(with: .scale(scale: 0.86)))
            }
            if running {
                stopControl
            } else {
                Button(action: onStartStop) {
                    HStack(spacing: 8) {
                        Image(systemName: "camera.fill")
                        Text("開始")
                    }
                }
                .buttonStyle(Lifted3DButtonStyle(
                    fill: WalkingTheme.action,
                    minHeight: 54,
                    haptic: .start))
                .accessibilityLabel("啟動鏡頭開始偵測")

                HStack(spacing: 10) {
                    soundPill
                    settingsPill
                }
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(ExpressiveMotion.resolved(
            ExpressiveMotion.spatial, reduceMotion: reduceMotion),
                   value: running)
        .animation(ExpressiveMotion.resolved(
            ExpressiveMotion.lift, reduceMotion: reduceMotion),
                   value: popoutOpen)
    }

    private var popoutRow: some View {
        HStack(spacing: 10) {
            soundPill
                .background(frameReader { soundFrame = $0 })
                .scaleEffect(dragChoice == .sound ? 1.06 : 1)
            settingsPill
                .background(frameReader { settingsFrame = $0 })
                .scaleEffect(dragChoice == .settings ? 1.06 : 1)
        }
    }

    private var soundPill: some View {
        Button(action: {
            onToggleSound()
            if running { collapsePopout() }
        }) {
            HStack(spacing: 8) {
                Image(systemName: engine.soundOn
                      ? "speaker.wave.2.fill" : "speaker.slash.fill")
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
        .accessibilityLabel(engine.soundOn ? "停用警告聲音" : "啟用警告聲音")
    }

    private var settingsPill: some View {
        Button(action: {
            onOpenSettings()
            if running { collapsePopout() }
        }) {
            HStack(spacing: 8) {
                Image(systemName: "gearshape.fill")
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

    private var stopControl: some View {
        HStack(spacing: 8) {
            Image(systemName: "stop.fill")
            Text("停止")
        }
        .font(.walking(17, weight: .semibold))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, minHeight: 54)
        .background(WalkingTheme.dangerFill)
        .clipShape(Capsule())
        .scaleEffect(stopPressed ? 1.035 : 1)
        .offset(y: stopPressed ? -4.5 : 0)
        .rotation3DEffect(.degrees(stopPressed ? 4 : 0),
                          axis: (x: 1, y: 0, z: 0),
                          perspective: 0.55)
        .shadow(color: Color.black.opacity(stopPressed ? 0.28 : 0.12),
                radius: stopPressed ? 16 : 6,
                y: stopPressed ? 10 : 3)
        .animation(ExpressiveMotion.lift, value: stopPressed)
        .contentShape(Capsule())
        .gesture(stopGesture)
        .accessibilityLabel("停止偵測")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onStartStop() }
    }

    private var stopGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                if pressStartedAt == nil {
                    pressStartedAt = Date()
                    stopPressed = true
                    HapticFeedbackManager.shared.touchDown(.stop)
                    let work = DispatchWorkItem {
                        guard engine.isRunning else { return }
                        holdArmed = true
                        popoutOpen = true
                        HapticFeedbackManager.shared.release(.stop)
                    }
                    holdWork = work
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.22, execute: work)
                }
                if popoutOpen {
                    let next = hitChoice(value.location)
                    if next != dragChoice {
                        dragChoice = next
                        if next != nil {
                            HapticFeedbackManager.shared.touchDown(.generic)
                        }
                    }
                }
            }
            .onEnded { value in
                holdWork?.cancel()
                holdWork = nil
                stopPressed = false
                let started = pressStartedAt ?? Date()
                pressStartedAt = nil
                let elapsed = Date().timeIntervalSince(started)
                let choice = hitChoice(value.location) ?? dragChoice
                dragChoice = nil
                // 放開手指就收起。只有還按著時才顯示兩個按鈕。
                if popoutOpen, let choice {
                    if choice == .sound { onToggleSound() }
                    else { onOpenSettings() }
                    collapsePopout()
                    return
                }
                if popoutOpen || holdArmed || elapsed >= 0.22 {
                    collapsePopout()
                    return
                }
                HapticFeedbackManager.shared.release(.stop)
                onStartStop()
            }
    }

    private func hitChoice(_ point: CGPoint) -> PopoutChoice? {
        if soundFrame.insetBy(dx: -8, dy: -8).contains(point) { return .sound }
        if settingsFrame.insetBy(dx: -8, dy: -8).contains(point) {
            return .settings
        }
        return nil
    }

    private func collapsePopout() {
        popoutOpen = false
        holdArmed = false
        dragChoice = nil
    }

    private func frameReader(_ assign: @escaping (CGRect) -> Void) -> some View {
        GeometryReader { geo in
            Color.clear
                .onAppear { assign(geo.frame(in: .global)) }
                .onChange(of: geo.frame(in: .global)) { _, frame in
                    assign(frame)
                }
        }
    }
}
