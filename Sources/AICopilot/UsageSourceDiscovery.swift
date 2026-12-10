import Foundation
import SQLite3
import UsageCore

/// One-click discovery for the *usage* sources QuotaHelm already knows how to
/// import. Every candidate is an absolute path under a documented standard
/// location; this type never walks an arbitrary directory, never reads a
/// credential, auth, or session payload, and never uses the network.
///
/// Validation is metadata/schema only:
/// - Codex: the sessions directory must contain at least one readable `.jsonl`
///   rollout owned by the current user.
/// - OpenCode: an `opencode*.db` file must expose the `message` or
///   `session_message` schema the importer handles.
/// - Antigravity: a standard app root must contain an owned transcript or a
///   conversation database with the `gen_metadata(idx, data)` table.
/// - DSH: the standard session directory must contain an owned event log.
///
/// The environment and home directory are injectable so tests can point every
/// lookup at a synthetic fixture. Nothing here is called at launch; discovery
/// runs only after an explicit `AppModel.configureUsageSourcesAutomatically()`.
struct UsageSourceDiscovery: Sendable {
    struct Candidate: Equatable, Sendable {
        let source: UsageSource
        let path: String
    }

    private let home: URL
    private let environment: [String: String]

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.home = home.standardizedFileURL
        self.environment = environment
    }

    func ccSwitchUsageDatabase() -> URL? {
        let directory = home.appendingPathComponent(".cc-switch", isDirectory: true)
        guard let root = ownedDirectory(directory) else { return nil }
        return ownedRegularFile(root.appendingPathComponent("cc-switch.db"), within: root)
    }

    /// Returns at most one concrete path per source, in `UsageSource.allCases`
    /// order. Missing, unreadable, or schema-incompatible sources are skipped.
    func discover() -> [Candidate] {
        var candidates: [Candidate] = []
        if let path = codexSessionsPath() {
            candidates.append(Candidate(source: .codex, path: path))
        }
        if let path = openCodeDatabasePath() {
            candidates.append(Candidate(source: .openCode, path: path))
        }
        if let path = antigravityConversationsPath() {
            candidates.append(Candidate(source: .antigravity, path: path))
        }
        let dshPath = dshSessionsPath(roots: [absoluteEnvironmentPath("DSH_HOME"), home.appendingPathComponent(".dsh")])
        if let path = dshPath {
            candidates.append(Candidate(source: .dsh, path: path))
        }
        if let path = dshSessionsPath(roots: [absoluteEnvironmentPath("DSH_DESKTOP_NEXT_HOME")]), path != dshPath {
            candidates.append(Candidate(source: .dshNext, path: path))
        }
        return candidates
    }

    private func dshSessionsPath(roots: [URL?]) -> String? {
        var seen = Set<String>()
        for root in roots.compactMap({ $0 }) {
            guard let directory = ownedDirectory(root.appendingPathComponent("sessions")),
                  seen.insert(directory.path).inserted,
                  let enumerator = FileManager.default.enumerator(
                    at: directory,
                    includingPropertiesForKeys: [.isSymbolicLinkKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                  ) else { continue }
            for case let file as URL in enumerator {
                if (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    enumerator.skipDescendants()
                    continue
                }
                let name = file.lastPathComponent.lowercased()
                if name.range(of: #"^session(?:\.v[0-9]+)?\.jsonl(?:\.zstd?)?$"#, options: .regularExpression) != nil,
                   ownedRegularFile(file, within: directory) != nil {
                    return directory.path
                }
            }
        }
        return nil
    }

    // MARK: - Codex

    /// Codex keeps rollouts below `sessions/`; `auth.json` is never a candidate.
    /// `CODEX_HOME` is honored only when it is an absolute path, and the default
    /// `~/.codex/sessions` remains a fallback.
    private func codexSessionsPath() -> String? {
        var roots: [URL] = []
        if let configured = absoluteEnvironmentPath("CODEX_HOME") {
            roots.append(configured)
        }
        roots.append(home.appendingPathComponent(".codex", isDirectory: true))

        var seen = Set<String>()
        for root in roots {
            let sessions = root.appendingPathComponent("sessions", isDirectory: true)
            guard let directory = ownedDirectory(sessions),
                  seen.insert(directory.path).inserted,
                  containsCodexRollout(in: directory) else {
                continue
            }
            return directory.path
        }
        return nil
    }

    private func containsCodexRollout(in directory: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [
                .isDirectoryKey,
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey
            ],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return false
        }

        var visited = 0
        for case let url as URL in enumerator {
            visited += 1
            if visited > 4_096 {
                break
            }

            let values = try? url.resourceValues(forKeys: [
                .isDirectoryKey,
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey
            ])
            if values?.isSymbolicLink == true {
                if values?.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            if values?.isDirectory == true {
                continue
            }
            guard url.pathExtension.lowercased() == "jsonl",
                  values?.isRegularFile == true,
                  (values?.fileSize ?? 0) > 0,
                  let file = ownedRegularFile(url, within: directory) else {
                continue
            }
            return FileManager.default.isReadableFile(atPath: file.path)
        }
        return false
    }

    // MARK: - OpenCode

    /// OpenCode stores session data in `$XDG_DATA_HOME/opencode` (falling back
    /// to `~/.local/share/opencode`). When several valid databases exist, the
    /// containing directory is returned because the importer reads every
    /// `opencode*.db` in it; a single database is returned as the exact file.
    private func openCodeDatabasePath() -> String? {
        var roots: [URL] = []
        if let xdg = absoluteEnvironmentPath("XDG_DATA_HOME") {
            roots.append(xdg.appendingPathComponent("opencode", isDirectory: true))
        }
        roots.append(home.appendingPathComponent(".local/share/opencode", isDirectory: true))

        var seen = Set<String>()
        for root in roots {
            guard let directory = ownedDirectory(root),
                  seen.insert(directory.path).inserted else {
                continue
            }
            let databases = openCodeDatabases(in: directory)
            let valid = databases.filter(hasOpenCodeSchema)
            if valid.count == 1 {
                return valid[0].path
            }
            if valid.count > 1 {
                return directory.path
            }
        }
        return nil
    }

    private func openCodeDatabases(in directory: URL) -> [URL] {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey
            ],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        return contents
            .filter {
                let name = $0.lastPathComponent.lowercased()
                return $0.pathExtension.lowercased() == "db"
                    && name.hasPrefix("opencode")
            }
            .sorted { lhs, rhs in
                // Prefer the long-standing exact database name, then a stable
                // lexical order for side-by-side databases.
                let lhsExact = lhs.lastPathComponent == "opencode.db"
                let rhsExact = rhs.lastPathComponent == "opencode.db"
                if lhsExact != rhsExact { return lhsExact }
                return lhs.path < rhs.path
            }
            .compactMap { ownedRegularFile($0, within: directory) }
    }

    private func hasOpenCodeSchema(_ database: URL) -> Bool {
        let v1: Set<String> = ["id", "session_id", "time_created", "time_updated", "data"]
        let v2: Set<String> = ["id", "session_id", "type", "time_created", "time_updated", "data"]

        let message = SQLiteSchema.tableColumns(at: database, named: "message")
        let sessionMessage = SQLiteSchema.tableColumns(at: database, named: "session_message")

        // The importer reads every supported table that exists. A present but
        // malformed table makes the whole database unusable, so fail closed
        // instead of enabling it and reporting a scan error later.
        if message != nil, !(message?.isSuperset(of: v1) ?? false) { return false }
        if sessionMessage != nil, !(sessionMessage?.isSuperset(of: v2) ?? false) { return false }
        return (message?.isSuperset(of: v1) ?? false)
            || (sessionMessage?.isSuperset(of: v2) ?? false)
    }

    // MARK: - Antigravity

    /// Antigravity CLI/IDE stores one SQLite conversation database per chat
    /// below `conversations/` and may also write transcripts under `brain/`.
    private func antigravityConversationsPath() -> String? {
        let roots = [
            home.appendingPathComponent(".gemini/antigravity", isDirectory: true),
            home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true),
            home.appendingPathComponent(".gemini/antigravity-ide", isDirectory: true)
        ]

        var seen = Set<String>()
        for root in roots {
            guard let directory = ownedDirectory(root), seen.insert(directory.path).inserted else { continue }
            if containsAntigravityTranscript(in: directory.appendingPathComponent("brain")) {
                return directory.path
            }
            if let conversations = ownedDirectory(directory.appendingPathComponent("conversations")),
               containsAntigravityDatabase(in: conversations) {
                return directory.path
            }
        }
        return nil
    }

    private func containsAntigravityTranscript(in brain: URL) -> Bool {
        guard let directory = ownedDirectory(brain),
              let sessions = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
              ) else { return false }
        return sessions.contains { session in
            let logs = session.appendingPathComponent(".system_generated/logs", isDirectory: true)
            return ["transcript_full.jsonl", "transcript.jsonl"].contains { name in
                ownedRegularFile(logs.appendingPathComponent(name), within: directory) != nil
            }
        }
    }

    private func containsAntigravityDatabase(in directory: URL) -> Bool {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey
            ],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return false
        }

        let databases = contents
            .filter { $0.pathExtension.lowercased() == "db" }
            .sorted { $0.path < $1.path }
        for database in databases.prefix(256) {
            guard let file = ownedRegularFile(database, within: directory),
                  let columns = SQLiteSchema.tableColumns(at: file, named: "gen_metadata") else {
                continue
            }
            if columns.isSuperset(of: ["idx", "data"]) {
                return true
            }
        }
        return false
    }

    // MARK: - Filesystem

    private func absoluteEnvironmentPath(_ key: String) -> URL? {
        guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("/"),
              !raw.contains("~") else {
            return nil
        }
        return URL(fileURLWithPath: raw).standardizedFileURL
    }

    private func canonical(_ url: URL) -> URL {
        URL(fileURLWithPath: PathChecks.canonical(url.path))
    }

    private func ownedDirectory(_ url: URL) -> URL? {
        let resolved = canonical(url)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: resolved.path),
              ownedByCurrentUser(resolved) else {
            return nil
        }
        return resolved
    }

    /// Resolves symlinks once and then requires the target to remain a regular
    /// file, be readable, and be owned by the current user. When `parent` is
    /// supplied the resolved file must also stay below it, so a link cannot
    /// redirect a standard directory into an unrelated tree.
    private func ownedRegularFile(_ url: URL, within parent: URL?) -> URL? {
        // Never follow a file-level symlink. Standard data directories may
        // themselves be symlinks (handled by `ownedDirectory`), but a link at
        // the exact database/rollout level could redirect a scan elsewhere.
        if let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]),
           values.isSymbolicLink == true {
            return nil
        }

        let resolved = canonical(url)
        guard FileManager.default.fileExists(atPath: resolved.path),
              FileManager.default.isReadableFile(atPath: resolved.path),
              ownedByCurrentUser(resolved) else {
            return nil
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path)
        guard attributes?[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes?[.size] as? NSNumber)?.int64Value,
              size > 0 else {
            return nil
        }
        if let parent {
            let root = canonical(parent)
            guard isContained(resolved, in: root) else { return nil }
        }
        return resolved
    }

    private func ownedByCurrentUser(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let owner = attributes[.ownerAccountID] as? NSNumber else {
            return false
        }
        return owner.uint32Value == getuid()
    }

    private func isContained(_ child: URL, in parent: URL) -> Bool {
        let childPath = child.path
        let parentPath = parent.path
        if childPath == parentPath { return true }
        let prefix = parentPath.hasSuffix("/") ? parentPath : parentPath + "/"
        return childPath.hasPrefix(prefix)
    }
}

