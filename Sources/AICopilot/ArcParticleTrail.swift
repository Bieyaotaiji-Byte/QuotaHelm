import SwiftUI

// MARK: - Directional Orbital Particle Trail
//
// Single focal animation along the primary open arc:
//   - Triggered ONLY by a real live window switch or real live quota change
//     while the panel is visible and Reduce Motion is off.
//   - Suppressed on initial open, identical repeat refreshes, cached / snapshot /
//     failed states, hidden panel, and Reduce Motion.
//   - Emits a capped micro-wake (14 crisp particles, 480 ms) peeling behind the
//     travelling bead along its movement direction, converging and dissipating
//     with zero background timers or idle loops.

struct ArcParticleSnapshot: Equatable {
    let accountID: String
    let windowKey: String
    let percent: Double?
    let isLive: Bool

    var fraction: Double? {
        guard let percent, percent.isFinite else { return nil }
        return min(1, max(0, percent / 100))
    }
}

struct ArcParticleBurst: Equatable {
    let from: Double
    let to: Double
}

enum ArcParticleTrigger {
    /// Minimum fraction change required to warrant a directional wake (~0.5%).
    static let minimumDelta: Double = 0.005

    static func evaluate(
        previous: ArcParticleSnapshot?,
        next: ArcParticleSnapshot,
        isVisible: Bool,
        reduceMotion: Bool
    ) -> ArcParticleBurst? {
        guard isVisible, !reduceMotion else { return nil }
        guard let previous else { return nil }
        guard previous.isLive, next.isLive else { return nil }
        guard let from = previous.fraction, let to = next.fraction else { return nil }
        guard abs(to - from) >= minimumDelta else { return nil }
        return ArcParticleBurst(from: from, to: to)
    }
}

struct ArcParticleSample: Equatable {
    let center: CGPoint
    let radius: CGFloat
    let opacity: Double
    /// Visual prominence tier: 0 = luminous core, 1 = mid wake, 2 = soft mist.
    let tier: Int
}

enum ArcParticleSystem {
    static let maxParticles = 14
    static let duration: TimeInterval = 0.48

    private struct Seed {
        let spawnPhase: Double
        let lifeDuration: Double
        let lagScale: Double
        let lateralSign: Double
        let lateralAmplitude: Double
        let baseRadius: Double
        let tier: Int
    }

    private static let seeds: [Seed] = (0..<maxParticles).map { index in
        let normalized = Double(index) / Double(maxParticles - 1)
        let tier = index < 4 ? 0 : (index < 10 ? 1 : 2)
        // Deterministic signed alternation so grains weave tightly around the arc
        // trajectory rather than leaning one-sidedly.
        let signTable: [Double] = [1, -1, 0.72, -0.82, 1.08, -0.56, 0.88, -1.04, 0.48, -0.92, 0.96, -0.68, 0.78, -0.84]
        let radiusTable: [Double] = [2.4, 2.15, 1.95, 1.85, 1.75, 1.65, 1.55, 1.45, 1.40, 1.32, 1.24, 1.18, 1.12, 1.05]
        return Seed(
            spawnPhase: 0.01 + normalized * 0.28,
            lifeDuration: 0.44 + Double((index * 7) % 5) * 0.045,
            lagScale: 0.25 + normalized * 0.75,
            lateralSign: signTable[index % signTable.count],
            lateralAmplitude: 2.2 + Double((index * 3) % 5) * 0.72,
            baseRadius: radiusTable[index % radiusTable.count],
            tier: tier
        )
    }

