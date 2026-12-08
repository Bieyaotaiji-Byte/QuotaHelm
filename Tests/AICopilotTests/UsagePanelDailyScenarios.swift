import Foundation
import UsageCore
@testable import AICopilot

/// Deterministic checks for the usage heatmap and its daily query wiring. They
/// do not render SwiftUI and never touch a real usage source: stores are local
/// stubs and every configured path is a throw-away `/private/tmp` directory.
enum UsagePanelScenarioFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case let .failed(message):
            return message
        }
    }
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw UsagePanelScenarioFailure.failed(message) }
}

private func checkEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String) throws {
    if lhs != rhs {
        throw UsagePanelScenarioFailure.failed("\(message) (expected \(rhs), got \(lhs))")
    }
}

@MainActor
enum UsagePanelDailyScenarios {
    struct Scenario {
        let name: String
        let run: @MainActor () async throws -> Void
    }

    static var all: [Scenario] {
        [
            Scenario(name: "heatmap lays out 30 local days by calendar week", run: gridLayout),
            Scenario(name: "low samples do not paint a busy gradient", run: lowSampleAndEmpty),
            Scenario(name: "legacy store without daily detail keeps summaries", run: legacyStoreKeepsSummaries),
            Scenario(name: "daily failure never clears the ordinary summary", run: dailyFailureIsIsolated),
            Scenario(name: "a manual scan re-reads daily rows for the same window", run: scanReloadsDaily),
            Scenario(name: "source switch and configuration change reset daily rows", run: sourceSwitchResetsDaily)
        ]
    }

    static func runAll() async throws {
        for scenario in all {
            do {
                try await scenario.run()
            } catch {
                throw UsagePanelScenarioFailure.failed("\(scenario.name): \(error)")
            }
        }
    }

    // MARK: - Grid

    static func gridLayout() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.firstWeekday = 2 // Monday-first, so row order is not accidental.

        let now = try makeDate(2026, 3, 10, 12, 0, calendar: calendar)
        let start = UsageHeatmapWindow.startDate(now: now, calendar: calendar)
        var counts: [UsageDailyRequestCount] = []
        for index in 0..<UsageHeatmapWindow.dayCount {
            guard let day = calendar.date(byAdding: .day, value: index, to: start) else {
                throw UsagePanelScenarioFailure.failed("could not build synthetic day \(index)")
            }
            counts.append(
                UsageDailyRequestCount(source: .codex, day: day, requests: index + 1)
            )
        }

        let grid = UsageHeatmapGrid.make(counts: counts, now: now, calendar: calendar)
        try checkEqual(grid.days.count, 30, "30 real days")
        try checkEqual(Set(grid.days.compactMap(\.date)).count, 30, "days are unique")
        try checkEqual(grid.rangeStart, start, "grid starts at the shared window start")
        try checkEqual(grid.rangeEnd, calendar.startOfDay(for: now), "grid ends today")
        try check(grid.columns.allSatisfy { $0.count == 7 }, "every week column has seven rows")
        try check(grid.columns.count == 5 || grid.columns.count == 6, "30 days span five or six weeks")

        let leading = (calendar.component(.weekday, from: start) - calendar.firstWeekday + 7) % 7
        try checkEqual(
            grid.columns[0][leading].date,
            start,
            "first real day sits under its weekday row"
        )
        try checkEqual(
            grid.rowSymbols[0],
            calendar.veryShortWeekdaySymbols[calendar.firstWeekday - 1],
            "row labels follow firstWeekday"
        )

        // A Sunday-start window with Monday-first rows needs six columns and
        // six leading blank cells; the first real day must sit in the last row.
        let sixNow = try makeDate(2026, 3, 9, 9, 0, calendar: calendar)
        let sixColumns = UsageHeatmapGrid.make(counts: [], now: sixNow, calendar: calendar)
        try checkEqual(sixColumns.columns.count, 6, "six week columns")
        try check(sixColumns.columns[0][0..<6].allSatisfy { $0.content == .empty }, "leading blanks")
        try checkEqual(sixColumns.columns[0][6].date, sixColumns.rangeStart, "first day in row six")
        for day in grid.days {
            guard let date = day.date else { continue }
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            try check(parts.hour == 0 && parts.minute == 0, "every cell is local midnight")
        }

