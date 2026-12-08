import CryptoKit
import Darwin
import Foundation
import SQLite3

/// The local provider families this discovery layer understands.
///
/// `antigravity` has no credential-reading path: discovery only surfaces the
/// official CLI executable as a bindable marker for the current login.
public enum LocalAccountProvider: String, Codable, Sendable {
    case codex
    case openCodeGo
    case antigravity
}

/// One local account source the user may bind to a settings profile.
///
/// `sourceURL` is a Codex dedicated home directory or an OpenCode credential
/// file/database. It is never a raw credential value. `id` is a one-way digest
/// so a persisted selection does not have to store the local path.
///
/// OpenCode V2 keeps several accounts in one `credential` table. Each account
/// becomes its own candidate; `credentialID` is the opaque row identifier the
/// user picked, never a secret. It is `nil` for stores that have no row
/// identity (legacy `auth.json`, Codex homes, an Antigravity executable), which
/// also keeps the initializer source-compatible with the single-account shape.
public struct LocalAccountCandidate: Identifiable, Sendable, Equatable {
    public let id: String
    public let provider: LocalAccountProvider
    public let label: String
    public let sourceURL: URL
    public let executableURL: URL?
    public let credentialID: String?

    public init(
        id: String,
        provider: LocalAccountProvider,
        label: String,
        sourceURL: URL,
        executableURL: URL? = nil,
        credentialID: String? = nil
    ) {
        self.id = id
        self.provider = provider
        self.label = label
        self.sourceURL = sourceURL
        self.executableURL = executableURL
        self.credentialID = credentialID
    }
}

/// Errors are intentionally path-free and value-free: they are shown in the UI
/// and must never echo a key, a token, a directory listing, or a file body.
public enum LocalAccountDiscoveryError: Error, Equatable, Sendable {
    case unsupportedPath
    case notRegularFile
    case unsafeOwnership
    case tooLarge
    case unreadable
    case unsupportedSchema
    case missingCredential
    case notAPIKey
    case credentialSelectionRequired
    case databaseBusy
    case databaseUnavailable
}

extension LocalAccountDiscoveryError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsupportedPath:
            return "只支持本机绝对文件路径。"
        case .notRegularFile:
            return "目标不是普通文件。"
        case .unsafeOwnership:
            return "文件归属或权限不符合只读检查要求。"
        case .tooLarge:
            return "文件超过允许的大小上限。"
        case .unreadable:
            return "无法以只读方式读取该文件。"
        case .unsupportedSchema:
            return "无法识别该本地凭据格式。"
        case .missingCredential:
            return "没有找到 OpenCode Go 的 API Key。"
        case .notAPIKey:
            return "该条目不是 OpenCode Go 的 API Key。"
        case .credentialSelectionRequired:
            return "该 OpenCode 数据库有多个 Go 账号；请先选择一个具体账号。"
        case .databaseBusy:
            return "OpenCode 数据库暂时被占用，请稍后重试。"
        case .databaseUnavailable:
            return "无法以只读方式打开 OpenCode 数据库。"
        }
    }
}

/// Read-only discovery of locally installed provider accounts.
///
/// Boundaries:
/// - Codex: only `$HOME/.aicopilot/codex-*` directories are considered. They
///   must be user-owned 0700 directories with a regular `auth.json` marker and
///   no user config, hooks, plugins, skills, rules, or marketplaces. This file
///   never opens, parses, copies, or logs `auth.json`; only its metadata and
///   existence are checked. `~/.codex`, the active `CODEX_HOME`, and
///   account-switcher backups are rejected.
/// - OpenCode: only the official data directory (`XDG_DATA_HOME/opencode`,
///   falling back to `$HOME/.local/share/opencode`) is considered. OpenCode V2
///   stores provider credentials in `opencode.db` (SQLite) and keeps one row per
///   saved account. Discovery projects only `id` and `label` for rows whose
///   integration is the confirmed OpenCode Go integration (`opencode-go`) and
///   whose value declares an API-key type; it never selects, parses, or returns
///   the `value` column. Several accounts therefore produce several candidates
///   with stable identifiers, and nothing is chosen by `active` or insertion
///   order. The shared generic `opencode` integration also stores Console/Zen
///   service-account keys and cannot be verified per row as Go, so it is never
///   treated as a Go source. The legacy `auth.json` is surfaced from safe file
///   metadata only when there is no credential database, and its key/type is
///   parsed only after an explicit binding.
/// - Antigravity: produces at most one candidate for the official `agy`
///   executable at its installer location. Presence is not an account check:
///   no credential, setting, or CLI output is read, and the candidate points at
///   the executable so one click can bind the current login.
public struct LocalAccountDiscovery: Sendable {
    private let environment: [String: String]

    public init() {
        self.environment = ProcessInfo.processInfo.environment
    }

    /// Test seam: lets fixtures provide `HOME`, `CODEX_HOME`, and
    /// `XDG_DATA_HOME` without touching the real user environment.
    init(environment: [String: String]) {
        self.environment = environment
    }

    /// Scans only the fixed locations documented above, off the main thread.
    /// The call returns an empty list instead of surfacing partial errors.
    public func discover(in home: URL) async -> [LocalAccountCandidate] {
        let environment = self.environment
        return await Task.detached(priority: .utility) {
            LocalAccountDiscovery.scan(in: home, environment: environment)
        }.value
    }

