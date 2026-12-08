import Foundation
import SQLite3

/// Stable reference to a bound account, used by the settings UI after a
/// discovery result is accepted.
enum AccountReference: Equatable {
    case codex(UUID)
    case openCodeGo(UUID)
    case antigravityCLI(UUID)
    case antigravitySnapshot(UUID)
}

enum AccountCandidateStatus: Equatable {
    case available
    case configured(String)
    case unavailable(String)
}

enum AccountBindingResult: Equatable {
    case bound(AccountReference)
    case alreadyConfigured(String)
    case rejected(String)
}

/// Pure decisions about discovery results. No network, no Keychain read, and no
/// file content read except the one-time, user-authorized OpenCode key probe that
/// proves the chosen file really is an auth file.
enum AccountBinder {
    enum Kind: Equatable {
        case codexHome
        case openCodeAuthFile
        case antigravityCLI(URL)
        case antigravitySnapshotFile
        case unsupported(String)
    }

    static func classify(_ candidate: LocalAccountCandidate) -> Kind {
        switch candidate.provider {
        case .codex:
            return .codexHome
        case .openCodeGo:
            return .openCodeAuthFile
        case .antigravity:
            if let executable = candidate.executableURL,
               PathChecks.isAbsolute(executable.path),
               PathChecks.isExecutable(executable.path) {
                return .antigravityCLI(executable)
            }
            if candidate.sourceURL.pathExtension.lowercased() == "json" {
                return .antigravitySnapshotFile
            }
            return .unsupported("未识别的 Antigravity 来源；需要 agy 可执行文件或 agy usage --json 导出")
        }
    }

    static func status(for candidate: LocalAccountCandidate, in settings: AppSettings) -> AccountCandidateStatus {
        switch classify(candidate) {
        case .codexHome:
            let home = PathChecks.canonical(candidate.sourceURL.path)
            if let owner = settings.codexProfiles.first(where: {
                CodexProfileIdentity.canonicalHome($0.homePath) == home
            }) {
                return .configured("已绑定为「\(CodexProfileIdentity.displayName(for: owner))」")
            }
            return .available
        case .openCodeAuthFile:
            if let owner = openCodeOwner(of: candidate, in: settings) {
                return .configured("已绑定为「\(owner.displayLabel)」")
            }
            guard AccountCredentials.identity(atPath: candidate.sourceURL.path) != nil else {
                return .unavailable("auth 文件不可读，或不是普通文件")
            }
            return .available
        case let .antigravityCLI(executable):
            guard let bound = settings.antigravityCLI else { return .available }
            let canonical = PathChecks.canonical(executable.path)
            if PathChecks.canonical(bound.executablePath) == canonical {
                return .configured("已绑定为「\(bound.displayLabel)」")
            }
            return .unavailable("已绑定另一个 agy；Antigravity 共享本机登录，只能保留一个实时账号")
        case .antigravitySnapshotFile:
            let path = PathChecks.canonical(candidate.sourceURL.path)
            if let existing = settings.antigravitySnapshots.first(where: {
                guard let file = $0.filePath else { return false }
                return PathChecks.canonical(file) == path
                    && $0.fileIdentity == AccountCredentials.identity(atPath: path)?.parameter
            }) {
                return .configured("已导入为快照「\(existing.displayLabel)」")
            }
            guard AccountCredentials.identity(atPath: candidate.sourceURL.path) != nil else {
                return .unavailable("快照文件不可读")
            }
            return .available
        case let .unsupported(reason):
            return .unavailable(reason)
        }
    }

    static func openCodeOwner(
        of candidate: LocalAccountCandidate,
        in settings: AppSettings
    ) -> OpenCodeGoAccount? {
        let path = PathChecks.canonical(candidate.sourceURL.path)
        let row = AccountLabels.normalizedCredentialID(candidate.credentialID)
        return settings.openCodeGoAccounts.first { account in
            guard let file = account.keySource.filePath else { return false }
            guard PathChecks.canonical(file) == path else { return false }
            return account.credentialID == row
        }
    }

