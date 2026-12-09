import AppKit
import SwiftUI

// MARK: - Palette
//
// The popover sits on real NSVisualEffectView material, so everything drawn on
// top stays thin: low-saturation steel blue for emphasis, a cool translucent
// plate for groups, and hairline strokes that follow the appearance. Colour is
// reserved for the number that needs attention; the rest is ink.

enum PanelPalette {
    static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return isDark ? dark : light
        })
    }

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    /// Steel blue: saturated enough to read as an accent, quiet enough to sit
    /// under body text without turning the panel into a dashboard.
    static let accent = dynamic(
        light: rgb(0.20, 0.36, 0.53),
        dark: rgb(0.62, 0.77, 0.91)
    )

    /// A cool counterpoint used only for the top-edge wash and focus rings.
    static let cyan = dynamic(
        light: rgb(0.16, 0.44, 0.50),
        dark: rgb(0.50, 0.78, 0.82)
    )

    static let inkSecondary = Color.secondary
    static let inkTertiary = Color(nsColor: .tertiaryLabelColor)

    static let hairline = dynamic(
        light: rgb(0.06, 0.13, 0.20, 0.085),
        dark: rgb(0.80, 0.89, 0.98, 0.105)
    )

    static let surface = dynamic(
        light: rgb(1, 1, 1, 0.50),
        dark: rgb(1, 1, 1, 0.052)
    )

    static let surfaceQuiet = dynamic(
        light: rgb(1, 1, 1, 0.34),
        dark: rgb(1, 1, 1, 0.034)
    )

    static let surfaceHover = dynamic(
        light: rgb(0.20, 0.36, 0.53, 0.055),
        dark: rgb(0.62, 0.77, 0.91, 0.075)
    )

    static let track = dynamic(
        light: rgb(0.08, 0.15, 0.23, 0.085),
        dark: rgb(0.85, 0.91, 0.98, 0.13)
    )

    static let selectedFill = dynamic(
        light: rgb(0.20, 0.36, 0.53, 0.115),
        dark: rgb(0.62, 0.77, 0.91, 0.155)
    )

    static let warning = dynamic(
        light: rgb(0.62, 0.40, 0.06),
        dark: rgb(0.95, 0.74, 0.36)
    )

    static let danger = dynamic(
        light: rgb(0.70, 0.22, 0.16),
        dark: rgb(1.00, 0.52, 0.43)
    )

    static let success = dynamic(
        light: rgb(0.10, 0.45, 0.28),
        dark: rgb(0.42, 0.80, 0.56)
    )

    /// Prediction is deliberately not the warning colour: it is an estimate,
    /// not a failure. The chart and the copy both say so.
    static let projection = dynamic(
        light: rgb(0.20, 0.43, 0.56),
        dark: rgb(0.55, 0.78, 0.88)
    )

    static let chartGrid = dynamic(
        light: rgb(0.06, 0.13, 0.20, 0.070),
        dark: rgb(0.80, 0.89, 0.98, 0.085)
    )

    static let chartBaseline = dynamic(
        light: rgb(0.06, 0.13, 0.20, 0.16),
        dark: rgb(0.80, 0.89, 0.98, 0.18)
    )

    /// Reduce Transparency replaces the material with an opaque plate that
    /// still keeps the tiny cool wash, so the layout does not change shape.
    static let opaqueBackdrop = dynamic(
        light: rgb(0.957, 0.965, 0.974),
        dark: rgb(0.105, 0.113, 0.127)
    )

    static func tint(for provider: QuotaProviderKind) -> Color {
        switch provider {
        case .codex:
            return dynamic(light: rgb(0.24, 0.42, 0.62), dark: rgb(0.51, 0.69, 0.88))
        case .antigravity:
            return dynamic(light: rgb(0.13, 0.44, 0.44), dark: rgb(0.44, 0.77, 0.74))
        case .openCode:
            return dynamic(light: rgb(0.35, 0.35, 0.56), dark: rgb(0.62, 0.62, 0.85))
        }
    }
}

extension QuotaProviderKind {
    var symbol: String {
        switch self {
        case .codex:
            return "terminal"
        case .antigravity:
            return "atom"
        case .openCode:
            return "key"
        }
    }
}

