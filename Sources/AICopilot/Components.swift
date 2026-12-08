import AppKit
import SwiftUI

// MARK: - Theme
//
// Semantic colours resolve per appearance. Cards are translucent white plates
// over the native popover material: slightly whiter in light mode, slightly
// lifted in dark mode, the way system sidebars and inspectors behave.

enum Theme {
    static let accent = BrandColor.accent
    static let warning = BrandColor.amber
    static let danger = BrandColor.coral
    static let success = BrandColor.adaptive(
        light: NSColor(srgbRed: 0.09, green: 0.52, blue: 0.27, alpha: 1),
        dark: NSColor(srgbRed: 0.33, green: 0.83, blue: 0.49, alpha: 1)
    )

    /// Kept for the settings window, which is a real `NSWindow`.
    static var cardBackground: Color {
        Color(nsColor: .controlBackgroundColor)
    }

    static var pageBackground: Color {
        Color(nsColor: .windowBackgroundColor)
    }

    static var cardFill: Color {
        BrandColor.adaptive(
            light: NSColor(white: 1, alpha: 0.66),
            dark: NSColor(white: 1, alpha: 0.11)
        )
    }

    static var cardStroke: Color {
        BrandColor.adaptive(
            light: NSColor(white: 0, alpha: 0.07),
            dark: NSColor(white: 1, alpha: 0.115)
        )
    }

    static var pillFill: Color {
        BrandColor.adaptive(
            light: NSColor(white: 1, alpha: 0.90),
            dark: NSColor(white: 1, alpha: 0.14)
        )
    }

    static var subtleFill: Color {
        BrandColor.adaptive(
            light: NSColor(white: 0, alpha: 0.045),
            dark: NSColor(white: 1, alpha: 0.07)
        )
    }

    static var hairline: Color {
        Color.primary.opacity(0.08)
    }

    static var separator: Color {
        Color.primary.opacity(0.07)
    }
}

// MARK: - Card

struct Card<Content: View>: View {
    enum Emphasis {
        case plain
        case raised
    }

    private let emphasis: Emphasis
    private let content: Content

    init(_ emphasis: Emphasis = .plain, @ViewBuilder content: () -> Content) {
        self.emphasis = emphasis
        self.content = content()
    }

    var body: some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Theme.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 1)
            )
            .shadow(
                color: emphasis == .raised ? Color.black.opacity(0.07) : .clear,
                radius: emphasis == .raised ? 7 : 0,
                y: emphasis == .raised ? 2 : 0
            )
    }
}

// MARK: - Pills and tags

struct StatusPill: View {
    let text: String
    let tint: Color
    var symbol: String?

    var body: some View {
        HStack(spacing: 3) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 8, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 9, weight: .medium))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .foregroundStyle(tint)
        .background(Capsule(style: .continuous).fill(tint.opacity(0.13)))
        .accessibilityElement(children: .combine)
    }
}

struct BrandTag: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 8, weight: .semibold))
            .tracking(0.3)
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(tint.opacity(0.11))
            )
    }
}

// MARK: - Metrics

struct MetricTile: View {
    let title: String
    let value: String
    var caption: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let caption {
                Text(caption)
                    .font(.system(size: 7.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Empty state

struct EmptyHint: View {
    let symbol: String
    let title: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                Circle()
                    .fill(Theme.accent.opacity(0.10))
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(Theme.accent)
            }
            .frame(width: 34, height: 34)

            Text(title)
                .font(.system(size: 12, weight: .medium))
            Text(message)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Theme.accent.opacity(0.11)))
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
    }
}

// MARK: - Buttons

struct SmallActionButton: View {
    let title: String
    var symbol: String?
    var isEnabled: Bool = true
    var help: String?
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 9, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(isEnabled ? Theme.accent : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Theme.accent.opacity(isEnabled ? 0.10 : 0.04))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(help ?? title)
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .frame(width: 25, height: 25)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovering ? Theme.subtleFill : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Tab rail

struct PanelTabRail: View {
    let selection: PanelTab
    let namespace: Namespace.ID
    let onSelect: (PanelTab) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(PanelTab.allCases) { tab in
                Button {
                    onSelect(tab)
                } label: {
                    Text(tab.title)
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .foregroundStyle(selection == tab ? Color.primary : Color.secondary)
                        .background {
                            if selection == tab {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Theme.pillFill)
                                    .shadow(color: .black.opacity(0.10), radius: 1.5, y: 0.5)
                                    .matchedGeometryEffect(id: "panel-tab", in: namespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == tab ? [.isSelected] : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Theme.subtleFill)
        )
    }
}

// MARK: - Banner

struct BrandBanner: View {
    enum Kind {
        case warning
        case error
        case info
    }

    let kind: Kind
    let title: String
    var detail: String?
    var actionTitle: String?
    var isActionEnabled: Bool = true
    var action: (() -> Void)?

    private var tint: Color {
        switch kind {
        case .warning:
            return Theme.warning
        case .error:
            return Theme.danger
        case .info:
            return Theme.accent
        }
    }

    private var symbol: String {
        switch kind {
        case .warning:
            return "exclamationmark.triangle.fill"
        case .error:
            return "exclamationmark.circle.fill"
        case .info:
            return "info.circle.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if let actionTitle, let action {
                SmallActionButton(
                    title: actionTitle,
                    symbol: "arrow.clockwise",
                    isEnabled: isActionEnabled,
                    action: action
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.16), lineWidth: 0.5)
        )
    }
}
