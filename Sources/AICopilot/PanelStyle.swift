import AppKit
import SwiftUI

// MARK: - Palette
//
// Committed dual-appearance palette ("Chronometer Daylight" / "Night Bridge"):
// cool mineral surfaces over native NSVisualEffectView material with calibrated
// specular rims, distinct jewel-toned provider series, and high-contrast
// semantic states. Under Reduce Transparency, translucent plates step cleanly
// to opaque mineral cards with crisp 1 pt boundaries.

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

    /// Cobalt-indigo primary accent for selection, focus rings, and active tabs.
    static let accent = dynamic(
        light: rgb(0.14, 0.36, 0.78),
        dark: rgb(0.45, 0.68, 0.98)
    )

    /// Precision teal accent used by the QuotaHelm gauge mark and Antigravity.
    static let cyan = dynamic(
        light: rgb(0.05, 0.48, 0.48),
        dark: rgb(0.32, 0.80, 0.76)
    )

    static let inkSecondary = Color.secondary
    static let inkTertiary = Color(nsColor: .tertiaryLabelColor)

    static let hairline = dynamic(
        light: rgb(0.08, 0.14, 0.24, 0.110),
        dark: rgb(0.82, 0.89, 1.00, 0.135)
    )

    static let hairlineSoft = dynamic(
        light: rgb(0.08, 0.14, 0.24, 0.072),
        dark: rgb(0.82, 0.89, 1.00, 0.095)
    )

    static let specularRim = dynamic(
        light: rgb(1.00, 1.00, 1.00, 0.86),
        dark: rgb(1.00, 1.00, 1.00, 0.13)
    )

    static let toolbarSurface = dynamic(
        light: rgb(0.972, 0.977, 0.986, 0.50),
        dark: rgb(0.084, 0.098, 0.128, 0.54)
    )

    static let surfaceElevated = dynamic(
        light: rgb(1.00, 1.00, 1.00, 0.94),
        dark: rgb(0.152, 0.178, 0.226, 0.90)
    )

    static let surface = dynamic(
        light: rgb(1.00, 1.00, 1.00, 0.82),
        dark: rgb(0.132, 0.158, 0.204, 0.80)
    )

    static let surfaceInset = dynamic(
        light: rgb(0.928, 0.940, 0.960, 0.72),
        dark: rgb(0.102, 0.120, 0.156, 0.74)
    )

    static let surfaceQuiet = dynamic(
        light: rgb(0.10, 0.18, 0.30, 0.044),
        dark: rgb(0.86, 0.92, 1.00, 0.062)
    )

    static let surfaceHover = dynamic(
        light: rgb(0.14, 0.36, 0.78, 0.068),
        dark: rgb(0.45, 0.68, 0.98, 0.105)
    )

    static let track = dynamic(
        light: rgb(0.08, 0.14, 0.24, 0.090),
        dark: rgb(0.85, 0.91, 1.00, 0.135)
    )

    static let selectedFill = dynamic(
        light: rgb(0.14, 0.36, 0.78, 0.095),
        dark: rgb(0.45, 0.68, 0.98, 0.155)
    )

    static let failedWash = dynamic(
        light: rgb(0.75, 0.17, 0.14, 0.068),
        dark: rgb(1.00, 0.45, 0.38, 0.118)
    )

    static let cachedWash = dynamic(
        light: rgb(0.66, 0.38, 0.02, 0.048),
        dark: rgb(0.98, 0.74, 0.30, 0.080)
    )

    static let warning = dynamic(
        light: rgb(0.66, 0.38, 0.02),
        dark: rgb(0.98, 0.74, 0.30)
    )

    static let danger = dynamic(
        light: rgb(0.75, 0.17, 0.14),
        dark: rgb(1.00, 0.47, 0.40)
    )

    static let success = dynamic(
        light: rgb(0.07, 0.48, 0.27),
        dark: rgb(0.32, 0.84, 0.54)
    )

    /// Prediction is distinct from warning/danger: cerulean blue rather than amber.
    static let projection = dynamic(
        light: rgb(0.12, 0.45, 0.70),
        dark: rgb(0.48, 0.78, 0.96)
    )

    /// Fixed local snapshot tint, visually quiet and slate-coded.
    static let snapshotTint = dynamic(
        light: rgb(0.34, 0.40, 0.52),
        dark: rgb(0.64, 0.70, 0.82)
    )

    static let chartGrid = dynamic(
        light: rgb(0.08, 0.14, 0.24, 0.075),
        dark: rgb(0.82, 0.89, 1.00, 0.095)
    )

    static let chartBaseline = dynamic(
        light: rgb(0.08, 0.14, 0.24, 0.18),
        dark: rgb(0.82, 0.89, 1.00, 0.22)
    )

    static let materialTint = dynamic(
        light: rgb(0.958, 0.965, 0.976, 0.56),
        dark: rgb(0.072, 0.086, 0.114, 0.64)
    )

    /// Reduce Transparency surfaces without changing layout.
    static let opaqueBackdrop = dynamic(
        light: rgb(0.968, 0.973, 0.982),
        dark: rgb(0.078, 0.092, 0.120)
    )

    static let opaqueSurface = dynamic(
        light: rgb(0.994, 0.996, 0.999),
        dark: rgb(0.128, 0.152, 0.194)
    )

    static let opaqueSurfaceElevated = dynamic(
        light: rgb(1.00, 1.00, 1.00),
        dark: rgb(0.150, 0.176, 0.224)
    )

    static let opaqueToolbarSurface = dynamic(
        light: rgb(0.972, 0.977, 0.986),
        dark: rgb(0.088, 0.104, 0.136)
    )

    static func tint(for provider: QuotaProviderKind) -> Color {
        switch provider {
        case .codex:
            return dynamic(light: rgb(0.15, 0.38, 0.82), dark: rgb(0.42, 0.68, 0.99))
        case .antigravity:
            return dynamic(light: rgb(0.04, 0.50, 0.46), dark: rgb(0.24, 0.82, 0.73))
        case .openCode:
            return dynamic(light: rgb(0.40, 0.27, 0.78), dark: rgb(0.67, 0.56, 0.99))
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
        case .snapshot:
            return PanelPalette.snapshotTint
        case .empty, .unconfigured:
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

    var trackTint: Color {
        switch self {
        case .normal:
            return PanelPalette.accent
        case .low:
            return PanelPalette.warning
        case .critical:
            return PanelPalette.danger
        case .unknown:
            return PanelPalette.track
        }
    }
}

// MARK: - Accessibility overrides for offscreen QA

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
                    .overlay(PanelPalette.materialTint)
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - Surfaces

struct PanelSurface<Content: View>: View {
    private let padding: CGFloat
    private let cornerRadius: CGFloat
    private let elevated: Bool
    private let content: Content

    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.panelReduceTransparency) private var override
    @Environment(\.colorScheme) private var colorScheme

    private var reduceTransparency: Bool {
        override ?? systemReduceTransparency
    }

    init(
        padding: CGFloat = 0,
        cornerRadius: CGFloat = 13,
        elevated: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.elevated = elevated
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let fillColor: Color = {
            if reduceTransparency {
                return elevated ? PanelPalette.opaqueSurfaceElevated : PanelPalette.opaqueSurface
            }
            return elevated ? PanelPalette.surfaceElevated : PanelPalette.surface
        }()

        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(fillColor))
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(
                        PanelPalette.hairline,
                        lineWidth: reduceTransparency ? 1 : 0.75
                    )
            )
            .overlay(alignment: .top) {
                if !reduceTransparency {
                    shape
                        .strokeBorder(
                            LinearGradient(
                                colors: [PanelPalette.specularRim, Color.clear],
                                startPoint: .top,
                                endPoint: .center
                            ),
                            lineWidth: 0.75
                        )
                        .allowsHitTesting(false)
                }
            }
            .shadow(
                color: Color.black.opacity(
                    elevated
                        ? (colorScheme == .dark ? 0.26 : 0.065)
                        : (colorScheme == .dark ? 0.14 : 0.03)
                ),
                radius: elevated ? 8 : 3,
                x: 0,
                y: elevated ? 2 : 1
            )
    }
}