/// Read-only SQLite schema inspection. Only `sqlite_master` and `PRAGMA
/// table_info` are queried; no application rows are selected.
private enum SQLiteSchema {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func tableColumns(at url: URL, named table: String) -> Set<String>? {
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &database, flags, nil) == SQLITE_OK,
              let database else {
            if let database {
                sqlite3_close_v2(database)
            }
            return nil
        }
        defer { sqlite3_close_v2(database) }

        _ = sqlite3_busy_timeout(database, 500)
        // Schema-defined functions must never run while iterating metadata.
        _ = sqlite3_exec(database, "PRAGMA trusted_schema = OFF", nil, nil, nil)
        _ = sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil)

        var tableStatement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1 COLLATE NOCASE LIMIT 1",
            -1,
            &tableStatement,
            nil
        ) == SQLITE_OK, let tableStatement else {
            return nil
        }
        defer { sqlite3_finalize(tableStatement) }
        sqlite3_bind_text(tableStatement, 1, table, -1, transient)
        guard sqlite3_step(tableStatement) == SQLITE_ROW else { return nil }

        // `table` is always one of the fixed identifiers above, never user
        // input; interpolation keeps PRAGMA usable on older SQLite builds.
        var columnStatement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "PRAGMA table_info(\"\(table)\")",
            -1,
            &columnStatement,
            nil
        ) == SQLITE_OK, let columnStatement else {
            return nil
        }
        defer { sqlite3_finalize(columnStatement) }

        var columns = Set<String>()
        while true {
            let code = sqlite3_step(columnStatement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { return nil }
            if let text = sqlite3_column_text(columnStatement, 1) {
                columns.insert(String(cString: text).lowercased())
            }
        }
        return columns
    }
}
