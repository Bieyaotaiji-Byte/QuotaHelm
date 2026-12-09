import SwiftUI
import UsageCore

/// One compact card for the 30-day usage heatmap. It can show the multi-source
/// overview or exactly one source; it never borrows rows from another scope and
/// a missing daily detail is stated in place instead of replacing the ordinary
/// totals.
enum UsageHeatmapCardState: Equatable {
    case loading
    case ready(UsageHeatmapGrid)
    /// The store behind the panel has no per-day detail (for example a narrow
    /// test double or an older cache adapter).
    case unsupported
    case failed
}

enum UsageDayDetailState: Equatable {
    case idle
    case loading
    case ready([UsageDailyModelUsage])
    case unavailable
    case failed
}

struct UsageHeatmapCard: View {
    let scope: UsageHeatmapScope
    let sourceCount: Int
    let state: UsageHeatmapCardState
    @Binding var metric: UsageHeatmapMetric
    let selectedDay: Date?
    let detail: UsageDayDetailState
    let dataRevision: Int
    let isVisible: Bool
    var isUpdating: Bool = false
    var calendar: Calendar = .current
    var onSelectDay: (Date) -> Void
    var onRetry: () -> Void
    var onRetryDetail: () -> Void

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride
    @FocusState private var isGridFocused: Bool

    private let cellSize: CGFloat = 11
    private let cellSpacing: CGFloat = 2

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    /// Motion is reserved for a real data replacement: it is off under Reduce
    /// Motion and while the popover/window is not on screen.
    private var dataAnimation: Animation? {
        guard isVisible, !reduceMotion else { return nil }
        return .easeOut(duration: 0.18)
    }

