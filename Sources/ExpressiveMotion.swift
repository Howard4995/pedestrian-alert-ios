import SwiftUI

/// Linear-grade high-tension motion for the walking HUD.
///
/// Structure (shape morph, spatial vs effects split, press geometry)
/// follows Material 3 Expressive as implemented by
/// `edenkollcinaku/ExpressiveUI` (MIT). The springs themselves are the
/// taut Linear-style constants requested for v2.09: high stiffness,
/// tight damping, instantaneous attack, exponential-out settle, no
/// rubbery overshoot.
enum ExpressiveMotion {
    /// Spatial layout, card morph, sheet presentation.
    static let spatial = Animation.interpolatingSpring(
        stiffness: 460, damping: 32)
    /// Crisp tactile button presses and SF Symbol swaps.
    static let press = Animation.interpolatingSpring(
        stiffness: 560, damping: 36)
    /// v2.10 lift-in-place release: snap back onto the surface.
    static let lift = Animation.interpolatingSpring(
        stiffness: 540, damping: 32)
    /// Fast decisive colour / opacity / panel settles.
    static let effects = Animation.timingCurve(
        0.16, 1.0, 0.3, 1.0, duration: 0.24)
    /// Hero status card state shifts.
    static let hero = Animation.timingCurve(
        0.22, 1.0, 0.36, 1.0, duration: 0.28)

    /// Aliases kept so older call sites still compile against one scheme.
    static let defaultSpatial = spatial
    static let fastSpatial = press
    static let slowSpatial = spatial
    static let defaultEffects = effects
    static let fastEffects = effects
    static let slowEffects = hero
    static let layout = spatial
    static let sheet = spatial
    static let tint = effects

    static func resolved(_ animation: Animation,
                         reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }
}

/// Frame-clock helpers for Canvas / TimelineView. Radar markers use the
/// same high-tension interpolating spring as layout (stiffness 460,
/// damping 32) so tracking stays snappy at 120 Hz.
enum ExpressiveSpringSolver {
    static let spatialStiffness = 460.0
    static let spatialDamping = 32.0
    static let pressStiffness = 560.0
    static let pressDamping = 36.0

    /// Semi-implicit Euler step of a unit-mass spring toward `target`.
    static func step(current: Double, velocity: inout Double,
                     target: Double, dt: Double,
                     stiffness: Double = spatialStiffness,
                     damping: Double = spatialDamping) -> Double {
        guard dt > 0 else { return current }
        let clamped = min(dt, 1.0 / 30.0)
        let accel = -stiffness * (current - target) - damping * velocity
        velocity += accel * clamped
        return current + velocity * clamped
    }

    /// Exponential-out chase used when a mark first appears.
    static func chase(current: Double, target: Double,
                      dt: Double, tau: Double = 0.055) -> Double {
        guard tau > 0, dt > 0 else { return target }
        let alpha = 1 - exp(-dt / tau)
        return current + (target - current) * alpha
    }

    /// High-tension ease-out for pulse rings: fast attack, razor settle.
    static func easeOut(_ t: Double) -> Double {
        let x = min(1, max(0, t))
        return 1 - pow(1 - x, 3.2)
    }
}
