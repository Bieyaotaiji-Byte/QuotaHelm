import Combine
import Foundation
import Security
import UsageCore

enum PanelTab: String, CaseIterable, Identifiable {
    case quota
    case usage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quota:
            return "额度"
        case .usage:
            return "用量"
        }
    }
}

/// What the settings row needs to know about one Keychain-backed account.
/// The secret itself never leaves `AppModel`.
enum OpenCodeKeyAccess: Equatable {
    /// The source is not a Keychain item.
    case notKeychain
    /// No read has succeeded yet; an explicit read is available.
    case notCached
    /// The key is in this process's memory and refresh can use it silently.
    case cached
    /// A silent read was refused. Nothing but an explicit user action may try
    /// again, so a refresh can never raise an authorization dialog.
    case unlockRequired(OSStatus)
}

@MainActor
final class AppModel: ObservableObject {
    let settingsStore: SettingsStore
    let quota: QuotaEngine
    let usage: UsageEngine
    let discovery: AccountDiscoveryController
    let usageSourceDiscovery: UsageSourceDiscovery

    @Published var selectedTab: PanelTab = .quota
    /// Per-Keychain-item existence status. Attributes only; the secret is never
    /// fetched here.
    @Published private(set) var keychainStatuses: [KeychainReference: OpenCodeKeyStatus] = [:]
    /// Keychain items whose silent read was refused and that now need an
    /// explicit, user-initiated read. Published so the settings row can offer
    /// the action without polling the Keychain itself.
    @Published private(set) var keychainUnlockRequired: Set<KeychainReference> = []

    var closePanel: (() -> Void)?
    var openSettings: (() -> Void)?
    var quit: (() -> Void)?

    private let probe: AccountCredentialProbe
    private let keychain: KeychainAccess
    /// Secrets read successfully in this process. Never persisted or logged.
    /// Saving seeds the entry because the user just typed the key; an explicit
    /// unlock seeds it after the system dialog; a silent read seeds it only
    /// when macOS already trusted this binary.
    private var authorizedKeys: [KeychainReference: String] = [:]
    /// Sticky denial. Until save, remove, rebind, or an explicit unlock, routine
    /// reads fail closed without touching Security.framework again.
    private var keychainDenials: [KeychainReference: OSStatus] = [:]
    /// Invalidates an explicit unlock that was still waiting for the system
    /// dialog when the key was saved, cleared, or rebound.
    private var keychainEpochs: [KeychainReference: Int] = [:]
    private let generationStore: OpenCodeKeyGenerationStore
    /// Minimum spacing between on-demand synchronization ticks while the usage
    /// surface is visible. `UsageEngine.tabDidAppear()` still applies its own
    /// scan TTL, so this is a wake-up cadence, not a polling rate.
    let usageSyncInterval: TimeInterval

    init(
        settingsStore: SettingsStore? = nil,
        quota: QuotaEngine? = nil,
        usage: UsageEngine? = nil,
        discovery: AccountDiscoveryController? = nil,
        usageSourceDiscovery: UsageSourceDiscovery = UsageSourceDiscovery(),
        probe: AccountCredentialProbe = .live,
        keychain: KeychainAccess = .live,
        generationStore: OpenCodeKeyGenerationStore? = nil,
        usageSyncInterval: TimeInterval = 60
    ) {
        let store = settingsStore ?? SettingsStore()
        let quotaEngine = quota ?? QuotaEngine()
        let usageEngine = usage ?? UsageEngine(findCCSwitchUsageDatabase: usageSourceDiscovery.ccSwitchUsageDatabase)

        self.settingsStore = store
        self.quota = quotaEngine
        self.usage = usageEngine
        self.discovery = discovery ?? AccountDiscoveryController()
        self.usageSourceDiscovery = usageSourceDiscovery
        self.probe = probe
        self.keychain = keychain
        self.generationStore = generationStore ?? OpenCodeKeyGenerationStore()
        self.usageSyncInterval = min(3_600, max(0.01, usageSyncInterval))

        quotaEngine.readOpenCodeKey = { [weak self] account in
            self?.lookupOpenCodeKey(for: account) ?? .notSaved
        }

        // Present the cache synchronously. The runtime schedules background
        // refresh after launch, independently of opening the panel.
        quotaEngine.update(settings: store.settings, openCodeKeys: [:])
        usageEngine.update(settings: store.settings)
        store.onChange = { [weak self] in
            self?.settingsDidChange()
        }
    }

