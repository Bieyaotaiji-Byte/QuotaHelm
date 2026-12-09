import Foundation
import UsageCore

// MARK: - Window
//
// The heatmap always covers the last 30 local calendar days, independent of the
// panel's 今日/7 天/30 天 summary range. Both the engine's query and the view's
// grid derive their start from here so the labels can never drift from the
// rows that were actually queried.
//
// Day arithmetic always goes through the caller's calendar: a local day can be
// 23 or 25 hours long around a DST transition, so the query interval is an
// explicit `[start, end)` pair rather than `start + 86_400`.

enum UsageHeatmapWindow {
    static let dayCount = 30

    static func startDate(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(dayCount - 1), to: startOfToday)
            ?? startOfToday
    }

    /// Exclusive end of today's local day, used as the half-open query end.
    static func endDate(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: 1, to: startOfToday)
            ?? startOfToday.addingTimeInterval(86_400)
    }

    /// The explicit half-open interval for one local day.
    static func dayInterval(
        for day: Date,
        calendar: Calendar = .current
    ) -> (start: Date, end: Date) {
        let start = calendar.startOfDay(for: day)
        let end = calendar.date(byAdding: .day, value: 1, to: start)
            ?? start.addingTimeInterval(86_400)
        return (start, end)
    }
}

// MARK: - Scope

/// What the heatmap is allowed to aggregate. Overview includes only the local
/// sources the usage panel already treats as dashboard sources; the legacy
/// CC Switch database and the separate OpenCode workspace report never enter
/// this query.
enum UsageHeatmapScope: Equatable, Sendable {
    case overview
    case source(UsageSource)

    var title: String {
        switch self {
        case .overview:
            return "总览"
        case let .source(source):
            return source.title
        }
    }

    var isOverview: Bool {
        self == .overview
    }
}

// MARK: - Metric

enum UsageHeatmapMetric: String, CaseIterable, Identifiable, Sendable {
    case requests
    case input
    case output
    case cached

    var id: String { rawValue }

    var title: String {
        switch self {
        case .requests: return "请求"
        case .input: return "输入"
        case .output: return "输出"
        case .cached: return "缓存"
        }
    }

    /// Longer name for the legend, tooltip, and VoiceOver.
    var fullTitle: String {
        switch self {
        case .requests: return "请求数"
        case .input: return "新鲜输入"
        case .output: return "输出"
        case .cached: return "缓存输入"
        }
    }

    var unit: String {
        switch self {
        case .requests: return "次"
        case .input, .output, .cached: return "tokens"
        }
    }

    var isTokenMetric: Bool {
        self != .requests
    }

    /// Shown beside the metric picker without relying on colour alone.
    var shortAccessibilityTitle: String {
        switch self {
        case .requests: return "请求"
        case .input: return "新鲜输入"
        case .output: return "输出"
        case .cached: return "缓存"
        }
    }
}

// MARK: - Day detail phase

enum UsageDayDetailPhase: Equatable {
    case idle
    case loading
    case ready
    case unavailable
    case failed
}

// MARK: - Intensity

enum UsageHeatmapIntensity: Int, CaseIterable, Equatable {
    case none
    case low
    case medium
    case high
    case peak

    /// Low-to-high legend labels. `none` is rendered as "无记录", not as a
    /// bucket, so it is deliberately separate.
    var legendTitle: String {
        switch self {
        case .none: return "无"
        case .low: return "少"
        case .medium: return "中"
        case .high: return "较多"
        case .peak: return "多"
        }
    }
}

// MARK: - Values

/// The four counters a heatmap day can expose. Token fields are optional so a
/// request-only compatibility store cannot masquerade as a day of zero tokens.
struct UsageHeatmapMetrics: Equatable {
    let requests: Int
    let inputTokens: Int64?
    let outputTokens: Int64?
    let cachedInputTokens: Int64?

    init(
        requests: Int,
        inputTokens: Int64?,
        outputTokens: Int64?,
        cachedInputTokens: Int64?
    ) {
        self.requests = requests
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
    }

    func value(for metric: UsageHeatmapMetric) -> Int64? {
        switch metric {
        case .requests:
            return Int64(requests)
        case .input:
            return inputTokens
        case .output:
            return outputTokens
        case .cached:
            return cachedInputTokens
        }
    }
}

// MARK: - Day

struct UsageHeatmapDay: Identifiable, Equatable {
    enum Content: Equatable {
        /// Padding outside the 30-day window (start/end of a week column).
        case empty
        /// A real local day in the window for which the cache had no record.
        case noRecords
        case requests(Int)
    }

