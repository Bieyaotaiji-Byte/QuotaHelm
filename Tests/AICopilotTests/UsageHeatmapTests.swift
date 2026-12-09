import Foundation
import UsageCore
@testable import AICopilot

/// Deterministic checks for the interactive usage heatmap. They never render
/// SwiftUI and never touch a real usage source: every store is a local stub and
/// every configured path is a throw-away `/private/tmp` directory.
enum UsageHeatmapScenarioFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case let .failed(message):
            return message
        }
    }
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw UsageHeatmapScenarioFailure.failed(message) }
}

private func checkEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String) throws {
    if lhs != rhs {
        throw UsageHeatmapScenarioFailure.failed("\(message) (expected \(rhs), got \(lhs))")
    }
}

@MainActor
enum UsageHeatmapScenarios {
    struct Scenario {
        let name: String
        let run: @MainActor () async throws -> Void
    }

    static var all: [Scenario] {
        [
            Scenario(
                name: "overview detail uses allowed sources and never reimports",
                run: overviewDetailSources
            ),
            Scenario(
                name: "rapid day switching drops the stale async detail",
                run: rapidDaySwitch
            ),
            Scenario(
                name: "switching scopes drops the stale async totals",
                run: staleTotalsAcrossScopes
            ),
            Scenario(
                name: "switching scopes drops the stale async detail",
                run: staleDetailAcrossScopes
            ),
            Scenario(
                name: "request-only store keeps token counters unknown",
                run: legacyStoreKeepsTokensUnknown
            ),
            Scenario(
                name: "selection clamps to the 30-day window",
                run: selectionClampsToWindow
            ),
            Scenario(
                name: "day intervals follow DST instead of 86400 seconds",
                run: dstDayIntervals
            ),
            Scenario(
                name: "grid sums overview sources and marks unknown cache",
                run: gridAggregatesOverview
            )
        ]
    }

    static func runAll() async throws {
        for scenario in all {
            do {
                try await scenario.run()
            } catch {
                throw UsageHeatmapScenarioFailure.failed("\(scenario.name): \(error)")
            }
        }
    }

    // MARK: - Overview detail

