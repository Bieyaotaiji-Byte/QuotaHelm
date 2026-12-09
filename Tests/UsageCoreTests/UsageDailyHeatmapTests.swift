import Foundation
@testable import UsageCore

/// Synthetic checks for the half-open daily queries that back the interactive
/// heatmap. Every row is created inside a throw-away `/private/tmp` cache; no
/// real usage source, credential, or user cache is opened.
///
/// The scenario functions are plain Swift so the isolated `swiftc` harness can
/// run them; the XCTest class at the bottom is the SwiftPM entry point.
enum UsageDailyHeatmapScenarioFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case let .failed(message):
            return message
        }
    }
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw UsageDailyHeatmapScenarioFailure.failed(message) }
}

private func checkEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String) throws {
    if lhs != rhs {
        throw UsageDailyHeatmapScenarioFailure.failed(
            "\(message) (expected \(rhs), got \(lhs))"
        )
    }
}

private func checkNil<T>(_ value: T?, _ message: String) throws {
    if value != nil {
        throw UsageDailyHeatmapScenarioFailure.failed("\(message) (got \(String(describing: value)))")
    }
}

private func checkNotNil<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else {
        throw UsageDailyHeatmapScenarioFailure.failed("\(message) (was nil)")
    }
    return value
}

enum UsageDailyHeatmapScenarios {
    struct Scenario {
        let name: String
        let run: () throws -> Void
    }

    static var all: [Scenario] {
        [
            Scenario(
                name: "half-open day stays 23 hours across spring forward",
                run: springForwardHalfOpenDay
            ),
            Scenario(
                name: "fall-back day stays 25 hours and keeps the repeated hour",
                run: fallBackDay
            ),
            Scenario(
                name: "unknown cached counter is never zero and dedup still applies",
                run: unknownCachedIsNotZero
            ),
            Scenario(
                name: "known cached counters are summed per model",
                run: knownCachedIsSummed
            ),
            Scenario(
                name: "detailed totals never mix unrequested sources",
                run: sourcesStaySeparate
            ),
            Scenario(
                name: "DSH family still shares one identity in detailed totals",
                run: dshFamilyDedup
            ),
            Scenario(
                name: "empty and reversed intervals are rejected",
                run: invalidIntervals
            )
        ]
    }

    static func runAll() throws {
        for scenario in all {
            do {
                try scenario.run()
            } catch {
                throw UsageDailyHeatmapScenarioFailure.failed("\(scenario.name): \(error)")
            }
        }
    }

    // MARK: Spring forward

    static func springForwardHalfOpenDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!

        let dayStart = try localDate(2026, 3, 8, 0, 0, calendar: calendar)
        let dayEnd = try checkNotNil(
            calendar.date(byAdding: .day, value: 1, to: dayStart),
            "spring day end"
        )
        try checkEqual(
            dayEnd.timeIntervalSince(dayStart),
            23 * 3_600,
            "spring-forward day is 23 hours"
        )

