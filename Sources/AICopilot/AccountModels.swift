import Foundation
import QuotaCore

/// Where the OpenCode Go key for one account lives.
///
/// - `.keychain`: the app owns a generic-password item, keyed by the account's
///   stable UUID. The secret is read only when a request is made.
/// - `.file(path:)`: the user explicitly authorized an existing OpenCode auth
///   file discovered by `LocalAccountDiscovery`. The path is non-secret
///   configuration; the key itself is read only after binding and only at
///   request time, and is never copied, hashed, or logged.
enum OpenCodeKeySource: Codable, Equatable {
    case keychain(KeychainReference)
    case file(path: String)

    var kindTitle: String {
        switch self {
        case .keychain:
            return "钥匙串"
        case .file:
            return "auth 文件"
        }
    }

    var filePath: String? {
        if case let .file(path) = self { return path }
        return nil
    }

    var keychainReference: KeychainReference? {
        if case let .keychain(reference) = self { return reference }
        return nil
    }

    var isLegacyKeychain: Bool {
        keychainReference == KeychainStore.legacyReference
    }
}

/// One OpenCode Go subscription. Every account has its own UUID, its own label,
/// and its own cache identity, so two accounts never share numbers or in-flight
/// state even when they point at the same billing pool.
struct OpenCodeGoAccount: Codable, Identifiable, Equatable {
    var id: UUID
    var label: String
    var enabled: Bool
    var keySource: OpenCodeKeySource
    /// Opaque OpenCode V2 credential-row identifier, when the source is a
    /// multi-account `opencode.db`. It is not a secret and is only used to read
    /// exactly the row the user picked. `nil` keeps every previously persisted
    /// shape valid: a legacy `auth.json` has no rows, and an account that was
    /// bound to a whole database before this field existed must be re-bound
    /// explicitly instead of silently following the database's active row.
    var credentialID: String?

    init(
        id: UUID = UUID(),
        label: String = "",
        enabled: Bool = true,
        keySource: OpenCodeKeySource,
        credentialID: String? = nil
    ) {
        self.id = id
        self.label = label
        self.enabled = enabled
        self.keySource = keySource
        self.credentialID = credentialID
    }

    var displayLabel: String {
        AccountLabels.display(label, fallback: "OpenCode Go 账号")
    }

    /// A short, non-secret description for the settings and quota cards.
    /// Credential paths are deliberately not shown in the primary label.
    var sourceDescription: String {
        switch keySource {
        case .keychain:
            return "钥匙串"
        case let .file(path):
            let name = URL(fileURLWithPath: path).lastPathComponent
            if let credentialID, !credentialID.isEmpty {
                return "\(name) · 记录 \(AccountLabels.shortIdentifier(credentialID))"
            }
            return "auth 文件 · \(name)"
        }
    }

    /// Two accounts are the same source only when both the canonical file and
    /// the selected OpenCode credential row match. Two rows in one database are
    /// independent accounts, not a duplicate binding.
    var sourceIdentity: String? {
        guard let path = keySource.filePath else { return nil }
        return AccountLabels.sourceIdentity(path: path, credentialID: credentialID)
    }
}

/// History is not identity. `capturedAt` is the moment this snapshot's numbers
/// were observed; `fileUpdatedAt` is only the source file's mtime and is
/// labelled as such in the UI.
struct AntigravitySnapshot: Codable, Identifiable, Equatable {
    var id: UUID
    var label: String
    var capturedAt: Date
    var sourceDescription: String
    var filePath: String?
    var fileUpdatedAt: Date?
    var fileIdentity: String?
    var windows: [QuotaWindow]
    var enabled: Bool
    /// The official CLI account this snapshot was captured from, when it came
    /// from a live card rather than an exported file.
    var capturedFromAccountID: UUID?

    init(
        id: UUID = UUID(),
        label: String,
        capturedAt: Date,
        sourceDescription: String,
        filePath: String? = nil,
        fileUpdatedAt: Date? = nil,
        fileIdentity: String? = nil,
        windows: [QuotaWindow],
        enabled: Bool = true,
        capturedFromAccountID: UUID? = nil
    ) {
        self.id = id
        self.label = label
        self.capturedAt = capturedAt
        self.sourceDescription = sourceDescription
        self.filePath = filePath
        self.fileUpdatedAt = fileUpdatedAt
        self.fileIdentity = fileIdentity
        self.windows = windows
        self.enabled = enabled
        self.capturedFromAccountID = capturedFromAccountID
    }

    var displayLabel: String {
        AccountLabels.display(label, fallback: "Antigravity 快照")
    }

    /// Used only by the quota card, where several offline records from the
    /// same shared login need their capture time in the title to be
    /// distinguishable. The editable settings label stays clean.
    var quotaDisplayLabel: String {
        "\(displayLabel) · \(Display.dateTime(capturedAt))"
    }