    static func overviewDetailSources() async throws {
        let directories = try makeDirectories()
        defer { removeDirectories(directories) }
        let calendar = utcCalendar()
        let today = calendar.startOfDay(for: Date())

        let store = HeatmapStubStore(
            summaries: [
                summary(.codex, requests: 2),
                summary(.openCode, requests: 1)
            ],
            dailyProvider: { sources, _, _, _ in
                var totals: [UsageDailyTotals] = []
                if sources.contains(.codex) {
                    totals.append(
                        UsageDailyTotals(
                            source: .codex,
                            day: today,
                            requests: 2,
                            inputTokens: 20,
                            outputTokens: 2,
                            cachedInputTokens: 2
                        )
                    )
                }
                if sources.contains(.openCode) {
                    totals.append(
                        UsageDailyTotals(
                            source: .openCode,
                            day: today,
                            requests: 1,
                            inputTokens: 5,
                            outputTokens: 1,
                            cachedInputTokens: nil
                        )
                    )
                }
                return totals
            },
            detailProvider: { sources, _, _ in
                var rows: [UsageDailyModelUsage] = []
                if sources.contains(.codex) {
                    rows.append(
                        UsageDailyModelUsage(
                            source: .codex,
                            provider: "openai",
                            model: "codex-model",
                            requests: 2,
                            inputTokens: 20,
                            outputTokens: 2,
                            cachedInputTokens: 2
                        )
                    )
                }
                if sources.contains(.openCode) {
                    rows.append(
                        UsageDailyModelUsage(
                            source: .openCode,
                            provider: "opencode-go",
                            model: "opencode-model",
                            requests: 1,
                            inputTokens: 5,
                            outputTokens: 1,
                            cachedInputTokens: nil
                        )
                    )
                }
                // Deliberately misbehaving row: CC Switch is not an allowed
                // overview source and must be filtered out by the engine.
                rows.append(
                    UsageDailyModelUsage(
                        source: .ccSwitch,
                        provider: "legacy",
                        model: "legacy-model",
                        requests: 99,
                        inputTokens: 990,
                        outputTokens: 99,
                        cachedInputTokens: nil
                    )
                )
                return rows
            }
        )

        let engine = UsageEngine(storeFactory: { store }, calendar: calendar)
        defer { engine.stop() }
        engine.update(
            settings: settings(
                codex: directories.codex,
                openCode: directories.openCode,
                ccSwitch: directories.ccSwitch
            )
        )
        engine.setHeatmapScope(.overview)
        engine.scan(manual: true)

        try await waitUntil("overview daily totals") {
            engine.phase == .ready && engine.dailyPhase == .ready
                && engine.dailyTotals.count == 2
        }
        try checkEqual(
            Set(engine.configuredSources),
            [.codex, .openCode],
            "CC Switch is never configured as a dashboard source"
        )
        try checkEqual(engine.dailyScope, .overview, "totals are tagged with their scope")
        let dailyQuery = try checkNotNil(store.dailyQueries().last, "daily query")
        try checkEqual(Set(dailyQuery.sources), [.codex, .openCode], "overview sources")
        try check(!dailyQuery.sources.contains(.ccSwitch), "no CC Switch in the query")

        let refreshesBefore = store.refreshCount()
        engine.selectHeatmapDay(today)
        try await waitUntil("selected day detail") {
            engine.dayDetailPhase == .ready && engine.dayDetail.count >= 2
        }

        let sources = Set(engine.dayDetail.map(\.source))
        try checkEqual(sources, [.codex, .openCode], "detail has both allowed sources")
        try check(!sources.contains(.ccSwitch), "detail never mixes CC Switch")
        try checkEqual(store.refreshCount(), refreshesBefore, "selection never re-imports")

        let detailQuery = try checkNotNil(store.detailQueries().last, "detail query")
        try checkEqual(Set(detailQuery.sources), [.codex, .openCode], "detail query sources")
        try checkEqual(detailQuery.start, today, "detail starts at local midnight")
        let expectedEnd = try checkNotNil(
            calendar.date(byAdding: .day, value: 1, to: today),
            "next local day"
        )
        try checkEqual(detailQuery.end, expectedEnd, "detail end is the next local midnight")
        try check(detailQuery.end > detailQuery.start, "half-open interval is non-empty")
        let windowStart = UsageHeatmapWindow.startDate(
            now: Date(),
            calendar: calendar
        )
        try checkEqual(
            detailQuery.historyStart,
            windowStart,
            "detail dedup uses the same window start as the heatmap"
        )
    }

    // MARK: - Async staleness

