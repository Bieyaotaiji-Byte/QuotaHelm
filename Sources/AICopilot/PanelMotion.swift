import SwiftUI

// MARK: - Motion timing
//
// Motion serves continuity, state clarity, and direct manipulation feedback.
// Exponential deceleration from an already-visible default; spatial motion is
// suppressed under Reduce Motion, and nothing ever loops while idle or hidden.

enum PanelMotion {
    /// Snappy spring for segmented tabs and inline window switchers.
    static let snap = Animation.spring(response: 0.24, dampingFraction: 0.86, blendDuration: 0.08)

    /// Balanced spring for list <-> detail transitions and drawers.
    static let transition = Animation.spring(response: 0.30, dampingFraction: 0.88, blendDuration: 0.10)

    /// 480 ms natural deceleration synchronized with the orbital particle wake.
    static let gauge = Animation.timingCurve(0.16, 1.0, 0.3, 1.0, duration: 0.48)

    /// Fast deceleration for tabular numeric text replacement.
    static let numeric = Animation.easeOut(duration: 0.22)

    /// Crisp pointer hover acknowledgment.
    static let hover = Animation.easeOut(duration: 0.14)

    /// Subtle state crossfade.
    static let subtle = Animation.easeOut(duration: 0.18)

    static func tabTransition(forward: Bool, reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)
        )
    }

    static func listTransition(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .move(edge: .leading).combined(with: .opacity),
            removal: .opacity
        )
    }

    static func detailTransition(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .move(edge: .trailing).combined(with: .opacity),
            removal: .move(edge: .trailing).combined(with: .opacity)
        )
    }

    static func drawerTransition(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .opacity.combined(with: .scale(scale: 0.985, anchor: .top))
    }
}

// MARK: - Animatable open-arc gauge shapes

/// Open-arc instrument shape conforming to `Animatable` via `progress` so
/// window switches and live quota changes sweep smoothly along the arc path.
struct HelmArcShape: Shape {
    var startDegrees: Double = 150
    var sweepDegrees: Double = 240
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let clamped = min(1, max(0, progress))
        var path = Path()
        guard clamped > 0.0005 else { return path }

        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = max(1, min(rect.width, rect.height) / 2)
        let endDegrees = startDegrees + sweepDegrees * clamped

        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(startDegrees),
            endAngle: .degrees(endDegrees),
            clockwise: false
        )
        return path
    }

    static func point(
        in rect: CGRect,
        inset: CGFloat = 0,
        startDegrees: Double = 150,
        sweepDegrees: Double = 240,
        fraction: Double
    ) -> CGPoint {
        let clamped = min(1, max(0, fraction))
        let angle = (startDegrees + sweepDegrees * clamped) * .pi / 180
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = max(1, min(rect.width, rect.height) / 2 - inset)
        return CGPoint(
            x: center.x + radius * CGFloat(cos(angle)),
            y: center.y + radius * CGFloat(sin(angle))
        )
    }
}

/// Circulating luminous endpoint bead constrained to the circular arc path.
struct HelmOrbitalTipShape: Shape {
    var startDegrees: Double = 150
    var sweepDegrees: Double = 240
    var progress: Double
    var inset: CGFloat = 0
    var beadRadius: CGFloat = 3

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let clamped = min(1, max(0, progress))
        guard clamped > 0.0005 else { return Path() }
        let center = HelmArcShape.point(
            in: rect,
            inset: inset,
            startDegrees: startDegrees,
            sweepDegrees: sweepDegrees,
            fraction: clamped
        )
        return Path(
            ellipseIn: CGRect(
                x: center.x - beadRadius,
                y: center.y - beadRadius,
                width: beadRadius * 2,
                height: beadRadius * 2
            )
        )
    }
}

/// Asymmetric curved horizon silhouette used behind the top canvas zone.
struct OrbitalHorizonFieldShape: Shape {
    var leftRiseRatio: CGFloat = 0.88
    var rightRiseRatio: CGFloat = 0.62

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let leftY = rect.minY + rect.height * leftRiseRatio
        let rightY = rect.minY + rect.height * rightRiseRatio
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rightY))
        path.addCurve(
            to: CGPoint(x: rect.minX, y: leftY),
            control1: CGPoint(x: rect.minX + rect.width * 0.66, y: rect.maxY * 1.03),
            control2: CGPoint(x: rect.minX + rect.width * 0.28, y: leftY + rect.height * 0.08)
        )
        path.closeSubpath()
        return path
    }
}