    // MARK: - Panel lifecycle

    func refreshQuotaInBackground() {
        // Read only metadata for bound items that need a status. Refreshes
        // reuse the process cache for keys and never present authorization UI.
        probeOpenCodeKeys(adoptLegacy: false)
        quota.panelDidOpen()
    }

    func panelDidOpen() {
        probeOpenCodeKeys()
        usage.update(settings: settingsStore.settings)
        quota.panelDidOpen()
        if selectedTab == .usage {
            usage.tabDidAppear()
        }
    }

    func select(_ tab: PanelTab) {
        selectedTab = tab
        if tab == .usage {
            usage.tabDidAppear()
        }
    }

    /// Called before the settings window becomes visible; refreshes the
    /// per-account badges without issuing any quota request.
    func settingsWillOpen() {
        probeOpenCodeKeys()
        usage.update(settings: settingsStore.settings)
    }

    // MARK: - Usage sources

    /// One-click discovery of the documented standard usage locations.
    ///
    /// Existing configuration is authoritative: a source is only touched when
    /// it has never been configured, or when the user explicitly enabled it but
    /// left the path empty. A source with a non-empty path (manual or previous
    /// automatic) or an explicit disable is left byte-for-byte alone.
    ///
    /// Discovery completes before `settingsStore.settings` is read for the
    /// write, and that read happens after the off-main probe returns, so a
    /// `@Published` refresh or a user edit made during discovery cannot be
    /// overwritten by a stale snapshot. The write is one atomic assignment,
    /// and the change observer plus an explicit `usage.update` bind the
    /// immediate scan to the final settings.
    @discardableResult
    func configureUsageSourcesAutomatically() async -> Int {
        guard !Task.isCancelled else { return 0 }
        // Filesystem probes run off the main actor; a locked SQLite database or
        // a large sessions tree must not freeze the panel. The settings snapshot
        // is deliberately read *after* this suspension, so an edit made while
        // discovery runs is never overwritten by a stale copy.
        let discovery = usageSourceDiscovery
        let discovered = await Task.detached(priority: .userInitiated) {
            discovery.discover()
        }.value
        guard !discovered.isEmpty, !Task.isCancelled else { return 0 }

        var settings = settingsStore.settings
        var applied = 0
        for candidate in discovered {
            guard PathChecks.isAbsolute(candidate.path) else { continue }
            if let existing = settings.usageSources[candidate.source.rawValue] {
                let path = existing.path.trimmingCharacters(in: .whitespacesAndNewlines)
                // A path is a more explicit setting than any standard path, and
                // an explicit disable is a user decision. Neither may be
                // overwritten by discovery, even when the path is missing.
                if !path.isEmpty || !existing.enabled { continue }
            }
            settings.setUsageSetting(
                UsageSourceSetting(enabled: true, path: candidate.path),
                for: candidate.source
            )
            applied += 1
        }
        guard applied > 0, !Task.isCancelled else { return 0 }

        settingsStore.settings = settings
        // The store's didSet normally performs this synchronously. Repeating it
        // here makes the scan independent of observer installation order.
        usage.update(settings: settingsStore.settings)
        // This is an explicit, one-shot user action, so it bypasses the scan
        // TTL. Routine synchronization below never does.
        usage.scan(manual: true)
        return applied
    }