        try checkEqual(grid.maximumRequests, 30, "peak is today")
        try checkEqual(grid.totalRequests, (1...30).reduce(0, +), "total is the window sum")
        try checkEqual(grid.intensity(for: grid.days.last!), .peak, "peak colour")
        try checkEqual(grid.intensity(for: grid.days.first!), .low, "smallest day is low")

        let tooltip = UsageHeatmapLabels.tooltip(for: grid.days.last!, calendar: calendar)
        try check(tooltip.contains("30"), "tooltip carries the count: \(tooltip)")
        try check(tooltip.contains("请求"), "tooltip names requests: \(tooltip)")
        let dayText = UsageHeatmapLabels.dayText(grid.days.last!.date!, calendar: calendar)
        try check(dayText.contains("月") && dayText.contains("日"), "Chinese day label: \(dayText)")
        let rangeText = UsageHeatmapLabels.rangeText(grid, calendar: calendar)
        try check(rangeText.contains("–"), "range uses an explicit separator: \(rangeText)")

        // Los Angeles fall-back day: local midnights stay at hour 0 even though
        // one of the 30 days is 25 hours long.
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let fallNow = try makeDate(2026, 11, 2, 9, 0, calendar: pacific)
        let fallGrid = UsageHeatmapGrid.make(counts: [], now: fallNow, calendar: pacific)
        try checkEqual(fallGrid.days.count, 30, "fall-back window still has 30 days")
        for day in fallGrid.days {
            let parts = pacific.dateComponents([.hour], from: day.date!)
            try checkEqual(parts.hour, 0, "fall-back day starts at local midnight")
        }
    }

    static func lowSampleAndEmpty() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = try makeDate(2026, 9, 10, 12, 0, calendar: calendar)
        let start = UsageHeatmapWindow.startDate(now: now, calendar: calendar)
        let one = calendar.date(byAdding: .day, value: 5, to: start)!
        let two = calendar.date(byAdding: .day, value: 6, to: start)!

        let low = UsageHeatmapGrid.make(
            counts: [
                UsageDailyRequestCount(source: .codex, day: one, requests: 1),
                UsageDailyRequestCount(source: .codex, day: two, requests: 2)
            ],
            now: now,
            calendar: calendar
        )
        try check(low.isLowSample, "one/two requests is a low sample")
        try checkEqual(low.intensity(for: low.days[5]), .low, "one request stays lightest")
        try checkEqual(low.intensity(for: low.days[6]), .low, "two requests stays lightest")
        try check(!low.days.contains { low.intensity(for: $0) == .peak }, "no peak colour")
        try checkEqual(low.intensity(for: low.days[0]), .none, "missing day has no fill")

        let normal = UsageHeatmapGrid.make(
            counts: [
                UsageDailyRequestCount(source: .codex, day: one, requests: 1),
                UsageDailyRequestCount(source: .codex, day: two, requests: 4)
            ],
            now: now,
            calendar: calendar
        )
        try check(!normal.isLowSample, "four requests is not a low sample")
        try checkEqual(normal.maximumRequests, 4, "peak")
        try checkEqual(normal.intensity(for: normal.days[5]), .low, "one of four")
        try checkEqual(normal.intensity(for: normal.days[6]), .peak, "four of four")

        let empty = UsageHeatmapGrid.make(counts: [], now: now, calendar: calendar)
        try check(!empty.hasAnyRecords, "empty window has no records")
        try checkEqual(empty.totalRequests, 0, "empty total")
        try check(empty.days.allSatisfy { $0.content == .noRecords }, "all days are no-records")
        let missing = UsageHeatmapLabels.tooltip(for: empty.days[0], calendar: calendar)
        try check(missing.contains("无记录"), "missing day is named: \(missing)")
    }

    // MARK: - Engine

    static func legacyStoreKeepsSummaries() async throws {
        let directories = try makeDirectories()
        defer { removeDirectories(directories) }
        let engine = UsageEngine(storeFactory: { RangeOnlyStore() })
        defer { engine.stop() }
        engine.update(settings: settings(codex: directories.codex))

        engine.scan(manual: true)
        try await waitUntil("legacy store daily detail") {
            engine.phase == .ready && engine.dailyPhase == .unavailable
        }

        try checkEqual(engine.summaries.count, 1, "ordinary summary survives")
        try checkEqual(engine.dailyPhase, .unavailable, "default protocol reports unavailable")
        try check(engine.dailyCounts.isEmpty, "no invented daily buckets")
        try checkEqual(engine.queryError, nil, "summary query has no error")
        try checkEqual(engine.scanError, nil, "scan has no error")
    }

    static func dailyFailureIsIsolated() async throws {
        let directories = try makeDirectories()
        defer { removeDirectories(directories) }
        let engine = UsageEngine(
            storeFactory: { FailingDailyStore() },
            calendar: utcCalendar()
        )
        defer { engine.stop() }
        engine.update(settings: settings(codex: directories.codex))

        engine.scan(manual: true)
        try await waitUntil("daily failure") {
            engine.phase == .ready && engine.dailyPhase == .failed
        }

        try checkEqual(engine.summaries.count, 1, "daily failure does not clear summaries")
        try checkEqual(engine.visibleSummaries.count, 1, "visible summary still present")
        try checkEqual(engine.queryError, nil, "summary error stays nil")
        try check(engine.dailyError != nil, "daily error is reported separately")
        try check(engine.dailyCounts.isEmpty, "failed daily query has no rows")
    }

    static func scanReloadsDaily() async throws {
        let directories = try makeDirectories()
        defer { removeDirectories(directories) }
        let store = RefreshingDailyStore()
        let engine = UsageEngine(
            storeFactory: { store },
            calendar: utcCalendar()
        )
        defer { engine.stop() }
        engine.update(settings: settings(codex: directories.codex))

        engine.scan(manual: true)
        try await waitUntil("first daily row set") {
            engine.phase == .ready
                && engine.dailyPhase == .ready
                && engine.dailyCounts.first?.requests == 3
        }

        engine.scan(manual: true)
        try await waitUntil("daily rows after a manual scan") {
            engine.phase == .ready
                && engine.dailyPhase == .ready
                && engine.dailyCounts.first?.requests == 4
        }
        try checkEqual(engine.summaries.count, 1, "summary still comes from the same store")
    }

    static func sourceSwitchResetsDaily() async throws {
        let directories = try makeDirectories()
        defer { removeDirectories(directories) }
        let engine = UsageEngine(
            storeFactory: { SwitchingDailyStore() },
            calendar: utcCalendar()
        )
        defer { engine.stop() }
        engine.update(settings: settings(codex: directories.codex, openCode: directories.openCode))

        engine.scan(manual: true)
        try await waitUntil("codex daily rows") {
            engine.phase == .ready
                && engine.dailyPhase == .ready
                && engine.dailyCounts.contains { $0.source == .codex }
        }
        try checkEqual(engine.dailyCounts.count, 2, "codex has two days")
        try check(engine.dailyCounts.allSatisfy { $0.source == .codex }, "no mixed sources")
        try checkEqual(
            engine.dailyCounts.reduce(0) { $0 + $1.requests },
            7,
            "a foreign-source row from the store is filtered out"
        )

        engine.selectSource(.openCode)
        try await waitUntil("OpenCode daily rows") {
            engine.dailyPhase == .ready
                && engine.dailyCounts.count == 1
                && engine.dailyCounts.first?.source == .openCode
        }
        try checkEqual(engine.dailyCounts.first?.requests, 9, "OpenCode count")

        var changed = settings(codex: directories.codex, openCode: directories.openCode)
        changed.setUsageSetting(
            UsageSourceSetting(enabled: true, path: directories.alternate.path),
            for: .codex
        )
        engine.update(settings: changed)

        try checkEqual(engine.dailyPhase, .idle, "configuration change clears daily state")
        try check(engine.dailyCounts.isEmpty, "configuration change clears daily rows")
        try check(engine.summaries.isEmpty, "configuration change clears summaries")
        try checkEqual(engine.phase, .idle, "configuration change cancels the scan state")
    }

    // MARK: - Helpers

    private static func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private struct Directories {
        let root: URL
        let codex: URL
        let openCode: URL
        let alternate: URL
    }

    private static func makeDirectories() throws -> Directories {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("quotahelm-panel-\(UUID().uuidString)", isDirectory: true)
        let codex = root.appendingPathComponent("codex", isDirectory: true)
        let openCode = root.appendingPathComponent("opencode", isDirectory: true)
        let alternate = root.appendingPathComponent("alternate", isDirectory: true)
        for directory in [root, codex, openCode, alternate] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return Directories(root: root, codex: codex, openCode: openCode, alternate: alternate)
    }

    private static func removeDirectories(_ directories: Directories) {
        try? FileManager.default.removeItem(at: directories.root)
    }

    private static func settings(codex: URL, openCode: URL? = nil) -> AppSettings {
        var settings = AppSettings()
        settings.setUsageSetting(
            UsageSourceSetting(enabled: true, path: codex.path),
            for: .codex
        )
        if let openCode {
            settings.setUsageSetting(
                UsageSourceSetting(enabled: true, path: openCode.path),
                for: .openCode
            )
        }
        return settings
    }

    private static func makeDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int,
        calendar: Calendar
    ) throws -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        guard let date = calendar.date(from: components) else {
            throw UsagePanelScenarioFailure.failed("could not build \(year)-\(month)-\(day)")
        }
        return date
    }

    private static func waitUntil(
        _ label: String,
        timeout: TimeInterval = 5,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        } while Date() < deadline
        throw UsagePanelScenarioFailure.failed("timed out waiting for \(label)")
    }
}

