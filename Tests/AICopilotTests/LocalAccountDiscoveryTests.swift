import Foundation
import SQLite3
import XCTest
@testable import AICopilot

private struct CredentialRow {
    enum Kind {
        case key(String)
        case oauth
        case external
    }

    let id: String
    let integrationID: String
    let label: String
    let kind: Kind
    let active: Bool
    let created: Int64

    init(
        id: String,
        integrationID: String,
        label: String,
        kind: Kind,
        active: Bool,
        created: Int64
    ) {
        self.id = id
        self.integrationID = integrationID
        self.label = label
        self.kind = kind
        self.active = active
        self.created = created
    }

    var jsonValue: String {
        switch kind {
        case .key(let key):
            return #"{"type":"key","key":"\#(key)"}"#
        case .oauth:
            return #"{"type":"oauth","methodID":"device","refresh":"synthetic-refresh","access":"synthetic-access","expires":0}"#
        case .external:
            return #"{"type":"external","methodID":"env"}"#
        }
    }
}

private enum FixtureError: Error {
    case sqlite(Int32)
}

private final class DiscoveryFixture {
    let root: URL
    let home: URL

    init() throws {
        root = URL(
            fileURLWithPath: "/private/tmp/AICopilotLocalAccountDiscoveryTests-\(UUID().uuidString)",
            isDirectory: true
        )
        home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    /// Fixture paths are relative to `home`, because every discovery test
    /// feeds `home` to `LocalAccountDiscovery`. The sandbox `root` only exists
    /// to own cleanup and to provide an explicit non-file target.
    @discardableResult
    func createDirectory(_ relative: String, mode: Int = 0o700) throws -> URL {
        let url = home.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: mode]
        )
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    func writeFile(_ relative: String, _ contents: String = "", mode: Int = 0o600) throws -> URL {
        let url = home.appendingPathComponent(relative, isDirectory: false)
        try prepareParent(of: url)
        try Data(contents.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    func writeData(_ relative: String, _ data: Data, mode: Int = 0o600) throws -> URL {
        let url = home.appendingPathComponent(relative, isDirectory: false)
        try prepareParent(of: url)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    func writeExecutable(_ relative: String, _ script: String = "#!/bin/sh\nexit 0\n") throws -> URL {
        try writeFile(relative, script, mode: 0o755)
    }

    @discardableResult
    func makeSymlink(_ relative: String, to target: URL) throws -> URL {
        let url = home.appendingPathComponent(relative, isDirectory: false)
        try prepareParent(of: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        return url
    }

    @discardableResult
    func makeHardLink(_ relative: String, to target: URL) throws -> URL {
        let url = home.appendingPathComponent(relative, isDirectory: false)
        try prepareParent(of: url)
        try FileManager.default.linkItem(at: target, to: url)
        return url
    }

    func setMode(_ url: URL, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func prepareParent(of url: URL) throws {
        let parent = url.deletingLastPathComponent()
        guard !FileManager.default.fileExists(atPath: parent.path) else { return }
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
}

private let credentialTableSQL = """
CREATE TABLE credential (
  id TEXT PRIMARY KEY,
  integration_id TEXT,
  label TEXT NOT NULL,
  value TEXT NOT NULL,
  connector_id TEXT,
  method_id TEXT,
  active INTEGER,
  time_created INTEGER NOT NULL,
  time_updated INTEGER NOT NULL
);
"""

private func executeSQL(_ database: OpaquePointer, _ sql: String) -> Int32 {
    var error: UnsafeMutablePointer<CChar>?
    let result = sql.withCString { pointer in
        sqlite3_exec(database, pointer, nil, nil, &error)
    }
    if let error {
        sqlite3_free(error)
    }
    return result
}

private func insertCredentials(_ rows: [CredentialRow], into database: OpaquePointer) throws {
    let sql = """
    INSERT INTO credential
      (id, integration_id, label, value, active, time_created, time_updated)
    VALUES (?, ?, ?, ?, ?, ?, ?)
    """
    var statement: OpaquePointer?
    let prepareResult = sql.withCString { pointer in
        sqlite3_prepare_v2(database, pointer, -1, &statement, nil)
    }
    guard prepareResult == SQLITE_OK, let statement else {
        throw FixtureError.sqlite(prepareResult)
    }
    defer { _ = sqlite3_finalize(statement) }

    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for row in rows {
        defer {
            _ = sqlite3_reset(statement)
            _ = sqlite3_clear_bindings(statement)
        }

        row.id.withCString { sqlite3_bind_text(statement, 1, $0, -1, transient) }
        row.integrationID.withCString { sqlite3_bind_text(statement, 2, $0, -1, transient) }
        row.label.withCString { sqlite3_bind_text(statement, 3, $0, -1, transient) }
        row.jsonValue.withCString { sqlite3_bind_text(statement, 4, $0, -1, transient) }
        sqlite3_bind_int(statement, 5, row.active ? 1 : 0)
        sqlite3_bind_int64(statement, 6, row.created)
        sqlite3_bind_int64(statement, 7, row.created)

        let stepResult = sqlite3_step(statement)
        guard stepResult == SQLITE_DONE else {
            throw FixtureError.sqlite(stepResult)
        }
    }
}

@discardableResult
private func makeSQLiteDatabase(
    at url: URL,
    statements: [String],
    credentials: [CredentialRow] = []
) throws -> URL {
    var database: OpaquePointer?
    let openResult = url.path.withCString { pointer in
        sqlite3_open(pointer, &database)
    }
    guard openResult == SQLITE_OK, let database else {
        if let database { _ = sqlite3_close(database) }
        throw FixtureError.sqlite(openResult)
    }
    defer { _ = sqlite3_close(database) }

    for statement in statements {
        let result = executeSQL(database, statement)
        guard result == SQLITE_OK else { throw FixtureError.sqlite(result) }
    }
    if !credentials.isEmpty {
        try insertCredentials(credentials, into: database)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    return url
}

final class LocalAccountDiscoveryTests: XCTestCase {
    private var fixture: DiscoveryFixture!

    override func setUpWithError() throws {
        fixture = try DiscoveryFixture()
    }

    override func tearDown() {
        fixture = nil
    }

    private var testEnvironment: [String: String] {
        ["HOME": fixture.home.path]
    }

    private func readKey(_ url: URL, credentialID: String? = nil) throws -> String {
        try LocalAccountDiscovery.openCodeGoKey(
            from: url,
            home: fixture.home,
            environment: testEnvironment,
            credentialID: credentialID
        )
    }

    private func readLegacyKey(_ url: URL) throws -> String {
        try readKey(url)
    }

    private func assertDiscoveryError(
        _ expected: LocalAccountDiscoveryError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> String
    ) {
        do {
            _ = try body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as LocalAccountDiscoveryError {
            XCTAssertEqual(error, expected, file: file, line: line)
            XCTAssertFalse((error.errorDescription ?? "").contains("secret"), file: file, line: line)
        } catch {
            XCTFail("Expected LocalAccountDiscoveryError, got \(error)", file: file, line: line)
        }
    }

    private func makeOpenCodeDatabase(
        _ relativeDirectory: String,
        rows: [CredentialRow],
        statements: [String] = [credentialTableSQL]
    ) throws -> URL {
        let directory = try fixture.createDirectory(relativeDirectory, mode: 0o700)
        let database = directory.appendingPathComponent("opencode.db", isDirectory: false)
        return try makeSQLiteDatabase(at: database, statements: statements, credentials: rows)
    }

    // MARK: - Codex

    func testCodexDiscoversDedicatedHomeWithoutOpeningCredential() async throws {
        _ = try fixture.createDirectory(".aicopilot", mode: 0o700)
        let work = try fixture.createDirectory(".aicopilot/codex-work", mode: 0o700)
        _ = try fixture.writeFile(
            ".aicopilot/codex-work/auth.json",
            "this-is-not-json-and-must-not-be-read",
            mode: 0o000
        )
        _ = try fixture.writeFile(
            ".aicopilot/codex-work/work.config.toml",
            "model = \"gpt-5\"\n",
            mode: 0o600
        )
        _ = try fixture.createDirectory(".local/bin", mode: 0o755)
        _ = try fixture.writeExecutable(".local/bin/codex")

        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        let candidates = await discovery.discover(in: fixture.home)

        XCTAssertEqual(candidates.count, 1)
        guard let candidate = candidates.first else { return XCTFail("Missing Codex candidate") }
        XCTAssertEqual(candidate.provider, .codex)
        XCTAssertEqual(candidate.label, "codex-work")
        XCTAssertEqual(candidate.sourceURL, work.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(candidate.executableURL?.lastPathComponent, "codex")
        XCTAssertNil(candidate.credentialID)
        XCTAssertFalse(candidate.id.contains("codex-work"))
        XCTAssertFalse(candidate.id.contains("must-not-be-read"))
        XCTAssertFalse(String(describing: candidate).contains("must-not-be-read"))
    }

    func testCodexRejectsUnsafeHomesAndMarkers() async throws {
        _ = try fixture.createDirectory(".aicopilot", mode: 0o700)
        _ = try fixture.createDirectory(".aicopilot/codex-work-ok", mode: 0o700)
        _ = try fixture.writeFile(".aicopilot/codex-work-ok/auth.json", "{}", mode: 0o600)

        _ = try fixture.createDirectory(".aicopilot/codex-perms", mode: 0o755)
        _ = try fixture.writeFile(".aicopilot/codex-perms/auth.json", "{}", mode: 0o600)

        _ = try fixture.createDirectory(".aicopilot/codex-config", mode: 0o700)
        _ = try fixture.writeFile(".aicopilot/codex-config/auth.json", "{}", mode: 0o600)
        _ = try fixture.writeFile(".aicopilot/codex-config/config.toml", "", mode: 0o600)

        _ = try fixture.createDirectory(".aicopilot/codex-hooks", mode: 0o700)
        _ = try fixture.writeFile(".aicopilot/codex-hooks/auth.json", "{}", mode: 0o600)
        _ = try fixture.writeFile(".aicopilot/codex-hooks/hooks.json", "{}", mode: 0o600)

        _ = try fixture.createDirectory(".aicopilot/codex-no-marker", mode: 0o700)

        _ = try fixture.createDirectory(".aicopilot/codex-backup", mode: 0o700)
        _ = try fixture.writeFile(".aicopilot/codex-backup/auth.json", "{}", mode: 0o600)

        _ = try fixture.createDirectory(".aicopilot/codex-cc-switch", mode: 0o700)
        _ = try fixture.writeFile(".aicopilot/codex-cc-switch/auth.json", "{}", mode: 0o600)

        _ = try fixture.createDirectory(".aicopilot/codex-mode-auth", mode: 0o700)
        _ = try fixture.writeFile(".aicopilot/codex-mode-auth/auth.json", "{}", mode: 0o644)

        _ = try fixture.createDirectory(".codex", mode: 0o700)
        _ = try fixture.writeFile(".codex/auth.json", "{}", mode: 0o600)
        try fixture.makeSymlink(
            ".aicopilot/codex-symlink-dir",
            to: fixture.home.appendingPathComponent(".codex", isDirectory: true)
        )

        _ = try fixture.createDirectory(".aicopilot/codex-auth-link", mode: 0o700)
        let outsideAuth = try fixture.writeFile("outside-auth.json", "{}", mode: 0o600)
        try fixture.makeSymlink(".aicopilot/codex-auth-link/auth.json", to: outsideAuth)

        _ = try fixture.createDirectory(".aicopilot/codex-auth-hardlink", mode: 0o700)
        let hardLinkSource = try fixture.writeFile("hardlink-source.json", "{}", mode: 0o600)
        try fixture.makeHardLink(".aicopilot/codex-auth-hardlink/auth.json", to: hardLinkSource)

        _ = try fixture.createDirectory(".aicopilot/codex-active", mode: 0o700)
        _ = try fixture.writeFile(".aicopilot/codex-active/auth.json", "{}", mode: 0o600)

        var environment = testEnvironment
        environment["CODEX_HOME"] = fixture.home
            .appendingPathComponent(".aicopilot/codex-active", isDirectory: true)
            .path

        let discovery = LocalAccountDiscovery(environment: environment)
        let candidates = await discovery.discover(in: fixture.home)
        let codexLabels = candidates.filter { $0.provider == .codex }.map(\.label)
        XCTAssertEqual(codexLabels, ["codex-work-ok"])
    }

    func testCodexDoesNotScanDefaultHome() async throws {
        _ = try fixture.createDirectory(".codex", mode: 0o700)
        _ = try fixture.writeFile(".codex/auth.json", "{}", mode: 0o600)

        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        let candidates = await discovery.discover(in: fixture.home)
        XCTAssertTrue(candidates.isEmpty)
    }

    // MARK: - OpenCode discovery

    func testOpenCodeDiscoversEveryGoAccountWithoutReadingKeys() async throws {
        let rows = [
            CredentialRow(
                id: "cred-work",
                integrationID: "opencode-go",
                label: "Work",
                kind: .key("synthetic-go-work-key"),
                active: false,
                created: 100
            ),
            CredentialRow(
                id: "cred-personal",
                integrationID: "opencode-go",
                label: "Personal",
                kind: .key("synthetic-go-personal-key"),
                active: true,
                created: 200
            ),
            CredentialRow(
                id: "cred-console",
                integrationID: "opencode",
                label: "Console",
                kind: .key("synthetic-console-key"),
                active: true,
                created: 300
            ),
            CredentialRow(
                id: "cred-other",
                integrationID: "anthropic",
                label: "Other",
                kind: .key("synthetic-other-key"),
                active: true,
                created: 50
            )
        ]
        let database = try makeOpenCodeDatabase(".local/share/opencode", rows: rows)
        _ = try fixture.writeFile(
            ".local/share/opencode/auth.json",
            #"{"opencode-go":{"type":"api","key":"stale-legacy-key"}}"#,
            mode: 0o600
        )

        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        let candidates = await discovery.discover(in: fixture.home)
        let goCandidates = candidates.filter { $0.provider == .openCodeGo }

        XCTAssertEqual(goCandidates.count, 2)
        XCTAssertEqual(goCandidates.map(\.label), ["OpenCode Go · Personal", "OpenCode Go · Work"])
        XCTAssertEqual(Set(goCandidates.compactMap(\.credentialID)), ["cred-work", "cred-personal"])
        XCTAssertEqual(Set(goCandidates.map(\.id)).count, 2)
        for candidate in goCandidates {
            XCTAssertEqual(candidate.sourceURL, database.standardizedFileURL.resolvingSymlinksInPath())
            XCTAssertFalse(candidate.id.contains("cred-work"))
            XCTAssertFalse(candidate.id.contains("cred-personal"))
            XCTAssertFalse(candidate.label.contains("synthetic"))
        }

        let rendered = goCandidates.map { String(describing: $0) }.joined(separator: "\n")
        XCTAssertFalse(rendered.contains("synthetic-go-work-key"))
        XCTAssertFalse(rendered.contains("synthetic-go-personal-key"))
        XCTAssertFalse(rendered.contains("synthetic-console-key"))
        XCTAssertFalse(rendered.contains("synthetic-other-key"))
        XCTAssertFalse(rendered.contains("stale-legacy-key"))

        XCTAssertEqual(try readKey(database, credentialID: "cred-work"), "synthetic-go-work-key")
        XCTAssertEqual(try readKey(database, credentialID: "cred-personal"), "synthetic-go-personal-key")

        assertDiscoveryError(.credentialSelectionRequired) {
            try self.readKey(database)
        }

        let second = await discovery.discover(in: fixture.home)
        XCTAssertEqual(candidates, second, "Two scans of unchanged data must produce stable candidates")
    }

    func testOpenCodeLegacyAuthJSONIsMetadataOnlyUntilBinding() async throws {
        _ = try fixture.createDirectory(".local/share/opencode", mode: 0o700)
        let auth = try fixture.writeFile(
            ".local/share/opencode/auth.json",
            "this-is-not-json-and-is-not-read-during-discovery",
            mode: 0o600
        )

        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        var candidates = await discovery.discover(in: fixture.home)
        XCTAssertEqual(candidates.count, 1)
        guard let candidate = candidates.first else { return XCTFail("Missing legacy candidate") }
        XCTAssertEqual(candidate.provider, .openCodeGo)
        XCTAssertEqual(candidate.label, "OpenCode Go（本机 auth.json）")
        XCTAssertEqual(candidate.sourceURL, auth.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertNil(candidate.credentialID)
        XCTAssertFalse(String(describing: candidate).contains("not-json"))

        assertDiscoveryError(.unsupportedSchema) {
            try self.readLegacyKey(auth)
        }

        _ = try fixture.writeFile(
            ".local/share/opencode/auth.json",
            #"{"opencode-go":{"type":"api","key":"legacy-key-123"}}"#,
            mode: 0o600
        )
        candidates = await discovery.discover(in: fixture.home)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(try readLegacyKey(auth), "legacy-key-123")
    }

    func testOpenCodeCredentialTableIsAuthoritativeAndGenericIntegrationIsNotGo() async throws {
        _ = try fixture.writeFile(
            ".local/share/opencode/auth.json",
            #"{"opencode-go":{"type":"api","key":"stale-legacy-key"}}"#,
            mode: 0o600
        )

        let consoleOnly = try makeOpenCodeDatabase(
            ".local/share/opencode",
            rows: [
                CredentialRow(
                    id: "cred-console",
                    integrationID: "opencode",
                    label: "Console",
                    kind: .key("synthetic-console-key"),
                    active: true,
                    created: 100
                )
            ]
        )
        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        var candidates = await discovery.discover(in: fixture.home)
        XCTAssertTrue(candidates.isEmpty, "The generic opencode integration is the shared Console connection, not a verified Go source")
        assertDiscoveryError(.missingCredential) {
            try self.readKey(consoleOnly)
        }
        assertDiscoveryError(.missingCredential) {
            try self.readKey(consoleOnly, credentialID: "cred-console")
        }

        // A database without a credential table is a V1 store, so the legacy
        // metadata candidate is still offered.
        try FileManager.default.removeItem(at: consoleOnly)
        try makeSQLiteDatabase(
            at: consoleOnly,
            statements: ["CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT);"]
        )
        candidates = await discovery.discover(in: fixture.home)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.label, "OpenCode Go（本机 auth.json）")

        // A real credential table with no Go row is authoritative: the legacy
        // file is stale and must not be offered.
        try FileManager.default.removeItem(at: consoleOnly)
        try makeSQLiteDatabase(
            at: consoleOnly,
            statements: [credentialTableSQL],
            credentials: [
                CredentialRow(
                    id: "cred-other",
                    integrationID: "anthropic",
                    label: "Other",
                    kind: .key("synthetic-other-key"),
                    active: true,
                    created: 100
                )
            ]
        )
        candidates = await discovery.discover(in: fixture.home)
        XCTAssertTrue(candidates.isEmpty)
    }

    func testOpenCodeXDGDataHomeAndDeduplication() async throws {
        let xdgRoot = try fixture.createDirectory("xdg", mode: 0o700)
        let openCode = try fixture.createDirectory("xdg/opencode", mode: 0o700)
        let database = openCode.appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: database,
            statements: [credentialTableSQL],
            credentials: [
                CredentialRow(
                    id: "cred-xdg",
                    integrationID: "opencode-go",
                    label: "XDG",
                    kind: .key("xdg-key"),
                    active: true,
                    created: 100
                )
            ]
        )

        var environment = testEnvironment
        environment["XDG_DATA_HOME"] = xdgRoot.path
        let discovery = LocalAccountDiscovery(environment: environment)
        var candidates = await discovery.discover(in: fixture.home)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.sourceURL, database.standardizedFileURL.resolvingSymlinksInPath())

        environment["XDG_DATA_HOME"] = fixture.home.appendingPathComponent(".local/share", isDirectory: true).path
        let defaultParent = try fixture.createDirectory(".local/share/opencode", mode: 0o700)
        _ = try? FileManager.default.removeItem(at: defaultParent.appendingPathComponent("opencode.db"))
        let defaultDatabase = defaultParent.appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: defaultDatabase,
            statements: [credentialTableSQL],
            credentials: [
                CredentialRow(
                    id: "cred-default",
                    integrationID: "opencode-go",
                    label: "Default",
                    kind: .key("default-key"),
                    active: true,
                    created: 100
                )
            ]
        )
        let deduped = LocalAccountDiscovery(environment: environment)
        candidates = await deduped.discover(in: fixture.home)
        XCTAssertEqual(candidates.count, 1, "XDG and default paths resolving to one directory must dedupe")
    }

    func testOpenCodeRelativeXDGIsIgnored() async throws {
        let openCode = try fixture.createDirectory(".local/share/opencode", mode: 0o700)
        let database = openCode.appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: database,
            statements: [credentialTableSQL],
            credentials: [
                CredentialRow(
                    id: "cred-default",
                    integrationID: "opencode-go",
                    label: "Default",
                    kind: .key("default-key"),
                    active: true,
                    created: 100
                )
            ]
        )

        var environment = testEnvironment
        environment["XDG_DATA_HOME"] = "relative-data"
        let discovery = LocalAccountDiscovery(environment: environment)
        let candidates = await discovery.discover(in: fixture.home)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.sourceURL, database.standardizedFileURL.resolvingSymlinksInPath())
    }

    func testOpenCodeDiscoveryRejectsUnsafeDatabasePaths() async throws {
        let openCode = try fixture.createDirectory(".local/share/opencode", mode: 0o700)
        let database = openCode.appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: database,
            statements: [credentialTableSQL],
            credentials: [
                CredentialRow(
                    id: "cred-unsafe",
                    integrationID: "opencode-go",
                    label: "Unsafe",
                    kind: .key("unsafe-key"),
                    active: true,
                    created: 100
                )
            ]
        )

        try fixture.setMode(database, 0o644)
        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        var candidates = await discovery.discover(in: fixture.home)
        XCTAssertTrue(candidates.isEmpty, "Group/world-readable credential files are rejected")

        try fixture.setMode(database, 0o600)
        try FileManager.default.removeItem(at: database)
        let outside = try fixture.createDirectory("outside", mode: 0o700)
        let outsideDatabase = outside.appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: outsideDatabase,
            statements: [credentialTableSQL],
            credentials: [
                CredentialRow(
                    id: "cred-outside",
                    integrationID: "opencode-go",
                    label: "Outside",
                    kind: .key("outside-key"),
                    active: true,
                    created: 100
                )
            ]
        )
        try fixture.makeSymlink(".local/share/opencode/opencode.db", to: outsideDatabase)
        candidates = await discovery.discover(in: fixture.home)
        XCTAssertTrue(candidates.isEmpty, "A database symlink escaping the official data directory is rejected")
    }

    func testOpenCodeDiscoveryFailsClosedOnBadSchemaAndImpostors() async throws {
        let openCode = try fixture.createDirectory(".local/share/opencode", mode: 0o700)
        let database = openCode.appendingPathComponent("opencode.db", isDirectory: false)
        _ = try fixture.writeFile(
            ".local/share/opencode/auth.json",
            #"{"opencode-go":{"type":"api","key":"stale-legacy-key"}}"#,
            mode: 0o600
        )

        try makeSQLiteDatabase(
            at: database,
            statements: ["CREATE TABLE credential (value TEXT NOT NULL);"]
        )
        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        var candidates = await discovery.discover(in: fixture.home)
        XCTAssertTrue(candidates.isEmpty, "A credential table with the wrong shape fails closed instead of using auth.json")

        assertDiscoveryError(.unsupportedSchema) {
            try self.readKey(database)
        }

        try FileManager.default.removeItem(at: database)
        _ = try fixture.writeFile(
            ".local/share/opencode/opencode.db",
            "this is not a sqlite database",
            mode: 0o600
        )
        candidates = await discovery.discover(in: fixture.home)
        XCTAssertTrue(candidates.isEmpty, "A non-SQLite impostor at opencode.db fails closed")

        try FileManager.default.removeItem(at: openCode.appendingPathComponent("opencode.db"))
        let corrupt = Data("SQLite format 3\u{0}".utf8) + Data(repeating: 0x41, count: 512)
        _ = try fixture.writeData(".local/share/opencode/opencode.db", corrupt, mode: 0o600)
        candidates = await discovery.discover(in: fixture.home)
        XCTAssertTrue(candidates.isEmpty, "A corrupt SQLite header match fails closed")
    }

    func testOpenCodeDiscoveryReadsLiveWALAndSelectsExactly() async throws {
        let openCode = try fixture.createDirectory(".local/share/opencode", mode: 0o700)
        let database = openCode.appendingPathComponent("opencode.db", isDirectory: false)

        var handle: OpaquePointer?
        let openResult = database.path.withCString { pointer in
            sqlite3_open(pointer, &handle)
        }
        guard openResult == SQLITE_OK, let handle else {
            throw FixtureError.sqlite(openResult)
        }
        var closed = false
        defer {
            if !closed { _ = sqlite3_close(handle) }
        }

        XCTAssertEqual(executeSQL(handle, "PRAGMA journal_mode=WAL;"), SQLITE_OK)
        XCTAssertEqual(executeSQL(handle, "PRAGMA wal_autocheckpoint=0;"), SQLITE_OK)
        XCTAssertEqual(executeSQL(handle, credentialTableSQL), SQLITE_OK)
        try insertCredentials(
            [
                CredentialRow(
                    id: "cred-wal-work",
                    integrationID: "opencode-go",
                    label: "WAL Work",
                    kind: .key("wal-work-key"),
                    active: false,
                    created: 100
                ),
                CredentialRow(
                    id: "cred-wal-home",
                    integrationID: "opencode-go",
                    label: "WAL Home",
                    kind: .key("wal-home-key"),
                    active: true,
                    created: 200
                )
            ],
            into: handle
        )
        try fixture.setMode(database, 0o600)

        let walAttributes = try FileManager.default.attributesOfItem(atPath: database.path + "-wal")
        let walSize = walAttributes[.size] as? Int ?? 0
        XCTAssertGreaterThan(walSize, 0, "The fixture must leave uncheckpointed WAL content")

        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        var candidates = await discovery.discover(in: fixture.home)
        XCTAssertEqual(candidates.filter { $0.provider == .openCodeGo }.count, 2)
        XCTAssertEqual(try readKey(database, credentialID: "cred-wal-work"), "wal-work-key")
        XCTAssertEqual(try readKey(database, credentialID: "cred-wal-home"), "wal-home-key")

        _ = sqlite3_close(handle)
        closed = true

        candidates = await discovery.discover(in: fixture.home)
        XCTAssertEqual(candidates.filter { $0.provider == .openCodeGo }.count, 2)
        XCTAssertEqual(try readKey(database, credentialID: "cred-wal-home"), "wal-home-key")
    }

    func testOpenCodeDiscoveryDoesNotApplyKeySizeOrTypeParsing() async throws {
        let oversizedKey = String(repeating: "k", count: 70 * 1024)
        let database = try makeOpenCodeDatabase(
            ".local/share/opencode",
            rows: [
                CredentialRow(
                    id: "cred-oversized",
                    integrationID: "opencode-go",
                    label: "Oversized",
                    kind: .key(oversizedKey),
                    active: true,
                    created: 100
                ),
                CredentialRow(
                    id: "cred-oauth",
                    integrationID: "opencode-go",
                    label: "OAuth",
                    kind: .oauth,
                    active: true,
                    created: 200
                ),
                CredentialRow(
                    id: "cred-usable",
                    integrationID: "opencode-go",
                    label: "Usable",
                    kind: .key("usable-key"),
                    active: false,
                    created: 50
                )
            ]
        )

        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        let candidates = await discovery.discover(in: fixture.home)
        let goCandidates = candidates.filter { $0.provider == .openCodeGo }
        XCTAssertEqual(goCandidates.count, 2, "OAuth rows are not API-key accounts")
        XCTAssertEqual(Set(goCandidates.compactMap(\.credentialID)), ["cred-oversized", "cred-usable"])

        assertDiscoveryError(.tooLarge) {
            try self.readKey(database, credentialID: "cred-oversized")
        }
        XCTAssertEqual(try readKey(database, credentialID: "cred-usable"), "usable-key")
        assertDiscoveryError(.notAPIKey) {
            try self.readKey(database, credentialID: "cred-oauth")
        }
        assertDiscoveryError(.missingCredential) {
            try self.readKey(database, credentialID: "cred-missing")
        }
    }

    // MARK: - Legacy auth.json reader

    func testLegacyAuthJSONReadsOnlyExplicitOpenCodeGoAPIKey() throws {
        let valid = try fixture.writeFile(
            "auth-valid.json",
            #"{"opencode-go":{"type":"api","key":"  padded-key  "}}"#,
            mode: 0o600
        )
        XCTAssertEqual(try readLegacyKey(valid), "padded-key")

        let duplicate = try fixture.writeFile(
            "auth-duplicate.json",
            #"{"opencode":{"type":"api","key":"console-key"},"opencode-go":{"type":"api","key":"go-key"}}"#,
            mode: 0o600
        )
        XCTAssertEqual(try readLegacyKey(duplicate), "go-key")

        let consoleOnly = try fixture.writeFile(
            "auth-console.json",
            #"{"opencode":{"type":"api","key":"console-only-key"}}"#,
            mode: 0o600
        )
        assertDiscoveryError(.missingCredential) {
            try self.readLegacyKey(consoleOnly)
        }

        let oauthFirst = try fixture.writeFile(
            "auth-oauth-first.json",
            #"{"opencode-go":{"type":"oauth","access":"synthetic-access-token"},"opencode":{"type":"api","key":"console-key"}}"#,
            mode: 0o600
        )
        assertDiscoveryError(.notAPIKey) {
            try self.readLegacyKey(oauthFirst)
        }

        let empty = try fixture.writeFile(
            "auth-empty.json",
            #"{"opencode-go":{"type":"api","key":"   "}}"#,
            mode: 0o600
        )
        assertDiscoveryError(.missingCredential) {
            try self.readLegacyKey(empty)
        }

        let wrongType = try fixture.writeFile(
            "auth-wrong-type.json",
            #"{"opencode-go":{"type":"api","key":42}}"#,
            mode: 0o600
        )
        assertDiscoveryError(.unsupportedSchema) {
            try self.readLegacyKey(wrongType)
        }

        let otherProvider = try fixture.writeFile(
            "auth-other.json",
            #"{"anthropic":{"type":"api","key":"other-secret"}}"#,
            mode: 0o600
        )
        assertDiscoveryError(.missingCredential) {
            try self.readLegacyKey(otherProvider)
        }

        let topLevelArray = try fixture.writeFile(
            "auth-array.json",
            #"["not-an-object"]"#,
            mode: 0o600
        )
        assertDiscoveryError(.unsupportedSchema) {
            try self.readLegacyKey(topLevelArray)
        }
    }

    func testLegacyAuthJSONInputBoundaries() throws {
        let tooLarge = try fixture.writeFile(
            "auth-too-large.json",
            #"{"opencode-go":{"type":"api","key":"\#(String(repeating: "a", count: 300 * 1024))"}}"#,
            mode: 0o600
        )
        assertDiscoveryError(.tooLarge) {
            try self.readLegacyKey(tooLarge)
        }

        let looseMode = try fixture.writeFile(
            "auth-loose.json",
            #"{"opencode-go":{"type":"api","key":"loose-key"}}"#,
            mode: 0o644
        )
        assertDiscoveryError(.unsafeOwnership) {
            try self.readLegacyKey(looseMode)
        }

        assertDiscoveryError(.notRegularFile) {
            try self.readLegacyKey(self.fixture.root)
        }

        assertDiscoveryError(.unsupportedPath) {
            try self.readLegacyKey(URL(string: "https://example.com/auth.json")!)
        }
        assertDiscoveryError(.unsupportedPath) {
            try self.readLegacyKey(URL(string: "relative/auth.json")!)
        }
        assertDiscoveryError(.unreadable) {
            try self.readLegacyKey(self.fixture.root.appendingPathComponent("missing.json"))
        }

        let hostSymlink = try fixture.makeSymlink(
            "auth-host-symlink.json",
            to: URL(fileURLWithPath: "/etc/hosts", isDirectory: false)
        )
        assertDiscoveryError(.unsafeOwnership) {
            try self.readLegacyKey(hostSymlink)
        }

        let realAuth = try fixture.writeFile(
            "real/auth.json",
            #"{"opencode-go":{"type":"api","key":"symlink-owned-key"}}"#,
            mode: 0o600
        )
        let ownedSymlink = try fixture.makeSymlink("auth-owned-symlink.json", to: realAuth)
        XCTAssertEqual(try readLegacyKey(ownedSymlink), "symlink-owned-key")

        _ = try fixture.createDirectory("Library/Application Support/CC Switch", mode: 0o700)
        let switcherAuth = try fixture.writeFile(
            "Library/Application Support/CC Switch/auth.json",
            #"{"opencode-go":{"type":"api","key":"switcher-secret"}}"#,
            mode: 0o600
        )
        assertDiscoveryError(.unsafeOwnership) {
            try self.readLegacyKey(switcherAuth)
        }

        let backupAuth = try fixture.writeFile(
            "backups/auth.json",
            #"{"opencode-go":{"type":"api","key":"backup-secret"}}"#,
            mode: 0o600
        )
        assertDiscoveryError(.unsafeOwnership) {
            try self.readLegacyKey(backupAuth)
        }

        let oldAuth = try fixture.writeFile(
            "auth.json.old",
            #"{"opencode-go":{"type":"api","key":"old-secret"}}"#,
            mode: 0o600
        )
        assertDiscoveryError(.unsafeOwnership) {
            try self.readLegacyKey(oldAuth)
        }
    }

    // MARK: - SQLite reader

    func testSQLiteReaderRejectsUnsupportedSchemaAndOtherProviders() throws {
        let noCredentialTable = try fixture.createDirectory("sqlite-kv", mode: 0o700)
            .appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: noCredentialTable,
            statements: ["CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT);"]
        )
        assertDiscoveryError(.unsupportedSchema) {
            try self.readKey(noCredentialTable)
        }

        let wrongColumns = try fixture.createDirectory("sqlite-wrong", mode: 0o700)
            .appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: wrongColumns,
            statements: ["CREATE TABLE credential (value TEXT NOT NULL);"]
        )
        assertDiscoveryError(.unsupportedSchema) {
            try self.readKey(wrongColumns)
        }

        let noOpenCodeRow = try fixture.createDirectory("sqlite-other", mode: 0o700)
            .appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: noOpenCodeRow,
            statements: [credentialTableSQL],
            credentials: [
                CredentialRow(
                    id: "cred-other",
                    integrationID: "anthropic",
                    label: "Other",
                    kind: .key("other-key"),
                    active: true,
                    created: 10
                )
            ]
        )
        assertDiscoveryError(.missingCredential) {
            try self.readKey(noOpenCodeRow)
        }