    /// Local, on-demand refresh for the usage surface. The view invokes this
    /// from `.task(id: visibility.isVisible)`; hiding the panel or switching to
    /// another tab cancels the task. The loop never starts a network request,
    /// never outlives that task, and defers the actual scan frequency to
    /// `UsageEngine.tabDidAppear()` (including its TTL and coalescing rules).
    func synchronizeUsageWhileVisible() async {
        guard !Task.isCancelled else { return }
        usage.update(settings: settingsStore.settings)
        usage.tabDidAppear()

        while !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: UInt64(usageSyncInterval * 1_000_000_000))
            } catch {
                // Cooperative cancellation from SwiftUI's `.task`.
                return
            }
            guard !Task.isCancelled else { return }
            usage.update(settings: settingsStore.settings)
            usage.tabDidAppear()
        }
    }

    // MARK: - OpenCode Go accounts

    var hasOpenCodeGoKey: Bool {
        settingsStore.settings.openCodeGoAccounts.contains { account in
            switch account.keySource {
            case let .keychain(reference):
                return (keychainStatuses[reference] ?? .notChecked).isSaved
            case let .file(path):
                return probe.fileIdentity(path) != nil
            }
        }
    }

    func keyStatus(for account: OpenCodeGoAccount) -> OpenCodeKeyStatus {
        guard let reference = account.keySource.keychainReference else {
            guard let path = account.keySource.filePath else { return .notSaved }
            if AccountCredentials.isAmbiguousDatabaseBinding(
                path: path,
                credentialID: account.credentialID
            ) {
                return .unreadable(errSecDecode)
            }
            return probe.fileIdentity(path) == nil ? .notSaved : .saved
        }
        return keychainStatuses[reference] ?? .notChecked
    }

    @discardableResult
    func addOpenCodeAccount(label: String, key: String) throws -> UUID {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AccountActionError.emptyKey }

        let accountID = UUID()
        let reference = KeychainStore.reference(for: accountID)
        try keychain.save(trimmed, reference)
        generationStore.rotate(accountID: accountID)
        keychainStatuses[reference] = .saved
        rememberAuthorizedKey(trimmed, for: reference)

        var settings = settingsStore.settings
        settings.openCodeGoAccounts.append(
            OpenCodeGoAccount(
                id: accountID,
                label: AccountLabels.display(label, fallback: "OpenCode Go 账号"),
                keySource: .keychain(reference)
            )
        )
        settingsStore.settings = settings
        syncQuotaKeyState()
        return accountID
    }

    /// Binds an auth file the user explicitly chose. The key is read once to
    /// prove the file and, for a V2 database, the selected credential row are
    /// usable; it is then discarded and never stored or logged.
    @discardableResult
    func addOpenCodeAccount(
        fileURL: URL,
        label: String,
        credentialID: String? = nil
    ) throws -> UUID {
        let path = PathChecks.canonical(fileURL.path)
        guard probe.fileIdentity(path) != nil else {
            throw AccountActionError.sourceUnreadable
        }
        let row = AccountLabels.normalizedCredentialID(credentialID)
        if AccountCredentials.isCredentialDatabase(atPath: path), row == nil {
            // A whole-database binding cannot say which account it means. It
            // would silently follow whichever row OpenCode marks active.
            throw AccountActionError.credentialRecordRequired
        }
        let identity = AccountLabels.sourceIdentity(path: path, credentialID: row)
        if let owner = settingsStore.settings.openCodeGoAccounts.first(where: {
            $0.sourceIdentity == identity
        }) {
            throw AccountActionError.duplicateSource(owner.displayLabel)
        }

        let key: String
        do {
            key = try probe.readFileKey(path, row)
        } catch LocalAccountDiscoveryError.credentialSelectionRequired {
            throw AccountActionError.credentialRecordRequired
        } catch LocalAccountDiscoveryError.missingCredential {
            throw AccountActionError.credentialRecordUnavailable
        } catch {
            throw AccountActionError.sourceUnreadable
        }
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AccountActionError.sourceEmpty
        }

        var settings = settingsStore.settings
        let account = OpenCodeGoAccount(
            label: AccountLabels.display(label, fallback: URL(fileURLWithPath: path).lastPathComponent),
            keySource: .file(path: path),
            credentialID: row
        )
        settings.openCodeGoAccounts.append(account)
        settingsStore.settings = settings
        syncQuotaKeyState()
        return account.id
    }

    /// Replaces the file or database row behind an existing account. The new
    /// source is proved readable first; any failure leaves the old binding
    /// exactly as it was. There is deliberately no fallback to an active row or
    /// to another account when the old row disappears.
    func updateOpenCodeAccountSource(
        accountID: UUID,
        fileURL: URL,
        credentialID: String?,
        label: String? = nil
    ) throws {
        guard let index = settingsStore.settings.openCodeGoAccounts.firstIndex(where: { $0.id == accountID }) else {
            throw AccountActionError.sourceUnreadable
        }
        let path = PathChecks.canonical(fileURL.path)
        let row = AccountLabels.normalizedCredentialID(credentialID)
        if AccountCredentials.isCredentialDatabase(atPath: path), row == nil {
            throw AccountActionError.credentialRecordRequired
        }
        guard probe.fileIdentity(path) != nil else {
            throw AccountActionError.sourceUnreadable
        }
        let identity = AccountLabels.sourceIdentity(path: path, credentialID: row)
        if let owner = settingsStore.settings.openCodeGoAccounts.first(where: {
            $0.id != accountID && $0.sourceIdentity == identity
        }) {
            throw AccountActionError.duplicateSource(owner.displayLabel)
        }

        do {
            let key = try probe.readFileKey(path, row)
            guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AccountActionError.sourceEmpty
            }
        } catch let error as AccountActionError {
            throw error
        } catch LocalAccountDiscoveryError.credentialSelectionRequired {
            throw AccountActionError.credentialRecordRequired
        } catch LocalAccountDiscoveryError.missingCredential {
            throw AccountActionError.credentialRecordUnavailable
        } catch {
            throw AccountActionError.sourceUnreadable
        }

        if let oldReference = settingsStore.settings.openCodeGoAccounts[index].keySource.keychainReference {
            // Rebind invalidates the in-memory authorization immediately. The
            // item itself is preserved; only this account stops using it.
            forgetAuthorizedKey(oldReference)
            keychainStatuses.removeValue(forKey: oldReference)
        }

        var settings = settingsStore.settings
        settings.openCodeGoAccounts[index].keySource = .file(path: path)
        settings.openCodeGoAccounts[index].credentialID = row
        if let label {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                settings.openCodeGoAccounts[index].label = trimmed
            }
        }
        settingsStore.settings = settings
        quota.clearOpenCodeGoCache(accountID: accountID)
        syncQuotaKeyState()
    }

    func saveOpenCodeKey(accountID: UUID, key: String) throws {
        guard let account = settingsStore.settings.openCodeAccount(id: accountID),
              let reference = account.keySource.keychainReference else {
            throw AccountActionError.sourceUnreadable
        }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AccountActionError.emptyKey }
        try keychain.save(trimmed, reference)
        generationStore.rotate(accountID: accountID)
        keychainStatuses[reference] = .saved
        // The user typed this value, so it is already authorized. Seeding the
        // cache also discards an unlock that may still be waiting on a dialog.
        rememberAuthorizedKey(trimmed, for: reference)
        quota.clearOpenCodeGoCache(accountID: accountID)
        syncQuotaKeyState()
    }

    func clearOpenCodeKey(accountID: UUID) throws {
        guard let account = settingsStore.settings.openCodeAccount(id: accountID),
              let reference = account.keySource.keychainReference else { return }
        try keychain.delete(reference)
        generationStore.rotate(accountID: accountID)
        keychainStatuses[reference] = .notSaved
        forgetAuthorizedKey(reference)
        quota.clearOpenCodeGoCache(accountID: accountID)
        syncQuotaKeyState()
    }

    /// Removes the account record and its own Keychain item. The legacy fixed
    /// item is only deleted here, by an explicit user deletion of that account.
    func removeOpenCodeAccount(id: UUID) throws {
        guard let account = settingsStore.settings.openCodeAccount(id: id) else { return }
        if let reference = account.keySource.keychainReference {
            try keychain.delete(reference)
            forgetAuthorizedKey(reference)
            keychainStatuses.removeValue(forKey: reference)
        }
        generationStore.forget(accountID: id)

        var settings = settingsStore.settings
        settings.openCodeGoAccounts.removeAll { $0.id == id }
        settingsStore.settings = settings
        quota.clearOpenCodeGoCache(accountID: id)
        syncQuotaKeyState()
    }

    func openCodeTarget(for accountID: UUID) -> QuotaTarget? {
        quota.targets.first { target in
            if case .openCodeGo = target.kind { return target.accountID == accountID }
            return false
        }
    }

    /// Resolves the key for one refresh. Keychain access here is silent by
    /// construction: the process cache is consulted first, a previous denial
    /// fails closed, and the only Security.framework read is the
    /// interaction-disabled one. It can never raise the macOS ACL dialog.
    func lookupOpenCodeKey(for account: OpenCodeGoAccount) -> OpenCodeKeyLookup {
        switch account.keySource {
        case let .keychain(reference):
            if let key = authorizedKeys[reference] {
                return .found(key)
            }
            if let denied = keychainDenials[reference] {
                return .accessDenied(denied)
            }
            switch keychain.lookupSilently(reference) {
            case let .found(key):
                rememberAuthorizedKey(key, for: reference)
                return .found(key)
            case .notSaved:
                return classifyMissingKeychainData(reference)
            case let .accessDenied(status):
                rememberDeniedKey(reference, status: status)
                return .accessDenied(status)
            case let .unreadable(status):
                rememberDeniedKey(reference, status: status)
                return .unreadable(status)
            }
        case let .file(path):
            guard probe.fileIdentity(path) != nil else { return .notSaved }
            // An old whole-database binding has no row identity. Reading it
            // would follow the currently active row, which may now be another
            // account. Fail closed and require a fresh explicit selection.
            if AccountCredentials.isAmbiguousDatabaseBinding(
                path: path,
                credentialID: account.credentialID
            ) {
                return .unreadable(errSecDecode)
            }
            do {
                let key = try probe.readFileKey(path, account.credentialID)
                let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? .notSaved : .found(trimmed)
            } catch {
                return .unreadable(errSecDecode)
            }
        }
    }

    /// What the settings row should offer for this account.
    func keyAccess(for account: OpenCodeGoAccount) -> OpenCodeKeyAccess {
        guard let reference = account.keySource.keychainReference else {
            return .notKeychain
        }
        if authorizedKeys[reference] != nil { return .cached }
        if let denied = keychainDenials[reference] {
            return .unlockRequired(denied)
        }
        return .notCached
    }

    /// The only path allowed to show a Keychain dialog. It runs on a detached
    /// task so the system prompt cannot block the main actor, and it caches the
    /// key only if the account still points at the same item.
    ///
    /// An explicit unlock is also a user action, so a success may immediately
    /// refresh the account (a server 429 cool-down still wins).
    func unlockOpenCodeKey(accountID: UUID) async throws {
        guard let account = settingsStore.settings.openCodeAccount(id: accountID),
              let reference = account.keySource.keychainReference else {
            throw AccountActionError.sourceUnreadable
        }

        let epoch = keychainEpochs[reference, default: 0]
        let access = keychain
        let outcome = await Task.detached(priority: .userInitiated) {
            access.lookupAllowingInteraction(reference)
        }.value

        // A save, clear, remove, or rebind while the dialog was up wins.
        guard settingsStore.settings.openCodeAccount(id: accountID)?.keySource.keychainReference == reference,
              keychainEpochs[reference, default: 0] == epoch else {
            return
        }

        switch outcome {
        case let .found(key):
            keychainStatuses[reference] = .saved
            rememberAuthorizedKey(key, for: reference)
            syncQuotaKeyState()
            quota.refresh(targetID: QuotaEngine.openCodeTargetID(accountID))
        case .notSaved:
            switch classifyMissingKeychainData(reference) {
            case .notSaved:
                syncQuotaKeyState()
                throw KeychainStore.KeychainError.notSaved
            case let .accessDenied(status), let .unreadable(status):
                throw KeychainStore.KeychainError.failed(status)
            case .found:
                return
            }
        case let .accessDenied(status):
            rememberDeniedKey(reference, status: status)
            throw KeychainStore.KeychainError.failed(status)
        case let .unreadable(status):
            rememberDeniedKey(reference, status: status)
            throw KeychainStore.KeychainError.failed(status)
        }
    }

    private func rememberAuthorizedKey(_ key: String, for reference: KeychainReference) {
        authorizedKeys[reference] = key
        keychainDenials.removeValue(forKey: reference)
        keychainUnlockRequired.remove(reference)
        // Any unlock still waiting on a dialog is now stale.
        keychainEpochs[reference, default: 0] &+= 1
    }

    private func rememberDeniedKey(_ reference: KeychainReference, status: OSStatus) {
        keychainDenials[reference] = status
        keychainUnlockRequired.insert(reference)
    }

    private func forgetAuthorizedKey(_ reference: KeychainReference) {
        authorizedKeys.removeValue(forKey: reference)
        keychainDenials.removeValue(forKey: reference)
        keychainUnlockRequired.remove(reference)
        keychainEpochs[reference, default: 0] &+= 1
    }

    /// Legacy Keychain data searches can return item-not-found when the
    /// current code identity cannot access the value. Only the attributes
    /// search can confirm that the bound item is actually absent.
    private func classifyMissingKeychainData(_ reference: KeychainReference) -> OpenCodeKeyLookup {
        switch probe.keychainStatus(reference) {
        case .notSaved:
            forgetAuthorizedKey(reference)
            keychainStatuses[reference] = .notSaved
            return .notSaved
        case let .unreadable(status):
            rememberDeniedKey(reference, status: status)
            return .unreadable(status)
        case let .accessDenied(status):
            rememberDeniedKey(reference, status: status)
            return .accessDenied(status)
        case .notChecked, .saved:
            let status = errSecInteractionNotAllowed
            rememberDeniedKey(reference, status: status)
            return .accessDenied(status)
        }
    }

    /// Existence-only probe. Background checks skip legacy adoption and reuse
    /// verified metadata. Only a visible surface rechecks saved entries.
    func probeOpenCodeKeys(adoptLegacy: Bool = true) {
        if adoptLegacy { adoptUnownedLegacyKeyIfNeeded() }

        var statuses: [KeychainReference: OpenCodeKeyStatus] = [:]
        if let legacy = keychainStatuses[KeychainStore.legacyReference] {
            statuses[KeychainStore.legacyReference] = legacy
        }
        for account in settingsStore.settings.openCodeGoAccounts {
            guard let reference = account.keySource.keychainReference else { continue }
            if !adoptLegacy {
                guard account.enabled else { continue }
                if keychainStatuses[reference] == .saved {
                    statuses[reference] = .saved
                    continue
                }
            }
            let status = probe.keychainStatus(reference)
            // A locked Keychain or an in-progress explicit authorization is
            // transient. Keep a previously verified binding and its quotas.
            if status.isWarning, keychainStatuses[reference] == .saved {
                statuses[reference] = .saved
                continue
            }
            statuses[reference] = status
            if status == .notSaved {
                // The item is gone. A cached secret must not outlive it, and a
                // stale denial must not hide a later re-save.
                forgetAuthorizedKey(reference)
            }
        }
        keychainStatuses = statuses
        syncQuotaKeyState()
    }

    /// The v1 fixed item is adopted as one bound account, untouched: no copy,
    /// rewrite, or delete. Adoption happens only on an explicit surface open,
    /// so a first launch stays free of Keychain access.
    private func adoptUnownedLegacyKeyIfNeeded() {
        let alreadyOwned = settingsStore.settings.openCodeGoAccounts.contains {
            $0.keySource.isLegacyKeychain
        }
        guard !alreadyOwned else { return }

        let status = probe.keychainStatus(KeychainStore.legacyReference)
        keychainStatuses[KeychainStore.legacyReference] = status
        if status == .notSaved {
            forgetAuthorizedKey(KeychainStore.legacyReference)
        }

        var settings = settingsStore.settings
        switch status {
        case .saved:
            settings.legacyOpenCodeKeyProbePending = false
            settings.openCodeGoAccounts.append(
                OpenCodeGoAccount(
                    label: "OpenCode Go（旧版）",
                    keySource: .keychain(KeychainStore.legacyReference)
                )
            )
            settingsStore.settings = settings
        case .notSaved:
            if settings.legacyOpenCodeKeyProbePending {
                settings.legacyOpenCodeKeyProbePending = false
                settingsStore.settings = settings
            }
        case .accessDenied, .unreadable, .notChecked:
            // Indeterminate: keep the pending flag so a later unlock can still
            // adopt the item without ever rewriting it.
            break
        }
    }

    private func keyStates() -> [UUID: OpenCodeKeyState] {
        var result: [UUID: OpenCodeKeyState] = [:]
        for account in settingsStore.settings.openCodeGoAccounts {
            switch account.keySource {
            case let .keychain(reference):
                switch keychainStatuses[reference] ?? .notChecked {
                case .notChecked:
                    result[account.id] = .notChecked
                case .saved, .accessDenied, .unreadable:
                    // Keep the account generation intact for temporary access
                    // failures. A silent read still controls whether it can query.
                    result[account.id] = .available(generation: generationStore.generation(for: account.id))
                case .notSaved:
                    result[account.id] = .missing
                }
            case let .file(path):
                guard let identity = probe.fileIdentity(path) else {
                    result[account.id] = .missing
                    continue
                }
                if AccountCredentials.isAmbiguousDatabaseBinding(
                    path: path,
                    credentialID: account.credentialID
                ) {
                    result[account.id] = .unreadable
                    continue
                }
                result[account.id] = .available(
                    generation: QuotaIdentity.fileGeneration(
                        path: path,
                        fileIdentity: identity.parameter,
                        credentialID: account.credentialID
                    )
                )
            }
        }
        return result
    }

    private func syncQuotaKeyState() {
        quota.update(settings: settingsStore.settings, openCodeKeys: keyStates())
    }

    private func settingsDidChange() {
        // Do not touch the Keychain or a key file on every keystroke. Key
        // changes flow through save/clear, binding, and surface opens.
        syncQuotaKeyState()
        usage.update(settings: settingsStore.settings)
    }

    // MARK: - Codex

    @discardableResult
    func addCodexProfile(name: String = "", homePath: String = "", executablePath: String = "") -> UUID {
        let profile = CodexProfile(name: name, homePath: homePath, executablePath: executablePath)
        var settings = settingsStore.settings
        settings.codexProfiles.append(profile)
        settingsStore.settings = settings
        return profile.id
    }

    func removeCodexProfile(id: UUID) {
        var settings = settingsStore.settings
        settings.codexProfiles.removeAll { $0.id == id }
        settingsStore.settings = settings
    }

    func codexTarget(for profileID: UUID) -> QuotaTarget? {
        quota.targets.first { target in
            if case let .codex(id) = target.kind { return id == profileID }
            return false
        }
    }

    // MARK: - Antigravity

    @discardableResult
    func bindAntigravityCLI(label: String, executablePath: String) throws -> UUID {
        let canonical = PathChecks.canonical(executablePath)
        guard PathChecks.isExecutable(canonical) else {
            throw AccountActionError.invalidExecutable
        }
        if let existing = settingsStore.settings.antigravityCLI {
            if PathChecks.canonical(existing.executablePath) == canonical {
                return existing.id
            }
            throw AccountActionError.antigravityAlreadyBound(existing.displayLabel)
        }

        let account = AntigravityCLIAccount(
            label: AccountLabels.display(label, fallback: "当前 CLI 登录"),
            executablePath: canonical
        )
        var settings = settingsStore.settings
        settings.antigravityCLI = account
        settingsStore.settings = settings
        return account.id
    }

    func unbindAntigravityCLI() {
        var settings = settingsStore.settings
        settings.antigravityCLI = nil
        settingsStore.settings = settings
    }

    func antigravityLiveAccount() -> AntigravityCLIAccount? {
        settingsStore.settings.antigravityCLI
    }

    func antigravityLiveState() -> QuotaTargetState? {
        guard let target = quota.targets.first(where: { target in
            if case .antigravity = target.kind { return !target.isSnapshot }
            return false
        }) else { return nil }
        return quota.state(for: target)
    }

    /// Imports an explicitly chosen `agy usage --json` export as an offline
    /// record. Never fetches, never overwrites an existing snapshot.
    @discardableResult
    func importAntigravitySnapshot(fileURL: URL, label: String) throws -> UUID {
        let path = PathChecks.canonical(fileURL.path)
        let identity = AccountCredentials.identity(atPath: path)?.parameter
        if let existing = settingsStore.settings.antigravitySnapshots.first(where: {
            guard let file = $0.filePath else { return false }
            return PathChecks.canonical(file) == path && $0.fileIdentity == identity
        }) {
            throw AccountActionError.duplicateSnapshot(existing.displayLabel)
        }
        let snapshot = try AntigravitySnapshotFactory.load(
            fileURL: URL(fileURLWithPath: path),
            label: label
        )

        var settings = settingsStore.settings
        settings.antigravitySnapshots.append(snapshot)
        settingsStore.settings = settings
        return snapshot.id
    }

    /// Saving the live card is only possible as an explicit user action and
    /// only when real numbers are on screen. The capture time is the moment
    /// those numbers were fetched, not "now".
    @discardableResult
    func captureAntigravitySnapshot(label: String) throws -> UUID {
        guard let account = settingsStore.settings.antigravityCLI else {
            throw AccountActionError.noLiveAntigravity
        }
        guard let state = antigravityLiveState(),
              let fetchedAt = state.fetchedAt,
              !state.windows.isEmpty,
              let snapshot = AntigravitySnapshotFactory.capture(
                from: account,
                windows: state.windows,
                capturedAt: fetchedAt,
                label: label
              ) else {
            throw AccountActionError.noSnapshotData
        }

        var settings = settingsStore.settings
        settings.antigravitySnapshots.append(snapshot)
        settingsStore.settings = settings
        return snapshot.id
    }

    func removeAntigravitySnapshot(id: UUID) {
        var settings = settingsStore.settings
        settings.antigravitySnapshots.removeAll { $0.id == id }
        settingsStore.settings = settings
    }

    func snapshotTarget(for snapshotID: UUID) -> QuotaTarget? {
        quota.targets.first { target in
            target.isSnapshot && target.accountID == snapshotID
        }
    }

    // MARK: - Discovery

    func scanLocalAccounts() {
        discovery.scan()
    }

    /// Resolves a manually chosen OpenCode database to concrete credential-row
    /// candidates. The scan is path- and label-only; no key is read until the
    /// user binds one specific row.
    func discoveredOpenCodeCandidates(for fileURL: URL) async -> [LocalAccountCandidate] {
        var found = discovery.candidates(forSourceAt: fileURL.path)
        if found.isEmpty {
            _ = await discovery.scanNow()
            found = discovery.candidates(forSourceAt: fileURL.path)
        }
        if found.isEmpty {
            found = await scanOpenCodeDatabaseDirectly(fileURL)
        }
        return found
    }

    /// A manually chosen OpenCode database is resolved to concrete row
    /// candidates. Official-shaped paths go through the discovery owner first;
    /// a custom `OPENCODE_DB` path (any file name/location) uses the
    /// metadata-only enumerator. Neither path reads a key until the user picks
    /// one concrete record and binds it.
    private func scanOpenCodeDatabaseDirectly(_ fileURL: URL) async -> [LocalAccountCandidate] {
        let database = fileURL.standardizedFileURL
        guard AccountCredentials.isCredentialDatabase(atPath: database.path) else { return [] }

        var found: [LocalAccountCandidate] = []
        let root = database.deletingLastPathComponent()
        if database.lastPathComponent == "opencode.db", root.lastPathComponent == "opencode" {
            let dataHome = root.deletingLastPathComponent()
            if dataHome.path != "/", PathChecks.isDirectory(dataHome.path) {
                var environment = ProcessInfo.processInfo.environment
                environment["XDG_DATA_HOME"] = dataHome.path
                let scanner = LocalAccountDiscovery(environment: environment)
                let scanned = await scanner.discover(in: FileManager.default.homeDirectoryForCurrentUser)
                let target = PathChecks.canonical(database.path)
                found = scanned.filter {
                    $0.provider == .openCodeGo
                        && PathChecks.canonical($0.sourceURL.path) == target
                }
            }
        }
        if found.isEmpty {
            found = (try? OpenCodeDatabaseEnumerator.candidates(at: database)) ?? []
        }
        return found
    }

    func candidateStatus(for candidate: LocalAccountCandidate) -> AccountCandidateStatus {
        AccountBinder.status(for: candidate, in: settingsStore.settings)
    }

    /// Accepts one discovery result. Binding never copies credentials and never
    /// reads a Codex credential; an OpenCode auth file is read once at this
    /// point because the click itself is the user's explicit authorization.
    func bind(_ candidate: LocalAccountCandidate) -> AccountBindingResult {
        let probe = self.probe
        var settings = settingsStore.settings
        let result = AccountBinder.bind(
            candidate,
            into: &settings,
            readKey: { url, credentialID in
                try probe.readFileKey(url.path, credentialID)
            }
        )
        if case .bound = result {
            settingsStore.settings = settings
            syncQuotaKeyState()
        }
        return result
    }

    // MARK: - Cache

    func clearAllQuotaCache() {
        quota.clearAllCache()
        syncQuotaKeyState()
    }
}