    var body: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 7) {
                header
                content
            }
            .padding(10)
            .animation(dataAnimation, value: dataRevision)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("近 30 天用量")
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
            Text(scopeCaption)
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
                Text(metricTotalText(grid))
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(metricTotalHelp(grid))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var scopeCaption: String {
        switch scope {
        case .overview:
            return sourceCount > 1 ? "总览 · \(sourceCount) 个来源" : "总览"
        case let .source(source):
            return source.title
        }
    }

    private func metricTotalText(_ grid: UsageHeatmapGrid) -> String {
        let metric = effectiveMetric(grid)
        if metric == .requests {
            return "\(Display.count(grid.total(for: .requests))) 次"
        }
        guard let total = grid.total(for: metric) else { return "部分缺失" }
        return "\(Display.compactCount(total)) tokens"
    }

    private func metricTotalHelp(_ grid: UsageHeatmapGrid) -> String {
        let metric = effectiveMetric(grid)
        if metric == .requests {
            return "近 30 天请求总数：\(Display.count(grid.total(for: .requests))) 次"
        }
        guard let total = grid.total(for: metric) else {
            return "近 30 天\(metric.fullTitle)：部分日期没有该计数器，未知值不按 0 计算"
        }
        return "近 30 天\(metric.fullTitle)：\(Display.count(total)) tokens"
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
                Button("重试", action: onRetry)
                    .buttonStyle(.plain)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(PanelPalette.accent)
            }
        case let .ready(grid):
            readyContent(grid)
        }
    }

    private func readyContent(_ grid: UsageHeatmapGrid) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 4) {
                ForEach(UsageHeatmapMetric.allCases) { candidate in
                    metricChip(candidate, grid: grid)
                }
                Spacer(minLength: 3)
                legend(grid)
            }
            HStack(alignment: .top, spacing: 7) {
                weekdayLabels(grid)
                columns(grid)
                Spacer(minLength: 4)
                summary(grid)
            }
            footer(grid)
            if selectedDay != nil || detail != .idle {
                PanelDivider()
                dayDetailSection(grid)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(scopeCaption)近 30 天用量，按周分列")
    }

    // MARK: Metric picker

    private func metricChip(
        _ candidate: UsageHeatmapMetric,
        grid: UsageHeatmapGrid
    ) -> some View {
        let available = isAvailable(candidate, grid: grid)
        let isActive = candidate == effectiveMetric(grid)
        return Button {
            metric = candidate
        } label: {
            Text(candidate.title)
                .font(.system(size: 8.5, weight: isActive ? .semibold : .medium))
                .foregroundStyle(
                    isActive
                        ? PanelPalette.accent
                        : Color.secondary.opacity(available ? 1 : 0.45)
                )
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(isActive ? PanelPalette.accent.opacity(0.12) : PanelPalette.surfaceQuiet)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            isActive ? PanelPalette.accent.opacity(0.22) : PanelPalette.hairline,
                            lineWidth: 0.5
                        )
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .help(
            available
                ? "按\(candidate.fullTitle)着色"
                : (candidate == .cached
                    ? "当前来源没有缓存计数器；未知不按 0 显示"
                    : "当前来源只有请求数，没有 token 明细")
        )
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityLabel(candidate.shortAccessibilityTitle)
        .accessibilityValue(available ? (isActive ? "当前指标" : "可切换") : "不可用")
    }

    private func effectiveMetric(_ grid: UsageHeatmapGrid) -> UsageHeatmapMetric {
        if metric.isTokenMetric, !isAvailable(metric, grid: grid) {
            return .requests
        }
        return metric
    }

    private func isAvailable(
        _ candidate: UsageHeatmapMetric,
        grid: UsageHeatmapGrid
    ) -> Bool {
        switch candidate {
        case .requests:
            return true
        case .input, .output:
            return grid.hasTokenData
        case .cached:
            return grid.hasCachedData
        }
    }

    // MARK: Grid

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
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isGridFocused ? PanelPalette.accent.opacity(0.045) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(
                    isGridFocused ? PanelPalette.accent.opacity(0.55) : Color.clear,
                    lineWidth: 0.9
                )
        )
        .focusable()
        .focused($isGridFocused)
        .onMoveCommand { direction in
            moveSelection(direction, in: grid)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(scopeCaption)每日用量网格")
        .accessibilityHint("左右方向键按周移动，上下方向键按天移动，选择后会读取当日来源与模型")
    }

    @ViewBuilder
    private func cell(_ day: UsageHeatmapDay, in grid: UsageHeatmapGrid) -> some View {
        if day.date == nil {
            Color.clear
                .frame(width: cellSize, height: cellSize)
                .accessibilityHidden(true)
        } else {
            let metric = effectiveMetric(grid)
            let isSelected = day.date == selectedDay
            let fillState = fill(for: day, in: grid, metric: metric)
            RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                .fill(fillColor(for: fillState))
                .overlay {
                    if case .unknown = fillState {
                        DiagonalHatch()
                            .stroke(PanelPalette.inkTertiary.opacity(0.6), lineWidth: 0.55)
                            .padding(1.6)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                        .strokeBorder(
                            isSelected
                                ? PanelPalette.accent
                                : (grid.isToday(day)
                                    ? PanelPalette.accent.opacity(0.45)
                                    : Color.clear),
                            lineWidth: isSelected ? 1.35 : 0.75
                        )
                )
                .frame(width: cellSize, height: cellSize)
                .contentShape(Rectangle())
                .onTapGesture {
                    isGridFocused = true
                    if let date = day.date {
                        onSelectDay(date)
                    }
                }
                .help(UsageHeatmapLabels.tooltip(for: day, metric: metric, calendar: calendar))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    UsageHeatmapLabels.tooltip(for: day, metric: metric, calendar: calendar)
                )
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    if let date = day.date {
                        isGridFocused = true
                        onSelectDay(date)
                    }
                }
        }
    }

    private func moveSelection(
        _ direction: MoveCommandDirection,
        in grid: UsageHeatmapGrid
    ) {
        let base = selectedDay ?? grid.rangeEnd
        let delta: Int
        switch direction {
        case .left:
            delta = -7
        case .right:
            delta = 7
        case .up:
            delta = -1
        case .down:
            delta = 1
        default:
            return
        }
        guard let moved = calendar.date(byAdding: .day, value: delta, to: base) else {
            return
        }
        let clamped = min(max(moved, grid.rangeStart), grid.rangeEnd)
        isGridFocused = true
        onSelectDay(clamped)
    }

    private func summary(_ grid: UsageHeatmapGrid) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            summaryLine("有记录", "\(grid.activeDayCount) / \(UsageHeatmapWindow.dayCount) 天")
            summaryLine(
                "单日峰值",
                peakText(grid)
            )
        }
        .frame(minWidth: 78, alignment: .leading)
    }

    private func peakText(_ grid: UsageHeatmapGrid) -> String {
        let metric = effectiveMetric(grid)
        let peak = grid.maximum(for: metric)
        guard peak > 0 else { return "—" }
        return metric == .requests
            ? "\(Display.count(peak)) 次"
            : "\(Display.compactCount(peak)) tokens"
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

    private func footer(_ grid: UsageHeatmapGrid) -> some View {
        HStack(spacing: 4) {
            Text(UsageHeatmapLabels.rangeText(grid, calendar: calendar))
            Text("· 本地日期")
            Spacer(minLength: 0)
            Text("已去重 · 点选或方向键")
        }
        .font(.system(size: 7.5))
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    // MARK: Legend

    private func legend(_ grid: UsageHeatmapGrid) -> some View {
        let metric = effectiveMetric(grid)
        let hasUnknown = grid.hasUnknownValue(for: metric)
        let hasRecords = grid.hasAnyRecords(for: metric)
        return HStack(spacing: 2.5) {
            swatch(color(for: .none))
                .help("无记录")
            if hasUnknown {
                unknownSwatch
                    .help("有记录，但该计数器没有明细")
                Text("缺明细")
                    .font(.system(size: 7))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            if !hasRecords {
                Text("无记录")
                    .font(.system(size: 7))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            } else if grid.isLowSample(for: metric) {
                swatch(color(for: .low))
                Text("少")
                    .font(.system(size: 7))
                    .foregroundStyle(.tertiary)
            } else {
                Text("少")
                    .font(.system(size: 7))
                    .foregroundStyle(.tertiary)
                ForEach([UsageHeatmapIntensity.low, .medium, .high, .peak], id: \.rawValue) { level in
                    swatch(color(for: level))
                        .help("\(metric.fullTitle)\(level.legendTitle)")
                }
                Text("多")
                    .font(.system(size: 7))
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(legendAccessibility(grid))
    }

    private func legendAccessibility(_ grid: UsageHeatmapGrid) -> String {
        let metric = effectiveMetric(grid)
        if !grid.hasAnyRecords(for: metric) {
            return "图例：近 30 天没有\(metric.fullTitle)记录"
        }
        var text = grid.isLowSample(for: metric)
            ? "图例：颜色表示\(metric.fullTitle)，样本较少，不做深浅分级"
            : "图例：颜色由浅到深表示\(metric.fullTitle)由少到多"
        if grid.hasUnknownValue(for: metric) {
            text += "；带斜线的格子表示有记录但缺少该计数器，未知不按 0 计算"
        }
        return text
    }

    private func swatch(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 1.8, style: .continuous)
            .fill(color)
            .frame(width: 8, height: 8)
    }

    /// A missing counter is visually distinct from "no records" and from zero.
    private var unknownSwatch: some View {
        RoundedRectangle(cornerRadius: 1.8, style: .continuous)
            .fill(PanelPalette.track.opacity(0.35))
            .frame(width: 8, height: 8)
            .overlay(
                RoundedRectangle(cornerRadius: 1.8, style: .continuous)
                    .strokeBorder(PanelPalette.hairline, lineWidth: 0.7)
            )
            .overlay(
                DiagonalHatch()
                    .stroke(PanelPalette.inkTertiary.opacity(0.55), lineWidth: 0.6)
                    .padding(1.4)
            )
    }

    // MARK: Colour

    private enum CellFill {
        case cleared
        case none
        case unknown
        case level(UsageHeatmapIntensity)
    }

    private func fillColor(for fill: CellFill) -> Color {
        switch fill {
        case .cleared:
            return .clear
        case .none:
            return color(for: .none)
        case .unknown:
            return PanelPalette.track.opacity(0.32)
        case let .level(intensity):
            return color(for: intensity)
        }
    }

    private func fill(
        for day: UsageHeatmapDay,
        in grid: UsageHeatmapGrid,
        metric: UsageHeatmapMetric
    ) -> CellFill {
        guard day.date != nil else { return .cleared }
        guard day.hasRecords else { return .none }
        guard grid.value(for: day, metric: metric) != nil else { return .unknown }
        return .level(grid.intensity(for: day, metric: metric))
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

    // MARK: Day detail

    @ViewBuilder
    private func dayDetailSection(_ grid: UsageHeatmapGrid) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let selectedDay {
                    Text(UsageHeatmapLabels.dayHeading(selectedDay, calendar: calendar))
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                    if let cell = grid.days.first(where: { $0.date == selectedDay }),
                       let requests = cell.requests {
                        Text("· \(requests) 次")
                            .font(.system(size: 8))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text("当日来源与模型")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                detailStatus
            }
            switch detail {
            case .idle:
                Text("点选日期，或用方向键切换，查看当日来源与模型。")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .loading:
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.5)
                        .frame(width: 8, height: 8)
                    Text("正在读取当日明细…")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                }
            case .unavailable:
                Text("当前来源没有提供当日来源/模型明细；上方汇总不受影响。")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .failed:
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 8))
                        .foregroundStyle(PanelPalette.warning)
                    Text("当日明细读取失败，汇总数字仍可用。")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("重试", action: onRetryDetail)
                        .buttonStyle(.plain)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(PanelPalette.accent)
                }
            case let .ready(rows):
                if rows.isEmpty {
                    Text("当日没有记录。")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(rows.prefix(6).enumerated()), id: \.offset) { _, row in
                        dayDetailRow(row)
                    }
                    if rows.count > 6 {
                        Text("另有 \(rows.count - 6) 个模型未展开。")
                            .font(.system(size: 7.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var detailStatus: some View {
        switch detail {
        case let .ready(rows) where !rows.isEmpty:
            Text("\(rows.count) 个模型")
                .font(.system(size: 8))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        default:
            EmptyView()
        }
    }

    private func dayDetailRow(_ row: UsageDailyModelUsage) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Circle()
                    .fill(tint(for: row.source))
                    .frame(width: 4, height: 4)
                Text(modelTitle(row.model))
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.model)
                Text(row.source.title)
                    .font(.system(size: 7))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(row.requests)")
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
                Text("请求")
                    .font(.system(size: 7.5))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 7) {
                detailToken("输入", row.inputTokens)
                detailToken("输出", row.outputTokens)
                detailToken("缓存", row.cachedInputTokens)
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.source.title)，\(modelTitle(row.model))")
        .accessibilityValue(detailAccessibility(row))
    }

    private func modelTitle(_ model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "unknown" ? "未知模型" : trimmed
    }

    private func detailToken(_ title: String, _ value: Int64?) -> some View {
        HStack(spacing: 2) {
            Text(title)
                .font(.system(size: 7))
                .foregroundStyle(.secondary)
            Text(value.map { Display.compactCount($0) } ?? "—")
                .font(.system(size: 8, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(value == nil ? Color.secondary : Color.primary)
        }
        .help(
            value.map { "\(title)：\(Display.count($0)) tokens" }
                ?? "\(title)：无明细（不按 0 计算）"
        )
    }

    private func detailAccessibility(_ row: UsageDailyModelUsage) -> String {
        var parts = ["请求 \(row.requests) 次"]
        parts.append("新鲜输入 \(Display.count(row.inputTokens)) tokens")
        parts.append("输出 \(Display.count(row.outputTokens)) tokens")
        parts.append(
            row.cachedInputTokens.map { "缓存 \(Display.count($0)) tokens" }
                ?? "缓存无明细，不按 0 计算"
        )
        return parts.joined(separator: "，")
    }

    private func tint(for source: UsageSource) -> Color {
        switch source {
        case .codex:
            return PanelPalette.tint(for: .codex)
        case .openCode:
            return PanelPalette.tint(for: .openCode)
        case .ccSwitch:
            return PanelPalette.success
        case .antigravity:
            return PanelPalette.tint(for: .antigravity)
        default:
            return Color.secondary
        }
    }
}

// MARK: - Hatch

/// A tiny diagonal mark for a recorded day whose selected counter is unknown.
private struct DiagonalHatch: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}
