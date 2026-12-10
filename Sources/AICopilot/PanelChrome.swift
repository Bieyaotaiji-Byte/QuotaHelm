import SwiftUI

// MARK: - Popover chrome
//
// Light, open header merging a circular horological emblem, live status dot,
// floating glass capsule tab switcher, and quick actions into a 44 pt seamless
// top band so the instrument canvas below feels unified rather than boxed.

struct PanelMark: View {
    var size: CGFloat = 26

    var body: some View {
        ZStack {
            Circle()
                .fill(PanelPalette.accent.opacity(0.08))

            Canvas { context, canvasSize in
                let rect = CGRect(origin: .zero, size: canvasSize)
                    .offsetBy(dx: -canvasSize.width * 0.020, dy: -canvasSize.height * 0.020)
                let mark = BrandMarkGeometry.layout(in: rect, radiusScale: 0.345, compact: true)

                var arcPath = Path()
                arcPath.addArc(
                    center: mark.center,
                    radius: mark.radius,
                    startAngle: .degrees(Double(mark.arcStartClock - 90)),
                    endAngle: .degrees(Double(mark.arcStartClock + mark.arcSpan - 90)),
                    clockwise: false
                )
                context.stroke(
                    arcPath,
                    with: .color(PanelPalette.accent),
                    style: StrokeStyle(lineWidth: mark.lineWidth, lineCap: .round)
                )

                var tailPath = Path()
                tailPath.move(to: mark.tailStart)
                tailPath.addLine(to: mark.tailEnd)
                context.stroke(
                    tailPath,
                    with: .color(PanelPalette.accent),
                    style: StrokeStyle(lineWidth: mark.tailWidth, lineCap: .round)
                )

                let dotRect = CGRect(
                    x: mark.dotCenter.x - mark.dotRadius,
                    y: mark.dotCenter.y - mark.dotRadius,
                    width: mark.dotRadius * 2,
                    height: mark.dotRadius * 2
                )
                context.fill(Path(ellipseIn: dotRect), with: .color(PanelPalette.cyan))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

enum PanelHeaderStatusTone {
    case live
    case active
    case cached
    case attention
    case neutral

    var tint: Color {
        switch self {
        case .live:
            return PanelPalette.success
        case .active:
            return PanelPalette.accent
        case .cached:
            return PanelPalette.warning
        case .attention:
            return PanelPalette.danger
        case .neutral:
            return PanelPalette.inkTertiary
        }
    }
}

struct PanelToolbar: View {
    let subtitle: String
    let statusTone: PanelHeaderStatusTone
    let tabTitles: [String]
    let selectedTabIndex: Int
    let tabNamespace: Namespace.ID
    let isRefreshing: Bool
    let canRefresh: Bool
    let refreshHelp: String
    let onSelectTab: (Int) -> Void
    let onRefresh: () -> Void
    let onSettings: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.panelReduceTransparency) private var transparencyOverride

    private var reduceTransparency: Bool {
        transparencyOverride ?? systemReduceTransparency
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                PanelMark(size: 26)

                VStack(alignment: .leading, spacing: 1) {
                    Text("QuotaHelm")
                        .font(.system(size: 13.5, weight: .semibold))
                        .tracking(-0.2)
                        .lineLimit(1)

                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusTone.tint)
                            .frame(width: 5, height: 5)
                            .accessibilityHidden(true)
                        Text(subtitle)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(minWidth: 0, alignment: .leading)

            Spacer(minLength: 4)

            PanelCapsuleTabBar(
                titles: tabTitles,
                selectedIndex: selectedTabIndex,
                namespace: tabNamespace,
                onSelect: onSelectTab
            )

            HStack(spacing: 2) {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.68)
                        .frame(width: 26, height: 26)
                        .help("正在刷新…")
                        .accessibilityLabel("正在刷新")
                } else {
                    PanelIconButton(
                        symbol: "arrow.clockwise",
                        help: refreshHelp,
                        isEnabled: canRefresh,
                        size: 26,
                        action: onRefresh
                    )
                }

                PanelIconButton(
                    symbol: "gearshape",
                    help: "设置 (⌘,)",
                    size: 26,
                    action: onSettings
                )
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(
            reduceTransparency
                ? PanelPalette.opaqueToolbarSurface
                : PanelPalette.toolbarSurface
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(PanelPalette.hairlineSoft)
                .frame(height: 0.5)
                .padding(.horizontal, 14)
        }
    }
}

struct PanelCapsuleTabBar: View {
    let titles: [String]
    let selectedIndex: Int
    let namespace: Namespace.ID
    let onSelect: (Int) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride
    @State private var hoveredIndex: Int?

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                let isSelected = selectedIndex == index
                Button {
                    onSelect(index)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: index == 0 ? "gauge" : "chart.bar.xaxis")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(title)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    }
                    .foregroundStyle(
                        isSelected
                            ? PanelPalette.accent
                            : (hoveredIndex == index ? Color.primary : Color.secondary)
                    )
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background {
                        if isSelected {
                            Capsule(style: .continuous)
                                .fill(PanelPalette.surfaceElevated)
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(PanelPalette.hairline, lineWidth: 0.75)
                                )
                                .matchedGeometryEffect(id: "panel-capsule-tab", in: namespace)
                        } else if hoveredIndex == index {
                            Capsule(style: .continuous)
                                .fill(PanelPalette.surfaceHover)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hoveredIndex = $0 ? index : nil }
                .animation(reduceMotion ? nil : PanelMotion.hover, value: hoveredIndex)
                .accessibilityLabel("\(title)视图")
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(3)
        .fixedSize()
        .background(
            Capsule(style: .continuous)
                .fill(PanelPalette.surfaceInset)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(PanelPalette.hairline, lineWidth: 0.75)
        )
    }
}

struct PanelFooterBar: View {
    let text: String
    let help: String
    let onQuit: () -> Void
    var update: (label: String, url: URL)? = nil

    @State private var hoveringQuit = false

    var body: some View {
        HStack(spacing: 8) {
            Text(text)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(help)

            Spacer(minLength: 4)

            if let update {
                Link(destination: update.url) {
                    Label(update.label, systemImage: "arrow.down.circle")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(PanelPalette.accent)
                .fixedSize()
                .help("在 GitHub 上查看并下载新版")
            }

            Button("退出", action: onQuit)
                .buttonStyle(.plain)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(hoveringQuit ? Color.primary : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(hoveringQuit ? PanelPalette.surfaceHover : Color.clear)
                )
                .contentShape(Rectangle())
                .onHover { hoveringQuit = $0 }
                .animation(PanelMotion.hover, value: hoveringQuit)
                .accessibilityLabel("退出 QuotaHelm")
        }
        .padding(.horizontal, 14)
        .frame(height: 28)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(PanelPalette.hairlineSoft)
                .frame(height: 0.5)
                .padding(.horizontal, 14)
        }
    }
}