        let emptyValue = try fixture.createDirectory("sqlite-empty", mode: 0o700)
            .appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: emptyValue,
            statements: [credentialTableSQL],
            credentials: [
                CredentialRow(
                    id: "cred-empty",
                    integrationID: "opencode-go",
                    label: "Empty",
                    kind: .key("   "),
                    active: true,
                    created: 10
                )
            ]
        )
        assertDiscoveryError(.missingCredential) {
            try self.readKey(emptyValue)
        }

        let wrongValueType = try fixture.createDirectory("sqlite-wrong-value", mode: 0o700)
            .appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: wrongValueType,
            statements: [credentialTableSQL],
            credentials: [
                CredentialRow(
                    id: "cred-number",
                    integrationID: "opencode-go",
                    label: "Number",
                    kind: .key("ignored"),
                    active: true,
                    created: 10
                )
            ]
        )
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(wrongValueType.path, &database), SQLITE_OK)
        if let database {
            XCTAssertEqual(
                executeSQL(database, #"UPDATE credential SET value = '{"type":"key","key":42}' WHERE id = 'cred-number';"#),
                SQLITE_OK
            )
            _ = sqlite3_close(database)
        }
        try fixture.setMode(wrongValueType, 0o600)
        assertDiscoveryError(.unsupportedSchema) {
            try self.readKey(wrongValueType, credentialID: "cred-number")
        }
    }

    func testSQLiteReaderIsReadOnlyAndDoesNotCreateJournal() throws {
        let database = try fixture.createDirectory("sqlite-ro", mode: 0o700)
            .appendingPathComponent("opencode.db", isDirectory: false)
        try makeSQLiteDatabase(
            at: database,
            statements: [credentialTableSQL],
            credentials: [
                CredentialRow(
                    id: "cred-ro",
                    integrationID: "opencode-go",
                    label: "Read Only",
                    kind: .key("read-only-key"),
                    active: true,
                    created: 10
                )
            ]
        )
        let sizeBefore = try FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int
        XCTAssertEqual(try readKey(database, credentialID: "cred-ro"), "read-only-key")
        let sizeAfter = try FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int
        XCTAssertEqual(sizeBefore, sizeAfter)
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path + "-journal"))
    }

    // MARK: - Antigravity

    func testAntigravityOffersCLIWithoutReadingCredentials() async throws {
        _ = try fixture.createDirectory(".local/bin", mode: 0o755)
        let executable = try fixture.writeExecutable(".local/bin/agy")
        _ = try fixture.writeFile(
            ".gemini/antigravity/credentials.json",
            #"{"access_token":"synthetic-antigravity-secret"}"#,
            mode: 0o600
        )

        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        let candidates = await discovery.discover(in: fixture.home)
        let antigravity = candidates.filter { $0.provider == .antigravity }

        XCTAssertEqual(antigravity.count, 1)
        guard let candidate = antigravity.first else { return XCTFail("Missing Antigravity candidate") }
        XCTAssertEqual(candidate.sourceURL, executable.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(candidate.executableURL, candidate.sourceURL)
        XCTAssertNil(candidate.credentialID)
        XCTAssertTrue(candidate.label.contains("Antigravity"))
        XCTAssertFalse(String(describing: candidate).contains("synthetic-antigravity-secret"))
    }

    func testAntigravityIgnoresNonExecutableFile() async throws {
        _ = try fixture.createDirectory(".local/bin", mode: 0o755)
        _ = try fixture.writeFile(".local/bin/agy", "not executable", mode: 0o644)

        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        let candidates = await discovery.discover(in: fixture.home)
        XCTAssertTrue(candidates.filter { $0.provider == .antigravity }.isEmpty)
    }

    // MARK: - General boundaries

    func testRelativeAndMissingHomeReturnNoCandidates() async throws {
        let discovery = LocalAccountDiscovery(environment: [:])
        let relative = await discovery.discover(in: URL(string: "relative-home")!)
        XCTAssertTrue(relative.isEmpty)

        let missing = await discovery.discover(
            in: fixture.root.appendingPathComponent("missing-home", isDirectory: true)
        )
        XCTAssertTrue(missing.isEmpty)
    }

    func testDiscoveryIsDeterministic() async throws {
        _ = try makeOpenCodeDatabase(
            ".local/share/opencode",
            rows: [
                CredentialRow(
                    id: "cred-a",
                    integrationID: "opencode-go",
                    label: "A",
                    kind: .key("stable-key-a"),
                    active: true,
                    created: 100
                ),
                CredentialRow(
                    id: "cred-b",
                    integrationID: "opencode-go",
                    label: "B",
                    kind: .key("stable-key-b"),
                    active: false,
                    created: 200
                )
            ]
        )

        let discovery = LocalAccountDiscovery(environment: testEnvironment)
        let first = await discovery.discover(in: fixture.home)
        let second = await discovery.discover(in: fixture.home)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 2)
        XCTAssertFalse(String(describing: first).contains("stable-key-a"))
        XCTAssertFalse(String(describing: first).contains("stable-key-b"))
    }

    func testCandidateInitializerDefaultsCredentialIDToNil() {
        let candidate = LocalAccountCandidate(
            id: "codex:test",
            provider: .codex,
            label: "Test",
            sourceURL: URL(fileURLWithPath: "/private/tmp/test"),
            executableURL: nil
        )
        XCTAssertNil(candidate.credentialID)
    }
}