struct PanelHeroSurface<Content: View>: View {
    private let tint: Color
    private let padding: CGFloat
    private let cornerRadius: CGFloat
    private let content: Content

    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.panelReduceTransparency) private var override
    @Environment(\.colorScheme) private var colorScheme

    private var reduceTransparency: Bool {
        override ?? systemReduceTransparency
    }

    init(
        tint: Color = PanelPalette.accent,
        padding: CGFloat = 12,
        cornerRadius: CGFloat = 15,
        @ViewBuilder content: () -> Content
    ) {
        self.tint = tint
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let baseFill = reduceTransparency
            ? PanelPalette.opaqueSurfaceElevated
            : PanelPalette.surfaceElevated

        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack {
                    shape.fill(baseFill)
                    shape.fill(
                        RadialGradient(
                            colors: [
                                tint.opacity(colorScheme == .dark ? 0.13 : 0.085),
                                tint.opacity(0.01),
                                Color.clear
                            ],
                            center: .topLeading,
                            startRadius: 4,
                            endRadius: 240
                        )
                    )
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    tint.opacity(
                        reduceTransparency
                            ? (colorScheme == .dark ? 0.38 : 0.28)
                            : (colorScheme == .dark ? 0.28 : 0.20)
                    ),
                    lineWidth: reduceTransparency ? 1.0 : 0.8
                )
            }
            .overlay {
                if !reduceTransparency {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [PanelPalette.specularRim, Color.clear],
                            startPoint: .top,
                            endPoint: .center
                        ),
                        lineWidth: 0.75
                    )
                    .allowsHitTesting(false)
                }
            }
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.075),
                radius: 10,
                x: 0,
                y: 3
            )
    }
}

