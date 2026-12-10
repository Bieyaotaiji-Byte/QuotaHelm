import SwiftUI
import UsageCore

/// Compact 30-day calendar instrument for Usage overview or single source.
/// Supports animated metric switching, 5-step Light/Dark intensity scale,
/// unknown-counter hatch, keyboard arrow navigation, and an inline animated
/// day-detail drawer with per-model share bars.

enum UsageHeatmapCardState: Equatable {
    case loading
    case ready(UsageHeatmapGrid)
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
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isGridFocused: Bool
    @Namespace private var metricNamespace
    @State private var hoveredDayID: Int?

    private let cellHeight: CGFloat = 23
    private let cellSpacing: CGFloat = 3.5
    private let cellRadius: CGFloat = 5.5

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    private var dataAnimation: Animation? {
        guard isVisible, !reduceMotion else { return nil }
        return PanelMotion.subtle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            content
        }
        .animation(dataAnimation, value: dataRevision)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("近 30 天日历热图")
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 6)
            if isUpdating {
                Text("更新中")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            if case let .ready(grid) = state, grid.hasAnyRecords {
                Text(metricTotalText(grid))
                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(PanelPalette.accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : PanelMotion.numeric, value: effectiveMetric(grid))
                    .help(metricTotalHelp(grid))
                    .accessibilityLabel(metricTotalHelp(grid))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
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
        let activeMetric = effectiveMetric(grid)
        if activeMetric == .requests {
            return "\(Display.count(grid.total(for: .requests))) 次"
        }
        guard let total = grid.total(for: activeMetric) else { return "部分缺失" }
        return "\(Display.compactCount(total)) tokens"
    }

    private func metricTotalHelp(_ grid: UsageHeatmapGrid) -> String {
        let activeMetric = effectiveMetric(grid)
        if activeMetric == .requests {
            return "近 30 天请求总数：\(Display.count(grid.total(for: .requests))) 次"
        }
        guard let total = grid.total(for: activeMetric) else {
            return "近 30 天\(activeMetric.fullTitle)：部分日期没有该计数器，未知值不按 0 计算"
        }
        return "近 30 天\(activeMetric.fullTitle)：\(Display.count(total)) tokens"
    }

    // MARK: States

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.58)
                    .frame(width: 11, height: 11)
                Text("正在读取每日明细…")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
        case .unsupported:
            Text("无每日明细；汇总数字不受影响。")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .failed:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 9))
                    .foregroundStyle(PanelPalette.warning)
                Text("明细读取失败，汇总仍可用。")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("重试", action: onRetry)
                    .buttonStyle(.plain)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(PanelPalette.accent)
            }
        case let .ready(grid):
            readyContent(grid)
        }
    }

    private func readyContent(_ grid: UsageHeatmapGrid) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                metricRail(grid)
                Spacer(minLength: 4)
                legend(grid)
            }
            calendarGrid(grid)
            footer(grid)

            if selectedDay != nil || detail != .idle {
                PanelDivider()
                dayDetailSection(grid)
                    .transition(PanelMotion.drawerTransition(reduceMotion: reduceMotion))
            } else if grid.hasAnyRecords {
                HStack(spacing: 4) {
                    Image(systemName: "cursorarrow.click")
                        .font(.system(size: 8.5))
                    Text("点选任意日期或使用方向键查看当日来源与模型明细")
                        .font(.system(size: 8.5))
                }
                .foregroundStyle(.tertiary)
                .padding(.top, 1)
            }
        }
        .animation(reduceMotion ? nil : PanelMotion.transition, value: selectedDay)
        .accessibilityElement(children: .contain)
    }

    // MARK: Metric picker

    private func metricRail(_ grid: UsageHeatmapGrid) -> some View {
        HStack(spacing: 1.5) {
            ForEach(UsageHeatmapMetric.allCases) { candidate in
                metricChip(candidate, grid: grid)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(PanelPalette.surfaceInset)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(PanelPalette.hairline, lineWidth: 0.5)
        )
    }

    private func metricChip(
        _ candidate: UsageHeatmapMetric,
        grid: UsageHeatmapGrid
    ) -> some View {
        let available = isAvailable(candidate, grid: grid)
        let isActive = candidate == effectiveMetric(grid)
        return Button {
            if reduceMotion {
                metric = candidate
            } else {
                withAnimation(PanelMotion.snap) {
                    metric = candidate
                }
            }
        } label: {
            Text(candidate.title)
                .font(.system(size: 9.5, weight: isActive ? .semibold : .medium))
                .foregroundStyle(
                    isActive
                        ? PanelPalette.accent
                        : Color.secondary.opacity(available ? 1 : 0.42)
                )
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background {
                    if isActive {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(PanelPalette.surfaceElevated)
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(PanelPalette.accent.opacity(0.24), lineWidth: 0.5)
                            )
                            .matchedGeometryEffect(id: "heatmap-metric-pill", in: metricNamespace)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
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

    // MARK: Calendar

    private func calendarGrid(_ grid: UsageHeatmapGrid) -> some View {
        VStack(spacing: cellSpacing) {
            weekdayHeader(grid)
            ForEach(Array(grid.columns.enumerated()), id: \.offset) { _, week in
                HStack(spacing: cellSpacing) {
                    ForEach(Array(week.enumerated()), id: \.offset) { _, day in
                        cell(day, in: grid)
                    }
                }
            }
        }
        .padding(5)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(PanelPalette.surfaceInset)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    isGridFocused ? PanelPalette.accent.opacity(0.60) : PanelPalette.hairline,
                    lineWidth: isGridFocused ? 1.1 : 0.6
                )
        )
        .focusable()
        .focused($isGridFocused)
        .onMoveCommand { direction in
            moveSelection(direction, in: grid)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(scopeCaption)近 30 天每日用量，按周排列")
        .accessibilityHint("左右方向键按天移动，上下方向键按周移动；选择后读取当日来源与模型")
    }

    private func weekdayHeader(_ grid: UsageHeatmapGrid) -> some View {
        HStack(spacing: cellSpacing) {
            ForEach(Array(grid.rowSymbols.enumerated()), id: \.offset) { _, symbol in
                Text(symbol.count == 1 ? "周\(symbol)" : symbol)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func cell(_ day: UsageHeatmapDay, in grid: UsageHeatmapGrid) -> some View {
        if day.date == nil {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: cellHeight)
                .accessibilityHidden(true)
        } else {
            let activeMetric = effectiveMetric(grid)
            let isSelected = day.date == selectedDay
            let fillState = fill(for: day, in: grid, metric: activeMetric)
            let ink = inkColor(for: fillState)
            let tooltip = dayHelp(day, in: grid, metric: activeMetric)

            ZStack {
                RoundedRectangle(cornerRadius: cellRadius, style: .continuous)
                    .fill(fillColor(for: fillState))
                if case .unknown = fillState {
                    DiagonalHatch()
                        .stroke(PanelPalette.inkTertiary.opacity(0.6), lineWidth: 0.55)
                        .padding(2)
                }
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(dayNumber(day))
                        .font(.system(
                            size: 8,
                            weight: grid.isToday(day) ? .bold : .medium
                        ))
                        .foregroundStyle(ink.opacity(0.72))
                        .underline(grid.isToday(day))
                    Spacer(minLength: 0)
                    if let value = cellValue(day, in: grid, metric: activeMetric) {
                        Text(value)
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                }
                .padding(.horizontal, 5)
            }
            .frame(maxWidth: .infinity)
            .frame(height: cellHeight)
            .overlay(
                RoundedRectangle(cornerRadius: cellRadius, style: .continuous)
                    .strokeBorder(
                        isSelected ? selectionBorder(for: fillState) : Color.clear,
                        lineWidth: 1.75
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: cellRadius, style: .continuous)
                    .strokeBorder(
                        hoveredDayID == day.id && !isSelected
                            ? selectionBorder(for: fillState).opacity(0.55)
                            : Color.clear,
                        lineWidth: 1.0
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: cellRadius, style: .continuous))
            .onTapGesture {
                isGridFocused = true
                if let date = day.date {
                    onSelectDay(date)
                }
            }
            .onHover { hovering in
                if hovering {
                    hoveredDayID = day.id
                } else if hoveredDayID == day.id {
                    hoveredDayID = nil
                }
            }
            .help(tooltip)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tooltip)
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

    private func dayNumber(_ day: UsageHeatmapDay) -> String {
        guard let date = day.date else { return "" }
        return "\(calendar.component(.day, from: date))"
    }

    private func cellValue(
        _ day: UsageHeatmapDay,
        in grid: UsageHeatmapGrid,
        metric: UsageHeatmapMetric
    ) -> String? {
        guard day.hasRecords, let value = grid.value(for: day, metric: metric) else {
            return nil
        }
        return metric == .requests ? Display.count(value) : Display.compactCount(value)
    }

    private func dayHelp(
        _ day: UsageHeatmapDay,
        in grid: UsageHeatmapGrid,
        metric: UsageHeatmapMetric
    ) -> String {
        var text = UsageHeatmapLabels.tooltip(for: day, metric: metric, calendar: calendar)
        if grid.isToday(day) {
            text += " · 今天"
        }
        return text
    }

    private func moveSelection(
        _ direction: MoveCommandDirection,
        in grid: UsageHeatmapGrid
    ) {
        let base = selectedDay ?? grid.rangeEnd
        let delta: Int
        switch direction {
        case .left:
            delta = -1
        case .right:
            delta = 1
        case .up:
            delta = -7
        case .down:
            delta = 7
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

    private func footer(_ grid: UsageHeatmapGrid) -> some View {
        let activeMetric = effectiveMetric(grid)
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(UsageHeatmapLabels.rangeText(grid, calendar: calendar))
            Text("· 已去重")
            Spacer(minLength: 4)
            Text("活跃 \(grid.activeDayCount)/\(UsageHeatmapWindow.dayCount) 天")
                .monospacedDigit()
            Text("· 峰值 \(peakText(grid, metric: activeMetric))")
                .monospacedDigit()
        }
        .font(.system(size: 8.5, weight: .medium))
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .help("按本地日期划分；同一次调用已去重。点选日期可查看当日来源与模型。")
        .accessibilityElement(children: .combine)
    }

    private func peakText(
        _ grid: UsageHeatmapGrid,
        metric: UsageHeatmapMetric
    ) -> String {
        let peak = grid.maximum(for: metric)
        guard peak > 0 else { return "—" }
        return metric == .requests
            ? "\(Display.count(peak)) 次"
            : "\(Display.compactCount(peak)) tokens"
    }

    // MARK: Legend

    private func legend(_ grid: UsageHeatmapGrid) -> some View {
        let activeMetric = effectiveMetric(grid)
        let hasUnknown = grid.hasUnknownValue(for: activeMetric)
        let hasRecords = grid.hasAnyRecords(for: activeMetric)
        return HStack(spacing: 3) {
            if hasUnknown {
                unknownSwatch
                    .help("有记录，但该计数器没有明细")
                Text("缺明细")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            if !hasRecords {
                Text("无记录")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            } else if grid.isLowSample(for: activeMetric) {
                swatch(color(for: .low))
                    .help("\(activeMetric.fullTitle)少")
                Text("少样本")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
            } else {
                Text("无")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                swatch(color(for: .none))
                    .help("无记录")
                Text("少")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                ForEach([UsageHeatmapIntensity.low, .medium, .high, .peak], id: \.rawValue) { level in
                    swatch(color(for: level))
                        .help("\(activeMetric.fullTitle)\(level.legendTitle)")
                }
                Text("多")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(legendAccessibility(grid))
    }

    private func legendAccessibility(_ grid: UsageHeatmapGrid) -> String {
        let activeMetric = effectiveMetric(grid)
        if !grid.hasAnyRecords(for: activeMetric) {
            return "图例：近 30 天没有\(activeMetric.fullTitle)记录"
        }
        var text = grid.isLowSample(for: activeMetric)
            ? "图例：颜色表示\(activeMetric.fullTitle)，样本较少，不做深浅分级"
            : "图例：颜色由浅到深表示\(activeMetric.fullTitle)由少到多"
        if grid.hasUnknownValue(for: activeMetric) {
            text += "；带斜线的格子表示有记录但缺少该计数器，未知不按 0 计算"
        }
        return text
    }

    private func swatch(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(color)
            .frame(width: 9.5, height: 9.5)
    }

    private var unknownSwatch: some View {
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(PanelPalette.track.opacity(0.35))
            .frame(width: 9.5, height: 9.5)
            .overlay(
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .strokeBorder(PanelPalette.hairline, lineWidth: 0.7)
            )
            .overlay(
                DiagonalHatch()
                    .stroke(PanelPalette.inkTertiary.opacity(0.55), lineWidth: 0.6)
                    .padding(1.6)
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
            return PanelPalette.track.opacity(0.52)
        case .low:
            return PanelPalette.accent.opacity(colorScheme == .dark ? 0.24 : 0.18)
        case .medium:
            return PanelPalette.accent.opacity(colorScheme == .dark ? 0.44 : 0.38)
        case .high:
            return PanelPalette.accent.opacity(colorScheme == .dark ? 0.74 : 0.72)
        case .peak:
            return PanelPalette.accent.opacity(colorScheme == .dark ? 0.96 : 0.96)
        }
    }

    private func inkColor(for fill: CellFill) -> Color {
        guard case let .level(intensity) = fill, intensity == .high || intensity == .peak else {
            return Color.primary
        }
        return colorScheme == .dark ? Color.black.opacity(0.88) : Color.white
    }

    private func selectionBorder(for fill: CellFill) -> Color {
        guard case let .level(intensity) = fill, intensity == .high || intensity == .peak else {
            return PanelPalette.accent
        }
        return colorScheme == .dark ? Color.black.opacity(0.85) : Color.white
    }

    // MARK: Day detail drawer

    @ViewBuilder
    private func dayDetailSection(_ grid: UsageHeatmapGrid) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if let selectedDay {
                    Text(UsageHeatmapLabels.dayHeading(selectedDay, calendar: calendar))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    if let cell = grid.days.first(where: { $0.date == selectedDay }),
                       let requests = cell.requests {
                        Text("· \(requests) 次")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text("当日来源与模型")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                detailStatus
            }
            switch detail {
            case .idle:
                Text("点选日期，或用方向键切换。")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .loading:
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.5)
                        .frame(width: 9, height: 9)
                    Text("正在读取当日明细…")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                }
            case .unavailable:
                Text("无当日来源 / 模型明细；汇总数字不受影响。")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .failed:
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 9))
                        .foregroundStyle(PanelPalette.warning)
                    Text("当日明细读取失败，汇总仍可用。")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("重试", action: onRetryDetail)
                        .buttonStyle(.plain)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(PanelPalette.accent)
                }
            case let .ready(rows):
                if rows.isEmpty {
                    Text("当日没有记录。")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                } else {
                    let peakRequests = max(1, rows.map(\.requests).max() ?? 1)
                    ForEach(Array(rows.prefix(6).enumerated()), id: \.offset) { _, row in
                        dayDetailRow(row, peakRequests: peakRequests)
                    }
                    if rows.count > 6 {
                        Text("另有 \(rows.count - 6) 个模型未展开。")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(PanelPalette.surfaceInset)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(PanelPalette.hairline, lineWidth: 0.5)
        )
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var detailStatus: some View {
        switch detail {
        case let .ready(rows) where !rows.isEmpty:
            Text("\(rows.count) 个模型")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        default:
            EmptyView()
        }
    }

    private func dayDetailRow(_ row: UsageDailyModelUsage, peakRequests: Int) -> some View {
        let share = Double(row.requests) / Double(max(1, peakRequests))
        let rowTint = tint(for: row.source)

        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Circle()
                    .fill(rowTint)
                    .frame(width: 5, height: 5)
                Text(modelTitle(row.model))
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.model)
                Text(row.source.title)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(row.requests)")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("次")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(PanelPalette.track)
                    Capsule(style: .continuous)
                        .fill(rowTint.opacity(0.85))
                        .frame(width: max(4, proxy.size.width * CGFloat(min(1, max(0, share)))))
                }
            }
            .frame(height: 2.5)
            .accessibilityHidden(true)

            HStack(spacing: 10) {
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
        HStack(spacing: 3) {
            Text(title)
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
            Text(value.map { Display.compactCount($0) } ?? "—")
                .font(.system(size: 9.5, weight: .medium))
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
