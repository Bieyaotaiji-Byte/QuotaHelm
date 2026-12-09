import Foundation
import QuotaCore
import UsageCore

struct CodexProfile: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var homePath: String
    var executablePath: String
    var enabled: Bool

    init(
        id: UUID = UUID(),
        name: String = "",
        homePath: String = "",
        executablePath: String = "",
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.homePath = homePath
        self.executablePath = executablePath
        self.enabled = enabled
    }

    /// Profiles persisted before per-account toggles existed have no `enabled`
    /// field; treat them as enabled instead of discarding the configuration.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        homePath = try container.decodeIfPresent(String.self, forKey: .homePath) ?? ""
        executablePath = try container.decodeIfPresent(String.self, forKey: .executablePath) ?? ""
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

struct UsageSourceSetting: Codable, Equatable {
    var enabled: Bool
    var path: String

    init(enabled: Bool = false, path: String = "") {
        self.enabled = enabled
        self.path = path
    }
}

struct QuotaFocus: Codable, Equatable {
    let targetID: String
    let fingerprint: String
    let windowKey: String

    func matches(_ window: QuotaWindow) -> Bool {
        windowKey == window.historyKey || windowKey == "label:\(window.label.trimmedWhitespace)"
    }
}

struct AppSettings: Codable, Equatable {
    /// Bumped when the on-disk shape changes. A v1 blob is decoded only by the
    /// explicit legacy path so a partial decode can never silently drop accounts.
    static let currentSchemaVersion = 2

    var schemaVersion: Int
    var codexProfiles: [CodexProfile]
    var openCodeGoAccounts: [OpenCodeGoAccount]
    var antigravityCLI: AntigravityCLIAccount?
    var antigravitySnapshots: [AntigravitySnapshot]
    var usageSources: [String: UsageSourceSetting]
    var refreshIntervalMinutes: Int
    var quotaFocus: QuotaFocus?
    /// Set once by the v1 migration. The first panel/settings open then checks
    /// only whether the legacy fixed Keychain item exists (attributes, never
    /// data) and adopts it as an account when present. The item itself is never
    /// read, rewritten, or deleted by the migration.
    var legacyOpenCodeKeyProbePending: Bool

    static let refreshChoices = [1, 5, 15, 30]