struct PanelDivider: View {
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    var opacity: Double = 1.0

    var body: some View {
        Rectangle()
            .fill(PanelPalette.hairline.opacity(opacity))
            .frame(height: 0.5)
            .padding(.leading, leadingInset)
            .padding(.trailing, trailingInset)
    }
}

// MARK: - Small parts

struct PanelGlyph: View {
    let provider: QuotaProviderKind
    var size: CGFloat = 22

    private var tint: Color { PanelPalette.tint(for: provider) }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
                .fill(tint.opacity(0.12))
            RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
                .strokeBorder(tint.opacity(0.24), lineWidth: 0.75)
            Image(systemName: provider.symbol)
                .font(.system(size: size * 0.43, weight: .semibold))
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
                    .frame(width: 4, height: 4)
            }
            Text(text)
                .font(.system(size: 8.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(emphasised ? 0.16 : 0.105))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(tint.opacity(emphasised ? 0.28 : 0.14), lineWidth: 0.5)
        )
        .accessibilityElement(children: .combine)
    }
}

struct PanelTrack: View {
    let percent: Double?
    var tint: Color = PanelPalette.accent
    var height: CGFloat = 4
    var showsThreshold: Bool = true
    var hatched: Bool = false
    var dashed: Bool = false

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    private var fraction: CGFloat {
        CGFloat(min(100, max(0, percent ?? 0)) / 100)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let fillWidth = max(fraction > 0.005 ? height : 0, width * fraction)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(PanelPalette.track)

                if hatched, percent != nil {
                    Capsule(style: .continuous)
                        .fill(tint.opacity(0.24))
                        .frame(width: fillWidth)
                    BrandStripes(spacing: 4)
                        .stroke(tint, lineWidth: 1.7)
                        .frame(width: fillWidth, height: proxy.size.height)
                        .mask(Capsule(style: .continuous).frame(width: fillWidth))
                } else if dashed, percent != nil, fillWidth > 1 {
                    Path { path in
                        let y = proxy.size.height / 2
                        path.move(to: CGPoint(x: height / 2, y: y))
                        path.addLine(to: CGPoint(x: max(height / 2, fillWidth - height / 2), y: y))
                    }
                    .stroke(
                        tint,
                        style: StrokeStyle(lineWidth: height * 0.78, lineCap: .round, dash: [3.2, 2.8])
                    )
                } else {
                    Capsule(style: .continuous)
                        .fill(tint)
                        .frame(width: fillWidth)
                        .opacity(percent == nil ? 0 : 1)
                }

                if showsThreshold, width > 44 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.20))
                        .frame(width: 1, height: proxy.size.height + 2)
                        .offset(x: width * CGFloat(BrandThreshold.low / 100) - 0.5)
                }
            }
        }
        .frame(height: height)
        .animation(reduceMotion ? nil : PanelMotion.gauge, value: fraction)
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
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: kind.symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(kind.tint)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2.5) {
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineSpacing(1.3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 4)

            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(actionEnabled ? kind.tint : Color.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(kind.tint.opacity(actionEnabled ? 0.14 : 0.05))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(kind.tint.opacity(actionEnabled ? 0.28 : 0.10), lineWidth: 0.6)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!actionEnabled)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(kind.tint.opacity(0.085))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(kind.tint.opacity(0.22), lineWidth: 0.75)
        )
    }
}

struct PanelIconButton: View {
    let symbol: String
    let help: String
    var isEnabled: Bool = true
    var size: CGFloat = 26
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.44, weight: .medium))
                .foregroundStyle(hovering && isEnabled ? Color.primary : Color.secondary)
                .frame(width: size, height: size)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering && isEnabled ? PanelPalette.surfaceHover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { hovering = $0 }
        .animation(PanelMotion.hover, value: hovering)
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

// MARK: - Small chart parts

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
                Text(isPinned ? "已固定" : "固定到菜单栏")
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundStyle(
                !isEnabled
                    ? Color.secondary
                    : (isPinned ? PanelPalette.accent : Color.secondary)
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .continuous)
                    .fill(
                        isPinned
                            ? PanelPalette.selectedFill
                            : (hovering && isEnabled ? PanelPalette.surfaceHover : PanelPalette.surfaceQuiet)
                    )
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isPinned ? PanelPalette.accent.opacity(0.32) : PanelPalette.hairline,
                        lineWidth: 0.6
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { hovering = $0 }
        .animation(PanelMotion.hover, value: hovering)
        .help(help)
        .accessibilityLabel(help)
    }
}