// MARK: - Stores

private final class RangeOnlyStore: UsageScanningStore, @unchecked Sendable {
    func refresh(locations: [UsageLocation]) async throws {}

    func summaries(since: Date) async throws -> [UsageSummary] {
        [
            UsageSummary(
                source: .codex,
                provider: "openai",
                model: "gpt-test",
                requests: 7,
                inputTokens: 70,
                outputTokens: 7
            )
        ]
    }
    // `dailyRequestCounts` intentionally omitted: the protocol default is the
    // compatibility contract this scenario pins.
}

private final class FailingDailyStore: UsageScanningStore, @unchecked Sendable {
    func refresh(locations: [UsageLocation]) async throws {}

    func summaries(since: Date) async throws -> [UsageSummary] {
        [
            UsageSummary(
                source: .codex,
                provider: "openai",
                model: "gpt-test",
                requests: 4,
                inputTokens: 40,
                outputTokens: 4
            )
        ]
    }

    func dailyRequestCounts(
        source: UsageSource,
        since: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyRequestCount]? {
        throw UsageCoreError.cacheDirectoryUnavailable
    }
}

private actor RefreshCounter {
    private var value = 0

    func increment() {
        value += 1
    }

    func current() -> Int {
        value
    }
}

private final class RefreshingDailyStore: UsageScanningStore, @unchecked Sendable {
    private let counter = RefreshCounter()

