import SwiftUI

enum WalkingTheme {
    static let canvas = Color(red: 0.961, green: 0.961, blue: 0.969) // #f5f5f7
    static let card = Color.white
    static let hairline = Color(red: 0.878, green: 0.878, blue: 0.878)
    static let ink = Color(red: 0.114, green: 0.114, blue: 0.122) // #1d1d1f
    static let muted = Color(red: 0.478, green: 0.478, blue: 0.478)
    static let secondary = Color(red: 0.200, green: 0.200, blue: 0.200)
    static let action = Color(red: 0.000, green: 0.400, blue: 0.800) // #0066cc
    static let danger = Color(red: 0.851, green: 0.188, blue: 0.145)
    static let dangerFill = Color(red: 0.890, green: 0.180, blue: 0.165)
    static let dangerOnDark = Color(red: 1.000, green: 0.231, blue: 0.188)
    static let caution = Color(red: 0.698, green: 0.369, blue: 0.000)
    static let cautionFill = Color(red: 0.980, green: 0.910, blue: 0.780)
    static let dangerCard = Color(red: 0.980, green: 0.860, blue: 0.850)
    static let obsidian = Color(red: 0.114, green: 0.114, blue: 0.122) // #1d1d1f
    static let ok = Color(red: 0.122, green: 0.478, blue: 0.227)

    static func markerColor(_ level: WarningLevel) -> Color {
        switch level {
        case .danger: return dangerOnDark
        case .caution, .degraded: return Color(red: 1.0, green: 0.624, blue: 0.039)
        case .clear: return Color.white.opacity(0.92)
        case .notReady: return Color.white.opacity(0.55)
        }
    }
}

enum WalkingHeroKind: Equatable {
    case paused
    case scanning
    case caution
    case danger
    case degraded
}

struct WalkingHeroModel: Equatable {
    var kind: WalkingHeroKind
    var title: String
    var cue: String
    var distanceValue: Double?
    var distanceText: String
    var obstacle: String
    var bearing: Double
    var arrow: String

    @MainActor
    static func make(engine: WarningEngine, stale: Bool) -> WalkingHeroModel {
        if !engine.isRunning {
            return WalkingHeroModel(
                kind: .paused,
                title: "尚未開始",
                cue: "尚未開始",
                distanceValue: nil,
                distanceText: "—",
                obstacle: "啟動鏡頭後才會確認前方",
                bearing: 0,
                arrow: "↑")
        }
        if stale || engine.stateAgeMs > 1200 {
            return WalkingHeroModel(
                kind: .degraded,
                title: "無法確認前方",
                cue: "無法確認前方",
                distanceValue: nil,
                distanceText: "—",
                obstacle: "偵測結果已過期",
                bearing: 0,
                arrow: "↑")
        }
        // Single truth: same target as radar label
        // (warnTarget ?? nearest), exact id, no min fallback.
        let displayId = engine.warnTargetId ?? engine.nearestId
        let nearest = displayId.flatMap { id in
            engine.obstacles.first { $0.id == id }
        }
        let level = engine.state.level
        let kind: WalkingHeroKind
        switch level {
        case .danger: kind = .danger
        case .caution: kind = .caution
        case .degraded, .notReady: kind = .degraded
        case .clear:
            kind = (engine.state.gateReady && engine.degradedReasons.isEmpty)
                ? .scanning : .degraded
        }
        let cue: String
        switch kind {
        case .danger: cue = "請停下"
        case .caution: cue = "請注意"
        case .degraded: cue = "無法確認前方"
        case .scanning: cue = engine.state.nearestTitle.isEmpty
            ? "掃描中" : engine.state.nearestTitle
        case .paused: cue = "尚未開始"
        }
        let dist = nearest?.dist
        let distanceText: String
        if let nearest {
            distanceText = nearest.distText.isEmpty
                ? "距離未知" : nearest.distText
        } else {
            distanceText = kind == .scanning ? "前方淨空" : "—"
        }
        return WalkingHeroModel(
            kind: kind,
            title: cue,
            cue: cue,
            distanceValue: dist,
            distanceText: distanceText,
            obstacle: nearest?.label
                ?? (engine.state.nearestTitle.isEmpty
                    ? "掃描前方" : engine.state.nearestTitle),
            bearing: nearest?.bearing ?? 0,
            arrow: engine.state.nearestArrow)
    }

    var cardFill: Color {
        switch kind {
        case .paused: return WalkingTheme.card
        case .scanning: return WalkingTheme.card
        case .caution: return WalkingTheme.cautionFill
        case .danger: return WalkingTheme.dangerCard
        case .degraded: return Color(red: 0.965, green: 0.945, blue: 0.900)
        }
    }

    var accent: Color {
        switch kind {
        case .paused, .scanning: return WalkingTheme.ink
        case .caution, .degraded: return WalkingTheme.caution
        case .danger: return WalkingTheme.danger
        }
    }

    var corner: CGFloat {
        switch kind {
        case .paused: return 22
        case .scanning: return 24
        case .caution: return 26
        case .danger: return 28
        case .degraded: return 22
        }
    }
}
