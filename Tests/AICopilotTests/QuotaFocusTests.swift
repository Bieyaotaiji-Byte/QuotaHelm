import Foundation
import QuotaCore
import XCTest
@testable import AICopilot

final class QuotaFocusTests: XCTestCase {
    func testFocusRoundTripsAndLegacySettingsStillLoad() throws {
        let legacy = Data(#"{"schemaVersion":2,"refreshIntervalMinutes":15}"#.utf8)
        var settings = try JSONDecoder().decode(AppSettings.self, from: legacy)
        XCTAssertNil(settings.quotaFocus)
        XCTAssertEqual(settings.refreshIntervalMinutes, 15)

        settings.quotaFocus = QuotaFocus(targetID: "account", fingerprint: "identity", windowKey: "roll")
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.quotaFocus, settings.quotaFocus)

        let oldWindow = QuotaWindow(label: "Rolling quota")
        let refreshedWindow = QuotaWindow(label: "Rolling quota", windowIdentifier: "rolling")
        let focus = QuotaFocus(targetID: "account", fingerprint: "identity", windowKey: oldWindow.historyKey)
        XCTAssertTrue(focus.matches(refreshedWindow))
    }

    @MainActor
    func testFocusPublishesOnlyTheSelectedLiveWindow() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = QuotaCacheStore(url: directory.appendingPathComponent("quota.json"))
        let engine = QuotaEngine(cache: cache)
        var settings = AppSettings(antigravityCLI: AntigravityCLIAccount(label: "Synthetic", executablePath: "/bin/cat"))
        engine.update(settings: settings, hasOpenCodeGoKey: false)
        let target = try XCTUnwrap(engine.targets.first)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(30)
        let selected = QuotaWindow(label: "Selected window", remainingPercent: 42, resetsAt: reset)

        cache.store(
            CachedQuotaEntry(
                fetchedAt: now.addingTimeInterval(-15),
                windows: [QuotaWindow(label: "Other window", remainingPercent: 10), selected],
                identity: target.fingerprint
            ),
            for: target.cacheKey
        )
        engine.update(settings: settings, hasOpenCodeGoKey: false)
        XCTAssertEqual(BrandQuotaDigest.make(quota: engine, settings: settings, now: now).minimum, 10)

        settings.quotaFocus = QuotaFocus(targetID: target.id, fingerprint: target.fingerprint, windowKey: selected.historyKey)
        let focus = try XCTUnwrap(QuotaFocusMenuBarReading.make(quota: engine, settings: settings, now: now))
        XCTAssertEqual(focus.text, "42%")
        XCTAssertEqual(focus.expiresAt, reset)
        XCTAssertEqual(QuotaFocusMenuBarReading.make(quota: engine, settings: settings, now: reset)?.text, "—")

        settings.quotaFocus = QuotaFocus(targetID: target.id, fingerprint: "replaced-account", windowKey: selected.historyKey)
        XCTAssertEqual(QuotaFocusMenuBarReading.make(quota: engine, settings: settings, now: now)?.text, "—")
    }
}
