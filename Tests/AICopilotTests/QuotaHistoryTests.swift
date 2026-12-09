import Foundation
import QuotaCore
import XCTest
@testable import AICopilot

@MainActor
final class QuotaHistoryTests: XCTestCase {
    private func makeTemporaryDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("quotahelm-history-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func waitFor(
        _ condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    // MARK: - Window identity

    func testHistoryKeyPrefersProviderIdentifierAndFallsBackToLabel() {
        let identified = QuotaWindow(
            label: "Rolling (5-hour)",
            remainingPercent: 80,
            windowIdentifier: "rolling"
        )
        XCTAssertEqual(identified.historyKey, "id:rolling")

        let renamed = QuotaWindow(
            label: "5h window",
            remainingPercent: 70,
            windowIdentifier: "rolling"
        )
        XCTAssertEqual(renamed.historyKey, identified.historyKey)

        let legacy = QuotaWindow(label: "Weekly", remainingPercent: 60)
        XCTAssertEqual(legacy.historyKey, "label:Weekly")

        let legacyWithNewMetadata = QuotaWindow(
            label: "Weekly",
            remainingPercent: 50,
            resetsAt: Date(timeIntervalSince1970: 1_800_003_600),
            windowDurationMinutes: 10_080
        )
        XCTAssertEqual(
            legacyWithNewMetadata.historyKey,
            "label:Weekly",
            "metadata must not change an old label-only identity"
        )
        XCTAssertNotEqual(
            legacy.historyKey,
            QuotaWindow(label: "Weekly", windowIdentifier: "Weekly").historyKey
        )
    }

    func testLegacyWindowAndQuotaCacheRemainReadable() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let legacyWindow = try JSONDecoder().decode(
            QuotaWindow.self,
            from: Data(#"{"label":"Weekly","remainingPercent":42}"#.utf8)
        )
        XCTAssertNil(legacyWindow.windowIdentifier)
        XCTAssertNil(legacyWindow.windowDurationMinutes)
        XCTAssertEqual(legacyWindow.historyKey, "label:Weekly")

        let cacheURL = directory.appendingPathComponent("quota-cache.json")
        let legacyEntry = """
        {"codex|old":{"fetchedAt":770000000,"windows":[{"label":"Codex · Primary 5-hour","remainingPercent":75}],"identity":"identity-old"}}
        """
        try Data(legacyEntry.utf8).write(to: cacheURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)

        let cache = QuotaCacheStore(url: cacheURL)
        let loaded = try XCTUnwrap(cache.entry(for: "codex|old", identity: "identity-old"))
        let loadedWindow = try XCTUnwrap(loaded.windows.first)
        XCTAssertNil(loadedWindow.windowIdentifier)
        XCTAssertNil(loadedWindow.windowDurationMinutes)
        XCTAssertEqual(loadedWindow.historyKey, "label:Codex · Primary 5-hour")

        let reset = Date(timeIntervalSince1970: 1_800_007_200)
        let modern = QuotaWindow(
            label: "Weekly",
            remainingPercent: 42,
            resetsAt: reset,
            windowDurationMinutes: 10_080,
            windowIdentifier: "weekly"
        )
        cache.store(
            CachedQuotaEntry(
                fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
                windows: [modern],
                identity: "identity-new"
            ),
            for: "codex|new"
        )
        let restored = try XCTUnwrap(
            QuotaCacheStore(url: cacheURL).entry(for: "codex|new", identity: "identity-new")
        )
        XCTAssertEqual(restored.windows.first?.windowIdentifier, "weekly")
        XCTAssertEqual(restored.windows.first?.windowDurationMinutes, 10_080)
        XCTAssertEqual(restored.windows.first?.historyKey, "id:weekly")
    }

    func testAntigravitySnapshotCarriesOnlyKnownWindowMetadata() throws {
        let data = Data(
            #"{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.75,"reset_time":"2026-12-08T05:01:45Z"}]}]}}"#.utf8
        )
        let windows = try QuotaReader.antigravitySnapshot(data: data)
        let window = try XCTUnwrap(windows.first)
        XCTAssertEqual(window.windowIdentifier, "gemini-5h")
        XCTAssertNil(window.windowDurationMinutes, "the reader must not guess a duration from display text")
        XCTAssertEqual(window.historyKey, "id:gemini-5h")
    }

    // MARK: - Projection

    private func linearRun(
        origin: Date,
        reset: Date,
        duration: Int? = 300
    ) -> [QuotaHistoryPoint] {
        [80.0, 70.0, 60.0, 50.0].enumerated().map { index, remaining in
            QuotaHistoryPoint(
                observedAt: origin.addingTimeInterval(TimeInterval(index - 3) * 300),
                remainingPercent: remaining,
                resetsAt: reset,
                windowDurationMinutes: duration
            )
        }
    }

    func testProjectedExhaustionOnFreshContiguousRun() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(7_200)
        let series = QuotaHistorySeries(points: Array(linearRun(origin: now, reset: reset).reversed()))

        XCTAssertEqual(series.points.map(\.observedAt), series.points.map(\.observedAt).sorted())
        let projected = series.projectedExhaustion(at: now)
        XCTAssertNotNil(projected)
        XCTAssertEqual(projected?.timeIntervalSince(now) ?? 0, 25 * 60, accuracy: 1)
        XCTAssertLessThan(projected ?? reset, reset)
    }

