import Foundation
@testable import UsageCore

/// Deterministic daily-aggregation checks that do not need XCTest. The XCTest
/// wrapper and the isolated `swiftc` harness both call these functions. Every
/// row is synthetic, created inside `/private/tmp`; no real usage source is
/// opened.
enum UsageDailyScenarioFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case let .failed(message):
            return message
        }
    }
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw UsageDailyScenarioFailure.failed(message) }
}

private func checkEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String) throws {
    if lhs != rhs {
        throw UsageDailyScenarioFailure.failed("\(message) (expected \(rhs), got \(lhs))")
    }
}

enum UsageDailyScenarios {
    struct Scenario {
        let name: String
        let run: () throws -> Void
    }

    static var all: [Scenario] {
        [
            Scenario(
                name: "local days survive both DST transitions",
                run: localDaysAcrossDST
            ),
            Scenario(
                name: "daily counts use the same active-root and record dedup as summaries",
                run: dedupMatchesSummaries
            ),
            Scenario(
                name: "daily counts never mix sources",
                run: sourcesStaySeparate
            ),
            Scenario(
                name: "DSH and DSH Next session copies share one request identity",
                run: dshFamilyDeduplicates
            ),
            Scenario(
                name: "model drill-down uses the same winner as the heatmap across day boundaries",
                run: dayDrillMatchesHeatmapWinner
            ),
            Scenario(
                name: "inactive roots and out-of-window rows are excluded",
                run: inactiveRootsAndWindow
            )
        ]
    }

    static func runAll() throws {
        for scenario in all {
            do {
                try scenario.run()
            } catch {
                throw UsageDailyScenarioFailure.failed("\(scenario.name): \(error)")
            }
        }
    }

    // MARK: Scenarios

    static func localDaysAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        calendar.locale = Locale(identifier: "en_US_POSIX")