extension QuotaAccountPhase {
    var tint: Color {
        switch self {
        case .current:
            return PanelPalette.success
        case .cached:
            return PanelPalette.warning
        case .loading:
            return PanelPalette.accent
        case .failed:
            return PanelPalette.danger
        case .empty, .unconfigured, .snapshot:
            return PanelPalette.inkTertiary
        }
    }
}

extension QuotaSeverity {
    var tint: Color {
        switch self {
        case .normal:
            return PanelPalette.accent
        case .low:
            return PanelPalette.warning
        case .critical:
            return PanelPalette.danger
        case .unknown:
            return PanelPalette.inkTertiary
        }
    }

    /// Tracks are quieter than text so the number remains the loudest thing.
    var trackTint: Color {
        switch self {
        case .normal:
            return PanelPalette.accent.opacity(0.78)
        case .low:
            return PanelPalette.warning
        case .critical:
            return PanelPalette.danger
        case .unknown:
            return PanelPalette.track
        }
    }
}

// MARK: - Backdrop

/// Preview/QA override. Production follows the system setting; the offscreen
/// renderer uses this to prove the opaque fallback without touching the user's
/// accessibility preferences.
private struct PanelReduceTransparencyKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    var panelReduceTransparency: Bool? {
        get { self[PanelReduceTransparencyKey.self] }
        set { self[PanelReduceTransparencyKey.self] = newValue }
    }
}

extension View {
    func panelReduceTransparency(_ value: Bool) -> some View {
        environment(\.panelReduceTransparency, value)
    }
}

struct PanelBackdrop: View {
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.panelReduceTransparency) private var override

    private var reduceTransparency: Bool {
        override ?? systemReduceTransparency
    }

    var body: some View {
        ZStack {
            if reduceTransparency {
                Rectangle()
                    .fill(PanelPalette.opaqueBackdrop)
            } else {
                Rectangle()
                    .fill(.regularMaterial)
            }

            // One cool highlight, top-leading. Same geometry in both modes so
            // toggling Reduce Transparency does not shift the eye.
            RadialGradient(
                colors: [
                    PanelPalette.cyan.opacity(reduceTransparency ? 0.045 : 0.065),
                    PanelPalette.cyan.opacity(0)
                ],
                center: .topLeading,
                startRadius: 0,
                endRadius: 260
            )

            VStack(spacing: 0) {
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [
                                PanelPalette.cyan.opacity(reduceTransparency ? 0.16 : 0.22),
                                PanelPalette.hairline.opacity(0)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(height: 0.75)
                Spacer(minLength: 0)
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - Surfaces

struct PanelSurface<Content: View>: View {
    private let padding: CGFloat
    private let content: Content

    init(padding: CGFloat = 0, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(PanelPalette.surface)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(PanelPalette.hairline, lineWidth: 0.75)
            )
    }
}

struct PanelDivider: View {
    var leadingInset: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(PanelPalette.hairline)
            .frame(height: 0.5)
            .padding(.leading, leadingInset)
    }
}

// MARK: - Small parts

struct PanelGlyph: View {
    let provider: QuotaProviderKind
    var size: CGFloat = 22

    private var tint: Color { PanelPalette.tint(for: provider) }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.31, style: .continuous)
                .fill(tint.opacity(0.10))
            RoundedRectangle(cornerRadius: size * 0.31, style: .continuous)
                .strokeBorder(tint.opacity(0.19), lineWidth: 0.75)
            Image(systemName: provider.symbol)
                .font(.system(size: size * 0.42, weight: .medium))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct PanelTag: View {
    let text: String
    var tint: Color = PanelPalette.inkSecondary
    var dot: Bool = true
    var symbol: String?
    var emphasised: Bool = false

    var body: some View {
        HStack(spacing: 3.5) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 7.5, weight: .semibold))
            } else if dot {
                Circle()
                    .fill(tint)
                    .frame(width: 3.5, height: 3.5)
            }
            Text(text)
                .font(.system(size: 8, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 5.5)
        .padding(.vertical, 1.8)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(emphasised ? 0.16 : 0.10))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(tint.opacity(emphasised ? 0.24 : 0.10), lineWidth: 0.5)
        )
        .accessibilityElement(children: .combine)
    }
}

