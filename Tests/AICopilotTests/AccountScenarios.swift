import Foundation
import QuotaCore
import SQLite3
import Security
#if canImport(AICopilot)
@testable import AICopilot
#endif

/// Deterministic account-layer checks that do not need XCTest. The XCTest
/// wrapper and the isolated `swiftc` harness both call these functions, so the
/// same assertions run on a normal SwiftPM machine and on this Command Line
/// Tools installation where the SwiftPM manifest library is broken.
enum AccountScenarioFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case let .failed(message):
            return message
        }
    }
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw AccountScenarioFailure.failed(message) }
}

private func checkEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String) throws {
    if lhs != rhs {
        throw AccountScenarioFailure.failed("\(message) (expected \(rhs), got \(lhs))")
    }
}

@MainActor
enum AccountScenarios {
    struct Scenario {
        let name: String
        let run: @MainActor () async throws -> Void
    }

    static var all: [Scenario] {
        [
            Scenario(name: "v1 settings migration keeps old configuration", run: v1Migration),
            Scenario(name: "old account JSON stays decodable without credentialID", run: codableCompatibility),
            Scenario(name: "two rows in one database bind independently", run: twoRowsInOneDatabase),
            Scenario(name: "real SQLite rows bind and fail closed after one is deleted", run: realDatabaseRows),
            Scenario(name: "deleting one row leaves the other account and cache", run: deleteOneRow),
            Scenario(name: "missing row fails closed without reading active key", run: missingRowFailsClosed),
            Scenario(name: "source update failure preserves the old binding", run: sourceUpdateIsTransactional),
            Scenario(name: "per-account backoff does not leak to another row", run: backoffIsPerAccount),
            Scenario(name: "Codex reset-credit cache is backward compatible and display-safe", run: codexResetCreditsCache),
            Scenario(name: "Codex reset credits follow refresh, failure, and clearing", run: codexResetCreditsRefresh),
            Scenario(name: "Antigravity keeps one live login and timestamped snapshots", run: antigravitySnapshots),
            Scenario(name: "Codex query still requires a private 0700 home", run: codexRequiresPrivateHome)
        ]
    }

    static func runAll() async throws {
        for scenario in all {
            do {
                try await scenario.run()
            } catch {
                throw AccountScenarioFailure.failed("\(scenario.name): \(error)")
            }
        }
    }

    // MARK: - Settings

    static func v1Migration() throws {
        let profileID = UUID()
        let v1 = """
        {
          "codexProfiles": [{
            "id": "\(profileID.uuidString)",
            "name": "work",
            "homePath": "/private/tmp/aicopilot-codex-work",
            "executablePath": "/usr/bin/true"
          }],
          "antigravityExecutable": "/opt/homebrew/bin/agy",
          "usageSources": {
            "codex": { "enabled": true, "path": "/private/tmp/aicopilot-sessions" }
          },
          "refreshIntervalMinutes": 15
        }
        """
        guard let legacy = AppSettings.decodeLegacy(Data(v1.utf8)) else {
            throw AccountScenarioFailure.failed("v1 payload did not decode")
        }
        let migrated = AppSettings.migrated(from: legacy)
        try checkEqual(migrated.schemaVersion, AppSettings.currentSchemaVersion, "schema version")
        try checkEqual(migrated.codexProfiles.count, 1, "codex profile count")
        try checkEqual(migrated.codexProfiles.first?.id, profileID, "codex UUID preserved")
        try checkEqual(migrated.codexProfiles.first?.homePath, "/private/tmp/aicopilot-codex-work", "codex home")
        try checkEqual(migrated.antigravityCLI?.executablePath, "/opt/homebrew/bin/agy", "agy executable")
        try checkEqual(migrated.refreshIntervalMinutes, 15, "refresh interval")
        try checkEqual(migrated.usageSetting(for: .codex).path, "/private/tmp/aicopilot-sessions", "usage path")
        try check(migrated.legacyOpenCodeKeyProbePending, "legacy Keychain probe must remain pending")
        try check(migrated.openCodeGoAccounts.isEmpty, "migration must not invent an OpenCode account")

        let defaults = MemoryDefaults()
        defaults.set(Data(v1.utf8), forKey: "settings.v1")
        _ = SettingsStore(defaults: defaults, key: "settings.v2", legacyKey: "settings.v1")
        let store = SettingsStore(defaults: defaults, key: "settings.v2", legacyKey: "settings.v1")
        try checkEqual(store.settings.codexProfiles.first?.id, profileID, "store migration UUID")
        try check(defaults.data(forKey: "settings.v1") != nil, "v1 blob must not be deleted")
        try check(defaults.data(forKey: "settings.v2") != nil, "migrated v2 blob must be written")
        try checkEqual(store.settings.antigravityCLI?.executablePath, "/opt/homebrew/bin/agy", "store agy")
    }