    static func rapidDaySwitch() async throws {
        let directories = try makeDirectories()
        defer { removeDirectories(directories) }
        let calendar = utcCalendar()
        let today = calendar.startOfDay(for: Date())
        let yesterday = try checkNotNil(
            calendar.date(byAdding: .day, value: -1, to: today),
            "yesterday"
        )

        let store = HeatmapStubStore(
            summaries: [summary(.codex, requests: 3)],
            dailyProvider: { _, _, _, _ in
                [
                    UsageDailyTotals(
                        source: .codex,
                        day: today,
                        requests: 3,
                        inputTokens: 30,
                        outputTokens: 3,
                        cachedInputTokens: 3
                    )
                ]
            },
            detailProvider: { _, start, _ in
                if start == yesterday {
                    // Long enough that the user can pick another day first.
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    return [
                        UsageDailyModelUsage(
                            source: .codex,
                            provider: "openai",
                            model: "slow-yesterday",
                            requests: 1,
                            inputTokens: 10,
                            outputTokens: 1,
                            cachedInputTokens: 1
                        )
                    ]
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
                return [
                    UsageDailyModelUsage(
                        source: .codex,
                        provider: "openai",
                        model: "fast-today",
                        requests: 2,
                        inputTokens: 20,
                        outputTokens: 2,
                        cachedInputTokens: 2
                    )
                ]
            }
        )

        let engine = UsageEngine(storeFactory: { store }, calendar: calendar)
        defer { engine.stop() }
        engine.update(settings: settings(codex: directories.codex))
        engine.scan(manual: true)
        try await waitUntil("daily total before day switching") {
            engine.dailyPhase == .ready && engine.dailyTotals.count == 1
        }

        engine.selectHeatmapDay(yesterday)
        engine.selectHeatmapDay(today)

        try await waitUntil("fast day detail") {
            engine.dayDetailPhase == .ready
                && engine.dayDetail.first?.model == "fast-today"
        }
        try checkEqual(engine.selectedHeatmapDay, today, "selection followed the last click")

        // If the cancelled slow query still delivered, this is where it would
        // overwrite the newer rows.
        try await Task.sleep(nanoseconds: 220_000_000)
        try checkEqual(engine.dayDetail.count, 1, "one detail row")
        try checkEqual(engine.dayDetail.first?.model, "fast-today", "stale result rejected")
        try checkEqual(engine.dayDetailPhase, .ready, "detail stays ready")
    }

    static func staleTotalsAcrossScopes() async throws {
        let directories = try makeDirectories()
        defer { removeDirectories(directories) }
        let calendar = utcCalendar()
        let today = calendar.startOfDay(for: Date())

        let store = HeatmapStubStore(
            summaries: [summary(.codex, requests: 3), summary(.openCode, requests: 1)],
            dailyProvider: { sources, _, _, _ in
                if sources.count > 1 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    return [
                        UsageDailyTotals(
                            source: .codex,
                            day: today,
                            requests: 99,
                            inputTokens: 990,
                            outputTokens: 99,
                            cachedInputTokens: nil
                        )
                    ]
                }
                return [
                    UsageDailyTotals(
                        source: .codex,
                        day: today,
                        requests: 3,
                        inputTokens: 30,
                        outputTokens: 3,
                        cachedInputTokens: 3
                    )
                ]
            },
            detailProvider: { _, _, _ in [] }
        )

        let engine = UsageEngine(storeFactory: { store }, calendar: calendar)
        defer { engine.stop() }
        engine.update(
            settings: settings(codex: directories.codex, openCode: directories.openCode)
        )
        engine.scan(manual: true)
        try await waitUntil("source totals first") {
            engine.dailyPhase == .ready && engine.dailyTotals.first?.requests == 3
        }

        engine.setHeatmapScope(.overview)
        engine.setHeatmapScope(.source(.codex))

        try await waitUntil("fast source totals") {
            engine.dailyPhase == .ready && engine.dailyTotals.first?.requests == 3
                && engine.dailyTotals.count == 1
        }
        try await Task.sleep(nanoseconds: 220_000_000)
        try checkEqual(
            engine.dailyTotals.first?.requests,
            3,
            "the slow overview result must not replace source rows"
        )
        try checkEqual(engine.dailyTotals.count, 1, "only codex rows remain")
        try checkEqual(engine.heatmapScope, .source(.codex), "scope stays on the last choice")
        try checkEqual(engine.dailyScope, .source(.codex), "totals are tagged with the source")
    }

    static func staleDetailAcrossScopes() async throws {
        let directories = try makeDirectories()
        defer { removeDirectories(directories) }
        let calendar = utcCalendar()
        let today = calendar.startOfDay(for: Date())

        let store = HeatmapStubStore(
            summaries: [summary(.codex, requests: 2), summary(.openCode, requests: 1)],
            dailyProvider: { sources, _, _, _ in
                var totals = [
                    UsageDailyTotals(
                        source: .codex,
                        day: today,
                        requests: 2,
                        inputTokens: 20,
                        outputTokens: 2,
                        cachedInputTokens: 2
                    )
                ]
                if sources.contains(.openCode) {
                    totals.append(
                        UsageDailyTotals(
                            source: .openCode,
                            day: today,
                            requests: 1,
                            inputTokens: 5,
                            outputTokens: 1,
                            cachedInputTokens: nil
                        )
                    )
                }
                return totals
            },
            detailProvider: { sources, _, _ in
                if sources.count > 1 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    return [
                        UsageDailyModelUsage(
                            source: .codex,
                            provider: "openai",
                            model: "slow-overview",
                            requests: 2,
                            inputTokens: 20,
                            outputTokens: 2,
                            cachedInputTokens: 2
                        )
                    ]
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
                return [
                    UsageDailyModelUsage(
                        source: .codex,
                        provider: "openai",
                        model: "fast-codex",
                        requests: 2,
                        inputTokens: 20,
                        outputTokens: 2,
                        cachedInputTokens: 2
                    )
                ]
            }
        )

        let engine = UsageEngine(storeFactory: { store }, calendar: calendar)
        defer { engine.stop() }
        engine.update(
            settings: settings(codex: directories.codex, openCode: directories.openCode)
        )
        engine.scan(manual: true)
        try await waitUntil("source totals before scope detail switch") {
            engine.dailyPhase == .ready && engine.dailyTotals.first?.requests == 2
        }

        engine.selectHeatmapDay(today)
        try await waitUntil("fast source detail") {
            engine.dayDetailPhase == .ready
                && engine.dayDetail.first?.model == "fast-codex"
        }

        engine.setHeatmapScope(.overview)
        try await waitUntil("slow overview detail started") {
            store.detailQueries().contains { $0.sources.count > 1 }
        }
        engine.setHeatmapScope(.source(.codex))

        try await waitUntil("source detail again") {
            engine.dayDetailPhase == .ready
                && engine.dayDetail.first?.model == "fast-codex"
        }
        try await Task.sleep(nanoseconds: 220_000_000)
        try checkEqual(
            engine.dayDetail.first?.model,
            "fast-codex",
            "slow overview detail must not overwrite source rows"
        )
        try checkEqual(engine.dayDetail.count, 1, "one detail row after the second switch")
    }