    static func bind(
        _ candidate: LocalAccountCandidate,
        into settings: inout AppSettings,
        now: Date = Date(),
        readKey: (URL, String?) throws -> String = { url, credentialID in
            try LocalAccountDiscovery.openCodeGoKey(from: url, credentialID: credentialID)
        },
        loadSnapshot: (URL, String) throws -> AntigravitySnapshot = { url, label in
            try AntigravitySnapshotFactory.load(fileURL: url, label: label)
        }
    ) -> AccountBindingResult {
        switch status(for: candidate, in: settings) {
        case let .configured(detail):
            return .alreadyConfigured(detail)
        case let .unavailable(reason):
            return .rejected(reason)
        case .available:
            break
        }

        switch classify(candidate) {
        case .codexHome:
            let home = PathChecks.canonical(candidate.sourceURL.path)
            guard PathChecks.isAbsolute(home), PathChecks.isDirectory(home) else {
                return .rejected("Codex 登录目录不可用；请选择一个已存在的目录")
            }
            let profile = CodexProfile(
                name: AccountLabels.display(candidate.label, fallback: "Codex 配置档"),
                homePath: home,
                executablePath: candidate.executableURL.map { PathChecks.canonical($0.path) } ?? ""
            )
            settings.codexProfiles.append(profile)
            return .bound(.codex(profile.id))

        case .openCodeAuthFile:
            let path = PathChecks.canonical(candidate.sourceURL.path)
            guard AccountCredentials.identity(atPath: path) != nil else {
                return .rejected("auth 文件不可读，或不是普通文件")
            }
            let row = AccountLabels.normalizedCredentialID(candidate.credentialID)
            if AccountCredentials.isCredentialDatabase(atPath: path),
               row == nil {
                return .rejected(AccountActionError.credentialRecordRequired.message)
            }
            do {
                let key = try readKey(URL(fileURLWithPath: path), row)
                guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .rejected("该来源中没有可用的 OpenCode Go key")
                }
            } catch LocalAccountDiscoveryError.credentialSelectionRequired {
                return .rejected(AccountActionError.credentialRecordRequired.message)
            } catch LocalAccountDiscoveryError.missingCredential {
                return .rejected(AccountActionError.credentialRecordUnavailable.message)
            } catch {
                // Never surface the underlying value or message: it may echo file
                // contents. The user only needs to know the file was not usable.
                return .rejected("无法从该来源读取 OpenCode Go key；请确认文件或所选记录仍可用")
            }
            let account = OpenCodeGoAccount(
                label: AccountLabels.display(candidate.label, fallback: URL(fileURLWithPath: path).lastPathComponent),
                enabled: true,
                keySource: .file(path: path),
                credentialID: row
            )
            settings.openCodeGoAccounts.append(account)
            return .bound(.openCodeGo(account.id))

        case let .antigravityCLI(executable):
            let canonical = PathChecks.canonical(executable.path)
            guard PathChecks.isExecutable(canonical) else {
                return .rejected("agy 不可执行")
            }
            let account = AntigravityCLIAccount(
                label: AccountLabels.display(candidate.label, fallback: "当前 CLI 登录"),
                executablePath: canonical
            )
            settings.antigravityCLI = account
            return .bound(.antigravityCLI(account.id))

        case .antigravitySnapshotFile:
            let path = PathChecks.canonical(candidate.sourceURL.path)
            let label = AccountLabels.display(
                candidate.label,
                fallback: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            )
            do {
                let snapshot = try loadSnapshot(URL(fileURLWithPath: path), label)
                settings.antigravitySnapshots.append(snapshot)
                return .bound(.antigravitySnapshot(snapshot.id))
            } catch let error as AntigravitySnapshotError {
                return .rejected(error.message)
            } catch {
                return .rejected("无法导入该快照文件")
            }

        case let .unsupported(reason):
            return .rejected(reason)
        }
    }

    static func canonicalKey(_ candidate: LocalAccountCandidate) -> String {
        let source = PathChecks.canonical(candidate.sourceURL.path)
        let executable = candidate.executableURL.map { PathChecks.canonical($0.path) } ?? ""
        let row = AccountLabels.normalizedCredentialID(candidate.credentialID) ?? ""
        return "\(candidate.provider.rawValue)|\(source)|\(executable)|\(row)"
    }
}

/// Metadata-only enumeration for a database the user explicitly selected
/// outside the official OpenCode data directory (for example a custom
/// `OPENCODE_DB` path). It projects only row identifiers and labels so the UI
/// can offer a concrete choice; the selected key is still read through
/// `LocalAccountDiscovery.openCodeGoKey(from:credentialID:)`, which performs
/// the authoritative safety checks and value parsing. This is never used for
/// automatic scanning.
enum OpenCodeDatabaseEnumerator {
    struct Row: Equatable {
        let id: String
        let label: String
    }

    static let maxRows = 256