    /// Stable position in the grid (column * 7 + row), not a day index.
    let id: Int
    let date: Date?
    let content: Content
    /// Present for a real day with at least one record. `content` stays the
    /// request-count compatibility view used by older callers.
    let metrics: UsageHeatmapMetrics?

    var requests: Int? {
        if case let .requests(value) = content {
            return value
        }
        return nil
    }

    var hasRecords: Bool {
        requests.map { $0 > 0 } ?? false
    }
}

// MARK: - Grid

/// A calendar-column layout: each inner array is one week column with seven
/// weekday rows, ordered by the calendar's `firstWeekday`. Padding cells keep
/// the first and last week aligned without shifting a real day.
struct UsageHeatmapGrid: Equatable {
    let columns: [[UsageHeatmapDay]]
    let rowSymbols: [String]
    let rangeStart: Date
    let rangeEnd: Date
    let maximumRequests: Int
    let totalRequests: Int

    var days: [UsageHeatmapDay] {
        columns.flatMap { $0 }.filter { $0.date != nil }
    }

    var activeDayCount: Int {
        days.reduce(0) { partial, day in
            partial + (day.hasRecords ? 1 : 0)
        }
    }

    var hasAnyRecords: Bool { totalRequests > 0 }

    /// Any day carries token counters. A request-only store leaves this false
    /// and the view disables the token metric chips instead of drawing zeros.
    var hasTokenData: Bool {
        days.contains { day in
            guard day.hasRecords else { return false }
            return day.metrics?.inputTokens != nil || day.metrics?.outputTokens != nil
        }
    }

    var hasCachedData: Bool {
        days.contains { day in
            day.hasRecords && day.metrics?.cachedInputTokens != nil
        }
    }

    /// With only one or two requests on the busiest day, a four-step gradient
    /// would make a trivial sample look busy. Those days all render at the
    /// lightest step and the legend says so explicitly.
    var isLowSample: Bool { maximumRequests > 0 && maximumRequests <= 2 }

    func isToday(_ day: UsageHeatmapDay) -> Bool {
        guard let date = day.date else { return false }
        return date == rangeEnd
    }

    func intensity(for day: UsageHeatmapDay) -> UsageHeatmapIntensity {
        intensity(for: day, metric: .requests)
    }

    func intensity(
        for day: UsageHeatmapDay,
        metric: UsageHeatmapMetric
    ) -> UsageHeatmapIntensity {
        guard day.hasRecords, let value = value(for: day, metric: metric) else {
            return .none
        }
        return Self.intensity(
            count: value,
            maximum: maximum(for: metric),
            isLowSample: isLowSample(for: metric)
        )
    }

    /// A real day with records whose selected counter is unknown. It is drawn
    /// differently from a missing day, never as zero.
    func hasUnknownValue(
        for day: UsageHeatmapDay,
        metric: UsageHeatmapMetric
    ) -> Bool {
        guard day.hasRecords, metric.isTokenMetric else { return false }
        return value(for: day, metric: metric) == nil
    }

    func value(
        for day: UsageHeatmapDay,
        metric: UsageHeatmapMetric
    ) -> Int64? {
        guard day.hasRecords else { return nil }
        return day.metrics?.value(for: metric)
    }

    func maximum(for metric: UsageHeatmapMetric) -> Int64 {
        if metric == .requests {
            return Int64(maximumRequests)
        }
        return days.compactMap { day -> Int64? in
            guard day.hasRecords else { return nil }
            return day.metrics?.value(for: metric)
        }.max() ?? 0
    }

    /// Sum of the selected metric over the whole window. It returns nil when a
    /// day with records has no value for that metric: a partial sum presented
    /// as the total would read as if unknown rows were zero.
    func total(for metric: UsageHeatmapMetric) -> Int64? {
        if metric == .requests {
            return Int64(totalRequests)
        }
        var sum: Int64 = 0
        for day in days where day.hasRecords {
            guard let value = day.metrics?.value(for: metric) else { return nil }
            let (next, overflow) = sum.addingReportingOverflow(value)
            guard !overflow else { return nil }
            sum = next
        }
        return sum
    }

    func hasAnyRecords(for metric: UsageHeatmapMetric) -> Bool {
        if metric == .requests { return hasAnyRecords }
        return days.contains { day in
            day.hasRecords && day.metrics?.value(for: metric) != nil
        }
    }

    func hasUnknownValue(for metric: UsageHeatmapMetric) -> Bool {
        guard metric.isTokenMetric else { return false }
        return days.contains { day in
            hasUnknownValue(for: day, metric: metric)
        }
    }

    func isLowSample(for metric: UsageHeatmapMetric) -> Bool {
        let peak = maximum(for: metric)
        return peak > 0 && peak <= 2
    }