    // MARK: - Compatibility

    static func legacyStoreKeepsTokensUnknown() async throws {
        let directories = try makeDirectories()
        defer { removeDirectories(directories) }
        let calendar = utcCalendar()
        let today = calendar.startOfDay(for: Date())

        let store = LegacyHeatmapStore(day: today)
        let engine = UsageEngine(storeFactory: { store }, calendar: calendar)
        defer { engine.stop() }
        engine.update(settings: settings(codex: directories.codex))
        engine.scan(manual: true)

        try await waitUntil("legacy daily rows") {
            engine.dailyPhase == .ready && engine.dailyTotals.count == 1
        }
        let row = try checkNotNil(engine.dailyTotals.first, "legacy row")
        try checkEqual(row.requests, 2, "request count survives")
        try checkNil(row.inputTokens, "legacy input is unknown")
        try checkNil(row.outputTokens, "legacy output is unknown")
        try checkNil(row.cachedInputTokens, "legacy cache is unknown")

        let grid = UsageHeatmapGrid.make(
            totals: engine.dailyTotals,
            now: Date(),
            calendar: calendar
        )
        try check(!grid.hasTokenData, "token metrics unavailable")
        try check(!grid.hasCachedData, "cache metric unavailable")
        let day = try checkNotNil(grid.days.last, "today cell")
        try checkNil(grid.value(for: day, metric: .input), "input is not zero")
        try check(grid.hasUnknownValue(for: .input), "input is explicitly unknown")
        try checkNil(grid.total(for: .input), "no partial token total")

        let refreshesBefore = store.refreshCount()
        engine.selectHeatmapDay(today)
        try await waitUntil("legacy day detail state") {
            engine.dayDetailPhase == .unavailable
        }
        try checkEqual(store.refreshCount(), refreshesBefore, "selection never re-imports")
    }

    // MARK: - Window

    static func selectionClampsToWindow() throws {
        let directories = try makeDirectories()
        defer { removeDirectories(directories) }
        let calendar = utcCalendar()
        let now = Date()
        let engine = UsageEngine(
            storeFactory: { LegacyHeatmapStore(day: calendar.startOfDay(for: now)) },
            calendar: calendar
        )
        defer { engine.stop() }

        let old = try checkNotNil(
            calendar.date(byAdding: .day, value: -90, to: now),
            "old date"
        )
        engine.selectHeatmapDay(old)
        try checkEqual(
            engine.selectedHeatmapDay,
            UsageHeatmapWindow.startDate(now: Date(), calendar: calendar),
            "an old day clamps to the window start"
        )

        let future = try checkNotNil(
            calendar.date(byAdding: .day, value: 5, to: now),
            "future date"
        )
        engine.selectHeatmapDay(future)
        try checkEqual(
            engine.selectedHeatmapDay,
            calendar.startOfDay(for: Date()),
            "a future day clamps to today"
        )
    }

    static func dstDayIntervals() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!