    static func candidates(at url: URL) throws -> [LocalAccountCandidate] {
        let path = PathChecks.canonical(url.path)
        guard PathChecks.isAbsolute(path) else {
            throw LocalAccountDiscoveryError.unsupportedPath
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular,
              let owner = attributes[.ownerAccountID] as? NSNumber,
              owner.uint32Value == getuid(),
              let permissions = attributes[.posixPermissions] as? NSNumber,
              (permissions.intValue & 0o077) == 0,
              let size = attributes[.size] as? NSNumber,
              size.int64Value <= 8 * 1024 * 1024 * 1024,
              AccountCredentials.isCredentialDatabase(atPath: path) else {
            throw LocalAccountDiscoveryError.unsafeOwnership
        }

        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let openResult = path.withCString { pointer in
            sqlite3_open_v2(pointer, &database, flags, nil)
        }
        guard openResult == SQLITE_OK, let database else {
            if let database { _ = sqlite3_close(database) }
            throw LocalAccountDiscoveryError.databaseUnavailable
        }
        defer { _ = sqlite3_close(database) }
        _ = sqlite3_busy_timeout(database, 1500)
        guard exec("PRAGMA query_only = ON", in: database),
              exec("PRAGMA trusted_schema = OFF", in: database),
              hasCredentialColumns(in: database) else {
            throw LocalAccountDiscoveryError.unsupportedSchema
        }

        let sql = """
        SELECT id, label
        FROM credential
        WHERE integration_id = 'opencode-go'
          AND CASE WHEN json_valid(value)
                   THEN json_extract(value, '$.type')
              END IN ('key', 'api')
        ORDER BY label COLLATE NOCASE, id
        LIMIT \(maxRows)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw LocalAccountDiscoveryError.unsupportedSchema
        }
        defer { _ = sqlite3_finalize(statement) }

        var rows: [Row] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw LocalAccountDiscoveryError.databaseUnavailable
            }
            guard let idText = sqlite3_column_text(statement, 0) else { continue }
            let idBytes = Int(sqlite3_column_bytes(statement, 0))
            guard idBytes > 0, idBytes <= 256 else { continue }
            let id = String(decoding: UnsafeBufferPointer(start: idText, count: idBytes), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            let label: String
            if let labelText = sqlite3_column_text(statement, 1) {
                let labelBytes = Int(sqlite3_column_bytes(statement, 1))
                if labelBytes > 0, labelBytes <= 1024 {
                    label = sanitizedLabel(
                        String(
                            decoding: UnsafeBufferPointer(start: labelText, count: labelBytes),
                            as: UTF8.self
                        )
                    )
                } else {
                    label = "OpenCode Go"
                }
            } else {
                label = "OpenCode Go"
            }
            rows.append(Row(id: id, label: label))
        }

        return rows.map { row in
            LocalAccountCandidate(
                id: "manual-opencode:" + QuotaIdentity.digest("\(path)\u{0}\(row.id)"),
                provider: .openCodeGo,
                label: "OpenCode Go · \(row.label)",
                sourceURL: URL(fileURLWithPath: path),
                credentialID: row.id
            )
        }
    }

    private static func hasCredentialColumns(in database: OpaquePointer) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(credential)", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            return false
        }
        defer { _ = sqlite3_finalize(statement) }
        var columns = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let name = sqlite3_column_text(statement, 1) else { continue }
            columns.insert(String(cString: name).lowercased())
        }
        return columns.isSuperset(of: ["id", "integration_id", "label", "value"])
    }

    private static func exec(_ sql: String, in database: OpaquePointer) -> Bool {
        sql.withCString { pointer in
            sqlite3_exec(database, pointer, nil, nil, nil)
        } == SQLITE_OK
    }

    private static func sanitizedLabel(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
        }
        let trimmed = String(String.UnicodeScalarView(filtered))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let capped = String(trimmed.prefix(120))
        return capped.isEmpty ? "OpenCode Go" : capped
    }
}

/// Drives the single "发现本机账号" action. The discovery itself is owned by
/// `LocalAccountDiscovery`; this controller only keeps its result, dedupes it,
/// and exposes whether each candidate is already bound.
@MainActor
final class AccountDiscoveryController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case scanning
        case finished(count: Int)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var candidates: [LocalAccountCandidate] = []
    @Published private(set) var lastScanAt: Date?

    let home: URL
    private var scanID: UUID?

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    var isScanning: Bool { phase == .scanning }

    func scan() {
        Task { [weak self] in
            _ = await self?.scanNow()
        }
    }

    /// Awaitable form used by the manual database picker. It keeps the same
    /// single-flight guard as the button action: a newer scan supersedes an
    /// older one and the stale result is never published.
    @discardableResult
    func scanNow() async -> [LocalAccountCandidate] {
        let id = UUID()
        scanID = id
        phase = .scanning
        let home = self.home
        let found = await LocalAccountDiscovery().discover(in: home)
        guard self.scanID == id else { return candidates }
        self.candidates = Self.deduped(found)
        self.lastScanAt = Date()
        self.phase = .finished(count: self.candidates.count)
        return self.candidates
    }

    /// Candidates that point at one exact on-disk source. For a V2 database
    /// this is a list of concrete credential rows, never one opaque "active"
    /// account.
    func candidates(forSourceAt path: String) -> [LocalAccountCandidate] {
        let canonical = PathChecks.canonical(path)
        return candidates.filter {
            $0.provider == .openCodeGo
                && PathChecks.canonical($0.sourceURL.path) == canonical
        }
    }

    func reset() {
        scanID = nil
        phase = .idle
        candidates = []
        lastScanAt = nil
    }

    static func deduped(_ candidates: [LocalAccountCandidate]) -> [LocalAccountCandidate] {
        var seen = Set<String>()
        var result: [LocalAccountCandidate] = []
        for candidate in candidates {
            let key = AccountBinder.canonicalKey(candidate)
            guard seen.insert(key).inserted else { continue }
            result.append(candidate)
        }
        return result
    }
}
