import Foundation
import Security
import XCTest
import QuotaCore
@testable import AICopilot

private final class KeychainFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [KeychainReference: String]
    private var silentReads = 0
    private var authorizations = 0

    init(values: [KeychainReference: String]) { self.values = values }
    func status(_ reference: KeychainReference) -> OpenCodeKeyStatus {
        lock.withLock { values[reference] == nil ? .notSaved : .saved }
    }
    func silent(_ reference: KeychainReference) -> OpenCodeKeyLookup {
        lock.withLock {
            silentReads += 1
            // Reproduce Security hiding an existing item's value from a
            // silent search. The metadata search can still find the item.
            return .notSaved
        }
    }
    func authorize(_ reference: KeychainReference) -> OpenCodeKeyLookup {
        lock.withLock {
            authorizations += 1
            return values[reference].map(OpenCodeKeyLookup.found) ?? .notSaved
        }
    }
    func store(_ value: String?, reference: KeychainReference) {
        lock.withLock { values[reference] = value }
    }
    var counts: (Int, Int) {
        lock.withLock { (silentReads, authorizations) }
    }
}

@MainActor
final class OpenCodeKeychainAccessTests: XCTestCase {
    func testSilentLookupsAndExplicitUnlockAreIsolatedPerAccount() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let firstItem = KeychainStore.reference(for: UUID())
        let secondItem = KeychainStore.reference(for: UUID())
        let first = OpenCodeGoAccount(keySource: .keychain(firstItem))
        let second = OpenCodeGoAccount(keySource: .keychain(secondItem))
        let fixture = KeychainFixture(values: [firstItem: "fixture-alpha", secondItem: "fixture-beta"])
        let suite = "quotahelm.auth-probe.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.settings = AppSettings(openCodeGoAccounts: [first, second])
        let cache = QuotaCacheStore(url: base.appendingPathComponent("quota.json"))
        let generationStore = OpenCodeKeyGenerationStore(defaults: defaults)
        let firstGeneration = generationStore.generation(for: first.id)
        cache.store(
            CachedQuotaEntry(
                fetchedAt: Date().addingTimeInterval(-3_600),
                windows: [QuotaWindow(label: "Weekly", remainingPercent: 40)],
                identity: QuotaIdentity.openCode(generation: firstGeneration)
            ),
            for: QuotaEngine.openCodeCacheKey(first.id)
        )
        let quota = QuotaEngine(
            cache: cache,
            fetcher: QuotaFetcher(codexWindows: { _, _ in [] }, antigravity: { _ in [] }, openCodeGo: { _ in [] })
        )
        let model = AppModel(
            settingsStore: settings,
            quota: quota,
            probe: AccountCredentialProbe(keychainStatus: { fixture.status($0) }, fileIdentity: { _ in nil }, readFileKey: { _, _ in "" }),
            keychain: KeychainAccess(
                lookupSilently: { fixture.silent($0) }, lookupAllowingInteraction: { fixture.authorize($0) },
                save: { fixture.store($0, reference: $1) }, delete: { fixture.store(nil, reference: $0) }
            ),
            generationStore: generationStore
        )
        XCTAssertEqual([fixture.counts.0, fixture.counts.1], [0, 0])
        model.refreshQuotaInBackground()
        for _ in 0..<100 where quota.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        let target = try XCTUnwrap(model.openCodeTarget(for: first.id))
        XCTAssertTrue(target.isConfigured)
        XCTAssertEqual(quota.state(for: target).windows.first?.remainingPercent, 40)
        XCTAssertEqual(model.keyStatus(for: first), .saved)
        for _ in 0..<40 {
            XCTAssertEqual(model.lookupOpenCodeKey(for: first), .accessDenied(errSecInteractionNotAllowed))
            XCTAssertEqual(model.lookupOpenCodeKey(for: second), .accessDenied(errSecInteractionNotAllowed))
        }
        XCTAssertEqual([fixture.counts.0, fixture.counts.1], [2, 0])
        try await model.unlockOpenCodeKey(accountID: first.id)
        for _ in 0..<100 where quota.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<40 {
            XCTAssertEqual(model.lookupOpenCodeKey(for: first), .found("fixture-alpha"))
            XCTAssertEqual(model.lookupOpenCodeKey(for: second), .accessDenied(errSecInteractionNotAllowed))
        }
        XCTAssertEqual([fixture.counts.0, fixture.counts.1], [2, 1])
        try model.saveOpenCodeKey(accountID: first.id, key: "fixture-replacement")
        XCTAssertEqual(model.lookupOpenCodeKey(for: first), .found("fixture-replacement"))
        try model.clearOpenCodeKey(accountID: first.id)
        XCTAssertEqual(model.lookupOpenCodeKey(for: first), .notSaved)
        XCTAssertEqual([fixture.counts.0, fixture.counts.1], [3, 1])
    }
}