        let springNoon = try localDate(2026, 3, 8, 12, 0, calendar: calendar)
        let spring = UsageHeatmapWindow.dayInterval(for: springNoon, calendar: calendar)
        try checkEqual(
            spring.end.timeIntervalSince(spring.start),
            23 * 3_600,
            "spring day is 23 hours"
        )
        try checkEqual(
            calendar.component(.hour, from: spring.start),
            0,
            "spring interval starts at local midnight"
        )

        let fallNoon = try localDate(2026, 11, 1, 12, 0, calendar: calendar)
        let fall = UsageHeatmapWindow.dayInterval(for: fallNoon, calendar: calendar)
        try checkEqual(
            fall.end.timeIntervalSince(fall.start),
            25 * 3_600,
            "fall day is 25 hours"
        )
        try checkEqual(
            calendar.component(.hour, from: fall.start),
            0,
            "fall interval starts at local midnight"
        )
    }

    // MARK: - Grid

    static func gridAggregatesOverview() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let today = calendar.startOfDay(for: Date())
        let totals = [
            UsageDailyTotals(
                source: .codex,
                day: today,
                requests: 2,
                inputTokens: 20,
                outputTokens: 2,
                cachedInputTokens: 2
            ),
            UsageDailyTotals(
                source: .openCode,
                day: today,
                requests: 1,
                inputTokens: 5,
                outputTokens: 1,
                cachedInputTokens: nil
            )
        ]

        let grid = UsageHeatmapGrid.make(totals: totals, now: Date(), calendar: calendar)
        let day = try checkNotNil(grid.days.last, "today cell")
        try checkEqual(day.metrics?.requests, 3, "requests sum across sources")
        try checkEqual(grid.total(for: .requests), 3, "grid request total")
        try checkEqual(grid.total(for: .input), 25, "input sum across sources")
        try checkEqual(grid.total(for: .output), 3, "output sum across sources")
        try checkNil(grid.total(for: .cached), "one unknown source makes cache unknown")
        try check(grid.hasUnknownValue(for: .cached), "cache day is explicitly unknown")
        try checkNil(day.metrics?.cachedInputTokens, "no mixed partial cache total")

        let known = UsageHeatmapGrid.make(
            totals: totals.map { total in
                UsageDailyTotals(
                    source: total.source,
                    day: total.day,
                    requests: total.requests,
                    inputTokens: total.inputTokens,
                    outputTokens: total.outputTokens,
                    cachedInputTokens: total.cachedInputTokens ?? 4
                )
            },
            now: Date(),
            calendar: calendar
        )
        try checkEqual(known.total(for: .cached), 6, "known caches sum")
        try check(!known.hasUnknownValue(for: .cached), "no unknown cache remains")
    }

    // MARK: - Helpers

    private struct Directories {
        let root: URL
        let codex: URL
        let openCode: URL
        let ccSwitch: URL
        let alternate: URL
    }

    private static func makeDirectories() throws -> Directories {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("quotahelm-heatmap-panel-\(UUID().uuidString)", isDirectory: true)
        let codex = root.appendingPathComponent("codex", isDirectory: true)
        let openCode = root.appendingPathComponent("opencode", isDirectory: true)
        let ccSwitch = root.appendingPathComponent("ccswitch", isDirectory: true)
        let alternate = root.appendingPathComponent("alternate", isDirectory: true)
        for directory in [root, codex, openCode, ccSwitch, alternate] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
        return Directories(
            root: root,
            codex: codex,
            openCode: openCode,
            ccSwitch: ccSwitch,
            alternate: alternate
        )
    }

    private static func removeDirectories(_ directories: Directories) {
        try? FileManager.default.removeItem(at: directories.root)
    }

    private static func settings(
        codex: URL,
        openCode: URL? = nil,
        ccSwitch: URL? = nil
    ) -> AppSettings {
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
        if let ccSwitch {
            settings.setUsageSetting(
                UsageSourceSetting(enabled: true, path: ccSwitch.path),
                for: .ccSwitch
            )
        }
        return settings
    }

    private static func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private static func localDate(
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
        return try checkNotNil(calendar.date(from: components), "bad local date")
    }

    private static func summary(_ source: UsageSource, requests: Int) -> UsageSummary {
        UsageSummary(
            source: source,
            provider: source.rawValue,
            model: "\(source.rawValue)-model",
            requests: requests,
            inputTokens: Int64(requests * 10),
            outputTokens: Int64(requests)
        )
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
        throw UsageHeatmapScenarioFailure.failed("timed out waiting for \(label)")
    }
}