    static func intensity(
        count: Int,
        maximum: Int,
        isLowSample: Bool
    ) -> UsageHeatmapIntensity {
        intensity(
            count: Int64(count),
            maximum: Int64(maximum),
            isLowSample: isLowSample
        )
    }

    static func intensity(
        count: Int64,
        maximum: Int64,
        isLowSample: Bool
    ) -> UsageHeatmapIntensity {
        guard count > 0 else { return .none }
        guard !isLowSample else { return .low }
        guard maximum > 0 else { return .low }
        // The busiest day is always the peak, whatever the rounding below.
        if count >= maximum { return .peak }

        let first = max(2, ceilingQuarter(maximum, of: 4))
        let second = max(saturatingAdd(first, 1), ceilingQuarter(maximum, of: 2))
        let third = max(
            saturatingAdd(second, 1),
            min(saturatingAdd(maximum, -1), ceilingQuarter(maximum, of: 4 * 3))
        )
        if count >= third { return .peak }
        if count >= second { return .high }
        if count >= first { return .medium }
        return .low
    }

    static func make(
        counts: [UsageDailyRequestCount],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> UsageHeatmapGrid {
        var metricsByDay: [Date: UsageHeatmapMetrics] = [:]
        for entry in counts {
            let day = calendar.startOfDay(for: entry.day)
            let existing = metricsByDay[day]?.requests ?? 0
            let requests = saturatingAdd(existing, max(0, entry.requests))
            metricsByDay[day] = UsageHeatmapMetrics(
                requests: requests,
                inputTokens: nil,
                outputTokens: nil,
                cachedInputTokens: nil
            )
        }
        return make(metricsByDay: metricsByDay, now: now, calendar: calendar)
    }

    /// Builds one grid from already-deduplicated daily totals. Several sources
    /// (the 总览 scope) are summed per local day. A token counter is kept only
    /// when every contributing row reported it; otherwise the day is marked
    /// unknown for that metric.
    static func make(
        totals: [UsageDailyTotals],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> UsageHeatmapGrid {
        struct Aggregate {
            var requests = 0
            var input: Int64 = 0
            var output: Int64 = 0
            var cached: Int64 = 0
            var inputKnown = true
            var outputKnown = true
            var cachedKnown = true
        }

        var aggregates: [Date: Aggregate] = [:]
        for entry in totals {
            let day = calendar.startOfDay(for: entry.day)
            var aggregate = aggregates[day] ?? Aggregate()
            aggregate.requests = saturatingAdd(
                aggregate.requests,
                max(0, entry.requests)
            )
            if let input = entry.inputTokens {
                if aggregate.inputKnown {
                    aggregate.input = saturatingAdd(aggregate.input, max(0, input))
                }
            } else {
                aggregate.inputKnown = false
            }
            if let output = entry.outputTokens {
                if aggregate.outputKnown {
                    aggregate.output = saturatingAdd(aggregate.output, max(0, output))
                }
            } else {
                aggregate.outputKnown = false
            }
            if let cached = entry.cachedInputTokens {
                if aggregate.cachedKnown {
                    aggregate.cached = saturatingAdd(aggregate.cached, max(0, cached))
                }
            } else {
                aggregate.cachedKnown = false
            }
            aggregates[day] = aggregate
        }

        var metricsByDay: [Date: UsageHeatmapMetrics] = [:]
        for (day, aggregate) in aggregates {
            metricsByDay[day] = UsageHeatmapMetrics(
                requests: aggregate.requests,
                inputTokens: aggregate.inputKnown ? aggregate.input : nil,
                outputTokens: aggregate.outputKnown ? aggregate.output : nil,
                cachedInputTokens: aggregate.cachedKnown ? aggregate.cached : nil
            )
        }
        return make(metricsByDay: metricsByDay, now: now, calendar: calendar)
    }

    private static func make(
        metricsByDay: [Date: UsageHeatmapMetrics],
        now: Date,
        calendar: Calendar
    ) -> UsageHeatmapGrid {
        let start = UsageHeatmapWindow.startDate(now: now, calendar: calendar)
        let end = calendar.startOfDay(for: now)

        let firstWeekday = calendar.firstWeekday
        let startWeekday = calendar.component(.weekday, from: start)
        let leadingBlanks = (startWeekday - firstWeekday + 7) % 7
        let slotCount = leadingBlanks + UsageHeatmapWindow.dayCount
        let columnCount = (slotCount + 6) / 7

        var columns: [[UsageHeatmapDay]] = []
        columns.reserveCapacity(columnCount)
        var windowCounts: [Int] = []
        windowCounts.reserveCapacity(UsageHeatmapWindow.dayCount)

        for column in 0..<columnCount {
            var days: [UsageHeatmapDay] = []
            days.reserveCapacity(7)
            for row in 0..<7 {
                let slot = column * 7 + row
                let dayIndex = slot - leadingBlanks
                if dayIndex >= 0, dayIndex < UsageHeatmapWindow.dayCount {
                    let date = calendar.date(byAdding: .day, value: dayIndex, to: start) ?? start
                    let metrics = metricsByDay[date]
                    let count = metrics?.requests ?? 0
                    windowCounts.append(count)
                    days.append(
                        UsageHeatmapDay(
                            id: slot,
                            date: date,
                            content: count > 0 ? .requests(count) : .noRecords,
                            metrics: count > 0 ? metrics : nil
                        )
                    )
                } else {
                    days.append(
                        UsageHeatmapDay(
                            id: slot,
                            date: nil,
                            content: .empty,
                            metrics: nil
                        )
                    )
                }
            }
            columns.append(days)
        }

        let symbols: [String]
        if calendar.veryShortWeekdaySymbols.count == 7 {
            symbols = calendar.veryShortWeekdaySymbols
        } else if calendar.shortWeekdaySymbols.count == 7 {
            symbols = calendar.shortWeekdaySymbols
        } else {
            symbols = ["日", "一", "二", "三", "四", "五", "六"]
        }
        var rowSymbols: [String] = []
        rowSymbols.reserveCapacity(7)
        for row in 0..<7 {
            let weekday = ((firstWeekday - 1 + row) % 7) + 1
            rowSymbols.append(symbols[weekday - 1])
        }

        let maximum = windowCounts.max() ?? 0
        let total = windowCounts.reduce(0) { saturatingAdd($0, $1) }

        return UsageHeatmapGrid(
            columns: columns,
            rowSymbols: rowSymbols,
            rangeStart: start,
            rangeEnd: end,
            maximumRequests: maximum,
            totalRequests: total
        )
    }

    private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(max(0, rhs))
        return overflow ? Int.max : sum
    }

    private static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(max(0, rhs))
        return overflow ? Int64.max : sum
    }