    /// Reads the official OpenCode Go API key only after the user explicitly
    /// binds a file. Both the current SQLite store and the legacy `auth.json`
    /// are accepted. For a SQLite store that holds several Go accounts, pass the
    /// `credentialID` shown on the selected candidate; without it, exactly one
    /// matching account is required and an ambiguous store throws
    /// `.credentialSelectionRequired` instead of guessing. The value is returned
    /// to the caller for direct Keychain storage; this type never writes a copy,
    /// cache, log, or invocation argument containing it.
    public static func openCodeGoKey(from file: URL, credentialID: String? = nil) throws -> String {
        try openCodeGoKey(
            from: file,
            home: FileManager.default.homeDirectoryForCurrentUser,
            environment: ProcessInfo.processInfo.environment,
            credentialID: credentialID
        )
    }

    /// Test seam for the same reader with an injected home/environment. The
    /// public API above always uses the real user home.
    static func openCodeGoKey(
        from file: URL,
        home: URL,
        environment: [String: String],
        credentialID: String? = nil
    ) throws -> String {
        switch try credentialKind(at: file, home: home, environment: environment) {
        case .sqlite:
            return try SQLiteCredentialReader.openCodeKey(at: file, credentialID: credentialID)
        case .legacyJSON:
            return try legacyOpenCodeKey(at: file, home: home, environment: environment)
        }
    }

    // MARK: - Scan orchestration

    static func scan(in home: URL, environment: [String: String]) -> [LocalAccountCandidate] {
        guard let home = validatedHome(home) else { return [] }

        var candidates: [LocalAccountCandidate] = []
        candidates.append(contentsOf: codexCandidates(in: home, environment: environment))
        candidates.append(contentsOf: openCodeCandidates(in: home, environment: environment))
        candidates.append(contentsOf: antigravityCandidates(in: home))

        var seen = Set<String>()
        let unique = candidates.filter { seen.insert($0.id).inserted }
        return unique.sorted { lhs, rhs in
            let leftRank = providerRank(lhs.provider)
            let rightRank = providerRank(rhs.provider)
            if leftRank != rightRank { return leftRank < rightRank }
            if lhs.label != rhs.label { return lhs.label < rhs.label }
            return lhs.id < rhs.id
        }
    }

    private static func providerRank(_ provider: LocalAccountProvider) -> Int {
        switch provider {
        case .codex: return 0
        case .openCodeGo: return 1
        case .antigravity: return 2
        }
    }

    // MARK: - Codex

    private static func codexCandidates(in home: URL, environment: [String: String]) -> [LocalAccountCandidate] {
        let root = home.appendingPathComponent(".aicopilot", isDirectory: true)
        guard let rootStatus = status(at: root, followSymlinks: false),
              rootStatus.isDirectory,
              !rootStatus.isSymbolicLink,
              rootStatus.uid == getuid(),
              (rootStatus.mode & 0o022) == 0 else {
            return []
        }

        let children = (try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        let reserved = reservedCodexHomes(home: home, environment: environment)
        let executable = firstExecutable(named: "codex", in: home)

        var candidates: [LocalAccountCandidate] = []
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = child.lastPathComponent
            guard name.hasPrefix("codex-"), name.count > "codex-".count else { continue }
            guard !isBackupLikeCodexHome(name) else { continue }
            guard let childStatus = status(at: child, followSymlinks: false),
                  childStatus.isDirectory,
                  !childStatus.isSymbolicLink,
                  childStatus.uid == getuid(),
                  (childStatus.mode & 0o777) == 0o700 else {
                continue
            }

            let canonicalChild = child.resolvingSymlinksInPath().standardizedFileURL
            guard isContained(canonicalChild, in: root) else { continue }
            guard !reserved.contains(canonicalChild.path) else { continue }
            guard !hasForbiddenCodexEntries(in: canonicalChild) else { continue }
            guard safeCodexMarker(in: canonicalChild, home: home, environment: environment) != nil else {
                continue
            }

            candidates.append(
                LocalAccountCandidate(
                    id: identifier(provider: .codex, canonicalPath: canonicalChild.path),
                    provider: .codex,
                    label: name,
                    sourceURL: canonicalChild,
                    executableURL: executable
                )
            )
        }
        return candidates
    }

    private static func reservedCodexHomes(home: URL, environment: [String: String]) -> Set<String> {
        var reserved = Set<String>()
        reserved.insert(canonicalURL(home.appendingPathComponent(".codex", isDirectory: true)).path)
        if let environmentHome = absoluteURL(environment["HOME"]) {
            reserved.insert(canonicalURL(environmentHome.appendingPathComponent(".codex", isDirectory: true)).path)
        }
        if let activeHome = absoluteURL(environment["CODEX_HOME"]) {
            reserved.insert(canonicalURL(activeHome).path)
        }
        return reserved
    }

