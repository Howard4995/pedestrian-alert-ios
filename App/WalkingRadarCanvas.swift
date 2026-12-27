import SwiftUI

/// Display-rate obstacle sample. Engine publishes at detection fps;
/// this struct is sprung toward the latest sample every Canvas frame.
struct WalkingRadarMark: Identifiable, Equatable {
    var id: String
    var lat: Double
    var dist: Double
    var latVel: Double
    var distVel: Double
    var level: WarningLevel
    var label: String
    var appear: Double
}

/// 120 Hz kinetic radar: concentric range arcs, linear sweep / taut
/// pulse rings, and high-tension tracked local + cloud markers.
@MainActor
struct WalkingRadarCanvas: View {
    @ObservedObject var engine: WarningEngine
    var stale: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var marks: [String: WalkingRadarMark] = [:]
    @State private var lastTick: Date = .now

    private let rangeM: Double = 4.5

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion
                                ? 1.0 / 20.0 : 1.0 / 120.0,
                                paused: false)) { timeline in
            Canvas { context, size in
                drawRadar(context: context, size: size,
                          now: timeline.date)
            }
            .onChange(of: timeline.date) { _, now in
                tick(now: now)
            }
        }
        .background(WalkingTheme.obsidian)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            if !engine.isRunning {
                pausedOverlay
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(ExpressiveMotion.resolved(
            ExpressiveMotion.spatial, reduceMotion: reduceMotion),
                   value: engine.isRunning)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(engine.isRunning
            ? "前方雷達，偵測中" : "前方雷達，尚未開始")
    }

    private var pausedOverlay: some View {
        VStack(spacing: 8) {
            Text("尚未開始")
                .font(.walking(20, weight: .semibold))
                .foregroundStyle(.white)
            Text("本機即時偵測；開啟雲端深度時會串流畫面分析。僅供輔助，請留意路況。")
                .font(.walking(14))
                .foregroundStyle(Color.white.opacity(0.78))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WalkingTheme.obsidian.opacity(0.55))
    }

    private func tick(now: Date) {
        let dt = min(0.05, max(0.001, now.timeIntervalSince(lastTick)))
        lastTick = now
        var next = marks
        var seen = Set<String>()
        if engine.isRunning, !stale {
            for obstacle in engine.obstacles {
                guard let dist = obstacle.dist, dist.isFinite,
                      let lat = obstacle.lat, lat.isFinite else { continue }
                seen.insert(obstacle.id)
                if var mark = next[obstacle.id] {
                    mark.lat = ExpressiveSpringSolver.step(
                        current: mark.lat, velocity: &mark.latVel,
                        target: lat, dt: dt)
                    mark.dist = ExpressiveSpringSolver.step(
                        current: mark.dist, velocity: &mark.distVel,
                        target: dist, dt: dt)
                    mark.level = obstacle.level
                    mark.label = obstacle.label
                    mark.appear = min(1, mark.appear + dt / 0.12)
                    next[obstacle.id] = mark
                } else {
                    next[obstacle.id] = WalkingRadarMark(
                        id: obstacle.id, lat: lat, dist: dist,
                        latVel: 0, distVel: 0,
                        level: obstacle.level, label: obstacle.label,
                        appear: 0.12)
                }
            }
        }
        for id in Array(next.keys) where !seen.contains(id) {
            if var mark = next[id] {
                mark.appear -= dt / 0.10
                if mark.appear <= 0 {
                    next.removeValue(forKey: id)
                } else {
                    next[id] = mark
                }
            }
        }
        marks = next
    }

    private func drawRadar(context: GraphicsContext, size: CGSize,
                           now: Date) {
        let inset: CGFloat = 16
        let plot = CGRect(x: inset, y: inset,
                          width: size.width - inset * 2,
                          height: size.height - inset * 2)
        let origin = CGPoint(x: plot.midX, y: plot.maxY - 8)
        let maxR = min(plot.width * 0.48, plot.height * 0.92)
        let t = now.timeIntervalSinceReferenceDate

        for metre in 1...4 {
            let r = maxR * CGFloat(Double(metre) / rangeM)
            var arc = Path()
            arc.addArc(center: origin, radius: r,
                       startAngle: .degrees(200),
                       endAngle: .degrees(-20),
                       clockwise: false)
            context.stroke(arc,
                           with: .color(Color.white.opacity(0.16)),
                           lineWidth: 1)
            let label = Text("\(metre)m")
                .font(.walking(10, weight: .semibold))
                .foregroundColor(Color.white.opacity(0.38))
            context.draw(label,
                         at: CGPoint(x: origin.x + r * 0.72,
                                     y: origin.y - r * 0.62))
        }

        let half = CGFloat(GroundGeometry.corridorHalfWidthM / rangeM) * maxR
        var corridor = Path()
        corridor.move(to: CGPoint(x: origin.x - half, y: origin.y))
        corridor.addLine(to: CGPoint(x: origin.x - half * 1.6,
                                     y: origin.y - maxR))
        corridor.move(to: CGPoint(x: origin.x + half, y: origin.y))
        corridor.addLine(to: CGPoint(x: origin.x + half * 1.6,
                                     y: origin.y - maxR))
        context.stroke(corridor,
                       with: .color(Color.white.opacity(0.10)),
                       lineWidth: 1)

        drawPulse(context: context, origin: origin, maxR: maxR, t: t)

        for mark in marks.values {
            drawMark(mark, context: context, origin: origin, maxR: maxR)
        }

        let ego = Path(ellipseIn: CGRect(x: origin.x - 6, y: origin.y - 6,
                                         width: 12, height: 12))
        context.fill(ego, with: .color(.white))
        context.stroke(ego, with: .color(Color.white.opacity(0.4)),
                       lineWidth: 3)
    }

    private func drawPulse(context: GraphicsContext, origin: CGPoint,
                           maxR: CGFloat, t: TimeInterval) {
        let danger = engine.isRunning && engine.state.level == .danger
        let scanning = engine.isRunning && !danger
        if danger {
            let cycle = 0.42
            let phase = (t / cycle).truncatingRemainder(dividingBy: 1)
            for i in 0..<3 {
                let raw = (phase + Double(i) / 3).truncatingRemainder(
                    dividingBy: 1)
                let p = ExpressiveSpringSolver.easeOut(raw)
                let r = maxR * CGFloat(0.16 + 0.78 * p)
                var ring = Path()
                ring.addArc(center: origin, radius: r,
                            startAngle: .degrees(200),
                            endAngle: .degrees(-20),
                            clockwise: false)
                context.stroke(
                    ring,
                    with: .color(WalkingTheme.dangerOnDark
                        .opacity(0.62 * (1 - p))),
                    lineWidth: 2.2)
            }
        } else if scanning {
            // Linear sweep: constant angular rate, no rubbery ease.
            let sweep = Angle.degrees((t * 96).truncatingRemainder(
                dividingBy: 220) - 200)
            var beam = Path()
            beam.move(to: origin)
            beam.addArc(center: origin, radius: maxR,
                        startAngle: sweep,
                        endAngle: sweep + .degrees(14),
                        clockwise: false)
            beam.closeSubpath()
            context.fill(beam, with: .color(Color.white.opacity(0.08)))
            let breath = 0.20 + 0.10 * ExpressiveSpringSolver.easeOut(
                0.5 + 0.5 * sin(t * 2.6))
            var ring = Path()
            ring.addArc(center: origin, radius: maxR * 0.28,
                        startAngle: .degrees(200),
                        endAngle: .degrees(-20),
                        clockwise: false)
            context.stroke(ring,
                           with: .color(Color.white.opacity(breath)),
                           lineWidth: 1.5)
        } else {
            let breath = 0.16 + 0.08 * (0.5 + 0.5 * sin(t * 1.15))
            var ring = Path()
            ring.addArc(center: origin, radius: maxR * 0.22,
                        startAngle: .degrees(200),
                        endAngle: .degrees(-20),
                        clockwise: false)
            context.stroke(ring,
                           with: .color(Color.white.opacity(breath)),
                           lineWidth: 1.5)
        }
    }

    private func drawMark(_ mark: WalkingRadarMark,
                          context: GraphicsContext,
                          origin: CGPoint, maxR: CGFloat) {
        let x = origin.x + CGFloat(mark.lat / rangeM) * maxR
        let y = origin.y - CGFloat(min(mark.dist, rangeM) / rangeM) * maxR
        let appear = ExpressiveSpringSolver.easeOut(mark.appear)
        let scale = 0.72 + 0.28 * appear
        let radius = CGFloat(7.5 * scale)
        let color = WalkingTheme.markerColor(mark.level)
        let rect = CGRect(x: x - radius, y: y - radius,
                          width: radius * 2, height: radius * 2)
        context.fill(Path(ellipseIn: rect),
                     with: .color(color.opacity(0.25 + 0.75 * appear)))
        context.stroke(Path(ellipseIn: rect),
                       with: .color(color.opacity(appear)),
                       lineWidth: 1.5)
        if appear > 0.55 {
            let caption = Text(mark.label)
                .font(.walking(10, weight: .semibold))
                .foregroundColor(.white.opacity(appear))
            context.draw(caption, at: CGPoint(x: x, y: y - radius - 9))
        }
    }
}