        try withCache { cache, root in
            try cache.setActiveRoots([RootDescriptor(key: root, source: .codex)])
            try cache.activateChild(rootKey: root, source: .codex, childKey: "spring")

            // 2026-03-08 is the spring-forward day in Los Angeles: local
            // midnight is UTC-8, local evening is UTC-7.
            let springRecords = [
                record(id: "spring-1", timestamp: date("2026-03-08T08:30:00Z")),
                record(id: "spring-2", timestamp: date("2026-03-08T11:30:00Z")),
                record(id: "spring-3", timestamp: date("2026-03-09T06:30:00Z")),
                record(id: "spring-4", timestamp: date("2026-03-09T07:10:00Z"))
            ]
            try commit(springRecords, to: cache, root: root, child: "spring")

            let spring = try cache.dailyRequestCounts(
                source: .codex,
                since: date("2026-03-01T00:00:00Z"),
                calendar: calendar
            )
            try checkEqual(spring.count, 2, "spring-forward should produce two local days")
            try checkEqual(spring[0].requests, 3, "March 8 local count")
            try checkEqual(
                spring[0].day.timeIntervalSince1970,
                date("2026-03-08T08:00:00Z").timeIntervalSince1970,
                "March 8 local midnight is UTC-8"
            )
            try checkEqual(spring[1].requests, 1, "March 9 local count")
            try checkEqual(
                spring[1].day.timeIntervalSince1970,
                date("2026-03-09T07:00:00Z").timeIntervalSince1970,
                "March 9 local midnight is UTC-7 (23-hour day)"
            )

            // 2026-11-01 is the fall-back day: 01:30 occurs twice locally.
            try cache.activateChild(rootKey: root, source: .codex, childKey: "fall")
            let fallRecords = [
                record(id: "fall-1", timestamp: date("2026-11-01T08:30:00Z")),
                record(id: "fall-2", timestamp: date("2026-11-01T09:30:00Z")),
                record(id: "fall-3", timestamp: date("2026-11-02T07:30:00Z")),
                record(id: "fall-4", timestamp: date("2026-11-02T08:30:00Z"))
            ]
            try commit(fallRecords, to: cache, root: root, child: "fall")

            let fall = try cache.dailyRequestCounts(
                source: .codex,
                since: date("2026-10-25T00:00:00Z"),
                calendar: calendar
            )
            try checkEqual(fall.count, 2, "fall-back should produce two local days")
            try checkEqual(fall[0].requests, 3, "repeated 01:30 both land on November 1")
            try checkEqual(
                fall[0].day.timeIntervalSince1970,
                date("2026-11-01T07:00:00Z").timeIntervalSince1970,
                "November 1 local midnight is UTC-7"
            )
            try checkEqual(fall[1].requests, 1, "November 2 local count")
        }
    }

    static func dedupMatchesSummaries() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!

        try withCache { cache, root in
            try cache.setActiveRoots([
                RootDescriptor(key: root, source: .codex),
                RootDescriptor(key: "\(root)-copy", source: .codex)
            ])
            try cache.activateChild(rootKey: root, source: .codex, childKey: "a")
            try cache.activateChild(rootKey: "\(root)-copy", source: .codex, childKey: "b")

            let timestamp = date("2026-05-04T10:00:00Z")
            let sparse = record(
                id: "shared",
                timestamp: timestamp,
                provider: "unknown",
                cached: nil,
                reasoning: nil
            )
            let complete = record(
                id: "shared",
                timestamp: timestamp,
                provider: "openai",
                cached: 3,
                reasoning: 2
            )
            try commit([sparse], to: cache, root: root, child: "a")
            try commit([complete], to: cache, root: "\(root)-copy", child: "b")

            let daily = try cache.dailyRequestCounts(
                source: .codex,
                since: date("2026-05-01T00:00:00Z"),
                calendar: calendar
            )
            try checkEqual(daily.count, 1, "one day")
            try checkEqual(daily[0].requests, 1, "same stable_id under two roots counts once")

            let summaries = try cache.summaries(since: date("2026-05-01T00:00:00Z"))
            try checkEqual(summaries.reduce(0) { $0 + $1.requests }, 1, "summaries dedup")
            try checkEqual(summaries.first?.provider, "openai", "the complete row wins")
            try checkEqual(
                daily.reduce(0) { $0 + $1.requests },
                summaries.reduce(0) { $0 + $1.requests },
                "daily and summary totals agree"
            )
        }
    }

    static func sourcesStaySeparate() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!

        try withCache { cache, root in
            let codexRoot = "\(root)-codex"
            let openCodeRoot = "\(root)-opencode"
            try cache.setActiveRoots([
                RootDescriptor(key: codexRoot, source: .codex),
                RootDescriptor(key: openCodeRoot, source: .openCode)
            ])
            try cache.activateChild(rootKey: codexRoot, source: .codex, childKey: "codex-child")
            try cache.activateChild(rootKey: openCodeRoot, source: .openCode, childKey: "opencode-child")

            let day = date("2026-06-15T03:00:00Z")
            try commit(
                (0..<2).map { record(source: .codex, id: "codex-\($0)", timestamp: day) },
                to: cache,
                root: codexRoot,
                child: "codex-child"
            )
            try commit(
                (0..<5).map { record(source: .openCode, id: "opencode-\($0)", timestamp: day) },
                to: cache,
                root: openCodeRoot,
                child: "opencode-child"
            )

            let codex = try cache.dailyRequestCounts(
                source: .codex,
                since: date("2026-06-01T00:00:00Z"),
                calendar: calendar
            )
            let openCode = try cache.dailyRequestCounts(
                source: .openCode,
                since: date("2026-06-01T00:00:00Z"),
                calendar: calendar
            )
            try checkEqual(codex.reduce(0) { $0 + $1.requests }, 2, "codex only")
            try checkEqual(openCode.reduce(0) { $0 + $1.requests }, 5, "OpenCode only")
            try check(codex.allSatisfy { $0.source == .codex }, "codex rows keep their source")
            try check(openCode.allSatisfy { $0.source == .openCode }, "OpenCode rows keep their source")

            let summaries = try cache.summaries(since: date("2026-06-01T00:00:00Z"))
            let summaryCodex = summaries.filter { $0.source == .codex }.reduce(0) { $0 + $1.requests }
            let summaryOpenCode = summaries.filter { $0.source == .openCode }.reduce(0) { $0 + $1.requests }
            try checkEqual(summaryCodex, 2, "summary codex count")
            try checkEqual(summaryOpenCode, 5, "summary OpenCode count")
        }
    }

    static func dshFamilyDeduplicates() throws {
        let timestamp = date("2026-06-15T03:00:00Z")
        let since = date("2026-06-01T00:00:00Z")
        try withCache { cache, root in
            let roots = [UsageSource.dsh, .dshNext, .codex].map { source in
                RootDescriptor(key: "\(root)-\(source.rawValue)", source: source)
            }
            try cache.setActiveRoots(roots)
            for descriptor in roots {
                let source = descriptor.source
                try cache.activateChild(rootKey: descriptor.key, source: source, childKey: source.rawValue)
                var records = [record(source: source, id: "shared", timestamp: timestamp)]
                if source == .dshNext {
                    records.append(record(source: source, id: "next-only", timestamp: timestamp))
                }
                try commit(records, to: cache, root: descriptor.key, child: source.rawValue)
            }
            let summaries = try cache.summaries(since: since)
            try checkEqual(summaries.reduce(0) { $0 + $1.requests }, 3, "one shared DSH, one Next-only, one Codex")
            try checkEqual(summaries.reduce(0) { $0 + $1.inputTokens }, 30, "duplicate tokens excluded")
            var combined = 0
            for source in [UsageSource.dsh, .dshNext] {
                combined += try cache.dailyRequestCounts(source: source, since: since, calendar: .current)
                    .reduce(0) { $0 + $1.requests }
            }
            try checkEqual(combined, 2, "daily counts agree across DSH clients")
        }
    }

    static func dayDrillMatchesHeatmapWinner() throws {
        let firstDay = date("2026-06-15T00:00:00Z")
        let secondDay = date("2026-06-16T00:00:00Z")
        let end = date("2026-06-17T00:00:00Z")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        try withCache { cache, root in
            try cache.setActiveRoots([RootDescriptor(key: root, source: .codex)])
            try cache.activateChild(rootKey: root, source: .codex, childKey: "original")
            try cache.activateChild(rootKey: root, source: .codex, childKey: "mirror")
            try commit([record(id: "shared", timestamp: firstDay)], to: cache, root: root, child: "original")
            try commit(
                [record(id: "shared", timestamp: secondDay, provider: "unknown", cached: nil, reasoning: nil)],
                to: cache, root: root, child: "mirror"
            )
            let days = try cache.dailyTotals(sources: [.codex], start: firstDay, end: end, calendar: calendar)
            try checkEqual(days.map(\.day), [firstDay], "the more complete record belongs to the first day")
            let models = try cache.dailyModelUsage(
                sources: [.codex], start: secondDay, end: end, historyStart: firstDay
            )
            try check(models.isEmpty, "the second day's drill-down does not count the mirror")
        }
    }

    static func inactiveRootsAndWindow() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!

        try withCache { cache, root in
            let activeRoot = "\(root)-active"
            let staleRoot = "\(root)-stale"
            try cache.activateChild(rootKey: staleRoot, source: .codex, childKey: "stale-child")
            try commit(
                [
                    record(id: "stale", timestamp: date("2026-07-01T12:00:00Z")),
                    record(id: "outside", timestamp: date("2026-04-01T12:00:00Z"))
                ],
                to: cache,
                root: staleRoot,
                child: "stale-child"
            )

            try cache.setActiveRoots([RootDescriptor(key: activeRoot, source: .codex)])
            try cache.activateChild(rootKey: activeRoot, source: .codex, childKey: "active-child")
            try commit(
                [
                    record(id: "live", timestamp: date("2026-07-02T12:00:00Z")),
                    record(id: "active-old", timestamp: date("2026-05-01T12:00:00Z"))
                ],
                to: cache,
                root: activeRoot,
                child: "active-child"
            )

            let daily = try cache.dailyRequestCounts(
                source: .codex,
                since: date("2026-06-10T00:00:00Z"),
                calendar: calendar
            )
            try checkEqual(daily.reduce(0) { $0 + $1.requests }, 1, "only the active root's July row")
            try checkEqual(daily.first?.requests, 1, "one live row")
            try check(
                daily.allSatisfy { $0.day >= date("2026-07-02T00:00:00Z") },
                "rows before the window are not returned"
            )

            // Deactivating a root removes its rows from both views.
            try cache.setActiveRoots([])
            let empty = try cache.dailyRequestCounts(
                source: .codex,
                since: date("2026-06-10T00:00:00Z"),
                calendar: calendar
            )
            try checkEqual(empty.count, 0, "no active roots means no daily rows")
        }
    }

    // MARK: Helpers

    private static func withCache(_ body: (UsageCache, String) throws -> Void) throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("quotahelm-daily-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try UsageCache(directory: directory)
        try body(cache, "root-\(UUID().uuidString)")
    }

    private static func commit(
        _ records: [NormalizedUsage],
        to cache: UsageCache,
        root: String,
        child: String
    ) throws {
        guard let source = records.first?.source else { return }
        try cache.commit(
            batch: ImportBatch(
                records: records,
                checkpoint: .empty,
                malformedLines: 0
            ),
            locationKey: "loc-\(child)",
            rootKey: root,
            childKey: child,
            source: source
        )
    }

    private static func record(
        source: UsageSource = .codex,
        id: String,
        timestamp: Date,
        provider: String = "openai",
        cached: Int64? = 1,
        reasoning: Int64? = 1
    ) -> NormalizedUsage {
        NormalizedUsage(
            source: source,
            stableID: id,
            provider: provider,
            model: "test-model",
            timestamp: timestamp,
            inputTokens: 10,
            outputTokens: 5,
            cachedInputTokens: cached,
            reasoningTokens: reasoning,
            durationMilliseconds: nil,
            speedTokens: nil,
            speedBasis: nil,
            locationKey: "synthetic"
        )
    }

    private static func date(_ string: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: string) else {
            preconditionFailure("bad test date \(string)")
        }
        return date
    }
}