    private static func ceilingQuarter(_ value: Int64, of divisor: Int64) -> Int64 {
        guard value > 0, divisor > 0 else { return 0 }
        let quotient = value / divisor
        return value % divisor == 0 ? quotient : saturatingAdd(quotient, 1)
    }
}

// MARK: - Labels

enum UsageHeatmapLabels {
    private static let locale = Locale(identifier: "zh_CN")

    static func dayText(_ date: Date, calendar: Calendar) -> String {
        let style = Date.FormatStyle(
            locale: locale,
            calendar: calendar,
            timeZone: calendar.timeZone
        )
        .month(.abbreviated)
        .day()
        return date.formatted(style)
    }

    static func weekdayText(_ date: Date, calendar: Calendar) -> String {
        let symbols = calendar.shortWeekdaySymbols
        guard symbols.count == 7 else { return "" }
        let weekday = calendar.component(.weekday, from: date)
        guard symbols.indices.contains(weekday - 1) else { return "" }
        return symbols[weekday - 1]
    }

    static func tooltip(for day: UsageHeatmapDay, calendar: Calendar) -> String {
        tooltip(for: day, metric: .requests, calendar: calendar)
    }

    static func tooltip(
        for day: UsageHeatmapDay,
        metric: UsageHeatmapMetric,
        calendar: Calendar
    ) -> String {
        guard let date = day.date else { return "" }
        let dayText = dayText(date, calendar: calendar)
        let weekday = weekdayText(date, calendar: calendar)
        let prefix = weekday.isEmpty ? dayText : "\(dayText) \(weekday)"
        switch day.content {
        case .empty:
            return ""
        case .noRecords:
            return "\(prefix) · 无记录"
        case let .requests(count):
            guard metric != .requests else {
                return "\(prefix) · \(count) 次请求"
            }
            guard let value = day.metrics?.value(for: metric) else {
                return "\(prefix) · \(metric.fullTitle)无明细 · \(count) 次请求"
            }
            return "\(prefix) · \(metric.fullTitle) \(Display.count(value)) \(metric.unit) · \(count) 次请求"
        }
    }

    static func rangeText(_ grid: UsageHeatmapGrid, calendar: Calendar) -> String {
        "\(dayText(grid.rangeStart, calendar: calendar)) – \(dayText(grid.rangeEnd, calendar: calendar))"
    }

    static func dayHeading(_ date: Date, calendar: Calendar) -> String {
        let dayText = dayText(date, calendar: calendar)
        let weekday = weekdayText(date, calendar: calendar)
        return weekday.isEmpty ? dayText : "\(dayText) \(weekday)"
    }
}