// MARK: - Stores

private struct HeatmapDailyQuery {
    let sources: [UsageSource]
    let start: Date
    let end: Date
}

private struct HeatmapDetailQuery {
    let sources: [UsageSource]
    let start: Date
    let end: Date
    let historyStart: Date?
}

private final class HeatmapStubStore: UsageScanningStore, @unchecked Sendable {
    typealias DailyProvider =
        @Sendable ([UsageSource], Date, Date, Calendar) async -> [UsageDailyTotals]?
    typealias DetailProvider =
        @Sendable ([UsageSource], Date, Date) async -> [UsageDailyModelUsage]?

    private let lock = NSLock()
    private var refreshCountValue = 0
    private var dailyQueriesValue: [HeatmapDailyQuery] = []
    private var detailQueriesValue: [HeatmapDetailQuery] = []
    private let summariesValue: [UsageSummary]
    private let dailyProvider: DailyProvider
    private let detailProvider: DetailProvider

    init(
        summaries: [UsageSummary],
        dailyProvider: @escaping DailyProvider,
        detailProvider: @escaping DetailProvider
    ) {
        self.summariesValue = summaries
        self.dailyProvider = dailyProvider
        self.detailProvider = detailProvider
    }

    func refresh(locations: [UsageLocation]) async throws {
        lock.lock()
        refreshCountValue += 1
        lock.unlock()
    }

    func summaries(since: Date) async throws -> [UsageSummary] {
        summariesValue
    }

    func dailyTotals(
        sources: [UsageSource],
        start: Date,
        end: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyTotals]? {
        lock.lock()
        dailyQueriesValue.append(
            HeatmapDailyQuery(sources: sources, start: start, end: end)
        )
        lock.unlock()
        return await dailyProvider(sources, start, end, calendar)
    }

    func dailyModelUsage(
        sources: [UsageSource],
        start: Date,
        end: Date,
        historyStart: Date?
    ) async throws -> [UsageDailyModelUsage]? {
        lock.lock()
        detailQueriesValue.append(
            HeatmapDetailQuery(
                sources: sources,
                start: start,
                end: end,
                historyStart: historyStart
            )
        )
        lock.unlock()
        return await detailProvider(sources, start, end)
    }

    func refreshCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return refreshCountValue
    }

    func dailyQueries() -> [HeatmapDailyQuery] {
        lock.lock()
        defer { lock.unlock() }
        return dailyQueriesValue
    }

    func detailQueries() -> [HeatmapDetailQuery] {
        lock.lock()
        defer { lock.unlock() }
        return detailQueriesValue
    }
}

/// Implements only the legacy daily request-count method. The protocol default
/// must adapt it into request-only totals without inventing token zeros.
private final class LegacyHeatmapStore: UsageScanningStore, @unchecked Sendable {
    private let lock = NSLock()
    private var refreshCountValue = 0
    private let day: Date

    init(day: Date) {
        self.day = day
    }

    func refresh(locations: [UsageLocation]) async throws {
        lock.lock()
        refreshCountValue += 1
        lock.unlock()
    }

    func summaries(since: Date) async throws -> [UsageSummary] {
        [
            UsageSummary(
                source: .codex,
                provider: "openai",
                model: "legacy-model",
                requests: 2,
                inputTokens: 20,
                outputTokens: 2
            )
        ]
    }

    func dailyRequestCounts(
        source: UsageSource,
        since: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyRequestCount]? {
        [UsageDailyRequestCount(source: .codex, day: day, requests: 2)]
    }

    func refreshCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return refreshCountValue
    }
}

private func checkNotNil<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else {
        throw UsageHeatmapScenarioFailure.failed("\(message) (was nil)")
    }
    return value
}

private func checkNil<T>(_ value: T?, _ message: String) throws {
    if value != nil {
        throw UsageHeatmapScenarioFailure.failed(
            "\(message) (got \(String(describing: value)))"
        )
    }
}

#if canImport(XCTest)
import XCTest

@MainActor
final class UsageHeatmapTests: XCTestCase {
    func testUsageHeatmapScenarios() async throws {
        try await UsageHeatmapScenarios.runAll()
    }
}
#endif