        try withCache { cache, root in
            try cache.setActiveRoots([RootDescriptor(key: root, source: .codex)])
            try cache.activateChild(rootKey: root, source: .codex, childKey: "spring")
            try commit(
                [
                    record(id: "before", timestamp: dayStart.addingTimeInterval(-1)),
                    record(id: "at-start", timestamp: dayStart),
                    record(id: "just-before-end", timestamp: dayEnd.addingTimeInterval(-1)),
                    record(id: "at-end", timestamp: dayEnd),
                    record(id: "next", timestamp: dayEnd.addingTimeInterval(3_600))
                ],
                to: cache,
                root: root,
                child: "spring"
            )

            let totals = try cache.dailyTotals(
                sources: [.codex],
                start: dayStart,
                end: dayEnd,
                calendar: calendar
            )
            try checkEqual(totals.count, 1, "only one local day is bucketed")
            try checkEqual(totals.first?.requests, 2, "start included, end excluded")
            try checkEqual(totals.first?.day, dayStart, "day key is local midnight")
            try checkEqual(totals.first?.inputTokens, 20, "two requests of input")
            try checkEqual(totals.first?.outputTokens, 10, "two requests of output")

            let models = try cache.dailyModelUsage(
                sources: [.codex],
                start: dayStart,
                end: dayEnd
            )
            try checkEqual(models.reduce(0) { $0 + $1.requests }, 2, "model interval")
            try checkEqual(models.reduce(Int64(0)) { $0 + $1.inputTokens }, 20, "model input")
        }
    }

    // MARK: Fall back

    static func fallBackDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!

        let dayStart = try localDate(2026, 11, 1, 0, 0, calendar: calendar)
        let dayEnd = try checkNotNil(
            calendar.date(byAdding: .day, value: 1, to: dayStart),
            "fall day end"
        )
        try checkEqual(
            dayEnd.timeIntervalSince(dayStart),
            25 * 3_600,
            "fall-back day is 25 hours"
        )

        try withCache { cache, root in
            try cache.setActiveRoots([RootDescriptor(key: root, source: .codex)])
            try cache.activateChild(rootKey: root, source: .codex, childKey: "fall")
            try commit(
                [
                    // 01:30 occurs twice locally; both are inside this day.
                    record(id: "first-0130", timestamp: dayStart.addingTimeInterval(1.5 * 3_600)),
                    record(id: "second-0130", timestamp: dayStart.addingTimeInterval(2.5 * 3_600)),
                    record(id: "next-day", timestamp: dayEnd.addingTimeInterval(1_800))
                ],
                to: cache,
                root: root,
                child: "fall"
            )

            let totals = try cache.dailyTotals(
                sources: [.codex],
                start: dayStart,
                end: dayEnd,
                calendar: calendar
            )
            try checkEqual(totals.count, 1, "one fall-back day")
            try checkEqual(totals.first?.requests, 2, "both 01:30 rows are kept")
            try checkEqual(totals.first?.day, dayStart, "fall-back day starts at midnight")
        }
    }

    // MARK: Unknown counters

    static func unknownCachedIsNotZero() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!

        let timestamp = try isoDate("2026-05-04T10:00:00Z")
        let start = try isoDate("2026-05-04T00:00:00Z")
        let end = try isoDate("2026-05-05T00:00:00Z")

        try withCache { cache, root in
            let copy = "\(root)-copy"
            try cache.setActiveRoots([
                RootDescriptor(key: root, source: .codex),
                RootDescriptor(key: copy, source: .codex)
            ])
            try cache.activateChild(rootKey: root, source: .codex, childKey: "a")
            try cache.activateChild(rootKey: copy, source: .codex, childKey: "b")

            // The same request identity appears in two roots. The complete row
            // wins, so the shared request is counted once with cached=3.
            try commit(
                [record(id: "shared", timestamp: timestamp, provider: "unknown", cached: nil)],
                to: cache,
                root: root,
                child: "a"
            )
            try commit(
                [record(id: "shared", timestamp: timestamp, provider: "openai", cached: 3)],
                to: cache,
                root: copy,
                child: "b"
            )
            // A genuinely distinct request lacks the counter. The day becomes
            // unknown, not 3 and not 0.
            try commit(
                [record(id: "unknown-cache", timestamp: timestamp, cached: nil)],
                to: cache,
                root: root,
                child: "a"
            )

            let totals = try cache.dailyTotals(
                sources: [.codex],
                start: start,
                end: end,
                calendar: calendar
            )
            try checkEqual(totals.count, 1, "one day")
            try checkEqual(totals.first?.requests, 2, "shared identity counted once")
            try checkEqual(totals.first?.inputTokens, 20, "input from both identities")
            try checkNil(totals.first?.cachedInputTokens, "unknown cache is nil, not zero")

            let models = try cache.dailyModelUsage(
                sources: [.codex],
                start: start,
                end: end
            )
            try checkEqual(models.reduce(0) { $0 + $1.requests }, 2, "model requests")
            try check(models.allSatisfy { $0.inputTokens > 0 }, "model input is known")
            try checkNil(models.first?.cachedInputTokens, "model cache is unknown")
        }
    }

    static func knownCachedIsSummed() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!

        let timestamp = try isoDate("2026-05-04T10:00:00Z")
        let start = try isoDate("2026-05-04T00:00:00Z")
        let end = try isoDate("2026-05-05T00:00:00Z")

        try withCache { cache, root in
            try cache.setActiveRoots([RootDescriptor(key: root, source: .codex)])
            try cache.activateChild(rootKey: root, source: .codex, childKey: "a")
            try commit(
                [
                    record(id: "a", timestamp: timestamp, cached: 3),
                    record(id: "b", timestamp: timestamp, cached: 4)
                ],
                to: cache,
                root: root,
                child: "a"
            )

            let models = try cache.dailyModelUsage(
                sources: [.codex],
                start: start,
                end: end
            )
            try checkEqual(models.count, 1, "same provider and model aggregate")
            try checkEqual(models.first?.requests, 2, "two requests")
            try checkEqual(models.first?.cachedInputTokens, 7, "cached sum")
        }
    }

    // MARK: Source isolation

    static func sourcesStaySeparate() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!

        let timestamp = try isoDate("2026-06-15T03:00:00Z")
        let start = try isoDate("2026-06-15T00:00:00Z")
        let end = try isoDate("2026-06-16T00:00:00Z")

        try withCache { cache, root in
            let sources: [(UsageSource, Int)] = [(.codex, 2), (.openCode, 3), (.ccSwitch, 4)]
            try cache.setActiveRoots(
                sources.map { RootDescriptor(key: "\(root)-\($0.0.rawValue)", source: $0.0) }
            )
            for (source, count) in sources {
                let key = "\(root)-\(source.rawValue)"
                try cache.activateChild(
                    rootKey: key,
                    source: source,
                    childKey: "\(source.rawValue)-child"
                )
                try commit(
                    (0..<count).map {
                        record(source: source, id: "\(source.rawValue)-\($0)", timestamp: timestamp)
                    },
                    to: cache,
                    root: key,
                    child: "\(source.rawValue)-child"
                )
            }

            let overview = try cache.dailyTotals(
                sources: [.codex, .openCode],
                start: start,
                end: end,
                calendar: calendar
            )
            try checkEqual(overview.reduce(0) { $0 + $1.requests }, 5, "only requested sources")
            try checkEqual(Set(overview.map(\.source)), [.codex, .openCode], "no CC Switch")
            try check(!overview.contains { $0.source == .ccSwitch }, "CC Switch excluded")

            let models = try cache.dailyModelUsage(
                sources: [.codex, .openCode],
                start: start,
                end: end
            )
            try checkEqual(models.reduce(0) { $0 + $1.requests }, 5, "model totals")
            try check(!models.contains { $0.source == .ccSwitch }, "model CC Switch excluded")

            let codexOnly = try cache.dailyTotals(
                sources: [.codex],
                start: start,
                end: end,
                calendar: calendar
            )
            try checkEqual(codexOnly.reduce(0) { $0 + $1.requests }, 2, "codex alone")
        }
    }

    static func dshFamilyDedup() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!

        let timestamp = try isoDate("2026-06-15T03:00:00Z")
        let start = try isoDate("2026-06-15T00:00:00Z")
        let end = try isoDate("2026-06-16T00:00:00Z")

        try withCache { cache, root in
            let sources: [UsageSource] = [.dsh, .dshNext]
            try cache.setActiveRoots(
                sources.map { RootDescriptor(key: "\(root)-\($0.rawValue)", source: $0) }
            )
            for source in sources {
                let key = "\(root)-\(source.rawValue)"
                try cache.activateChild(
                    rootKey: key,
                    source: source,
                    childKey: source.rawValue
                )
                try commit(
                    [record(source: source, id: "shared", timestamp: timestamp)],
                    to: cache,
                    root: key,
                    child: source.rawValue
                )
            }

            let totals = try cache.dailyTotals(
                sources: [.dsh, .dshNext],
                start: start,
                end: end,
                calendar: calendar
            )
            try checkEqual(totals.reduce(0) { $0 + $1.requests }, 1, "DSH family counted once")

            let models = try cache.dailyModelUsage(
                sources: [.dsh, .dshNext],
                start: start,
                end: end
            )
            try checkEqual(models.reduce(0) { $0 + $1.requests }, 1, "model DSH family once")
        }
    }

    // MARK: Invalid intervals

    static func invalidIntervals() throws {
        try withCache { cache, root in
            try cache.setActiveRoots([RootDescriptor(key: root, source: .codex)])
            let day = try isoDate("2026-06-15T00:00:00Z")

            do {
                _ = try cache.dailyTotals(
                    sources: [.codex],
                    start: day,
                    end: day,
                    calendar: .current
                )
                throw UsageDailyHeatmapScenarioFailure.failed("empty interval was accepted")
            } catch UsageCoreError.invalidInterval {
                // Expected.
            }

            do {
                _ = try cache.dailyModelUsage(
                    sources: [.codex],
                    start: day,
                    end: day.addingTimeInterval(-1)
                )
                throw UsageDailyHeatmapScenarioFailure.failed("reversed interval was accepted")
            } catch UsageCoreError.invalidInterval {
                // Expected.
            }
        }
    }

    // MARK: Helpers

    private static func withCache(_ body: (UsageCache, String) throws -> Void) throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("quotahelm-heatmap-\(UUID().uuidString)", isDirectory: true)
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
        cached: Int64? = 1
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
            reasoningTokens: 1,
            durationMilliseconds: nil,
            speedTokens: nil,
            speedBasis: nil,
            locationKey: "synthetic"
        )
    }

    private static func isoDate(_ value: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return try checkNotNil(formatter.date(from: value), "bad test date \(value)")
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
}

#if canImport(XCTest)
import XCTest

final class UsageDailyHeatmapTests: XCTestCase {
    func testUsageDailyHeatmapScenarios() throws {
        try UsageDailyHeatmapScenarios.runAll()
    }
}
#endif