    func refresh(locations: [UsageLocation]) async throws {
        await counter.increment()
    }

    func summaries(since: Date) async throws -> [UsageSummary] {
        [
            UsageSummary(
                source: .codex,
                provider: "openai",
                model: "gpt-test",
                requests: 1,
                inputTokens: 10,
                outputTokens: 1
            )
        ]
    }

    func dailyRequestCounts(
        source: UsageSource,
        since: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyRequestCount]? {
        let count = await counter.current()
        let day = calendar.startOfDay(for: Date())
        return [UsageDailyRequestCount(source: .codex, day: day, requests: 2 + count)]
    }
}

private final class SwitchingDailyStore: UsageScanningStore, @unchecked Sendable {
    func refresh(locations: [UsageLocation]) async throws {}

    func summaries(since: Date) async throws -> [UsageSummary] {
        [
            UsageSummary(
                source: .codex,
                provider: "openai",
                model: "gpt-test",
                requests: 7,
                inputTokens: 70,
                outputTokens: 7
            ),
            UsageSummary(
                source: .openCode,
                provider: "opencode-go",
                model: "opencode-test",
                requests: 9,
                inputTokens: 90,
                outputTokens: 9
            )
        ]
    }

    func dailyRequestCounts(
        source: UsageSource,
        since: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyRequestCount]? {
        let today = calendar.startOfDay(for: Date())
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        switch source {
        case .codex:
            return [
                UsageDailyRequestCount(source: .codex, day: yesterday, requests: 2),
                UsageDailyRequestCount(source: .codex, day: today, requests: 5),
                // Deliberately misbehaving row: the engine must filter it out
                // rather than let another source's count into this heatmap.
                UsageDailyRequestCount(source: .openCode, day: today, requests: 100)
            ]
        case .openCode:
            return [UsageDailyRequestCount(source: .openCode, day: today, requests: 9)]
        case .ccSwitch, .antigravity, .dsh, .dshNext:
            return []
        }
    }
}
