import SwiftUI

// MARK: - Popover chrome
//
// Header, tabs and footer are pure views so the same chrome can be rendered
// offscreen with synthetic data. The root supplies live state and callbacks.

struct PanelMark: View {
    var size: CGFloat = 20

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
                .fill(PanelPalette.accent.opacity(0.10))
            RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
                .strokeBorder(PanelPalette.accent.opacity(0.16), lineWidth: 0.75)

            // Two offset arcs and a centre pip: a compact gauge, not a face
            // and not a copy of another product's mark.
            Circle()
                .trim(from: 0.06, to: 0.56)
                .stroke(
                    PanelPalette.accent.opacity(0.88),
                    style: StrokeStyle(lineWidth: size * 0.085, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .padding(size * 0.21)
            Circle()
                .trim(from: 0.66, to: 0.94)
                .stroke(
                    PanelPalette.cyan.opacity(0.72),
                    style: StrokeStyle(lineWidth: size * 0.085, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .padding(size * 0.21)
            Circle()
                .fill(PanelPalette.accent)
                .frame(width: size * 0.10, height: size * 0.10)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct PanelHeaderBar: View {
    let subtitle: String
    let isRefreshing: Bool
    let canRefresh: Bool
    let refreshHelp: String
    let onRefresh: () -> Void
    let onSettings: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            PanelMark(size: 20)

            VStack(alignment: .leading, spacing: 0.5) {
                Text("QuotaHelm")
                    .font(.system(size: 12.5, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.65)
                    .frame(width: 24, height: 24)
                    .help("正在刷新…")
                    .accessibilityLabel("正在刷新")
            } else {
                PanelIconButton(
                    symbol: "arrow.clockwise",
                    help: refreshHelp,
                    isEnabled: canRefresh,
                    action: onRefresh
                )
            }

            PanelIconButton(
                symbol: "gearshape",
                help: "设置",
                action: onSettings
            )
        }
        .padding(.horizontal, 11)
        .padding(.top, 9)
        .padding(.bottom, 6)
    }
}

struct PanelTabBar: View {
    let titles: [String]
    let selectedIndex: Int
    let namespace: Namespace.ID
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                Button {
                    onSelect(index)
                } label: {
                    Text(title)
                        .font(.system(size: 10.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .foregroundStyle(selectedIndex == index ? PanelPalette.accent : Color.secondary)
                        .background {
                            if selectedIndex == index {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(PanelPalette.selectedFill)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(PanelPalette.accent.opacity(0.13), lineWidth: 0.5)
                                    )
                                    .matchedGeometryEffect(id: "panel-tab", in: namespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selectedIndex == index ? [.isSelected] : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(PanelPalette.surfaceQuiet)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(PanelPalette.hairline, lineWidth: 0.75)
        )
        .padding(.horizontal, 11)
        .padding(.bottom, 7)
    }
}

struct PanelFooterBar: View {
    let text: String
    let help: String
    let onQuit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(text)
                .font(.system(size: 8.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .help(help)

            Spacer(minLength: 4)

            Button("退出", action: onQuit)
                .buttonStyle(.plain)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(PanelPalette.hairline)
                .frame(height: 0.5)
        }
    }
}