    /// Numbers stored in settings are a fixed record, not a live reading.
    var isOfflineSnapshot: Bool { true }

    static func == (lhs: AntigravitySnapshot, rhs: AntigravitySnapshot) -> Bool {
        lhs.id == rhs.id
            && lhs.label == rhs.label
            && lhs.capturedAt == rhs.capturedAt
            && lhs.sourceDescription == rhs.sourceDescription
            && lhs.filePath == rhs.filePath
            && lhs.fileUpdatedAt == rhs.fileUpdatedAt
            && lhs.fileIdentity == rhs.fileIdentity
            && lhs.enabled == rhs.enabled
            && lhs.capturedFromAccountID == rhs.capturedFromAccountID
            && QuotaWindowValue.same(lhs.windows, rhs.windows)
    }
}

/// One bound official Antigravity CLI. Antigravity shares a single local login
/// per machine, so exactly one executable can be live at a time; extra
/// historical readings are kept as offline snapshots instead.
struct AntigravityCLIAccount: Codable, Identifiable, Equatable {
    var id: UUID
    var label: String
    var executablePath: String
    var enabled: Bool

    init(
        id: UUID = UUID(),
        label: String = "",
        executablePath: String,
        enabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.executablePath = executablePath
        self.enabled = enabled
    }

    var displayLabel: String {
        AccountLabels.display(label, fallback: "当前 CLI 登录")
    }

    var trimmedExecutable: String {
        executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum AccountLabels {
    static func display(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    /// Stable, non-secret identity for a file-backed OpenCode source. The
    /// canonical path is paired with the selected credential row so two
    /// accounts in one database never collapse into one source, while a legacy
    /// `auth.json` (no row) keeps its past path-only identity.
    static func sourceIdentity(path: String, credentialID: String?) -> String {
        let canonical = PathChecks.canonical(path)
        let row = normalizedCredentialID(credentialID) ?? ""
        return "\(canonical)\u{0}\(row)"
    }

    static func normalizedCredentialID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A short, copy-safe rendering of an opaque credential-row identifier.
    static func shortIdentifier(_ raw: String, limit: Int = 10) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "…"
    }

    /// A short, non-secret rendering of a local path for dense settings rows.
    static func abbreviatedPath(_ path: String, limit: Int = 48) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let home = NSHomeDirectory()
        var display = trimmed
        if display.hasPrefix(home + "/") {
            display = "~/" + display.dropFirst(home.count + 1)
        }
        guard display.count > limit else { return display }
        let headLength = max(8, limit / 2)
        let tailLength = max(8, limit - headLength - 1)
        return String(display.prefix(headLength)) + "…" + String(display.suffix(tailLength))
    }
}

/// Field-by-field comparison for `QuotaWindow`, which `QuotaCore` does not
/// conform to `Equatable`. Comparing values (not identities) keeps settings
/// change detection honest without a retroactive conformance.
enum QuotaWindowValue {
    static func same(_ lhs: [QuotaWindow], _ rhs: [QuotaWindow]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (left, right) in zip(lhs, rhs) {
            guard left.label == right.label,
                  left.remainingPercent == right.remainingPercent,
                  left.remainingText == right.remainingText,
                  left.resetsAt == right.resetsAt,
                  left.resetText == right.resetText else {
                return false
            }
        }
        return true
    }
}

enum AccountActionError: Error, Equatable {
    case emptyKey
    case duplicateSource(String)
    case sourceUnreadable
    case sourceEmpty
    case antigravityAlreadyBound(String)
    case noLiveAntigravity
    case noSnapshotData
    case duplicateSnapshot(String)
    case invalidExecutable
    case credentialRecordRequired
    case credentialRecordUnavailable

    var message: String {
        switch self {
        case .emptyKey:
            return "Key 不能为空"
        case let .duplicateSource(detail):
            return "该来源已经配置：\(detail)"
        case .sourceUnreadable:
            return "无法读取该文件；请确认存在且可读"
        case .sourceEmpty:
            return "文件中没有可用的 OpenCode Go key"
        case let .antigravityAlreadyBound(detail):
            return "已绑定另一个 agy（\(detail)）。Antigravity 共享本机登录，请先解除绑定"
        case .noLiveAntigravity:
            return "尚未绑定当前 CLI；请先绑定官方 agy"
        case .noSnapshotData:
            return "当前 CLI 卡片还没有可保存的额度，请先刷新一次"
        case let .duplicateSnapshot(detail):
            return "相同文件内容已导入为「\(detail)」；如需新的记录请直接重新选择该文件的最新导出"
        case .invalidExecutable:
            return "agy 路径不可执行；请选择官方 CLI 的可执行文件"
        case .credentialRecordRequired:
            return "该 OpenCode 数据库需要选择一个具体记录；不会自动读取当前活动 Key"
        case .credentialRecordUnavailable:
            return "该数据库记录已更新或删除；为避免读取另一个账号，请重新选择具体记录"
        }
    }
}