    func testProjectionHiddenForStaleInsufficientFlatAndResetSoonRuns() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(7_200)
        let run = linearRun(origin: now, reset: reset)

        XCTAssertNil(
            QuotaHistorySeries(points: run).projectedExhaustion(at: now.addingTimeInterval(16 * 60)),
            "a stale tail must hide the estimate"
        )
        XCTAssertNil(
            QuotaHistorySeries(points: Array(run.suffix(2))).projectedExhaustion(at: now),
            "two points are not a rate"
        )
        XCTAssertNil(
            QuotaHistorySeries(
                points: run.map {
                    QuotaHistoryPoint(
                        observedAt: $0.observedAt,
                        remainingPercent: $0.remainingPercent,
                        resetsAt: now.addingTimeInterval(600),
                        windowDurationMinutes: 300
                    )
                }
            ).projectedExhaustion(at: now),
            "a reset before the projected exhaustion is not a pre-reset risk"
        )
        XCTAssertNil(
            QuotaHistorySeries(
                points: run.map {
                    QuotaHistoryPoint(
                        observedAt: $0.observedAt,
                        remainingPercent: $0.remainingPercent,
                        resetsAt: nil,
                        windowDurationMinutes: 300
                    )
                }
            ).projectedExhaustion(at: now),
            "an unknown reset window is not used"
        )
        XCTAssertNil(
            QuotaHistorySeries(
                points: run.map {
                    QuotaHistoryPoint(
                        observedAt: $0.observedAt,
                        remainingPercent: 50,
                        resetsAt: reset,
                        windowDurationMinutes: 300
                    )
                }
            ).projectedExhaustion(at: now),
            "a flat run has no exhaustion estimate"
        )
    }

    func testProjectionUsesOnlyTheTrailingResetRunAndRejectsIncreases() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldReset = now.addingTimeInterval(-300)
        let newReset = now.addingTimeInterval(3_600)
        let segmented = [
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-1_800),
                remainingPercent: 80,
                resetsAt: oldReset,
                windowDurationMinutes: 300
            ),
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-1_500),
                remainingPercent: 70,
                resetsAt: oldReset,
                windowDurationMinutes: 300
            ),
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-600),
                remainingPercent: 100,
                resetsAt: newReset,
                windowDurationMinutes: 300
            ),
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-300),
                remainingPercent: 90,
                resetsAt: newReset,
                windowDurationMinutes: 300
            ),
            QuotaHistoryPoint(
                observedAt: now,
                remainingPercent: 80,
                resetsAt: newReset,
                windowDurationMinutes: 300
            )
        ]

        let projected = QuotaHistorySeries(points: segmented).projectedExhaustion(at: now)
        XCTAssertNotNil(projected)
        XCTAssertEqual(projected?.timeIntervalSince(now) ?? 0, 40 * 60, accuracy: 1)

        XCTAssertNil(
            QuotaHistorySeries(points: Array(segmented.prefix(3))).projectedExhaustion(at: now),
            "one point after a reset is not a new rate"
        )

        let increasing = [
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-900),
                remainingPercent: 80,
                resetsAt: newReset,
                windowDurationMinutes: 300
            ),
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-600),
                remainingPercent: 70,
                resetsAt: newReset,
                windowDurationMinutes: 300
            ),
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-300),
                remainingPercent: 60,
                resetsAt: newReset,
                windowDurationMinutes: 300
            ),
            QuotaHistoryPoint(
                observedAt: now,
                remainingPercent: 75,
                resetsAt: newReset,
                windowDurationMinutes: 300
            )
        ]
        XCTAssertNil(
            QuotaHistorySeries(points: increasing).projectedExhaustion(at: now),
            "an increase inside one reset window must hide the estimate"
        )

        let changedDuration = [
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-1_200),
                remainingPercent: 80,
                resetsAt: newReset,
                windowDurationMinutes: 300
            ),
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-900),
                remainingPercent: 70,
                resetsAt: newReset,
                windowDurationMinutes: 300
            ),
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-600),
                remainingPercent: 60,
                resetsAt: newReset,
                windowDurationMinutes: 600
            ),
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(-300),
                remainingPercent: 50,
                resetsAt: newReset,
                windowDurationMinutes: 600
            ),
            QuotaHistoryPoint(
                observedAt: now,
                remainingPercent: 40,
                resetsAt: newReset,
                windowDurationMinutes: 600
            )
        ]
        let durationProjection = QuotaHistorySeries(points: changedDuration).projectedExhaustion(at: now)
        XCTAssertNotNil(durationProjection, "the trailing known-duration run is usable")
    }

    func testProjectionAllowsKnownResetWithUnknownDuration() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(7_200)
        let run = linearRun(origin: now, reset: reset, duration: nil)
        let projected = QuotaHistorySeries(points: run).projectedExhaustion(at: now)
        XCTAssertNotNil(projected)
        XCTAssertEqual(projected?.timeIntervalSince(now) ?? 0, 25 * 60, accuracy: 1)
    }

    func testProjectionReturnsObservedTimeWhenAlreadyEmpty() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(7_200)
        let run = [10.0, 5.0, 0.0].enumerated().map { index, remaining in
            QuotaHistoryPoint(
                observedAt: now.addingTimeInterval(TimeInterval(index - 2) * 300),
                remainingPercent: remaining,
                resetsAt: reset,
                windowDurationMinutes: 300
            )
        }
        XCTAssertEqual(
            QuotaHistorySeries(points: run).projectedExhaustion(at: now),
            now,
            "zero remaining is a known upper bound, not a future prediction"
        )
    }

    // MARK: - Persistence

    func testStoreSeparatesIdentityAndAccountAndPersists() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = QuotaHistoryStore(url: directory.appendingPathComponent("quota-history.json"))
        let observedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let window = QuotaWindow(
            label: "Weekly",
            remainingPercent: 80,
            resetsAt: observedAt.addingTimeInterval(7_200),
            windowDurationMinutes: 10_080,
            windowIdentifier: "weekly"
        )

        store.record(windows: [window], for: "account-a", identity: "identity-a", at: observedAt)
        XCTAssertEqual(
            store.series(for: "account-a", identity: "identity-a", windowKey: window.historyKey).points.count,
            1
        )
        XCTAssertTrue(
            store.series(for: "account-a", identity: "identity-b", windowKey: window.historyKey).isEmpty
        )
        XCTAssertTrue(
            store.series(for: "account-b", identity: "identity-a", windowKey: window.historyKey).isEmpty
        )

        let rotatedAt = observedAt.addingTimeInterval(300)
        store.record(windows: [window], for: "account-a", identity: "identity-b", at: rotatedAt)
        XCTAssertTrue(
            store.series(for: "account-a", identity: "identity-a", windowKey: window.historyKey).isEmpty,
            "a rotated identity must retire the prior points"
        )
        let rotated = store.series(
            for: "account-a",
            identity: "identity-b",
            windowKey: window.historyKey
        )
        XCTAssertEqual(rotated.points.map(\.observedAt), [rotatedAt])

        let reloaded = QuotaHistoryStore(url: directory.appendingPathComponent("quota-history.json"))
        XCTAssertEqual(
            reloaded.series(for: "account-a", identity: "identity-b", windowKey: window.historyKey).points.count,
            1
        )
        reloaded.remove(for: "account-a")
        XCTAssertTrue(
            reloaded.series(for: "account-a", identity: "identity-b", windowKey: window.historyKey).isEmpty
        )
    }

    func testStoreEnforcesExplicitPointWindowAccountAgeAndTotalBounds() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = base.addingTimeInterval(7_200)

        var perWindow = QuotaHistoryStore.Limits()
        perWindow.maximumPointsPerWindow = 3
        perWindow.maximumWindowsPerAccount = 2
        perWindow.maximumAccounts = 10
        perWindow.maximumTotalPoints = 100
        perWindow.maximumAge = 24 * 60 * 60
        let store = QuotaHistoryStore(
            url: directory.appendingPathComponent("bounded.json"),
            limits: perWindow
        )
        for index in 0..<6 {
            let at = base.addingTimeInterval(TimeInterval(index * 60))
            store.record(
                windows: [
                    QuotaWindow(label: "A", remainingPercent: 90, resetsAt: reset, windowDurationMinutes: 300, windowIdentifier: "a"),
                    QuotaWindow(label: "B", remainingPercent: 80, resetsAt: reset, windowDurationMinutes: 300, windowIdentifier: "b"),
                    QuotaWindow(label: "C", remainingPercent: 70, resetsAt: reset, windowDurationMinutes: 300, windowIdentifier: "c")
                ],
                for: "account-0",
                identity: "identity-0",
                at: at
            )
        }
        XCTAssertEqual(
            store.series(for: "account-0", identity: "identity-0", windowKey: "id:a", now: base).points.count,
            3
        )
        XCTAssertTrue(
            store.series(for: "account-0", identity: "identity-0", windowKey: "id:c", now: base).isEmpty
        )
        XCTAssertLessThanOrEqual(store.totalPointCount, 6)

        var global = QuotaHistoryStore.Limits()
        global.maximumPointsPerWindow = 10
        global.maximumWindowsPerAccount = 10
        global.maximumAccounts = 10
        global.maximumTotalPoints = 4
        global.maximumAge = 24 * 60 * 60
        let globalStore = QuotaHistoryStore(
            url: directory.appendingPathComponent("global.json"),
            limits: global
        )
        for account in 0..<3 {
            globalStore.record(
                windows: [
                    QuotaWindow(label: "A", remainingPercent: 90, resetsAt: reset, windowDurationMinutes: 300, windowIdentifier: "a"),
                    QuotaWindow(label: "B", remainingPercent: 80, resetsAt: reset, windowDurationMinutes: 300, windowIdentifier: "b")
                ],
                for: "account-\(account)",
                identity: "identity-\(account)",
                at: base.addingTimeInterval(TimeInterval(account * 60))
            )
        }
        XCTAssertEqual(globalStore.totalPointCount, 4)
        XCTAssertEqual(globalStore.accountCount, 2)
        XCTAssertTrue(
            globalStore.series(for: "account-0", identity: "identity-0", windowKey: "id:a", now: base).isEmpty
        )

        var age = QuotaHistoryStore.Limits()
        age.maximumAge = 60 * 60
        let ageStore = QuotaHistoryStore(
            url: directory.appendingPathComponent("age.json"),
            limits: age
        )
        ageStore.record(
            windows: [
                QuotaWindow(label: "A", remainingPercent: 90, resetsAt: reset, windowDurationMinutes: 300, windowIdentifier: "a")
            ],
            for: "account",
            identity: "identity",
            at: base
        )
        ageStore.record(
            windows: [
                QuotaWindow(label: "A", remainingPercent: 80, resetsAt: reset, windowDurationMinutes: 300, windowIdentifier: "a")
            ],
            for: "account",
            identity: "identity",
            at: base.addingTimeInterval(7_200)
        )
        let aged = ageStore.series(
            for: "account",
            identity: "identity",
            windowKey: "id:a",
            now: base.addingTimeInterval(7_200)
        )
        XCTAssertEqual(aged.points.count, 1)
        XCTAssertEqual(aged.points.first?.observedAt, base.addingTimeInterval(7_200))
    }

    // MARK: - Engine integration

    func testEngineRecordsSuccessfulReadsAndClearsOnIdentityChange() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = QuotaCacheStore(url: directory.appendingPathComponent("quota-cache.json"))
        let history = QuotaHistoryStore(url: directory.appendingPathComponent("quota-history.json"))
        let reset = Date().addingTimeInterval(3_600)
        let window = QuotaWindow(
            label: "Gemini · weekly",
            remainingPercent: 55,
            resetsAt: reset,
            windowDurationMinutes: 10_080,
            windowIdentifier: "gemini/weekly"
        )
        let fetcher = QuotaFetcher(
            codexWindows: { _, _ in [] },
            antigravity: { _ in [window] },
            openCodeGo: { _ in [] }
        )
        let engine = QuotaEngine(cache: cache, history: history, fetcher: fetcher)
        history.record(
            windows: [window],
            for: "orphan-account",
            identity: "orphan-identity",
            at: Date()
        )
        XCTAssertEqual(history.totalPointCount, 1)

        var settings = AppSettings(
            antigravityCLI: AntigravityCLIAccount(
                label: "Synthetic",
                executablePath: "/usr/bin/true"
            )
        )
        engine.update(settings: settings, hasOpenCodeGoKey: false)
        XCTAssertEqual(history.totalPointCount, 0, "an account removed while away is pruned")
        let target = try XCTUnwrap(engine.targets.first)
        XCTAssertFalse(target.isSnapshot)

        engine.refresh(targetID: target.id)
        let refreshed = await waitFor { engine.state(for: target).fetchedAt != nil }
        XCTAssertTrue(refreshed)

        let recorded = engine.history(for: target, windowKey: window.historyKey)
        XCTAssertEqual(recorded.points.count, 1)
        XCTAssertEqual(recorded.points.first?.remainingPercent, 55)
        XCTAssertEqual(recorded.points.first?.resetsAt, reset)
        XCTAssertEqual(recorded.points.first?.windowDurationMinutes, 10_080)
        XCTAssertTrue(engine.history(for: target, windowKey: "id:other").isEmpty)

        engine.update(settings: settings, hasOpenCodeGoKey: false)
        XCTAssertEqual(
            engine.history(for: target, windowKey: window.historyKey).points.count,
            1,
            "a normal settings update must keep the current identity's history"
        )

        engine.clearAllCache()
        XCTAssertTrue(engine.history(for: target, windowKey: window.historyKey).isEmpty)

        engine.refresh(targetID: target.id)
        let refreshedAgain = await waitFor { engine.state(for: target).fetchedAt != nil }
        XCTAssertTrue(refreshedAgain)
        XCTAssertEqual(engine.history(for: target, windowKey: window.historyKey).points.count, 1)

        settings.antigravityCLI = AntigravityCLIAccount(
            label: "Synthetic",
            executablePath: "/bin/cat"
        )
        engine.update(settings: settings, hasOpenCodeGoKey: false)
        let replacedTarget = try XCTUnwrap(engine.targets.first)
        XCTAssertNotEqual(replacedTarget.fingerprint, target.fingerprint)
        XCTAssertEqual(history.totalPointCount, 0)
        XCTAssertTrue(engine.history(for: replacedTarget, windowKey: window.historyKey).isEmpty)
    }

    func testEngineNeverExposesOfflineSnapshotHistory() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = QuotaHistoryStore(url: directory.appendingPathComponent("quota-history.json"))
        let capturedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let window = QuotaWindow(
            label: "Gemini · weekly",
            remainingPercent: 55,
            resetsAt: capturedAt.addingTimeInterval(3_600),
            windowDurationMinutes: 10_080,
            windowIdentifier: "gemini/weekly"
        )
        let snapshot = AntigravitySnapshot(
            label: "Snapshot",
            capturedAt: capturedAt,
            sourceDescription: "synthetic",
            windows: [window]
        )
        var settings = AppSettings()
        settings.antigravitySnapshots = [snapshot]
        let engine = QuotaEngine(
            cache: QuotaCacheStore(url: directory.appendingPathComponent("quota-cache.json")),
            history: history,
            fetcher: QuotaFetcher(
                codexWindows: { _, _ in [] },
                antigravity: { _ in [] },
                openCodeGo: { _ in [] }
            )
        )
        engine.update(settings: settings, hasOpenCodeGoKey: false)

        let target = try XCTUnwrap(engine.targets.first)
        XCTAssertTrue(target.isSnapshot)
        XCTAssertTrue(engine.history(for: target, windowKey: window.historyKey).isEmpty)
        XCTAssertEqual(history.totalPointCount, 0)
    }
}