    /// Computes active wake particles for a transition `[from -> to]` at normalized
    /// linear time `phase` in `(0, 1)`. Returns `[]` at rest (`<= 0.001` or `>= 0.999`).
    static func particles(
        from: Double,
        to: Double,
        phase: Double,
        startDegrees: Double,
        sweepDegrees: Double,
        in rect: CGRect
    ) -> [ArcParticleSample] {
        guard phase > 0.001, phase < 0.999 else { return [] }
        let clampedFrom = min(1, max(0, from))
        let clampedTo = min(1, max(0, to))
        let delta = clampedTo - clampedFrom
        guard abs(delta) >= ArcParticleTrigger.minimumDelta else { return [] }

        let travelCurve = bezierEase(phase)
        let direction: Double = delta >= 0 ? 1 : -1
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let arcRadius = max(1, min(rect.width, rect.height) / 2)

        // Cap wake arc length so both subtle 5% ticks and large jumps peel off a
        // focused, short tapered tail along the track.
        let maxWakeSpan = max(0.06, min(0.22, abs(delta) * 0.78 + 0.04))

        var samples: [ArcParticleSample] = []
        samples.reserveCapacity(maxParticles)

        for seed in seeds {
            let effectiveEnd = min(0.985, seed.spawnPhase + seed.lifeDuration)
            let localDuration = max(0.20, effectiveEnd - seed.spawnPhase)
            let age = (phase - seed.spawnPhase) / localDuration
            guard age > 0, age < 1 else { continue }

            let emitFraction = clampedFrom + delta * bezierEase(min(1, seed.spawnPhase))
            let currentFraction = clampedFrom + delta * travelCurve

            // Fluid slip: grain sheds at emitFraction and drifts partially forward
            // in the travelling bead's wake, staying strictly trailing behind the tip.
            let rawSlip = emitFraction + (currentFraction - emitFraction) * (0.40 - 0.14 * age)
            let extraLag = direction * (0.014 + 0.028 * seed.lagScale * age)
            var trailFraction = rawSlip - extraLag

            // Keep every particle behind the moving bead and within maxWakeSpan.
            let offsetFromTip = (trailFraction - currentFraction) * direction
            if offsetFromTip > -0.008 {
                trailFraction = currentFraction - direction * (0.008 + 0.016 * seed.lagScale)
            } else if -offsetFromTip > maxWakeSpan {
                trailFraction = currentFraction - direction * maxWakeSpan
            }

            let clampedFraction = min(1.02, max(-0.02, trailFraction))
            let angleRad = (startDegrees + sweepDegrees * clampedFraction) * .pi / 180

            // When increasing (delta > 0), the bead leaves solid tint ink (half-width ~3.75pt)
            // directly behind it; offset grains clear past the stroke rim into the adjacent
            // negative space so the wake reads cleanly against both Light and Dark canvases.
            let radialOffset: CGFloat
            let sign: Double = seed.lateralSign >= 0 ? 1 : -1
            if direction > 0 {
                let rimClearance: Double = seed.tier == 0 ? 4.9 : 5.3
                let peakFan = sin(min(1, age * 1.12) * .pi * 0.85) * seed.lateralAmplitude * 1.18
                let converge = 1 - age * 0.58
                radialOffset = CGFloat(sign * (rimClearance + peakFan * converge))
            } else {
                let envelope = sin(min(1, age * 1.15) * .pi * 0.82) * (1 - age * 0.65)
                radialOffset = CGFloat(seed.lateralSign * (1.2 + seed.lateralAmplitude * 1.15 * envelope))
            }
            let r = arcRadius + radialOffset

            let point = CGPoint(
                x: center.x + r * CGFloat(cos(angleRad)),
                y: center.y + r * CGFloat(sin(angleRad))
            )

            let attack = min(1, age / 0.10)
            let decay = pow(1 - age, 1.35)
            let opacity = attack * decay
            let radius = CGFloat(seed.baseRadius * (0.34 + 0.72 * decay))

            guard opacity > 0.03, radius > 0.35 else { continue }
            samples.append(
                ArcParticleSample(
                    center: point,
                    radius: radius,
                    opacity: opacity,
                    tier: seed.tier
                )
            )
        }

        return samples
    }

    /// Matches SwiftUI `.timingCurve(0.16, 1.0, 0.3, 1.0)` accurately with 3 Newton steps.
    static func bezierEase(_ x: Double) -> Double {
        let clamped = min(1, max(0, x))
        guard clamped > 0, clamped < 1 else { return clamped }

        // Cubic Bezier control points P1(0.16, 1.0), P2(0.3, 1.0)
        var t = clamped
        for _ in 0..<3 {
            let oneMinus = 1 - t
            let xt = 3 * oneMinus * oneMinus * t * 0.16
                + 3 * oneMinus * t * t * 0.30
                + t * t * t
            let dxdt = 3 * oneMinus * oneMinus * 0.16
                + 6 * oneMinus * t * (0.30 - 0.16)
                + 3 * t * t * (1.0 - 0.30)
            guard abs(dxdt) > 1e-5 else { break }
            t = min(1, max(0, t - (xt - clamped) / dxdt))
        }
        let oneMinus = 1 - t
        return 3 * oneMinus * oneMinus * t * 1.0
            + 3 * oneMinus * t * t * 1.0
            + t * t * t
    }
}

struct ArcParticleTrailOverlay: View, Animatable {
    let burst: ArcParticleBurst?
    let rangeStart: Double
    let rangeEnd: Double
    var animProgress: Double
    let startDegrees: Double
    let sweepDegrees: Double
    let tint: Color

    // The Canvas clips its drawing, so leave room for grains outside the track.
    static let drawingInset: CGFloat = 14

    @Environment(\.colorScheme) private var colorScheme

    var animatableData: Double {
        get { animProgress }
        set { animProgress = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let span = rangeEnd - rangeStart
            let inset = Self.drawingInset
            guard let burst, span > 0.0001 else { return }
            let samples = ArcParticleSystem.particles(
                from: burst.from,
                to: burst.to,
                phase: (animProgress - rangeStart) / span,
                startDegrees: startDegrees,
                sweepDegrees: sweepDegrees,
                in: CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
            )
            let tierOpacities = colorScheme == .dark ? [0.98, 0.82, 0.50] : [0.96, 0.78, 0.44]
            for sample in samples {
                let halfSide = sample.radius * 0.76
                let grain = CGRect(
                    x: sample.center.x - halfSide,
                    y: sample.center.y - halfSide,
                    width: halfSide * 2,
                    height: halfSide * 2
                )
                let ink = tint.opacity(sample.opacity * tierOpacities[sample.tier])
                context.fill(Path(grain), with: .color(ink))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