    init(
        codexProfiles: [CodexProfile] = [],
        openCodeGoAccounts: [OpenCodeGoAccount] = [],
        antigravityCLI: AntigravityCLIAccount? = nil,
        antigravitySnapshots: [AntigravitySnapshot] = [],
        usageSources: [String: UsageSourceSetting] = [:],
        refreshIntervalMinutes: Int = 5,
        legacyOpenCodeKeyProbePending: Bool = false,
        quotaFocus: QuotaFocus? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.codexProfiles = codexProfiles
        self.openCodeGoAccounts = openCodeGoAccounts
        self.antigravityCLI = antigravityCLI
        self.antigravitySnapshots = antigravitySnapshots
        self.usageSources = usageSources
        self.refreshIntervalMinutes = refreshIntervalMinutes
        self.legacyOpenCodeKeyProbePending = legacyOpenCodeKeyProbePending
        self.quotaFocus = quotaFocus
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        guard version == Self.currentSchemaVersion else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "settings schema \(version) is not handled by this version"
                )
            )
        }
        schemaVersion = version
        codexProfiles = try container.decodeIfPresent([CodexProfile].self, forKey: .codexProfiles) ?? []
        openCodeGoAccounts = try container.decodeIfPresent([OpenCodeGoAccount].self, forKey: .openCodeGoAccounts) ?? []
        antigravityCLI = try container.decodeIfPresent(AntigravityCLIAccount.self, forKey: .antigravityCLI)
        antigravitySnapshots = try container.decodeIfPresent([AntigravitySnapshot].self, forKey: .antigravitySnapshots) ?? []
        usageSources = try container.decodeIfPresent([String: UsageSourceSetting].self, forKey: .usageSources) ?? [:]
        refreshIntervalMinutes = try container.decodeIfPresent(Int.self, forKey: .refreshIntervalMinutes) ?? 5
        quotaFocus = try? container.decodeIfPresent(QuotaFocus.self, forKey: .quotaFocus)
        legacyOpenCodeKeyProbePending = try container.decodeIfPresent(
            Bool.self,
            forKey: .legacyOpenCodeKeyProbePending
        ) ?? false
    }

    var refreshInterval: TimeInterval {
        TimeInterval(max(1, min(120, refreshIntervalMinutes)) * 60)
    }

    func usageSetting(for source: UsageSource) -> UsageSourceSetting {
        usageSources[source.rawValue] ?? UsageSourceSetting()
    }

    mutating func setUsageSetting(_ setting: UsageSourceSetting, for source: UsageSource) {
        usageSources[source.rawValue] = setting
    }

    // MARK: - Accounts

    func openCodeAccount(id: UUID) -> OpenCodeGoAccount? {
        openCodeGoAccounts.first { $0.id == id }
    }

    func snapshot(id: UUID) -> AntigravitySnapshot? {
        antigravitySnapshots.first { $0.id == id }
    }

    var hasAnyQuotaAccount: Bool {
        !codexProfiles.isEmpty || !openCodeGoAccounts.isEmpty
            || antigravityCLI != nil || !antigravitySnapshots.isEmpty
    }

    // MARK: - Legacy migration

    /// The exact v1 payload. Every field is optional so a truncated or
    /// hand-edited blob still migrates what it can instead of resetting the app.
    struct LegacyV1: Decodable {
        var codexProfiles: [LegacyCodexProfile]?
        var antigravityExecutable: String?
        var usageSources: [String: UsageSourceSetting]?
        var refreshIntervalMinutes: Int?

        struct LegacyCodexProfile: Decodable {
            var id: UUID?
            var name: String?
            var homePath: String?
            var executablePath: String?
        }
    }

    /// Converts a v1 blob into the account model without touching the Keychain.
    /// Codex profiles keep their UUID (so their cached numbers stay valid) and
    /// the single `agy` executable becomes the one live Antigravity account.
    static func migrated(from legacy: LegacyV1) -> AppSettings {
        let profiles: [CodexProfile] = (legacy.codexProfiles ?? []).map { old in
            CodexProfile(
                id: old.id ?? UUID(),
                name: old.name ?? "",
                homePath: old.homePath ?? "",
                executablePath: old.executablePath ?? "",
                enabled: true
            )
        }

        let executable = (legacy.antigravityExecutable ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cli: AntigravityCLIAccount? = executable.isEmpty
            ? nil
            : AntigravityCLIAccount(label: "当前 CLI 登录", executablePath: executable)

        var settings = AppSettings(
            codexProfiles: profiles,
            openCodeGoAccounts: [],
            antigravityCLI: cli,
            antigravitySnapshots: [],
            usageSources: legacy.usageSources ?? [:],
            refreshIntervalMinutes: legacy.refreshIntervalMinutes ?? 5
        )
        settings.schemaVersion = currentSchemaVersion
        // Only a v1 payload can own the legacy fixed Keychain item. The probe is
        // deferred to the first user-visible surface so launch stays Keychain-free.
        settings.legacyOpenCodeKeyProbePending = true
        return settings
    }

    static func decodeLegacy(_ data: Data) -> LegacyV1? {
        try? JSONDecoder().decode(LegacyV1.self, from: data)
    }
}

/// Non-secret configuration only. OpenCode Go keys never enter this store.
@MainActor
final class SettingsStore: ObservableObject {
    nonisolated static let defaultsKey = "ai-copilot.settings.v2"
    nonisolated static let legacyDefaultsKey = "ai-copilot.settings.v1"

    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            save()
            onChange?()
        }
    }

    var onChange: (() -> Void)?

    private let defaults: UserDefaults
    private let key: String
    private let legacyKey: String

    init(
        defaults: UserDefaults = .standard,
        key: String = SettingsStore.defaultsKey,
        legacyKey: String = SettingsStore.legacyDefaultsKey
    ) {
        self.defaults = defaults
        self.key = key
        self.legacyKey = legacyKey

        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            self.settings = decoded
        } else if let legacyData = defaults.data(forKey: legacyKey),
                  let legacy = AppSettings.decodeLegacy(legacyData) {
            self.settings = AppSettings.migrated(from: legacy)
            if let data = try? JSONEncoder().encode(self.settings) {
                defaults.set(data, forKey: key)
            }
        } else {
            self.settings = AppSettings()
        }
    }

    func save() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key)
    }
}