    private static func hasForbiddenCodexEntries(in directory: URL) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return true
        }
        for entry in entries {
            let lower = entry.lowercased()
            if lower == "config.toml" ||
                lower == "requirements.toml" ||
                lower == "hooks.json" ||
                lower == "hooks" ||
                lower == "agents.md" ||
                lower == "plugins" ||
                lower == "marketplaces" ||
                lower == "skills" ||
                lower == "rules" ||
                lower == ".rules" ||
                lower == ".tmp" ||
                lower.hasSuffix(".rules") {
                return true
            }
        }
        return false
    }

    /// The marker is only ever inspected as metadata. No Codex credential is
    /// opened or parsed here; a symlink is accepted only when it resolves to a
    /// regular user-owned file inside the same dedicated directory.
    private static func safeCodexMarker(
        in directory: URL,
        home: URL,
        environment: [String: String]
    ) -> URL? {
        let marker = directory.appendingPathComponent("auth.json", isDirectory: false)
        guard let markerStatus = status(at: marker, followSymlinks: false) else { return nil }

        let resolved: URL
        if markerStatus.isSymbolicLink {
            resolved = marker.resolvingSymlinksInPath().standardizedFileURL
            guard isContained(resolved, in: directory) else { return nil }
        } else {
            guard markerStatus.isRegular else { return nil }
            resolved = marker.standardizedFileURL
        }

        guard let targetStatus = status(at: resolved, followSymlinks: true),
              targetStatus.isRegular,
              targetStatus.uid == getuid(),
              (targetStatus.mode & 0o077) == 0,
              targetStatus.linkCount == 1,
              targetStatus.size <= Limits.maxCodexAuthMarkerBytes else {
            return nil
        }
        guard !isForbiddenCredentialPath(resolved, home: home, environment: environment) else { return nil }
        guard !isBackupLikeCredentialPath(resolved) else { return nil }
        return resolved
    }

    private static func isBackupLikeCodexHome(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.contains("cc-switch") || lower.contains("ccswitch") { return true }
        let tokens = lower.split(separator: "-").map(String.init)
        return tokens.contains("backup") ||
            tokens.contains("bak") ||
            tokens.contains("copy") ||
            tokens.contains("snapshot")
    }

    // MARK: - OpenCode

    private static func openCodeCandidates(in home: URL, environment: [String: String]) -> [LocalAccountCandidate] {
        let executable = firstExecutable(named: "opencode", in: home)

        var candidates: [LocalAccountCandidate] = []
        for dataRoot in openCodeDataRoots(in: home, environment: environment) {
            guard let root = validatedOpenCodeRoot(dataRoot, home: home, environment: environment) else {
                continue
            }

            let database = root.appendingPathComponent("opencode.db", isDirectory: false)
            if status(at: database, followSymlinks: false) != nil {
                guard let safeDatabase = safeCredentialFile(
                    at: database,
                    within: root,
                    home: home,
                    environment: environment,
                    maxBytes: Limits.maxDatabaseBytes
                ) else {
                    // The database exists but is not safe to touch. Do not
                    // fall back to the legacy file: in V2 it is stale.
                    continue
                }

                do {
                    switch try SQLiteCredentialReader.enumerate(at: safeDatabase) {
                    case let .credentials(records):
                        candidates.append(contentsOf: openCodeCandidates(
                            records: records,
                            database: safeDatabase,
                            executable: executable
                        ))
                        // A credential table is authoritative even when it has
                        // no Go row: auth.json is a stale migration source.
                        continue
                    case .notCredentialStore:
                        // This is a v1 database (or a different SQLite file).
                        // The legacy auth.json remains the authoritative store.
                        break
                    }
                } catch {
                    // A credential database exists; never use a possibly stale
                    // auth.json after a database read failure.
                    continue
                }
            }

            let legacy = root.appendingPathComponent("auth.json", isDirectory: false)
            guard let safeLegacy = safeCredentialFile(
                at: legacy,
                within: root,
                home: home,
                environment: environment,
                maxBytes: Limits.maxCredentialFileBytes
            ) else {
                continue
            }

            // Discovery sees only the safe file metadata. The JSON body is not
            // opened, parsed, or type-checked until the user binds this file;
            // a file without a Go key therefore fails at binding, not here.
            candidates.append(
                LocalAccountCandidate(
                    id: identifier(provider: .openCodeGo, canonicalPath: safeLegacy.path),
                    provider: .openCodeGo,
                    label: "OpenCode Go（本机 auth.json）",
                    sourceURL: safeLegacy,
                    executableURL: executable
                )
            )
        }
        return candidates
    }

    private static func openCodeCandidates(
        records: [SQLiteCredentialReader.Record],
        database: URL,
        executable: URL?
    ) -> [LocalAccountCandidate] {
        let baseLabels = records.map { openCodeDisplayLabel($0.label) }
        var labelCounts: [String: Int] = [:]
        for label in baseLabels {
            labelCounts[label, default: 0] += 1
        }

        return zip(records, baseLabels).map { record, baseLabel in
            let label = labelCounts[baseLabel, default: 0] > 1
                ? "\(baseLabel) · \(credentialSuffix(record.id))"
                : baseLabel
            return LocalAccountCandidate(
                id: identifier(
                    provider: .openCodeGo,
                    canonicalPath: database.path,
                    credentialID: record.id
                ),
                provider: .openCodeGo,
                label: label,
                sourceURL: database,
                executableURL: executable,
                credentialID: record.id
            )
        }
    }

    /// `label` is user-chosen display text, not a secret. Strip control
    /// characters and cap the length so a hostile or accidental value cannot
    /// flood the UI; an empty label becomes a neutral name.
    private static func openCodeDisplayLabel(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
        }
        let trimmed = String(String.UnicodeScalarView(filtered))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let capped = String(trimmed.prefix(Limits.maxCandidateLabelCharacters))
        return capped.isEmpty ? "OpenCode Go" : "OpenCode Go · \(capped)"
    }

    /// Only used to tell apart two accounts that share a label. The credential
    /// ID is an opaque row identifier, never key material.
    private static func credentialSuffix(_ credentialID: String) -> String {
        let tail = credentialID.suffix(4).filter { $0.isLetter || $0.isNumber }
        return tail.isEmpty ? "…" : String(tail)
    }

    private static func openCodeDataRoots(in home: URL, environment: [String: String]) -> [URL] {
        var roots: [URL] = []
        if let xdg = absoluteURL(environment["XDG_DATA_HOME"]) {
            roots.append(xdg.appendingPathComponent("opencode", isDirectory: true))
        }
        roots.append(home.appendingPathComponent(".local/share/opencode", isDirectory: true))

        var seen = Set<String>()
        return roots.compactMap { root in
            let identity = canonicalURL(root).path
            guard seen.insert(identity).inserted else { return nil }
            return root
        }
    }

    private static func validatedOpenCodeRoot(
        _ root: URL,
        home: URL,
        environment: [String: String]
    ) -> URL? {
        guard let rootStatus = status(at: root, followSymlinks: false) else { return nil }

        let resolved: URL
        if rootStatus.isSymbolicLink {
            resolved = root.resolvingSymlinksInPath().standardizedFileURL
        } else {
            guard rootStatus.isDirectory else { return nil }
            resolved = root.standardizedFileURL
        }

        guard let resolvedStatus = status(at: resolved, followSymlinks: true),
              resolvedStatus.isDirectory,
              resolvedStatus.uid == getuid(),
              (resolvedStatus.mode & 0o022) == 0 else {
            return nil
        }
        guard !isForbiddenCredentialPath(resolved, home: home, environment: environment) else { return nil }
        return resolved
    }

    /// Validates a credential file before any parser sees it: absolute file
    /// URL, regular file, current-user owner, no group/other permissions, a
    /// byte cap, and a symlink target that stays inside the expected directory.
    private static func safeCredentialFile(
        at url: URL,
        within root: URL,
        home: URL,
        environment: [String: String],
        maxBytes: Int
    ) -> URL? {
        guard url.isFileURL,
              url.path.hasPrefix("/"),
              !url.path.contains("~") else {
            return nil
        }
        let original = url.standardizedFileURL
        guard let originalStatus = status(at: original, followSymlinks: false) else { return nil }

        let resolved: URL
        if originalStatus.isSymbolicLink {
            resolved = original.resolvingSymlinksInPath().standardizedFileURL
            guard isContained(resolved, in: root) else { return nil }
        } else {
            guard originalStatus.isRegular,
                  originalStatus.uid == getuid(),
                  (originalStatus.mode & 0o077) == 0,
                  originalStatus.size <= maxBytes else {
                return nil
            }
            resolved = original
        }

        guard let targetStatus = status(at: resolved, followSymlinks: true),
              targetStatus.isRegular,
              targetStatus.uid == getuid(),
              (targetStatus.mode & 0o077) == 0,
              targetStatus.size <= maxBytes else {
            return nil
        }
        guard !isForbiddenCredentialPath(resolved, home: home, environment: environment) else { return nil }
        guard !isBackupLikeCredentialPath(resolved) else { return nil }
        return resolved
    }

    // MARK: - Legacy auth.json

    private enum CredentialKind {
        case sqlite
        case legacyJSON
    }

    private static func credentialKind(
        at file: URL,
        home: URL,
        environment: [String: String]
    ) throws -> CredentialKind {
        let opened = try openSafeFile(
            at: file,
            maxBytes: Limits.maxDatabaseBytes,
            root: nil,
            home: home,
            environment: environment
        )
        defer { _ = close(opened.fd) }

        let prefix = try readPrefix(fd: opened.fd, count: 16)
        return prefix == sqliteMagic ? .sqlite : .legacyJSON
    }

    private static let sqliteMagic = Data("SQLite format 3\u{0}".utf8)

    /// Legacy OpenCode V1 `auth.json` is a flat object keyed by integration id.
    /// Only the explicit `opencode-go` entry is treated as a Go credential.
    /// The shared `opencode` integration is the Console/Zen service-account
    /// connection in current OpenCode and a row/file under that id cannot be
    /// verified as Go, so it is never read for a key: a Console key sent to the
    /// Go usage endpoint would be the wrong account rather than a quota.
    private static let openCodeGoIntegrationID = "opencode-go"

    private static func legacyOpenCodeKey(
        at file: URL,
        home: URL,
        environment: [String: String]
    ) throws -> String {
        let opened = try openSafeFile(
            at: file,
            maxBytes: Limits.maxCredentialFileBytes,
            root: nil,
            home: home,
            environment: environment
        )
        defer { _ = close(opened.fd) }

        let data = try readAll(fd: opened.fd, maxBytes: Limits.maxCredentialFileBytes)
        let normalized: Data
        if data.prefix(3) == Data([0xEF, 0xBB, 0xBF]) {
            normalized = Data(data.dropFirst(3))
        } else {
            normalized = data
        }

        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: normalized, options: [])
        } catch {
            throw LocalAccountDiscoveryError.unsupportedSchema
        }
        guard let dictionary = object as? [String: Any] else {
            throw LocalAccountDiscoveryError.unsupportedSchema
        }
        return try legacyOpenCodeKey(from: dictionary)
    }

    private static func legacyOpenCodeKey(from object: [String: Any]) throws -> String {
        guard let rawEntry = object[openCodeGoIntegrationID] else {
            throw LocalAccountDiscoveryError.missingCredential
        }
        guard let entry = rawEntry as? [String: Any] else {
            throw LocalAccountDiscoveryError.unsupportedSchema
        }
        guard let type = entry["type"] as? String else {
            throw LocalAccountDiscoveryError.unsupportedSchema
        }
        switch type {
        case "api":
            guard let rawKey = entry["key"] as? String else {
                throw LocalAccountDiscoveryError.unsupportedSchema
            }
            return try validatedKey(rawKey)
        case "oauth", "wellknown":
            throw LocalAccountDiscoveryError.notAPIKey
        default:
            throw LocalAccountDiscoveryError.unsupportedSchema
        }
    }

    private static func validatedKey(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LocalAccountDiscoveryError.missingCredential }
        guard trimmed.count <= Limits.maxKeyCharacters else { throw LocalAccountDiscoveryError.notAPIKey }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw LocalAccountDiscoveryError.notAPIKey
        }
        return trimmed
    }

    // MARK: - Filesystem boundaries

    private static func validatedHome(_ home: URL) -> URL? {
        guard home.isFileURL,
              home.path.hasPrefix("/"),
              !home.path.contains("~") else {
            return nil
        }
        let standardized = home.standardizedFileURL
        guard let homeStatus = status(at: standardized, followSymlinks: true),
              homeStatus.isDirectory else {
            return nil
        }
        return standardized.resolvingSymlinksInPath()
    }

    private static func absoluteURL(_ raw: String?, isDirectory: Bool = true) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !trimmed.contains("~"), trimmed != "/" else { return nil }
        return URL(fileURLWithPath: trimmed, isDirectory: isDirectory)
    }

    private static func canonicalURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func isContained(_ child: URL, in parent: URL) -> Bool {
        let childPath = canonicalURL(child).path
        let parentPath = canonicalURL(parent).path
        if childPath == parentPath { return true }
        let prefix = parentPath == "/" ? "/" : (parentPath.hasSuffix("/") ? parentPath : parentPath + "/")
        return childPath.hasPrefix(prefix)
    }

    private static func isForbiddenCredentialPath(
        _ url: URL,
        home: URL,
        environment: [String: String]
    ) -> Bool {
        let canonical = canonicalURL(url)
        let lowerPath = canonical.path.lowercased()
        let lowerHome = canonicalURL(home).path.lowercased()

        let forbiddenRoots = [
            lowerHome + "/.codex",
            lowerHome + "/.cc-switch",
            lowerHome + "/library/application support/cc switch",
            lowerHome + "/library/application support/cc-switch"
        ]
        for root in forbiddenRoots where lowerPath == root || lowerPath.hasPrefix(root + "/") {
            return true
        }

        let components = lowerPath.split(separator: "/").map(String.init)
        if components.contains(where: { $0 == "cc-switch" || $0 == "cc switch" || $0.hasPrefix(".cc-switch") }) {
            return true
        }
        if lowerPath.hasSuffix("/cc-switch.db") { return true }

        if let activeHome = absoluteURL(environment["CODEX_HOME"]),
           isContained(canonical, in: activeHome) {
            return true
        }
        if let environmentHome = absoluteURL(environment["HOME"]),
           isContained(canonical, in: environmentHome.appendingPathComponent(".codex", isDirectory: true)) {
            return true
        }
        return false
    }

    private static func isBackupLikeCredentialPath(_ url: URL) -> Bool {
        let components = url.pathComponents.map { $0.lowercased() }
        if components.contains("backup") || components.contains("backups") { return true }
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".bak") || name.hasSuffix(".backup") || name.hasSuffix(".old") { return true }
        if name.contains("cc-switch") || name.contains("ccswitch") { return true }
        return false
    }

    private struct FileStatus {
        let mode: mode_t
        let uid: uid_t
        let size: Int
        let linkCount: Int
        let isRegular: Bool
        let isDirectory: Bool
        let isSymbolicLink: Bool
        let device: dev_t
        let inode: ino_t
    }

    private static func status(at url: URL, followSymlinks: Bool) -> FileStatus? {
        var info = stat()
        let result: Int32
        if followSymlinks {
            result = stat(url.path, &info)
        } else {
            result = lstat(url.path, &info)
        }
        guard result == 0 else { return nil }

        return FileStatus(
            mode: info.st_mode,
            uid: info.st_uid,
            size: Int(info.st_size),
            linkCount: Int(info.st_nlink),
            isRegular: (info.st_mode & S_IFMT) == S_IFREG,
            isDirectory: (info.st_mode & S_IFMT) == S_IFDIR,
            isSymbolicLink: (info.st_mode & S_IFMT) == S_IFLNK,
            device: info.st_dev,
            inode: info.st_ino
        )
    }

    /// For an explicit binding the caller picked the file, so any absolute
    /// location is allowed as long as the symlink target is a regular,
    /// user-owned file and not a known account-switcher/Codex credential path.
    /// For discovery, `root` additionally pins the resolved target to the
    /// official provider directory.
    private static func resolveSafeFile(
        _ url: URL,
        root: URL?,
        home: URL,
        environment: [String: String]
    ) throws -> URL {
        guard url.isFileURL,
              url.path.hasPrefix("/"),
              !url.path.contains("~") else {
            throw LocalAccountDiscoveryError.unsupportedPath
        }

        let original = url.standardizedFileURL
        guard let originalStatus = status(at: original, followSymlinks: false) else {
            throw LocalAccountDiscoveryError.unreadable
        }

        let resolved: URL
        if originalStatus.isSymbolicLink {
            resolved = original.resolvingSymlinksInPath().standardizedFileURL
        } else {
            resolved = original
        }

        guard let targetStatus = status(at: resolved, followSymlinks: true),
              targetStatus.isRegular else {
            throw LocalAccountDiscoveryError.notRegularFile
        }
        if let root, !isContained(resolved, in: root) {
            throw LocalAccountDiscoveryError.unsafeOwnership
        }
        guard !isForbiddenCredentialPath(resolved, home: home, environment: environment) else {
            throw LocalAccountDiscoveryError.unsafeOwnership
        }
        guard !isBackupLikeCredentialPath(resolved) else {
            throw LocalAccountDiscoveryError.unsafeOwnership
        }
        return resolved
    }

    private static func openSafeFile(
        at url: URL,
        maxBytes: Int,
        root: URL?,
        home: URL,
        environment: [String: String]
    ) throws -> (fd: Int32, size: Int) {
        let resolved = try resolveSafeFile(url, root: root, home: home, environment: environment)
        let fd = open(resolved.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw LocalAccountDiscoveryError.unreadable }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            _ = close(fd)
            throw LocalAccountDiscoveryError.unreadable
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            _ = close(fd)
            throw LocalAccountDiscoveryError.notRegularFile
        }
        guard info.st_uid == getuid() else {
            _ = close(fd)
            throw LocalAccountDiscoveryError.unsafeOwnership
        }
        guard (info.st_mode & 0o077) == 0 else {
            _ = close(fd)
            throw LocalAccountDiscoveryError.unsafeOwnership
        }
        let size = Int(info.st_size)
        guard size >= 0, size <= maxBytes else {
            _ = close(fd)
            throw LocalAccountDiscoveryError.tooLarge
        }
        return (fd, size)
    }

    private static func readPrefix(fd: Int32, count: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: count)
        while data.count < count {
            let remaining = count - data.count
            let readCount = buffer.withUnsafeMutableBytes { raw in
                read(fd, raw.baseAddress, remaining)
            }
            guard readCount >= 0 else { throw LocalAccountDiscoveryError.unreadable }
            if readCount == 0 { break }
            data.append(contentsOf: buffer.prefix(Int(readCount)))
        }
        return data
    }

    private static func readAll(fd: Int32, maxBytes: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let readCount = buffer.withUnsafeMutableBytes { raw in
                read(fd, raw.baseAddress, raw.count)
            }
            guard readCount >= 0 else { throw LocalAccountDiscoveryError.unreadable }
            if readCount == 0 { break }
            if data.count + Int(readCount) > maxBytes {
                throw LocalAccountDiscoveryError.tooLarge
            }
            data.append(contentsOf: buffer.prefix(Int(readCount)))
        }
        return data
    }

    // MARK: - Identifier

    private static func identifier(
        provider: LocalAccountProvider,
        canonicalPath: String,
        credentialID: String? = nil
    ) -> String {
        var material = "\(provider.rawValue)\u{0}\(canonicalPath)"
        if let credentialID {
            material += "\u{0}\(credentialID)"
        }
        let digest = SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(provider.rawValue):\(digest)"
    }

    // MARK: - Executable candidates

    private static func firstExecutable(named name: String, in home: URL) -> URL? {
        for candidate in executableCandidates(named: name, in: home) {
            if let executable = validatedExecutable(candidate, home: home) {
                return executable
            }
        }
        return nil
    }

    /// Standard package-manager locations only. No `PATH` parsing and no
    /// recursive home scan; the user confirms or replaces the suggestion when
    /// binding the profile.
    private static func executableCandidates(named name: String, in home: URL) -> [URL] {
        var candidates: [URL] = []
        switch name {
        case "codex":
            candidates.append(home.appendingPathComponent(".local/bin/codex", isDirectory: false))
            candidates.append(home.appendingPathComponent(".bun/bin/codex", isDirectory: false))
            candidates.append(home.appendingPathComponent(".npm-global/bin/codex", isDirectory: false))
            candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/codex", isDirectory: false))
            candidates.append(URL(fileURLWithPath: "/usr/local/bin/codex", isDirectory: false))
            candidates.append(URL(fileURLWithPath: "/usr/bin/codex", isDirectory: false))
        case "opencode":
            candidates.append(home.appendingPathComponent(".opencode/bin/opencode", isDirectory: false))
            candidates.append(home.appendingPathComponent(".local/bin/opencode", isDirectory: false))
            candidates.append(home.appendingPathComponent(".bun/bin/opencode", isDirectory: false))
            candidates.append(home.appendingPathComponent(".npm-global/bin/opencode", isDirectory: false))
            candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/opencode", isDirectory: false))
            candidates.append(URL(fileURLWithPath: "/usr/local/bin/opencode", isDirectory: false))
        case "agy":
            // Official installer default on macOS/Linux. Homebrew installs are
            // intentionally not probed here: the manual picker covers them, and
            // a home-relative path keeps discovery inside the selected home.
            candidates.append(home.appendingPathComponent(".local/bin/agy", isDirectory: false))
        default:
            break
        }
        return candidates
    }

    private static func validatedExecutable(_ url: URL, home: URL) -> URL? {
        guard let fileStatus = status(at: url, followSymlinks: true),
              fileStatus.isRegular else {
            return nil
        }
        let resolved = canonicalURL(url)
        if isContained(resolved, in: home), fileStatus.uid != getuid() {
            return nil
        }
        guard FileManager.default.isExecutableFile(atPath: resolved.path) else { return nil }
        return resolved
    }

    private enum Limits {
        static let maxCredentialFileBytes = 256 * 1024
        static let maxDatabaseBytes = 8 * 1024 * 1024 * 1024
        static let maxCodexAuthMarkerBytes = 1 * 1024 * 1024
        static let maxCredentialValueBytes = 64 * 1024
        static let maxKeyCharacters = 4096
        static let maxCandidateLabelCharacters = 64
    }

    // MARK: - Antigravity

    /// Antigravity has no verified multi-account store, so no account is
    /// enumerated. The official `agy` executable is a credential-free marker:
    /// its presence only lets one click bind the current login. The candidate
    /// points at the executable itself, and this file never runs it, reads its
    /// settings, or touches its credential store.
    private static func antigravityCandidates(in home: URL) -> [LocalAccountCandidate] {
        guard let executable = firstExecutable(named: "agy", in: home) else {
            return []
        }
        return [
            LocalAccountCandidate(
                id: identifier(provider: .antigravity, canonicalPath: executable.path),
                provider: .antigravity,
                label: "Antigravity CLI（当前登录）",
                sourceURL: executable,
                executableURL: executable
            )
        ]
    }

    // MARK: - SQLite reader

    /// Read-only access to the OpenCode V2 `credential` table.
    ///
    /// The connection is a normal read-only SQLite connection (`mode=ro`), not
    /// `immutable=1`: a live OpenCode database may have a valid WAL sidecar and
    /// must still be readable. `query_only` and `trusted_schema=OFF` keep the
    /// session from writing or executing schema-embedded functions, and every
    /// read runs inside one short transaction so a writer cannot change the
    /// snapshot halfway through. Discovery projects `id` and `label` only; the
    /// `value` column is filtered by its fixed `$.type` and read solely when the
    /// caller supplies the credential ID to bind (or when exactly one Go
    /// account exists and no selection is needed).
    private enum SQLiteCredentialReader {
        struct Record: Equatable {
            let id: String
            let label: String
        }

        enum Enumeration {
            case notCredentialStore
            case credentials([Record])
        }

        private static let goIntegrationID = "opencode-go"
        private static let requiredColumns: Set<String> = ["id", "integration_id", "label", "value"]
        private static let maxRows = 256
        private static let maxIDBytes = 256
        private static let maxLabelBytes = 1024
        private static let maxColumnNameBytes = 128
        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        static func enumerate(at url: URL) throws -> Enumeration {
            try withReadOnlyDatabase(at: url) { database in
                switch try credentialColumns(in: database) {
                case nil:
                    return .notCredentialStore
                case let columns?:
                    guard columns.isSuperset(of: requiredColumns) else {
                        throw LocalAccountDiscoveryError.unsupportedSchema
                    }
                }

                let sql = """
                SELECT id, label
                FROM credential
                WHERE integration_id = ?
                  AND CASE WHEN json_valid(value)
                           THEN json_extract(value, '$.type')
                      END IN ('key', 'api')
                ORDER BY label COLLATE NOCASE, id
                LIMIT \(maxRows)
                """
                let statement = try prepare(database, sql)
                defer { _ = sqlite3_finalize(statement) }
                try bindText(statement, 1, goIntegrationID)

                var records: [Record] = []
                while true {
                    let stepResult = sqlite3_step(statement)
                    if stepResult == SQLITE_DONE { break }
                    guard stepResult == SQLITE_ROW else { throw sqliteError(stepResult) }
                    guard let id = columnText(statement, 0, maxBytes: maxIDBytes), !id.isEmpty,
                          let label = columnText(statement, 1, maxBytes: maxLabelBytes) else {
                        continue
                    }
                    records.append(Record(id: id, label: label))
                }
                return .credentials(records)
            }
        }

        static func openCodeKey(at url: URL, credentialID: String?) throws -> String {
            try withReadOnlyDatabase(at: url) { database in
                switch try credentialColumns(in: database) {
                case nil:
                    throw LocalAccountDiscoveryError.unsupportedSchema
                case let columns?:
                    guard columns.isSuperset(of: requiredColumns) else {
                        throw LocalAccountDiscoveryError.unsupportedSchema
                    }
                }

                let selectedID: String
                if let credentialID {
                    guard !credentialID.isEmpty else {
                        throw LocalAccountDiscoveryError.missingCredential
                    }
                    selectedID = credentialID
                } else {
                    let sql = """
                    SELECT id
                    FROM credential
                    WHERE integration_id = ?
                      AND CASE WHEN json_valid(value)
                               THEN json_extract(value, '$.type')
                          END IN ('key', 'api')
                    LIMIT 2
                    """
                    let statement = try prepare(database, sql)
                    defer { _ = sqlite3_finalize(statement) }
                    try bindText(statement, 1, goIntegrationID)

                    var ids: [String] = []
                    while true {
                        let stepResult = sqlite3_step(statement)
                        if stepResult == SQLITE_DONE { break }
                        guard stepResult == SQLITE_ROW else { throw sqliteError(stepResult) }
                        if let id = columnText(statement, 0, maxBytes: maxIDBytes), !id.isEmpty {
                            ids.append(id)
                        }
                    }
                    guard let only = ids.first else {
                        throw LocalAccountDiscoveryError.missingCredential
                    }
                    guard ids.count == 1 else {
                        throw LocalAccountDiscoveryError.credentialSelectionRequired
                    }
                    selectedID = only
                }

                return try keyValue(in: database, credentialID: selectedID)
            }
        }

        private static func keyValue(in database: OpaquePointer, credentialID: String) throws -> String {
            let sql = """
            SELECT value
            FROM credential
            WHERE id = ? AND integration_id = ?
            LIMIT 1
            """
            let statement = try prepare(database, sql)
            defer { _ = sqlite3_finalize(statement) }
            try bindText(statement, 1, credentialID)
            try bindText(statement, 2, goIntegrationID)

            let stepResult = sqlite3_step(statement)
            if stepResult == SQLITE_DONE {
                throw LocalAccountDiscoveryError.missingCredential
            }
            guard stepResult == SQLITE_ROW else { throw sqliteError(stepResult) }
            guard let text = sqlite3_column_text(statement, 0) else {
                throw LocalAccountDiscoveryError.unsupportedSchema
            }
            let byteCount = Int(sqlite3_column_bytes(statement, 0))
            guard byteCount > 0, byteCount <= Limits.maxCredentialValueBytes else {
                throw LocalAccountDiscoveryError.tooLarge
            }
            let valueData = Data(bytes: text, count: byteCount)

            let object: Any
            do {
                object = try JSONSerialization.jsonObject(with: valueData, options: [])
            } catch {
                throw LocalAccountDiscoveryError.unsupportedSchema
            }
            guard let dictionary = object as? [String: Any] else {
                throw LocalAccountDiscoveryError.unsupportedSchema
            }
            guard let type = dictionary["type"] as? String else {
                throw LocalAccountDiscoveryError.unsupportedSchema
            }
            guard type == "key" || type == "api" else {
                throw LocalAccountDiscoveryError.notAPIKey
            }
            guard let rawKey = dictionary["key"] as? String else {
                throw LocalAccountDiscoveryError.unsupportedSchema
            }
            return try validatedKey(rawKey)
        }

        /// `nil` means the file has no `credential` table (a V1 database), which
        /// is the only case where the legacy `auth.json` may still be used.
        private static func credentialColumns(in database: OpaquePointer) throws -> Set<String>? {
            let existsSQL = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'credential' LIMIT 1"
            let exists = try prepare(database, existsSQL)
            defer { _ = sqlite3_finalize(exists) }
            let existsStep = sqlite3_step(exists)
            if existsStep == SQLITE_DONE { return nil }
            guard existsStep == SQLITE_ROW else { throw sqliteError(existsStep) }

            let statement = try prepare(database, "PRAGMA table_info(credential)")
            defer { _ = sqlite3_finalize(statement) }
            var columns = Set<String>()
            while true {
                let stepResult = sqlite3_step(statement)
                if stepResult == SQLITE_DONE { break }
                guard stepResult == SQLITE_ROW else { throw sqliteError(stepResult) }
                if let name = columnText(statement, 1, maxBytes: maxColumnNameBytes) {
                    columns.insert(name.lowercased())
                }
            }
            guard !columns.isEmpty else {
                throw LocalAccountDiscoveryError.unsupportedSchema
            }
            return columns
        }

        // MARK: Connection

        private static func withReadOnlyDatabase<T>(
            at url: URL,
            _ body: (OpaquePointer) throws -> T
        ) throws -> T {
            guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("~") else {
                throw LocalAccountDiscoveryError.unsupportedPath
            }

            let original = url.standardizedFileURL
            guard let originalStatus = status(at: original, followSymlinks: false) else {
                throw LocalAccountDiscoveryError.unreadable
            }
            let resolved = originalStatus.isSymbolicLink
                ? original.resolvingSymlinksInPath().standardizedFileURL
                : original
            guard let before = status(at: resolved, followSymlinks: true), before.isRegular else {
                throw LocalAccountDiscoveryError.notRegularFile
            }
            guard before.uid == getuid(), (before.mode & 0o077) == 0 else {
                throw LocalAccountDiscoveryError.unsafeOwnership
            }
            guard before.size <= Limits.maxDatabaseBytes else {
                throw LocalAccountDiscoveryError.tooLarge
            }
            guard try sqliteHeader(at: resolved) == sqliteMagic else {
                throw LocalAccountDiscoveryError.unsupportedSchema
            }

            var handle: OpaquePointer?
            let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
            let openResult = resolved.path.withCString { path in
                sqlite3_open_v2(path, &handle, flags, nil)
            }
            guard openResult == SQLITE_OK, let database = handle else {
                if let handle { _ = sqlite3_close(handle) }
                throw openError(openResult)
            }
            defer { _ = sqlite3_close(database) }

            _ = sqlite3_busy_timeout(database, 1500)
            try execute(database, "PRAGMA query_only = ON")
            try execute(database, "PRAGMA trusted_schema = OFF")

            guard let after = status(at: resolved, followSymlinks: true),
                  after.isRegular,
                  after.device == before.device,
                  after.inode == before.inode else {
                throw LocalAccountDiscoveryError.databaseUnavailable
            }

            try execute(database, "BEGIN")
            do {
                let value = try body(database)
                _ = sqlite3_exec(database, "COMMIT", nil, nil, nil)
                return value
            } catch {
                _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }

        private static func sqliteHeader(at url: URL) throws -> Data {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw LocalAccountDiscoveryError.unreadable }
            defer { _ = close(fd) }

            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 16)
            while data.count < 16 {
                let count = buffer.withUnsafeMutableBytes { raw in
                    read(fd, raw.baseAddress, 16 - data.count)
                }
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(Int(count)))
            }
            return data
        }

        private static func execute(_ database: OpaquePointer, _ sql: String) throws {
            let result = sql.withCString { pointer in
                sqlite3_exec(database, pointer, nil, nil, nil)
            }
            guard result == SQLITE_OK else { throw sqliteError(result) }
        }

        private static func prepare(_ database: OpaquePointer, _ sql: String) throws -> OpaquePointer {
            var statement: OpaquePointer?
            let result = sql.withCString { pointer in
                sqlite3_prepare_v2(database, pointer, -1, &statement, nil)
            }
            guard result == SQLITE_OK, let statement else {
                throw sqliteError(result)
            }
            return statement
        }

        private static func bindText(_ statement: OpaquePointer, _ index: Int32, _ value: String) throws {
            let result = value.withCString { pointer in
                sqlite3_bind_text(statement, index, pointer, -1, transient)
            }
            guard result == SQLITE_OK else { throw sqliteError(result) }
        }

        /// Bounded so a hostile row cannot make discovery allocate an
        /// arbitrarily large identifier or label.
        private static func columnText(
            _ statement: OpaquePointer,
            _ index: Int32,
            maxBytes: Int
        ) -> String? {
            guard let pointer = sqlite3_column_text(statement, index) else { return nil }
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, count <= maxBytes else { return nil }
            return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
        }

        private static func sqliteError(_ code: Int32) -> LocalAccountDiscoveryError {
            switch code & 0xFF {
            case SQLITE_BUSY, SQLITE_LOCKED:
                return .databaseBusy
            case SQLITE_NOTADB, SQLITE_CORRUPT, SQLITE_ERROR:
                return .unsupportedSchema
            case SQLITE_CANTOPEN, SQLITE_READONLY, SQLITE_PERM:
                return .databaseBusy
            default:
                return .databaseUnavailable
            }
        }

        private static func openError(_ code: Int32) -> LocalAccountDiscoveryError {
            switch code & 0xFF {
            case SQLITE_CANTOPEN, SQLITE_PERM:
                return .databaseBusy
            case SQLITE_NOTADB:
                return .unsupportedSchema
            default:
                return .databaseUnavailable
            }
        }
    }
}
