import Foundation
import UsageCore

// MARK: - Window
//
// The heatmap always covers the last 30 local calendar days, independent of the
// panel's 今日/7 天/30 天 summary range. Both the engine's query and the view's
// grid derive their start from here so the labels can never drift from the
// rows that were actually queried.

enum UsageHeatmapWindow {
    static let dayCount = 30

    static func startDate(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(dayCount - 1), to: startOfToday)
            ?? startOfToday
    }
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

    var requests: Int? {
        if case let .requests(value) = content {
            return value
        }
        return nil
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
            partial + ((day.requests ?? 0) > 0 ? 1 : 0)
        }
    }

    var hasAnyRecords: Bool { totalRequests > 0 }

    /// With only one or two requests on the busiest day, a four-step gradient
    /// would make a trivial sample look busy. Those days all render at the
    /// lightest step and the legend says so explicitly.
    var isLowSample: Bool { maximumRequests > 0 && maximumRequests <= 2 }

    func isToday(_ day: UsageHeatmapDay) -> Bool {
        guard let date = day.date else { return false }
        return date == rangeEnd
    }

    func intensity(for day: UsageHeatmapDay) -> UsageHeatmapIntensity {
        guard let requests = day.requests, requests > 0 else { return .none }
        return Self.intensity(
            count: requests,
            maximum: maximumRequests,
            isLowSample: isLowSample
        )
    }

    static func intensity(
        count: Int,
        maximum: Int,
        isLowSample: Bool
    ) -> UsageHeatmapIntensity {
        guard count > 0 else { return .none }
        guard !isLowSample else { return .low }
        guard maximum > 0 else { return .low }
        // The busiest day is always the peak, whatever the rounding below.
        if count >= maximum { return .peak }

        let first = max(2, Int((Double(maximum) * 0.25).rounded(.up)))
        let second = max(first + 1, Int((Double(maximum) * 0.5).rounded(.up)))
        let third = max(
            second + 1,
            min(maximum - 1, Int((Double(maximum) * 0.75).rounded(.up)))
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
        let start = UsageHeatmapWindow.startDate(now: now, calendar: calendar)
        let end = calendar.startOfDay(for: now)

        var byDay: [Date: Int] = [:]
        for entry in counts {
            let day = calendar.startOfDay(for: entry.day)
            byDay[day] = saturatingAdd(byDay[day] ?? 0, entry.requests)
        }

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
                    let count = byDay[date] ?? 0
                    windowCounts.append(count)
                    days.append(
                        UsageHeatmapDay(
                            id: slot,
                            date: date,
                            content: count > 0 ? .requests(count) : .noRecords
                        )
                    )
                } else {
                    days.append(UsageHeatmapDay(id: slot, date: nil, content: .empty))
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
            return "\(prefix) · \(count) 次请求"
        }
    }

    static func rangeText(_ grid: UsageHeatmapGrid, calendar: Calendar) -> String {
        "\(dayText(grid.rangeStart, calendar: calendar)) – \(dayText(grid.rangeEnd, calendar: calendar))"
    }
}
