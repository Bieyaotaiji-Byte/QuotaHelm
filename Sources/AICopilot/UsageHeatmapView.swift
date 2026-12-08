import SwiftUI
import UsageCore

/// One compact card: a 30-day calendar grid for exactly one source. It never
/// borrows rows from another source, and a missing daily detail is stated in
/// place instead of replacing the ordinary totals.
enum UsageHeatmapCardState: Equatable {
    case loading
    case ready(UsageHeatmapGrid)
    /// The store behind the panel has no per-day detail (for example a narrow
    /// test double or an older cache adapter).
    case unsupported
    case failed
}

struct UsageHeatmapCard: View {
    let source: UsageSource
    let state: UsageHeatmapCardState
    var onRetry: (() -> Void)?
    var calendar: Calendar = .current
    var isUpdating: Bool = false

    private let cellSize: CGFloat = 11
    private let cellSpacing: CGFloat = 2

    var body: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 7) {
                header
                content
            }
            .padding(10)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("近 30 天每日请求")
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
            Text(source.title)
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if isUpdating {
                Text("更新中…")
                    .font(.system(size: 8))
                    .foregroundStyle(.tertiary)
            }
            if case let .ready(grid) = state, grid.hasAnyRecords {
                Text("\(Display.count(Int64(grid.totalRequests))) 次")
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: States

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.55)
                    .frame(width: 9, height: 9)
                Text("正在读取每日明细…")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
            }
        case .unsupported:
            Text("当前来源没有提供每日明细；普通汇总数字不受影响。")
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .failed:
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 8))
                    .foregroundStyle(PanelPalette.warning)
                Text("每日明细读取失败，普通汇总仍可用。")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let onRetry {
                    Button("重试", action: onRetry)
                        .buttonStyle(.plain)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(PanelPalette.accent)
                }
            }
        case let .ready(grid):
            readyContent(grid)
        }
    }

    // MARK: Grid

    private func readyContent(_ grid: UsageHeatmapGrid) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 7) {
                weekdayLabels(grid)
                columns(grid)
                Spacer(minLength: 4)
                summary(grid)
            }
            legend(grid)
            HStack(spacing: 4) {
                Text(UsageHeatmapLabels.rangeText(grid, calendar: calendar))
                Text("· 按本地日期")
                Spacer(minLength: 0)
                Text("仅当前来源")
            }
            .font(.system(size: 7.5))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(source.title)近 30 天每日请求，按周分列")
    }

    private func weekdayLabels(_ grid: UsageHeatmapGrid) -> some View {
        VStack(spacing: cellSpacing) {
            ForEach(Array(grid.rowSymbols.enumerated()), id: \.offset) { _, symbol in
                Text(symbol)
                    .font(.system(size: 6.5))
                    .foregroundStyle(.tertiary)
                    .frame(width: 9, height: cellSize)
            }
        }
        .accessibilityHidden(true)
    }

    private func columns(_ grid: UsageHeatmapGrid) -> some View {
        HStack(alignment: .top, spacing: cellSpacing) {
            ForEach(Array(grid.columns.enumerated()), id: \.offset) { _, column in
                VStack(spacing: cellSpacing) {
                    ForEach(column) { day in
                        cell(day, in: grid)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func cell(_ day: UsageHeatmapDay, in grid: UsageHeatmapGrid) -> some View {
        if day.date == nil {
            Color.clear
                .frame(width: cellSize, height: cellSize)
                .accessibilityHidden(true)
        } else {
            RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                .fill(fillColor(for: day, in: grid))
                .overlay(
                    RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                        .strokeBorder(
                            grid.isToday(day)
                                ? PanelPalette.accent.opacity(0.70)
                                : Color.clear,
                            lineWidth: 0.75
                        )
                )
                .frame(width: cellSize, height: cellSize)
                .help(UsageHeatmapLabels.tooltip(for: day, calendar: calendar))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(UsageHeatmapLabels.tooltip(for: day, calendar: calendar))
        }
    }

    private func summary(_ grid: UsageHeatmapGrid) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            summaryLine("有记录", "\(grid.activeDayCount) / \(UsageHeatmapWindow.dayCount) 天")
            summaryLine(
                "单日峰值",
                grid.hasAnyRecords ? "\(grid.maximumRequests) 次" : "—"
            )
        }
        .frame(minWidth: 78, alignment: .leading)
    }

    private func summaryLine(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(title)
                .font(.system(size: 7.5))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 8.5, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Legend

    private func legend(_ grid: UsageHeatmapGrid) -> some View {
        HStack(spacing: 3) {
            swatch(color(for: .none))
            Text("无记录")
                .font(.system(size: 7.5))
                .foregroundStyle(.tertiary)
            if !grid.hasAnyRecords {
                Text("· 近 30 天没有记录")
                    .font(.system(size: 7.5))
                    .foregroundStyle(.tertiary)
            } else if grid.isLowSample {
                swatch(color(for: .low))
                Text("有记录 · 样本较少，不做深浅分级")
                    .font(.system(size: 7.5))
                    .foregroundStyle(.tertiary)
            } else {
                Text("少")
                    .font(.system(size: 7.5))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 2)
                ForEach([UsageHeatmapIntensity.low, .medium, .high, .peak], id: \.rawValue) { level in
                    swatch(color(for: level))
                        .help(level.legendTitle)
                }
                Text("多")
                    .font(.system(size: 7.5))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            grid.hasAnyRecords
                ? (grid.isLowSample
                    ? "图例：无记录、有记录；样本较少，不做深浅分级"
                    : "图例：颜色由浅到深表示请求数由少到多")
                : "图例：近 30 天没有记录"
        )
    }

    private func swatch(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 1.8, style: .continuous)
            .fill(color)
            .frame(width: 8, height: 8)
    }

    // MARK: Colour

    private func fillColor(for day: UsageHeatmapDay, in grid: UsageHeatmapGrid) -> Color {
        switch day.content {
        case .empty:
            return .clear
        case .noRecords:
            return color(for: .none)
        case .requests:
            return color(for: grid.intensity(for: day))
        }
    }

    private func color(for intensity: UsageHeatmapIntensity) -> Color {
        switch intensity {
        case .none:
            return PanelPalette.track.opacity(0.55)
        case .low:
            return PanelPalette.accent.opacity(0.17)
        case .medium:
            return PanelPalette.accent.opacity(0.34)
        case .high:
            return PanelPalette.accent.opacity(0.56)
        case .peak:
            return PanelPalette.accent.opacity(0.80)
        }
    }
}