struct PanelTrack: View {
    let percent: Double?
    var tint: Color = PanelPalette.accent
    var height: CGFloat = 3

    private var fraction: CGFloat {
        CGFloat(min(100, max(0, percent ?? 0)) / 100)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(PanelPalette.track)
                Capsule(style: .continuous)
                    .fill(tint)
                    .frame(width: proxy.size.width * fraction)
                    .opacity(percent == nil ? 0 : 1)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

struct PanelNotice: View {
    enum Kind {
        case info
        case warning
        case error

        var tint: Color {
            switch self {
            case .info:
                return PanelPalette.accent
            case .warning:
                return PanelPalette.warning
            case .error:
                return PanelPalette.danger
            }
        }

        var symbol: String {
            switch self {
            case .info:
                return "info.circle.fill"
            case .warning:
                return "exclamationmark.triangle.fill"
            case .error:
                return "exclamationmark.circle.fill"
            }
        }
    }

    let kind: Kind
    let title: String
    var detail: String?
    var actionTitle: String?
    var actionEnabled: Bool = true
    var action: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: kind.symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(kind.tint)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 4)

            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(actionEnabled ? kind.tint : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(kind.tint.opacity(actionEnabled ? 0.10 : 0.04))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!actionEnabled)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(kind.tint.opacity(0.075))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(kind.tint.opacity(0.14), lineWidth: 0.5)
        )
    }
}

struct PanelIconButton: View {
    let symbol: String
    let help: String
    var isEnabled: Bool = true
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovering && isEnabled ? Color.primary : Color.secondary)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovering && isEnabled ? PanelPalette.surfaceHover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

struct PanelFootnote: View {
    let text: String
    var help: String?

    var body: some View {
        Text(text)
            .font(.system(size: 8.5))
            .foregroundStyle(.tertiary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .help(help ?? text)
    }
}

// MARK: - Hero surface
//
// Keep the translucent plate above the popover's native material. The chart
// and reading sit on a stable surface in both appearances.

struct PanelHeroSurface<Content: View>: View {
    private let tint: Color
    private let padding: CGFloat
    private let content: Content

    init(
        tint: Color = PanelPalette.accent,
        padding: CGFloat = 12,
        @ViewBuilder content: () -> Content
    ) {
        self.tint = tint
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)

        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack {
                    shape.fill(PanelPalette.surface)
                    shape.fill(
                        LinearGradient(
                            colors: [tint.opacity(0.085), tint.opacity(0.012)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                }
            }
            .overlay {
                shape.strokeBorder(tint.opacity(0.16), lineWidth: 0.75)
            }
    }
}

// MARK: - Small chart parts

/// A two-colour line key for the measured / uniform-budget legend. The dashed
/// version uses real gaps rather than a low-opacity solid line, so it survives
/// Reduce Transparency and greyscale.
struct PanelLineSwatch: View {
    let tint: Color
    var dashed: Bool = false
    var width: CGFloat = 15

    var body: some View {
        Group {
            if dashed {
                HStack(spacing: 2.2) {
                    ForEach(0..<5, id: \.self) { _ in
                        Capsule(style: .continuous)
                            .fill(tint)
                            .frame(width: 1.8, height: 1.4)
                    }
                }
                .frame(width: width, alignment: .leading)
            } else {
                Capsule(style: .continuous)
                    .fill(tint)
                    .frame(width: width, height: 1.6)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A pin-style button used by the detail header. Plain button styling keeps it
/// native; the background only appears for the pinned state or on hover.
struct PanelFocusButton: View {
    let isPinned: Bool
    let isEnabled: Bool
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 9, weight: .semibold))
                Text(isPinned ? "已固定" : "固定")
                    .font(.system(size: 9.5, weight: .medium))
            }
            .foregroundStyle(
                !isEnabled
                    ? Color.secondary
                    : (isPinned ? PanelPalette.accent : Color.secondary)
            )
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isPinned
                            ? PanelPalette.accent.opacity(0.12)
                            : (hovering && isEnabled ? PanelPalette.surfaceHover : PanelPalette.surfaceQuiet)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isPinned ? PanelPalette.accent.opacity(0.20) : PanelPalette.hairline,
                        lineWidth: 0.5
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}
