import SwiftUI

/// Display-rate obstacle sample. Engine publishes at detection fps;
/// this struct is sprung toward the latest sample every Canvas frame.
struct WalkingRadarMark: Identifiable, Equatable {
    var id: String
    var lat: Double
    var dist: Double
    var latVel: Double
    var distVel: Double
    var appear: Double
}

/// 彈簧標記存在參考型別：TimelineView 每幀推進，不寫
/// `@State marks`，避免顯示迴圈把 WalkingRadarCanvas.body
/// 整棵重跑。Canvas 只吃 TimelineView 當下拷出的值型。
@MainActor
final class WalkingRadarClock {
    var marks: [String: WalkingRadarMark] = [:]
    var lastTick: Date = .now
    /// TimelineView 同一幀可能重入；同一 date 只推進一次。
    var lastDrawnDate: Date = .distantPast

    func reset() {
        marks = [:]
        lastTick = .now
        lastDrawnDate = .distantPast
    }

    func stepIfNeeded(now: Date, engine: WarningEngine, stale: Bool)
        -> [String: WalkingRadarMark] {
        guard now != lastDrawnDate else { return marks }
        lastDrawnDate = now
        return step(now: now, engine: engine, stale: stale)
    }

    func step(now: Date, engine: WarningEngine, stale: Bool)
        -> [String: WalkingRadarMark] {
        let dt = min(0.05, max(0.001, now.timeIntervalSince(lastTick)))
        lastTick = now
        var next = marks
        var seen = Set<String>()
        if engine.isRunning, !stale {
            for obstacle in engine.obstacles
            where obstacle.superClass == .person {
                let placed = RadarV208.place(
                    obstacle, latOverride: nil, distOverride: nil)
                seen.insert(obstacle.id)
                if var mark = next[obstacle.id] {
                    mark.lat = ExpressiveSpringSolver.step(
                        current: mark.lat, velocity: &mark.latVel,
                        target: placed.lat, dt: dt)
                    mark.dist = ExpressiveSpringSolver.step(
                        current: mark.dist, velocity: &mark.distVel,
                        target: placed.dist, dt: dt)
                    mark.appear = min(1, mark.appear + dt / 0.12)
                    next[obstacle.id] = mark
                } else {
                    next[obstacle.id] = WalkingRadarMark(
                        id: obstacle.id, lat: placed.lat, dist: placed.dist,
                        latVel: 0, distVel: 0, appear: 0.12)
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
        return next
    }
}

/// 走路雷達舞台：外框維持 v2.09 黑曜石圓角，內部 100% 使用
/// v2.08 `drawBev3D` 的建模、透視與 8m 距離設計。
@MainActor
struct WalkingRadarCanvas: View {
    @ObservedObject var engine: WarningEngine
    @ObservedObject var navigation: NavigationManager
    var stale: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var clock = WalkingRadarClock()
    @State private var mapSeq: Int64 = 0
    @State private var mapSeqSeenAt: Date = .distantPast

    var body: some View {
        let route = navigation.displayRoute
        let userLat = navigation.userLatitude
        let userLon = navigation.userLongitude
        let heading = navigation.userHeadingDeg
        let showsMapGround = engine.radarMapEnabled
            && engine.isRunning
            && mapSeq != 0
        // 偵測 30fps，雷達顯示對齊 30Hz。降低動態維持 20Hz。
        // 待機 paused，不空轉。
        let frameInterval = reduceMotion ? 1.0 / 20.0 : 1.0 / 30.0
        ZStack {
            if engine.radarMapEnabled, engine.isRunning {
                RadarMapGroundView(engine: engine)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            TimelineView(.animation(minimumInterval: frameInterval,
                                    paused: !engine.isRunning)) { timeline in
                // 在進入 Canvas 之前、主執行緒上拷貝引擎欄位。
                // Canvas 閉包是 nonisolated，只能讀這份值型快照。
                // 彈簧只在時間軸換幀時推進，畫面重繪不另算。
                // 同一幀 date 重入不重算；換幀才推進彈簧。
                // ViewBuilder 不能放裸陳述句，用 let 接回標記。
                let drawnMarks = clock.stepIfNeeded(
                    now: timeline.date, engine: engine, stale: stale)
                let snapshot = RadarV208Snapshot(engine: engine,
                                                 includeMemory: false)
                let ring = RadarV208.visibleRing(snapshot: snapshot)
                ZStack {
                    Canvas { context, size in
                        RadarV208.draw(context: context, size: size,
                                       snapshot: snapshot, stale: stale,
                                       marks: drawnMarks,
                                       showsMapGround: showsMapGround,
                                       pass: .base,
                                       ring: ring)
                    }
                    if engine.isRunning, !stale {
                        RadarCloudMetalView(stale: stale)
                    }
                    Canvas { context, size in
                        RadarV208.draw(context: context, size: size,
                                       snapshot: snapshot, stale: stale,
                                       marks: drawnMarks,
                                       showsMapGround: showsMapGround,
                                       pass: .overlayPeople,
                                       ring: ring)
                    }
                    if engine.isRunning {
                        RadarMemoryMetalView(speedProvider: {
                            [weak engine] in
                            engine?.freshPedometerSpeedMps()
                        })
                    }
                    Canvas { context, size in
                        RadarV208.draw(context: context, size: size,
                                       snapshot: snapshot, stale: stale,
                                       marks: drawnMarks,
                                       showsMapGround: showsMapGround,
                                       pass: .overlayChrome,
                                       ring: ring)
                        RadarRouteOverlay.draw(
                            context: context, size: size,
                            route: route, userLat: userLat,
                            userLon: userLon, headingDeg: heading)
                    }
                }
                .onChange(of: timeline.date) { _, now in
                    refreshMapSeq(now: now)
                }
            }
        }
        .background(WalkingTheme.obsidian)
        .overlay {
            if !engine.isRunning {
                pausedOverlay
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        // 裁切須在 pausedOverlay 之後：overlay 方形半透明底
        // 若在 clip 之後，四角未裁會露出灰邊。移至此處
        // 保留 24pt 圓角、四角露 canvas 淺底，不改 frame。
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .animation(ExpressiveMotion.resolved(
            ExpressiveMotion.spatial, reduceMotion: reduceMotion),
                   value: engine.isRunning)
        .onAppear {
            refreshMapSeq(now: .now)
        }
        .onChange(of: engine.isRunning) { _, running in
            if !running {
                clock.reset()
                mapSeq = 0
            }
        }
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

    private func refreshMapSeq(now: Date) {
        if engine.radarMapEnabled, engine.isRunning {
            engine.mapOverlay.promotePendingWithoutAck()
            // seq 瞬斷（閘門閃爍）保留上一張：黑底遮蓋與
            // 地圖層同源續顯，不因一幀 nil 就黑掉。
            let seq = engine.mapOverlay.fields().seq ?? 0
            if seq != 0 {
                mapSeqSeenAt = now
                if seq != mapSeq { mapSeq = seq }
            } else if now.timeIntervalSince(mapSeqSeenAt) > 3 {
                // 續顯上限 3 秒：持續無圖（GPS 過期等）撤圖，
                // 不無限期凍結假裝對齊。
                mapSeq = 0
            }
        } else if mapSeq != 0 {
            mapSeq = 0
        }
    }
}