    static func codableCompatibility() throws {
        let id = UUID()
        let old = """
        {
          "schemaVersion": 2,
          "openCodeGoAccounts": [{
            "id": "\(id.uuidString)",
            "label": "old",
            "enabled": true,
            "keySource": { "file": { "path": "/private/tmp/aicopilot-auth.json" } }
          }]
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        guard let account = decoded.openCodeGoAccounts.first else {
            throw AccountScenarioFailure.failed("old account did not decode")
        }
        try checkEqual(account.id, id, "old account UUID")
        try check(account.credentialID == nil, "old JSON must decode with no row identity")
        let oldData = try JSONEncoder().encode(account)
        let object = try JSONSerialization.jsonObject(with: oldData) as? [String: Any]
        try check(object?["credentialID"] == nil, "nil row identity must not be written")

        var updated = account
        updated.credentialID = "row-42"
        let updatedData = try JSONEncoder().encode(updated)
        let roundTrip = try JSONDecoder().decode(OpenCodeGoAccount.self, from: updatedData)
        try checkEqual(roundTrip.credentialID, "row-42", "row identity round trip")
        try checkEqual(roundTrip.keySource.filePath, "/private/tmp/aicopilot-auth.json", "file path round trip")
    }

    // MARK: - OpenCode rows

    static func twoRowsInOneDatabase() throws {
        let sandbox = try AccountSandbox()
        defer { sandbox.cleanup() }
        let database = try sandbox.makeDatabase("opencode.db")
        let candidateA = LocalAccountCandidate(
            id: "candidate-a",
            provider: .openCodeGo,
            label: "工作",
            sourceURL: database,
            credentialID: "row-a"
        )
        let candidateB = LocalAccountCandidate(
            id: "candidate-b",
            provider: .openCodeGo,
            label: "个人",
            sourceURL: database,
            credentialID: "row-b"
        )
        try checkEqual(AccountBinder.status(for: candidateA, in: AppSettings()), .available, "row A status")
        try checkEqual(AccountBinder.status(for: candidateB, in: AppSettings()), .available, "row B status")
        try check(
            AccountBinder.canonicalKey(candidateA) != AccountBinder.canonicalKey(candidateB),
            "candidate keys must include the row identity"
        )

        var settings = AppSettings()
        var readRows: [String?] = []
        let first = AccountBinder.bind(
            candidateA,
            into: &settings,
            readKey: { _, credentialID in
                readRows.append(credentialID)
                return "key-a"
            }
        )
        guard case let .bound(.openCodeGo(idA)) = first else {
            throw AccountScenarioFailure.failed("row A did not bind: \(first)")
        }
        try checkEqual(readRows, ["row-a"], "binding must read exactly the chosen row")
        try checkEqual(AccountBinder.status(for: candidateB, in: settings), .available, "row B must remain available")
        if case let .configured(detail) = AccountBinder.status(for: candidateA, in: settings) {
            try check(detail.contains("工作") || detail.contains("OpenCode"), "configured detail")
        } else {
            throw AccountScenarioFailure.failed("row A must be configured after binding")
        }

        let second = AccountBinder.bind(
            candidateB,
            into: &settings,
            readKey: { _, credentialID in
                readRows.append(credentialID)
                return "key-b"
            }
        )
        guard case let .bound(.openCodeGo(idB)) = second else {
            throw AccountScenarioFailure.failed("row B did not bind: \(second)")
        }
        try checkEqual(readRows, ["row-a", "row-b"], "each binding reads its own row")
        try checkEqual(settings.openCodeGoAccounts.count, 2, "both rows must be persisted")
        try check(idA != idB, "rows must have distinct account UUIDs")
        let accountA = settings.openCodeAccount(id: idA)
        let accountB = settings.openCodeAccount(id: idB)
        try checkEqual(accountA?.credentialID, "row-a", "row A identity")
        try checkEqual(accountB?.credentialID, "row-b", "row B identity")
        try check(accountA?.sourceIdentity != accountB?.sourceIdentity, "row identities must differ")
        try check(QuotaEngine.openCodeFileDuplicates(in: settings.openCodeGoAccounts).isEmpty, "different rows are not duplicates")

        let targets = QuotaEngine.makeTargets(
            settings: settings,
            openCodeKeys: [
                idA: .available(generation: "generation-a"),
                idB: .available(generation: "generation-b")
            ]
        ).filter { target in
            if case .openCodeGo = target.kind { return true }
            return false
        }
        try checkEqual(targets.count, 2, "two quota targets")
        try checkEqual(Set(targets.map(\.fingerprint)).count, 2, "two cache identities")
        try check(targets.allSatisfy { $0.configurationNote == nil }, "both rows are configured")
        try checkEqual(AccountDiscoveryController.deduped([candidateA, candidateB]).count, 2, "candidate dedupe")

        // A write to another row changes the database file's size/mtime. That
        // must not invalidate a row whose own identity did not change.
        let generationA1 = QuotaIdentity.fileGeneration(
            path: database.path,
            fileIdentity: "db-mtime-1",
            credentialID: "row-a"
        )
        let generationA2 = QuotaIdentity.fileGeneration(
            path: database.path,
            fileIdentity: "db-mtime-2",
            credentialID: "row-a"
        )
        let generationB = QuotaIdentity.fileGeneration(
            path: database.path,
            fileIdentity: "db-mtime-1",
            credentialID: "row-b"
        )
        try checkEqual(generationA1, generationA2, "database mtime must not rotate a row identity")
        try check(generationA1 != generationB, "different rows have different identities")
    }

    static func realDatabaseRows() async throws {
        let sandbox = try AccountSandbox()
        defer { sandbox.cleanup() }
        let home = sandbox.root.appendingPathComponent("home", isDirectory: true)
        let dataHome = home.appendingPathComponent(".local/share", isDirectory: true)
        let dataRoot = dataHome.appendingPathComponent("opencode", isDirectory: true)
        for directory in [home, dataHome, dataRoot] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        let database = dataRoot.appendingPathComponent("opencode.db", isDirectory: false)
        try sandbox.createCredentialDatabase(
            at: database,
            rows: [
                ("row-a", "工作", #"{"type":"key","key":"synthetic-key-a"}"#),
                ("row-b", "个人", #"{"type":"key","key":"synthetic-key-b"}"#)
            ]
        )

        // A custom `OPENCODE_DB` can live at any path and file name. The
        // metadata-only enumerator must still offer the concrete rows without
        // touching the key column.
        let customDirectory = sandbox.root.appendingPathComponent("custom", isDirectory: true)
        try FileManager.default.createDirectory(
            at: customDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let customDatabase = customDirectory.appendingPathComponent("opencode-custom.db", isDirectory: false)
        try FileManager.default.copyItem(at: database, to: customDatabase)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: customDatabase.path)
        let customCandidates = try OpenCodeDatabaseEnumerator.candidates(at: customDatabase)
        try checkEqual(customCandidates.count, 2, "custom database rows")
        try checkEqual(Set(customCandidates.compactMap(\.credentialID)), ["row-a", "row-b"], "custom row IDs")
        var customSettings = AppSettings()
        guard let customCandidate = customCandidates.first(where: { $0.credentialID == "row-b" }),
              case .bound(.openCodeGo(let customAccountID)) = AccountBinder.bind(customCandidate, into: &customSettings) else {
            throw AccountScenarioFailure.failed("custom database row did not bind")
        }
        try checkEqual(customSettings.openCodeAccount(id: customAccountID)?.credentialID, "row-b", "custom row binding")

        // The settings picker path must resolve the same custom file without
        // an official data-directory layout.
        let pickerModel = try sandbox.makeModel(
            settings: AppSettings(),
            probe: sandbox.probe { _, _ in "synthetic-key" }
        )
        let pickerCandidates = await pickerModel.model.discoveredOpenCodeCandidates(for: customDatabase)
        try checkEqual(pickerCandidates.count, 2, "manual picker resolves custom database")

        let discovery = LocalAccountDiscovery(environment: ["XDG_DATA_HOME": dataHome.path])
        let found = await discovery.discover(in: home).filter { $0.provider == .openCodeGo }
        try checkEqual(found.count, 2, "discovery must project two rows")
        try checkEqual(Set(found.compactMap(\.credentialID)), ["row-a", "row-b"], "row IDs")
        guard let candidateA = found.first(where: { $0.credentialID == "row-a" }),
              let candidateB = found.first(where: { $0.credentialID == "row-b" }) else {
            throw AccountScenarioFailure.failed("discovery did not return both rows")
        }

        var settings = AppSettings()
        guard case .bound(.openCodeGo(let idA)) = AccountBinder.bind(candidateA, into: &settings) else {
            throw AccountScenarioFailure.failed("row A did not bind")
        }
        guard case .bound(.openCodeGo(let idB)) = AccountBinder.bind(candidateB, into: &settings) else {
            throw AccountScenarioFailure.failed("row B did not bind")
        }
        try check(idA != idB, "distinct account IDs")

        let probe = AccountCredentialProbe(
            keychainStatus: { _ in .notSaved },
            fileIdentity: { AccountCredentials.identity(atPath: $0) },
            readFileKey: { path, credentialID in
                try AccountCredentials.readOpenCodeGoKey(atPath: path, credentialID: credentialID)
            }
        )
        let environment = try sandbox.makeModel(settings: settings, probe: probe)
        let accountA = environment.store.settings.openCodeAccount(id: idA)
        let accountB = environment.store.settings.openCodeAccount(id: idB)
        guard let accountA, let accountB else {
            throw AccountScenarioFailure.failed("bound accounts missing")
        }
        try checkEqual(
            environment.model.lookupOpenCodeKey(for: accountA),
            .found("synthetic-key-a"),
            "row A reads its own key"
        )
        try checkEqual(
            environment.model.lookupOpenCodeKey(for: accountB),
            .found("synthetic-key-b"),
            "row B reads its own key"
        )

        // Two rows make an ID-less read ambiguous; the reader must refuse to
        // guess instead of following the active row.
        var ambiguousError: LocalAccountDiscoveryError?
        do {
            _ = try LocalAccountDiscovery.openCodeGoKey(from: database, credentialID: nil)
        } catch let error as LocalAccountDiscoveryError {
            ambiguousError = error
        }
        try checkEqual(ambiguousError, .credentialSelectionRequired, "ID-less multi-row read is rejected")

        try sandbox.deleteCredential("row-a", from: database)
        try checkEqual(
            environment.model.lookupOpenCodeKey(for: accountA),
            OpenCodeKeyLookup.unreadable(errSecDecode),
            "deleted row A fails closed"
        )
        try checkEqual(
            environment.model.lookupOpenCodeKey(for: accountB),
            .found("synthetic-key-b"),
            "row B still reads its own key"
        )
        var missingError: LocalAccountDiscoveryError?
        do {
            _ = try LocalAccountDiscovery.openCodeGoKey(from: database, credentialID: "row-a")
        } catch let error as LocalAccountDiscoveryError {
            missingError = error
        }
        try checkEqual(missingError, .missingCredential, "deleted row A is missing")
    }

    static func deleteOneRow() throws {
        let sandbox = try AccountSandbox()
        defer { sandbox.cleanup() }
        let database = try sandbox.makeDatabase("opencode.db")
        let accountA = OpenCodeGoAccount(
            label: "A",
            keySource: .file(path: database.path),
            credentialID: "row-a"
        )
        let accountB = OpenCodeGoAccount(
            label: "B",
            keySource: .file(path: database.path),
            credentialID: "row-b"
        )
        var settings = AppSettings()
        settings.openCodeGoAccounts = [accountA, accountB]
        let environment = try sandbox.makeModel(settings: settings, probe: sandbox.probe { _, _ in "synthetic-key" })
        let targetA = environment.quota.targets.first { $0.accountID == accountA.id }
        let targetB = environment.quota.targets.first { $0.accountID == accountB.id }
        guard let targetA, let targetB else {
            throw AccountScenarioFailure.failed("expected two OpenCode targets")
        }
        let entry = CachedQuotaEntry(
            fetchedAt: Date(timeIntervalSince1970: 100),
            windows: [QuotaWindow(label: "rolling", remainingPercent: 50)],
            identity: targetA.fingerprint
        )
        environment.cache.store(entry, for: targetA.cacheKey)
        environment.cache.store(
            CachedQuotaEntry(
                fetchedAt: entry.fetchedAt,
                windows: entry.windows,
                identity: targetB.fingerprint
            ),
            for: targetB.cacheKey
        )
        try check(environment.cache.entry(for: targetA.cacheKey) != nil, "cache A seeded")
        try check(environment.cache.entry(for: targetB.cacheKey) != nil, "cache B seeded")

        try environment.model.removeOpenCodeAccount(id: accountA.id)
        try checkEqual(environment.store.settings.openCodeGoAccounts.map(\.id), [accountB.id], "only row A removed")
        try checkEqual(environment.quota.targets.count, 1, "only row B target remains")
        try checkEqual(environment.quota.targets.first?.accountID, accountB.id, "remaining target is row B")
        try check(environment.cache.entry(for: targetA.cacheKey) == nil, "row A cache removed")
        try check(environment.cache.entry(for: targetB.cacheKey) != nil, "row B cache retained")
    }

    static func missingRowFailsClosed() throws {
        let sandbox = try AccountSandbox()
        defer { sandbox.cleanup() }
        let database = try sandbox.makeDatabase("opencode.db")
        let account = OpenCodeGoAccount(
            label: "A",
            keySource: .file(path: database.path),
            credentialID: "row-a"
        )
        let ambiguous = OpenCodeGoAccount(
            label: "legacy whole database",
            keySource: .file(path: database.path),
            credentialID: nil
        )
        var settings = AppSettings()
        settings.openCodeGoAccounts = [account]
        var reads: [(String, String?)] = []
        let environment = try sandbox.makeModel(
            settings: settings,
            probe: sandbox.probe { path, credentialID in
                reads.append((path, credentialID))
                throw LocalAccountDiscoveryError.missingCredential
            }
        )
        let lookup = environment.model.lookupOpenCodeKey(for: account)
        try checkEqual(lookup, OpenCodeKeyLookup.unreadable(errSecDecode), "missing row must fail closed")
        try checkEqual(reads.count, 1, "exactly one explicit-row read")
        try checkEqual(reads.first?.1, "row-a", "read must use the bound row")
        try checkEqual(PathChecks.canonical(reads.first?.0 ?? ""), PathChecks.canonical(database.path), "read path")

        // A persisted whole-database binding has no row identity. It must not
        // read the database at all, because that would follow the active row.
        let ambiguousLookup = environment.model.lookupOpenCodeKey(for: ambiguous)
        try checkEqual(ambiguousLookup, OpenCodeKeyLookup.unreadable(errSecDecode), "ambiguous database binding fails closed")
        try checkEqual(reads.count, 1, "ambiguous binding must not read any key")
    }

    static func sourceUpdateIsTransactional() throws {
        let sandbox = try AccountSandbox()
        defer { sandbox.cleanup() }
        let oldDatabase = try sandbox.makeDatabase("old/opencode.db")
        let newDatabase = try sandbox.makeDatabase("new/opencode.db")
        let account = OpenCodeGoAccount(
            label: "A",
            keySource: .file(path: oldDatabase.path),
            credentialID: "row-old"
        )
        var settings = AppSettings()
        settings.openCodeGoAccounts = [account]
        var failNewRowOnce = true
        let environment = try sandbox.makeModel(
            settings: settings,
            probe: sandbox.probe { _, credentialID in
                if credentialID == "row-new", failNewRowOnce {
                    failNewRowOnce = false
                    throw LocalAccountDiscoveryError.missingCredential
                }
                return "synthetic-key"
            }
        )

        var failure: AccountActionError?
        do {
            try environment.model.updateOpenCodeAccountSource(
                accountID: account.id,
                fileURL: newDatabase,
                credentialID: "row-new"
            )
        } catch let error as AccountActionError {
            failure = error
        } catch {
            throw AccountScenarioFailure.failed("unexpected update error: \(error)")
        }
        try checkEqual(failure, .credentialRecordUnavailable, "missing new row must be reported")
        let unchanged = environment.store.settings.openCodeAccount(id: account.id)
        try checkEqual(unchanged?.keySource.filePath, oldDatabase.path, "old path retained")
        try checkEqual(unchanged?.credentialID, "row-old", "old row retained")

        // The same operation with a readable row succeeds and rotates only the
        // account's source identity.
        try environment.model.updateOpenCodeAccountSource(
            accountID: account.id,
            fileURL: newDatabase,
            credentialID: "row-new",
            label: "renamed"
        )
        let updated = environment.store.settings.openCodeAccount(id: account.id)
        try checkEqual(updated?.keySource.filePath, PathChecks.canonical(newDatabase.path), "new path persisted")
        try checkEqual(updated?.credentialID, "row-new", "new row persisted")
        try checkEqual(updated?.label, "renamed", "label persisted")
    }

    static func backoffIsPerAccount() async throws {
        let sandbox = try AccountSandbox()
        defer { sandbox.cleanup() }
        let database = try sandbox.makeDatabase("opencode.db")
        let accountA = OpenCodeGoAccount(
            label: "A",
            keySource: .file(path: database.path),
            credentialID: "row-a"
        )
        let accountB = OpenCodeGoAccount(
            label: "B",
            keySource: .file(path: database.path),
            credentialID: "row-b"
        )
        var settings = AppSettings()
        settings.openCodeGoAccounts = [accountA, accountB]
        let probe = sandbox.probe { _, credentialID in
            credentialID == "row-a" ? "key-a" : "key-b"
        }
        let cache = try sandbox.makeCache()
        let fetcher = QuotaFetcher(
            codexWindows: { _, _ in [] },
            antigravity: { _ in [] },
            openCodeGo: { key in
                if key == "key-a" { throw QuotaFailure.unavailable }
                return [QuotaWindow(label: "rolling", remainingPercent: 42)]
            }
        )
        let quota = QuotaEngine(cache: cache, fetcher: fetcher)
        let model = sandbox.makeModel(
            settings: settings,
            probe: probe,
            cache: cache,
            quota: quota
        )
        try checkEqual(quota.targets.count, 2, "two targets")
        guard let targetA = quota.targets.first(where: { $0.accountID == accountA.id }),
              let targetB = quota.targets.first(where: { $0.accountID == accountB.id }) else {
            throw AccountScenarioFailure.failed("missing account target")
        }

        quota.refresh(targetID: targetA.id)
        let failed = await waitFor {
            if case .failed = quota.state(for: targetA).phase { return true }
            return false
        }
        try check(failed, "row A should fail")
        try checkEqual(quota.state(for: targetB).failureCount, 0, "row B must not inherit row A's failure")
        try checkEqual(quota.state(for: targetB).phase, .idle, "row B stays idle")
        try check(quota.retryNotBefore(for: targetB) == nil, "row B has no backoff")

        quota.refresh(targetID: targetB.id)
        let loaded = await waitFor { quota.state(for: targetB).fetchedAt != nil }
        try check(loaded, "row B should refresh")
        try checkEqual(quota.state(for: targetB).windows.count, 1, "row B windows")
        _ = model
    }

    // MARK: - Codex reset credits

    static func codexResetCreditsCache() throws {
        let sandbox = try AccountSandbox()
        defer { sandbox.cleanup() }
        let cacheURL = sandbox.root.appendingPathComponent("quota-cache-reset-credits.json")
        let legacyIdentity = "codex|legacy"
        let legacy = """
        {"codex|legacy":{"fetchedAt":770000000,"windows":[{"label":"Codex · Primary 5-hour","remainingPercent":75}],"identity":"\(legacyIdentity)"}}
        """
        try Data(legacy.utf8).write(to: cacheURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)

        let cache = QuotaCacheStore(url: cacheURL)
        let loaded = cache.entry(for: "codex|legacy", identity: legacyIdentity)
        try check(loaded != nil, "cache entry written before reset-credit support must still load")
        try check(loaded?.resetCredits == nil, "an old entry means unknown credits, not zero credits")
        try check(loaded?.codexPlan == nil, "old entries have no subscription tier")

        let credits = CodexResetCredits(
            availableCount: 2,
            credits: [
                CodexResetCredit(expiresAt: Date(timeIntervalSince1970: 1_900_000_000)),
                CodexResetCredit(expiresAt: nil)
            ]
        )
        let identity = "codex|new"
        cache.store(
            CachedQuotaEntry(
                fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
                windows: [QuotaWindow(label: "Codex · Primary 5-hour", remainingPercent: 50)],
                identity: identity,
                resetCredits: credits,
                codexPlan: .plus
            ),
            for: "codex|new"
        )

        let reloaded = QuotaCacheStore(url: cacheURL)
        try checkEqual(reloaded.entry(for: "codex|new", identity: identity)?.codexPlan, .plus, "plan round-trip")
        try checkEqual(
            reloaded.entry(for: "codex|new", identity: identity)?.resetCredits,
            credits,
            "reset credits must round-trip through the per-account cache"
        )
        try check(
            reloaded.entry(for: "codex|legacy", identity: legacyIdentity)?.resetCredits == nil,
            "legacy entry stays decodable after the schema gains a field"
        )

        let raw = try String(contentsOf: cacheURL, encoding: .utf8)
        try check(!raw.contains("RateLimitResetCredit_"), "opaque credit ids must never be cached")
        try check(!raw.contains("\"id\""), "no opaque id field may be cached")
        try check(!raw.contains("\"title\""), "backend display text must not be cached")
        try check(!raw.contains("\"description\""), "backend display text must not be cached")
    }

    static func codexResetCreditsRefresh() async throws {
        let sandbox = try AccountSandbox()
        defer { sandbox.cleanup() }

        let homeA = sandbox.root.appendingPathComponent("codex-a", isDirectory: true)
        let homeB = sandbox.root.appendingPathComponent("codex-b", isDirectory: true)
        for home in [homeA, homeB] {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        }
        let profileA = CodexProfile(name: "A", homePath: homeA.path, executablePath: "/usr/bin/true")
        let profileB = CodexProfile(name: "B", homePath: homeB.path, executablePath: "/usr/bin/true")
        var settings = AppSettings()
        settings.codexProfiles = [profileA, profileB]

        let creditsA = CodexResetCredits(
            availableCount: 2,
            credits: [
                CodexResetCredit(expiresAt: Date(timeIntervalSince1970: 1_900_000_000)),
                CodexResetCredit(expiresAt: nil)
            ]
        )
        let responses = LockedCodexResponses([
            .success(
                CodexQuotaSnapshot(
                    windows: [QuotaWindow(label: "Codex · Primary 5-hour", remainingPercent: 75)],
                    resetCredits: creditsA,
                    plan: .plus
                )
            ),
            .failure(.unavailable),
            .success(
                CodexQuotaSnapshot(
                    windows: [QuotaWindow(label: "Codex · Primary 5-hour", remainingPercent: 80)],
                    resetCredits: CodexResetCredits(availableCount: 2, credits: nil),
                    plan: .pro
                )
            ),
            .success(
                CodexQuotaSnapshot(
                    windows: [QuotaWindow(label: "Codex · Primary 5-hour", remainingPercent: 85)],
                    resetCredits: nil
                )
            )
        ])
        let fetcher = QuotaFetcher(
            codex: { _, home in
                if home.lastPathComponent == homeA.lastPathComponent {
                    return try responses.next().get()
                }
                return CodexQuotaSnapshot(
                    windows: [QuotaWindow(label: "Codex · Primary 5-hour", remainingPercent: 50)],
                    resetCredits: CodexResetCredits(availableCount: 0, credits: []),
                    plan: .go
                )
            },
            antigravity: { _ in [] },
            openCodeGo: { _ in [] }
        )
        let cache = try sandbox.makeCache()
        let quota = QuotaEngine(cache: cache, fetcher: fetcher)
        quota.update(settings: settings, hasOpenCodeGoKey: false)

        guard let targetA = quota.targets.first(where: { $0.accountID == profileA.id }),
              let targetB = quota.targets.first(where: { $0.accountID == profileB.id }) else {
            throw AccountScenarioFailure.failed("expected two Codex targets")
        }

        quota.refresh(targetID: targetA.id)
        try check(await waitFor { quota.state(for: targetA).fetchedAt != nil }, "account A refresh")
        try checkEqual(quota.state(for: targetA).resetCredits, creditsA, "account A reset credits")
        try checkEqual(
            cache.entry(for: targetA.cacheKey, identity: targetA.fingerprint)?.resetCredits,
            creditsA,
            "account A cache"
        )

        quota.refresh(targetID: targetB.id)
        try check(await waitFor { quota.state(for: targetB).fetchedAt != nil }, "account B refresh")
        try checkEqual(quota.state(for: targetB).resetCredits?.availableCount, 0, "account B count")
        try checkEqual(quota.state(for: targetB).resetCredits?.credits?.count, 0, "account B empty details")
        try check(quota.state(for: targetA).resetCredits == creditsA, "account B must not touch account A")
        try checkEqual(quota.state(for: targetA).codexPlan, .plus, "account A retains its plan")
        try checkEqual(quota.state(for: targetB).codexPlan, .go, "account B has its own plan")
        try checkEqual(
            cache.entry(for: targetB.cacheKey, identity: targetB.fingerprint)?.resetCredits?.credits?.count,
            0,
            "account B cache stays separate"
        )

        let restored = QuotaEngine(cache: cache, fetcher: fetcher)
        restored.update(settings: settings, hasOpenCodeGoKey: false)
        guard let restoredA = restored.targets.first(where: { $0.accountID == profileA.id }) else {
            throw AccountScenarioFailure.failed("expected a restored account A target")
        }
        try checkEqual(
            restored.state(for: restoredA).resetCredits,
            creditsA,
            "a restart restores reset credits from the per-account cache"
        )
        try checkEqual(restored.state(for: restoredA).codexPlan, .plus, "restart restores the account's plan")

        quota.refresh(targetID: targetA.id)
        let failed = await waitFor {
            if case .failed = quota.state(for: targetA).phase { return true }
            return false
        }
        try check(failed, "account A second refresh should fail")
        try checkEqual(quota.state(for: targetA).codexPlan, .plus, "failure retains the last observed plan")
        try checkEqual(
            quota.state(for: targetA).resetCredits,
            creditsA,
            "a failed refresh keeps the last known credits"
        )
        try checkEqual(
            cache.entry(for: targetA.cacheKey, identity: targetA.fingerprint)?.resetCredits,
            creditsA,
            "a failed refresh must not erase the cached credits"
        )

        quota.refresh(targetID: targetA.id)
        let countOnly = await waitFor {
            quota.state(for: targetA).phase == .idle
                && quota.state(for: targetA).resetCredits?.availableCount == 2
                && quota.state(for: targetA).resetCredits?.credits == nil
        }
        try check(countOnly, "a detail-less read keeps the official count but no rows")
        try checkEqual(quota.state(for: targetA).codexPlan, .pro, "successful refresh replaces the plan")
        try checkEqual(quota.state(for: targetA).windows.first?.remainingPercent, 80, "windows stay complete")
        try checkEqual(
            cache.entry(for: targetA.cacheKey, identity: targetA.fingerprint)?.resetCredits?.availableCount,
            2,
            "count-only summary is cached"
        )
        try check(
            cache.entry(for: targetA.cacheKey, identity: targetA.fingerprint)?.resetCredits?.credits == nil,
            "detail rows stay unknown, not empty"
        )

        quota.refresh(targetID: targetA.id)
        let cleared = await waitFor {
            quota.state(for: targetA).phase == .idle
                && quota.state(for: targetA).resetCredits == nil
        }
        try check(cleared, "a successful read without credits must clear them")
        try check(quota.state(for: targetA).codexPlan == nil, "success without a plan clears the old one")
        try check(
            cache.entry(for: targetA.cacheKey, identity: targetA.fingerprint)?.resetCredits == nil,
            "the cache must clear along with the state"
        )
    }

    // MARK: - Antigravity

    static func antigravitySnapshots() throws {
        let sandbox = try AccountSandbox()
        defer { sandbox.cleanup() }
        let payload = """
        {
          "status": "SUCCESS",
          "data": {
            "groups": [{
              "display_name": "Gemini",
              "buckets": [{
                "display_name": "5h",
                "remaining_fraction": 0.625
              }]
            }]
          }
        }
        """
        let file = try sandbox.write("agy-usage.json", payload)
        let imported = try AntigravitySnapshotFactory.load(
            fileURL: file,
            label: "imported"
        )
        try checkEqual(imported.windows.count, 1, "imported window count")
        try checkEqual(imported.windows.first?.label, "Gemini · 5h", "imported label")
        try checkEqual(imported.windows.first?.remainingPercent, 62.5, "imported percent")
        try checkEqual(imported.filePath.map(PathChecks.canonical), PathChecks.canonical(file.path), "snapshot keeps source file")
        try check(imported.fileUpdatedAt != nil, "snapshot records file mtime")
        try check(imported.fileIdentity != nil, "snapshot records file identity")
        try check(imported.isOfflineSnapshot, "stored snapshot is offline")

        let cli = AntigravityCLIAccount(label: "current", executablePath: "/opt/homebrew/bin/agy")
        let firstCapture = Date(timeIntervalSince1970: 1_700_000_000)
        let secondCapture = firstCapture.addingTimeInterval(3_600)
        guard let capturedA = AntigravitySnapshotFactory.capture(
            from: cli,
            windows: imported.windows,
            capturedAt: firstCapture,
            label: "evening"
        ), let capturedB = AntigravitySnapshotFactory.capture(
            from: cli,
            windows: [QuotaWindow(label: "Gemini · weekly", remainingPercent: 80)],
            capturedAt: secondCapture,
            label: "later"
        ) else {
            throw AccountScenarioFailure.failed("capture returned nil")
        }
        try checkEqual(capturedA.capturedAt, firstCapture, "capture time is the fetch time")
        try checkEqual(capturedA.capturedFromAccountID, cli.id, "capture provenance")
        try check(capturedA.filePath == nil, "live capture is not a file copy")

        var settings = AppSettings()
        settings.antigravityCLI = cli
        settings.antigravitySnapshots = [imported, capturedA, capturedB]
        let targets = QuotaEngine.makeTargets(settings: settings, openCodeKeys: [:])
            .filter { target in
                if case .antigravity = target.kind { return true }
                return false
            }
        let live = targets.filter { !$0.isSnapshot }
        let offline = targets.filter(\.isSnapshot)
        try checkEqual(live.count, 1, "exactly one live Antigravity account")
        try checkEqual(offline.count, 3, "three offline snapshots")
        try check(live.first?.canManuallyRefresh == true, "live account can refresh")
        try check(offline.allSatisfy { !$0.canManuallyRefresh }, "snapshots never refresh")
        try check(offline.allSatisfy { $0.profileName.contains("·") }, "snapshot titles carry their capture time")
        try check(offline.allSatisfy { $0.sourceDetail?.contains("离线快照") == true }, "snapshot provenance")

        let cache = try sandbox.makeCache()
        let engine = QuotaEngine(cache: cache)
        engine.update(settings: settings, openCodeKeys: [:])
        guard let importedTarget = engine.targets.first(where: { $0.accountID == imported.id }) else {
            throw AccountScenarioFailure.failed("imported snapshot target missing")
        }
        let state = engine.state(for: importedTarget)
        try checkEqual(state.windows.count, 1, "snapshot state windows")
        try checkEqual(state.fetchedAt, imported.capturedAt, "snapshot state time")
        engine.refresh(targetID: importedTarget.id)
        try checkEqual(engine.state(for: importedTarget).windows.count, 1, "refresh is a no-op for snapshots")

        // Importing the same file twice is rejected before any key read.
        let environment = try sandbox.makeModel(
            settings: AppSettings(),
            probe: sandbox.probe { _, _ in
                throw LocalAccountDiscoveryError.unreadable
            }
        )
        _ = try environment.model.importAntigravitySnapshot(fileURL: file, label: "first")
        var duplicate: AccountActionError?
        do {
            _ = try environment.model.importAntigravitySnapshot(fileURL: file, label: "second")
        } catch let error as AccountActionError {
            duplicate = error
        }
        if case .duplicateSnapshot = duplicate {
            // expected
        } else {
            throw AccountScenarioFailure.failed("duplicate snapshot was not rejected")
        }
    }

    // MARK: - Codex

    static func codexRequiresPrivateHome() throws {
        let sandbox = try AccountSandbox()
        defer { sandbox.cleanup() }
        let home = sandbox.root.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path)

        var profile = CodexProfile(
            name: "work",
            homePath: home.path,
            executablePath: "/usr/bin/true"
        )
        var settings = AppSettings()
        settings.codexProfiles = [profile]
        var targets = QuotaEngine.makeTargets(settings: settings, openCodeKeys: [:])
        var note = targets.first?.configurationNote ?? ""
        try check(note.contains("权限"), "0755 home must be rejected, got: \(note)")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        profile.homePath = home.path
        settings.codexProfiles = [profile]
        targets = QuotaEngine.makeTargets(settings: settings, openCodeKeys: [:])
        note = targets.first?.configurationNote ?? ""
        try check(note.isEmpty, "0700 home must be accepted, got: \(note)")
        try checkEqual(QuotaEngine.backoff(failureCount: 1), 30, "first backoff")
        try checkEqual(QuotaEngine.backoff(failureCount: 7), 900, "backoff cap")
    }

    // MARK: - Async helper

    @MainActor
    private static func waitFor(
        timeout: TimeInterval = 5,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }
}

// MARK: - Fixtures

private final class LockedCodexResponses: @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [Result<CodexQuotaSnapshot, QuotaFailure>]

    init(_ responses: [Result<CodexQuotaSnapshot, QuotaFailure>]) {
        self.responses = responses
    }

    func next() -> Result<CodexQuotaSnapshot, QuotaFailure> {
        lock.lock()
        defer { lock.unlock() }
        guard !responses.isEmpty else { return .failure(.invalidResponse) }
        return responses.removeFirst()
    }
}

/// In-memory `UserDefaults`. It never writes to the user's preferences; only
/// the overridden accessors are used by `SettingsStore` and the generation
/// store.
private final class MemoryDefaults: UserDefaults {
    private var storage: [String: Any] = [:]

    init() {
        super.init(suiteName: "AICopilotAccountTests-\(UUID().uuidString)")!
    }

    override func object(forKey defaultName: String) -> Any? {
        storage[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        if let value {
            storage[defaultName] = value
        } else {
            storage.removeValue(forKey: defaultName)
        }
    }

    override func removeObject(forKey defaultName: String) {
        storage.removeValue(forKey: defaultName)
    }

    override func string(forKey defaultName: String) -> String? {
        storage[defaultName] as? String
    }

    override func data(forKey defaultName: String) -> Data? {
        storage[defaultName] as? Data
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

@MainActor
private final class AccountSandbox {
    let root: URL
    private let defaults = MemoryDefaults()
    private var cacheCounter = 0

    init() throws {
        root = URL(
            fileURLWithPath: "/private/tmp/AICopilotAccountTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ relative: String, _ contents: String) throws -> URL {
        let url = root.appendingPathComponent(relative, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data(contents.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    func makeDatabase(_ relative: String) throws -> URL {
        let url = root.appendingPathComponent(relative, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let header = Data("SQLite format 3\u{0}".utf8)
        try header.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    func createCredentialDatabase(
        at url: URL,
        rows: [(id: String, label: String, value: String)]
    ) throws {
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let openResult = sqlite3_open_v2(url.path, &database, flags, nil)
        guard openResult == SQLITE_OK, let database else {
            throw AccountScenarioFailure.failed("sqlite open failed: \(openResult)")
        }
        defer { _ = sqlite3_close(database) }
        try execSQL(
            """
            CREATE TABLE credential (
                id TEXT PRIMARY KEY NOT NULL,
                integration_id TEXT NOT NULL,
                label TEXT NOT NULL,
                value TEXT NOT NULL,
                active INTEGER NOT NULL DEFAULT 0,
                time_created INTEGER NOT NULL DEFAULT 0
            )
            """,
            in: database
        )
        let insert = "INSERT INTO credential (id, integration_id, label, value, active, time_created) VALUES (?, 'opencode-go', ?, ?, 0, 0)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, insert, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw AccountScenarioFailure.failed("sqlite prepare failed")
        }
        defer { _ = sqlite3_finalize(statement) }
        for row in rows {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            bindText(row.id, at: 1, in: statement)
            bindText(row.label, at: 2, in: statement)
            bindText(row.value, at: 3, in: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw AccountScenarioFailure.failed("sqlite insert failed")
            }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func deleteCredential(_ id: String, from url: URL) throws {
        var database: OpaquePointer?
        let openResult = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil)
        guard openResult == SQLITE_OK, let database else {
            throw AccountScenarioFailure.failed("sqlite open failed: \(openResult)")
        }
        defer { _ = sqlite3_close(database) }
        let sql = "DELETE FROM credential WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw AccountScenarioFailure.failed("sqlite prepare failed")
        }
        defer { _ = sqlite3_finalize(statement) }
        bindText(id, at: 1, in: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw AccountScenarioFailure.failed("sqlite delete failed")
        }
    }

    private func execSQL(_ sql: String, in database: OpaquePointer) throws {
        var message: UnsafeMutablePointer<Int8>?
        let result = sqlite3_exec(database, sql, nil, nil, &message)
        guard result == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? "sqlite error"
            sqlite3_free(message)
            throw AccountScenarioFailure.failed(detail)
        }
    }

    private func bindText(_ value: String, at index: Int32, in statement: OpaquePointer) {
        value.withCString { pointer in
            _ = sqlite3_bind_text(statement, index, pointer, -1, sqliteTransient)
        }
    }

    func makeCache() throws -> QuotaCacheStore {
        cacheCounter += 1
        return QuotaCacheStore(url: root.appendingPathComponent("quota-cache-\(cacheCounter).json"))
    }

    func probe(
        read: @escaping (String, String?) throws -> String
    ) -> AccountCredentialProbe {
        AccountCredentialProbe(
            keychainStatus: { _ in .notSaved },
            fileIdentity: { _ in
                FileCredentialIdentity(
                    device: 1,
                    inode: 2,
                    size: 3,
                    modifiedAt: Date(timeIntervalSince1970: 1)
                )
            },
            readFileKey: read
        )
    }

    struct Environment {
        let model: AppModel
        let store: SettingsStore
        let quota: QuotaEngine
        let cache: QuotaCacheStore
    }

    func makeModel(
        settings: AppSettings,
        probe: AccountCredentialProbe
    ) throws -> Environment {
        let cache = try makeCache()
        let quota = QuotaEngine(cache: cache)
        return makeModel(settings: settings, probe: probe, cache: cache, quota: quota)
    }

    func makeModel(
        settings: AppSettings,
        probe: AccountCredentialProbe,
        cache: QuotaCacheStore,
        quota: QuotaEngine
    ) -> Environment {
        let store = SettingsStore(
            defaults: defaults,
            key: "account-tests.settings.v2",
            legacyKey: "account-tests.settings.v1"
        )
        let model = AppModel(
            settingsStore: store,
            quota: quota,
            discovery: AccountDiscoveryController(home: root),
            probe: probe,
            generationStore: OpenCodeKeyGenerationStore(
                defaults: defaults,
                key: "account-tests.generation",
                accountPrefix: "account-tests.generation."
            )
        )
        // Publish after the model installed its change observer so key states
        // and quota targets are rebuilt exactly as in the app.
        store.settings = settings
        return Environment(model: model, store: store, quota: quota, cache: cache)
    }
}
