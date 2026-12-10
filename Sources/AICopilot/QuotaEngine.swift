import Combine
import Foundation
import OSLog
import QuotaCore

struct QuotaTarget: Identifiable {
    enum Kind {
        case codex(UUID)
        case antigravity
        case openCodeGo
    }

    let id: String
    let cacheKey: String
    /// Non-secret configuration identity. It is also persisted with cached
    /// numbers so a restart can reject entries from another configuration.
    let fingerprint: String
    let kind: Kind
    let sourceTitle: String
    let profileName: String
    let configurationNote: String?
    /// The OpenCode card before the Keychain has been inspected. Its persisted
    /// cache is unverified, not invalid: keep it until a real status arrives.
    var configurationIsUnknown: Bool = false
    /// Which bound account this card renders. Codex targets also carry the
    /// profile UUID in `kind`; this is the single lookup key for the others.
    var accountID: UUID?
    /// Non-secret provenance line: Keychain vs auth file, official CLI vs an
    /// offline snapshot, plus when a snapshot was captured.
    var sourceDetail: String?
    /// An offline snapshot is a fixed local record. It is never fetched,
    /// polled, or refreshed, and its refresh control must stay disabled.
    var isSnapshot: Bool = false

    var isConfigured: Bool { configurationNote == nil }

    var canManuallyRefresh: Bool { !isSnapshot }
}

enum QuotaPhase: Equatable {
    case idle
    case loading
    case failed(String)
}

struct QuotaTargetState {
    var windows: [QuotaWindow] = []
    var fetchedAt: Date?
    var phase: QuotaPhase = .idle
    var failureCount: Int = 0
    var nextRetryAt: Date?
    /// Server-mandated cool-down (429 Retry-After). Manual retries must respect
    /// this even when they are allowed to bypass ordinary exponential backoff.
    var retryAfter: Date?
    var fingerprint: String?
    /// Official Codex reset-credit summary from the last successful read.
    /// `nil` means unknown/not provided; it is display-only and never redeemed.
    var resetCredits: CodexResetCredits? = nil
    /// The subscription tier from the same successful Codex snapshot.
    var codexPlan: CodexPlan? = nil
    var openCodeRecovery: OpenCodeRecovery? = nil
}

enum OpenCodeRecovery {
    case unlock
    case settings
}

enum QuotaCardStatus {
    case unconfigured
    case loading
    case failed
    case empty
    case expired
    case current
}

enum OpenCodeKeyState: Equatable {
    case notChecked
    case missing
    case available(generation: String)
    case accessDenied
    case unreadable
}

enum QuotaEngineFailure: Error {
    case openCodeKeyMissing
    case openCodeFileUnreadable
    case openCodeKeychainAccessDenied
    case openCodeKeychainUnreadable
}

struct QuotaFetcher: Sendable {
    var codex: @Sendable (URL, URL) async throws -> CodexQuotaSnapshot
    var antigravity: @Sendable (URL) async throws -> [QuotaWindow]
    var openCodeGo: @Sendable (String) async throws -> [QuotaWindow]

    static let live = QuotaFetcher(
        codex: { executable, home in
            try await QuotaReader.codexSnapshot(executable: executable, home: home)
        },
        antigravity: { executable in
            try await QuotaReader.antigravity(executable: executable)
        },
        openCodeGo: { key in
            try await QuotaReader.openCodeGo(key: key)
        }
    )
}

extension QuotaFetcher {
    /// Compatibility initializer for callers that only inject the window API
    /// (including existing tests). Such a fetcher reports reset credits as
    /// unknown (`nil`) rather than inventing them from window reset times.
    init(
        codexWindows: @escaping @Sendable (URL, URL) async throws -> [QuotaWindow],
        antigravity: @escaping @Sendable (URL) async throws -> [QuotaWindow],
        openCodeGo: @escaping @Sendable (String) async throws -> [QuotaWindow]
    ) {
        self.init(
            codex: { executable, home in
                CodexQuotaSnapshot(
                    windows: try await codexWindows(executable, home),
                    resetCredits: nil
                )
            },
            antigravity: antigravity,
            openCodeGo: openCodeGo
        )
    }
}

/// Serial refresh coordinator: at most one quota request is in flight, repeated
/// clicks are coalesced, hidden panels never poll, and failures back off.
///
/// Every queued job captures the target's non-secret identity and a per-target
/// revision. Results are applied only if both still match after the await, so a
/// configuration change — switching accounts, replacing a key file, or editing a
/// path — can never let an old request write current state or the persistent
/// cache. The single run token also makes sure a cancelled run that finishes
/// late cannot clear a newer run's handle.
@MainActor
final class QuotaEngine: ObservableObject {
    @Published private(set) var targets: [QuotaTarget] = []
    @Published private(set) var states: [String: QuotaTargetState] = [:]
    @Published private(set) var isRefreshing = false

    private struct QuotaJob {
        let target: QuotaTarget
        let revision: String
    }

    private let cache: QuotaCacheStore
    private let historyStore: QuotaHistoryStore
    private let fetcher: QuotaFetcher
    /// Reads a secret only at request time. `AppModel` replaces the default with
    /// a closure that knows about Keychain- and file-backed accounts; tests inject
    /// a fake so no real credential is ever touched.
    var readOpenCodeKey: (OpenCodeGoAccount) -> OpenCodeKeyLookup
    private var settings = AppSettings()
    private var openCodeKeyStates: [UUID: OpenCodeKeyState] = [:]

    private var queue: [QuotaTarget] = []
    private var activeKeys: Set<String> = []
    private var activeRevisions: [String: String] = [:]
    private var activeTask: Task<Void, Never>?
    private var activeToken: UUID?
    private var revisionByKey: [String: Int] = [:]
    private var globalRevision = 0

    init(
        cache: QuotaCacheStore? = nil,
        history: QuotaHistoryStore? = nil,
        fetcher: QuotaFetcher = .live,
        openCodeKey: @escaping (OpenCodeGoAccount) -> OpenCodeKeyLookup = { _ in .notSaved }
    ) {
        let resolvedCache = cache ?? QuotaCacheStore()
        self.cache = resolvedCache
        self.historyStore = history ?? QuotaHistoryStore(url: resolvedCache.historyURL)
        self.fetcher = fetcher
        self.readOpenCodeKey = openCodeKey
    }

    /// True only when at least one target can actually be fetched. Offline
    /// snapshots do not make the refresh control live.
    var hasConfiguredTargets: Bool {
        targets.contains { $0.isConfigured && !$0.isSnapshot }
    }

    /// Compatibility for callers that only know whether one key exists. New
    /// code passes a per-account state map so key replacement can rotate the
    /// identity of exactly the account that changed.
    func update(settings: AppSettings, hasOpenCodeGoKey: Bool) {
        update(
            settings: settings,
            openCodeKeys: Self.compatibilityKeys(settings, hasOpenCodeGoKey: hasOpenCodeGoKey)
        )
    }

    func update(settings: AppSettings, openCodeKey: OpenCodeKeyState) {
        update(settings: settings, openCodeKeys: Self.keys(settings, applying: openCodeKey))
    }

    func update(settings: AppSettings, openCodeKeys: [UUID: OpenCodeKeyState]) {
        self.settings = settings
        self.openCodeKeyStates = openCodeKeys

        let previous = targets
        let rebuilt = Self.makeTargets(settings: settings, openCodeKeys: openCodeKeys)
        let previousByKey = Dictionary(previous.map { ($0.cacheKey, $0) }) { first, _ in first }
        let newKeys = Set(rebuilt.map(\.cacheKey))
        var next = states
        var affected: Set<String> = []

        for key in Set(next.keys).subtracting(newKeys) {
            next.removeValue(forKey: key)
            cache.remove(for: key)
            historyStore.remove(for: key)
            affected.insert(key)
        }
        // Also prune cache-only orphans (for example, an account removed while
        // the app was not running). They have no target anymore and must not
        // linger in the persisted file.
        for key in Set(cache.entries.keys).subtracting(newKeys) {
            cache.remove(for: key)
            historyStore.remove(for: key)
            affected.insert(key)
        }

        for target in rebuilt {
            if target.isSnapshot {
                // Snapshots carry their own numbers. They never enter the queue,
                // so there is no revision to bump and no cache entry to trust.
                guard let accountID = target.accountID,
                      let snapshot = settings.snapshot(id: accountID) else {
                    next.removeValue(forKey: target.cacheKey)
                    continue
                }
                if next[target.cacheKey]?.fingerprint == target.fingerprint {
                    continue
                }
                next[target.cacheKey] = QuotaTargetState(
                    windows: snapshot.windows,
                    fetchedAt: snapshot.capturedAt,
                    phase: .idle,
                    fingerprint: target.fingerprint
                )
                continue
            }

            let old = previousByKey[target.cacheKey]
            if let old {
                if old.fingerprint == target.fingerprint,
                   old.isConfigured == target.isConfigured {
                    if var existing = next[target.cacheKey] {
                        if existing.fingerprint == target.fingerprint,
                           target.isConfigured {
                            existing.fingerprint = target.fingerprint
                            next[target.cacheKey] = existing
                            continue
                        }
                        affected.insert(target.cacheKey)
                        next.removeValue(forKey: target.cacheKey)
                        if !(old.configurationIsUnknown || target.configurationIsUnknown) {
                            cache.remove(for: target.cacheKey)
                            historyStore.remove(for: target.cacheKey)
                        }
                    }
                } else {
                    // A directory/executable edit, an account removal, a key
                    // generation change, or a configuration becoming invalid:
                    // old numbers must not survive under the same UUID.
                    affected.insert(target.cacheKey)
                    next.removeValue(forKey: target.cacheKey)
                    if !(old.configurationIsUnknown || target.configurationIsUnknown) {
                        cache.remove(for: target.cacheKey)
                        historyStore.remove(for: target.cacheKey)
                    }
                }
            } else if let existing = next[target.cacheKey],
                      existing.fingerprint != nil,
                      existing.fingerprint != target.fingerprint {
                affected.insert(target.cacheKey)
                next.removeValue(forKey: target.cacheKey)
                cache.remove(for: target.cacheKey)
                historyStore.remove(for: target.cacheKey)
            } else if let existing = next[target.cacheKey],
                      existing.fingerprint == target.fingerprint,
                      target.isConfigured {
                continue
            }

            guard target.isConfigured else {
                next.removeValue(forKey: target.cacheKey)
                if !target.configurationIsUnknown {
                    cache.remove(for: target.cacheKey)
                    historyStore.remove(for: target.cacheKey)
                }
                continue
            }

            if let cached = cache.entry(for: target.cacheKey, identity: target.fingerprint) {
                next[target.cacheKey] = QuotaTargetState(
                    windows: cached.windows,
                    fetchedAt: cached.fetchedAt,
                    fingerprint: target.fingerprint,
                    resetCredits: cached.resetCredits,
                    codexPlan: cached.codexPlan
                )
            } else {
                next.removeValue(forKey: target.cacheKey)
            }
        }

        targets = rebuilt
        states = next
        historyStore.retainOnly(cacheKeys: newKeys)

        // A restart has no `previous` target to compare with. Prune history for
        // identities that are already definitively different, while leaving an
        // unverified configuration (for example an inspected-later key) alone.
        for target in rebuilt
        where target.isConfigured && !target.isSnapshot && !target.configurationIsUnknown {
            historyStore.discard(for: target.cacheKey, unlessIdentity: target.fingerprint)
        }

        guard !affected.isEmpty else { return }
        for key in affected {
            bumpRevision(for: key)
        }
        queue.removeAll { affected.contains($0.cacheKey) }
        cancelActiveIfFullyInvalidated(affected)
    }

    /// Enqueues every target that is due. Called by the panel and by the
    /// authorized background loop. Key access goes through `readOpenCodeKey`,
    /// which is interaction-disabled and cache-first, so neither path can raise
    /// a Keychain authorization dialog.
    func panelDidOpen() {
        enqueue(targets, manual: false)
    }

    func manualRefresh() {
        enqueue(targets, manual: true)
    }

    /// Refreshes one card. Offline snapshots ignore this on purpose.
    func refresh(targetID: String) {
        guard let target = targets.first(where: { $0.id == targetID }) else { return }
        guard !target.isSnapshot else { return }
        enqueue([target], manual: true)
    }

    func state(for target: QuotaTarget) -> QuotaTargetState {
        states[target.cacheKey] ?? QuotaTargetState(fingerprint: target.fingerprint)
    }

    /// Observations recorded by successful live reads of this exact target
    /// identity. It never fetches, never reads the quota cache, and never
    /// includes offline snapshots or another account's points.
    func history(for target: QuotaTarget, windowKey: String) -> QuotaHistorySeries {
        guard target.isConfigured,
              !target.isSnapshot,
              !windowKey.isEmpty,
              isTargetCurrent(target),
              state(for: target).windows.contains(where: { $0.historyKey == windowKey }) else {
            return .empty
        }
        return historyStore.series(
            for: target.cacheKey,
            identity: target.fingerprint,
            windowKey: windowKey
        )
    }

    func status(for target: QuotaTarget, now: Date = Date()) -> QuotaCardStatus {
        guard target.isConfigured else { return .unconfigured }
        let current = state(for: target)
        if target.isSnapshot {
            // A fixed record is neither stale nor refreshed; only its presence
            // matters. Capture time is shown separately from `fetchedAt`.
            return current.windows.isEmpty ? .empty : .current
        }
        switch current.phase {
        case .loading:
            return .loading
        case .failed:
            return .failed
        case .idle:
            break
        }
        guard let fetchedAt = current.fetchedAt else { return .empty }
        if now.timeIntervalSince(fetchedAt) >= settings.refreshInterval {
            return .expired
        }
        return .current
    }

    /// A server-mandated cool-down that even a manual retry must respect.
    func retryNotBefore(for target: QuotaTarget, now: Date = Date()) -> Date? {
        guard !target.isSnapshot else { return nil }
        guard let retryAfter = state(for: target).retryAfter, retryAfter > now else {
            return nil
        }
        return retryAfter
    }

    func stop() {
        globalRevision &+= 1
        queue.removeAll()
        for (key, value) in states where value.phase == .loading {
            var next = value
            next.phase = .idle
            states[key] = next
        }
        activeTask?.cancel()
        if activeTask == nil {
            isRefreshing = false
        }
    }

    /// Drops every OpenCode Go cache entry. Used when the whole provider's
    /// credentials changed, or by the settings reset control.
    func clearOpenCodeGoCache() {
        let keys = Set(
            targets
                .filter { if case .openCodeGo = $0.kind { return true } else { return false } }
                .map(\.cacheKey)
        ).union(cache.entries.keys.filter { $0 == "opencodego" || $0.hasPrefix("opencodego|") })

        for key in keys {
            cache.remove(for: key)
            states.removeValue(forKey: key)
            historyStore.remove(for: key)
            bumpRevision(for: key)
        }
        historyStore.removeAll(cacheKeysWithPrefix: "opencodego")
        queue.removeAll { keys.contains($0.cacheKey) }
        cancelActiveIfFullyInvalidated(keys)
    }

    /// Drops the cache of exactly one OpenCode Go account, leaving other
    /// accounts untouched.
    func clearOpenCodeGoCache(accountID: UUID) {
        let key = Self.openCodeCacheKey(accountID)
        cache.remove(for: key)
        states.removeValue(forKey: key)
        historyStore.remove(for: key)
        bumpRevision(for: key)
        queue.removeAll { $0.cacheKey == key }
        cancelActiveIfFullyInvalidated([key])
    }

    func clearAllCache() {
        cache.removeAll()
        historyStore.removeAll()
        states.removeAll()
        globalRevision &+= 1
        queue.removeAll()
        activeTask?.cancel()
        if activeTask == nil {
            isRefreshing = false
        }
    }

    /// Cancelling is an optimization, not the correctness boundary: the
    /// revision check already rejects stale results. Only stop a run when every
    /// job in it is invalid, so an unrelated in-flight result can still land.
    private func cancelActiveIfFullyInvalidated(_ keys: Set<String>) {
        guard !activeKeys.isEmpty, activeKeys.isSubset(of: keys) else { return }
        activeTask?.cancel()
    }

    private func revisionToken(for key: String) -> String {
        "\(globalRevision)|\(revisionByKey[key] ?? 0)"
    }

    private func bumpRevision(for key: String) {
        revisionByKey[key, default: 0] &+= 1
    }

    private func isTargetCurrent(_ target: QuotaTarget) -> Bool {
        guard let current = targets.first(where: { $0.cacheKey == target.cacheKey }) else {
            return false
        }
        return current.isConfigured
            && !current.isSnapshot
            && current.fingerprint == target.fingerprint
            && current.kind.isSameKind(as: target.kind)
            && current.accountID == target.accountID
    }

    private func isJobCurrent(_ job: QuotaJob) -> Bool {
        guard job.revision == revisionToken(for: job.target.cacheKey) else { return false }
        return isTargetCurrent(job.target)
    }

    private func shouldRefresh(_ target: QuotaTarget, now: Date) -> Bool {
        guard target.isConfigured, !target.isSnapshot else { return false }
        let current = state(for: target)
        if case .loading = current.phase { return false }
        if let nextRetryAt = current.nextRetryAt, nextRetryAt > now { return false }
        guard let fetchedAt = current.fetchedAt else { return true }
        return now.timeIntervalSince(fetchedAt) >= settings.refreshInterval
    }

    private func enqueue(_ candidates: [QuotaTarget], manual: Bool) {
        let now = Date()
        var seen = Set<String>()

        for target in candidates {
            guard target.isConfigured, !target.isSnapshot else { continue }
            guard seen.insert(target.cacheKey).inserted else { continue }
            guard isTargetCurrent(target) else { continue }

            if manual {
                // A manual retry may bypass ordinary backoff, but not a
                // server 429 Retry-After.
                if let retryAfter = state(for: target).retryAfter, retryAfter > now {
                    continue
                }
            } else if !shouldRefresh(target, now: now) {
                continue
            }

            let revision = revisionToken(for: target.cacheKey)
            if activeRevisions[target.cacheKey] == revision,
               activeTask != nil,
               activeTask?.isCancelled == false {
                // A request for this exact configuration is already running.
                continue
            }
            if queue.contains(where: { $0.cacheKey == target.cacheKey }) { continue }
            queue.append(target)
        }

        pump()
    }

    private func pump() {
        guard activeTask == nil else { return }

        var seen = Set<String>()
        var batch: [QuotaJob] = []
        for target in queue {
            guard seen.insert(target.cacheKey).inserted else { continue }
            guard isTargetCurrent(target) else { continue }
            batch.append(
                QuotaJob(
                    target: target,
                    revision: revisionToken(for: target.cacheKey)
                )
            )
        }
        queue.removeAll()

        guard !batch.isEmpty else {
            isRefreshing = false
            return
        }

        let token = UUID()
        activeToken = token
        activeKeys = Set(batch.map(\.target.cacheKey))
        activeRevisions = Dictionary(
            uniqueKeysWithValues: batch.map { ($0.target.cacheKey, $0.revision) }
        )
        isRefreshing = true
        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.execute(batch: batch, token: token)
        }
    }

    private func execute(batch: [QuotaJob], token: UUID) async {
        for job in batch {
            if Task.isCancelled { break }
            await refresh(job)
        }
        finishRun(token: token)
    }

    private func finishRun(token: UUID) {
        // A late cancelled run must not clear the handle of a newer run.
        guard activeToken == token else { return }
        activeToken = nil
        activeTask = nil
        activeKeys = []
        activeRevisions = [:]
        isRefreshing = false
        pump()
    }

    private func refresh(_ job: QuotaJob) async {
        guard isJobCurrent(job) else { return }

        let target = job.target
        var current = state(for: target)
        current.fingerprint = target.fingerprint
        current.phase = .loading
        current.openCodeRecovery = nil
        current.retryAfter = nil
        current.nextRetryAt = nil
        states[target.cacheKey] = current

        do {
            let snapshot = try await fetchSnapshot(for: target)
            guard isJobCurrent(job), !Task.isCancelled else { return }
            guard !snapshot.windows.isEmpty else { throw QuotaFailure.invalidResponse }

            let now = Date()
            current.windows = snapshot.windows
            // A successful read is authoritative: `nil` clears credits that an
            // earlier read reported, so stale opportunities never linger.
            current.resetCredits = snapshot.resetCredits
            current.codexPlan = snapshot.plan
            current.fetchedAt = now
            current.phase = .idle
            current.failureCount = 0
            current.nextRetryAt = nil
            current.retryAfter = nil
            states[target.cacheKey] = current
            cache.store(
                CachedQuotaEntry(
                    fetchedAt: now,
                    windows: snapshot.windows,
                    identity: target.fingerprint,
                    resetCredits: snapshot.resetCredits,
                    codexPlan: snapshot.plan
                ),
                for: target.cacheKey
            )
            historyStore.record(
                windows: snapshot.windows,
                for: target.cacheKey,
                identity: target.fingerprint,
                at: now
            )
        } catch is CancellationError {
            guard isJobCurrent(job) else { return }
            current.phase = .idle
            states[target.cacheKey] = current
        } catch {
            guard isJobCurrent(job), !Task.isCancelled else { return }
            current.failureCount += 1
            current.phase = .failed(Self.message(for: error, kind: target.kind))
            if case .openCodeGo = target.kind {
                let resolution = Self.openCodeResolution(for: error)
                current.openCodeRecovery = resolution.recovery
                Self.openCodeLog.notice("Quota refresh failed: \(resolution.reason, privacy: .public)")
            }
            let serverRetry = (error as? QuotaFailure).flatMap { failure -> Date? in
                if case let .rateLimited(date) = failure { return date }
                return nil
            }
            current.retryAfter = serverRetry
            let backoff = Date().addingTimeInterval(Self.backoff(failureCount: current.failureCount))
            if let serverRetry, serverRetry > backoff {
                current.nextRetryAt = serverRetry
            } else {
                current.nextRetryAt = backoff
            }
            states[target.cacheKey] = current
        }
    }

    private static let openCodeLog = Logger(subsystem: "com.aicopilot.menubar", category: "OpenCodeGo")

    /// Only fixed diagnostic categories reach the system log.
    private static func openCodeResolution(for error: Error) -> (recovery: OpenCodeRecovery?, reason: String) {
        switch error {
        case QuotaEngineFailure.openCodeKeychainAccessDenied: return (.unlock, "keychain-authorization")
        case QuotaEngineFailure.openCodeKeychainUnreadable: return (.unlock, "keychain-unreadable")
        case QuotaEngineFailure.openCodeKeyMissing: return (.settings, "key-missing")
        case QuotaEngineFailure.openCodeFileUnreadable: return (.settings, "credential-source")
        case QuotaFailure.unauthorized: return (.settings, "http-401")
        case QuotaFailure.unsupported: return (.settings, "http-403")
        case QuotaFailure.invalidResponse: return (nil, "invalid-response")
        case QuotaFailure.unavailable: return (nil, "connection-or-server")
        case QuotaFailure.rateLimited: return (nil, "http-429")
        default: return (nil, "other")
        }
    }

    private func fetchSnapshot(for target: QuotaTarget) async throws -> CodexQuotaSnapshot {
        switch target.kind {
        case let .codex(id):
            guard let profile = settings.codexProfiles.first(where: { $0.id == id }),
                  profile.enabled else {
                throw QuotaFailure.unavailable
            }
            let home = profile.homePath.trimmedWhitespace
            let executable = profile.executablePath.trimmedWhitespace
            guard PathChecks.isDirectory(home) else {
                throw QuotaFailure.unavailable
            }
            guard !CodexProfileIdentity.isReservedHome(home),
                  PathChecks.privateDirectoryIssue(home) == nil else {
                throw QuotaFailure.unsupported
            }
            guard PathChecks.isExecutable(executable) else {
                throw QuotaFailure.unavailable
            }
            return try await fetcher.codex(
                URL(fileURLWithPath: executable),
                URL(fileURLWithPath: home)
            )
        case .antigravity:
            guard let account = settings.antigravityCLI,
                  account.id == target.accountID,
                  account.enabled else {
                throw QuotaFailure.unavailable
            }
            let executable = account.trimmedExecutable
            guard PathChecks.isExecutable(executable) else {
                throw QuotaFailure.unavailable
            }
            return CodexQuotaSnapshot(
                windows: try await fetcher.antigravity(URL(fileURLWithPath: executable)),
                resetCredits: nil
            )
        case .openCodeGo:
            guard let accountID = target.accountID,
                  let account = settings.openCodeAccount(id: accountID),
                  account.enabled else {
                throw QuotaFailure.unavailable
            }
            switch readOpenCodeKey(account) {
            case let .found(key):
                return CodexQuotaSnapshot(
                    windows: try await fetcher.openCodeGo(key),
                    resetCredits: nil
                )
            case .notSaved:
                if account.keySource.filePath != nil {
                    throw QuotaEngineFailure.openCodeFileUnreadable
                }
                throw QuotaEngineFailure.openCodeKeyMissing
            case .accessDenied:
                throw QuotaEngineFailure.openCodeKeychainAccessDenied
            case .unreadable:
                if account.keySource.filePath != nil {
                    throw QuotaEngineFailure.openCodeFileUnreadable
                }
                throw QuotaEngineFailure.openCodeKeychainUnreadable
            }
        }
    }

    static func message(for error: Error, kind: QuotaTarget.Kind) -> String {
        if error is CancellationError {
            return "已取消"
        }
        if let failure = error as? QuotaEngineFailure {
            switch failure {
            case .openCodeKeyMissing:
                return "未保存 API Key，请在设置中保存后再试"
            case .openCodeFileUnreadable:
                return "无法从绑定的来源读取 Key；该数据库记录可能已更新或删除。请重新选择具体账号，应用不会改读活动 Key"
            case .openCodeKeychainAccessDenied:
                return "钥匙串需要一次明确授权。请在设置中该账号旁点按「解锁读取」；后台刷新和设置页不会弹出授权窗口"
            case .openCodeKeychainUnreadable:
                return "无法读取钥匙串；请检查系统钥匙串状态，或在该账号旁点按「解锁读取」重试"
            }
        }
        guard let failure = error as? QuotaFailure else {
            return "刷新失败，请稍后重试"
        }
        switch (kind, failure) {
        case (_, let .rateLimited(retryAfter)):
            if let retryAfter {
                return "请求被限流（429），服务端要求 \(Display.dateTime(retryAfter)) 后再试；面板隐藏时不轮询，请重新打开面板或手动刷新。"
            }
            return "请求被限流（429），面板隐藏时不轮询，请稍后重新打开面板或手动刷新。"
        case (_, .invalidResponse):
            return "返回数据无法识别"
        case (.codex, .unauthorized):
            return "登录已失效，请在该配置档目录重新登录"
        case (.codex, .unsupported):
            return "目录不符合隔离要求（默认/活动目录、非当前用户、权限非 0700，或含用户配置），或 CLI 版本过旧。请按 README「Codex 隔离登录」处理"
        case (.codex, .unavailable):
            return "登录目录不可用（不存在、无权限或被移动），或 codex 进程未响应"
        case (.antigravity, .unauthorized):
            return "当前 agy 会话未登录，请先在终端完成登录"
        case (.antigravity, .unsupported):
            return "agy 版本低于 1.5.22，或 usage 子命令不可用"
        case (.antigravity, .unavailable):
            return "无法执行 agy 或进程超时"
        case (.openCodeGo, .unauthorized):
            return "API Key 无效或已撤销（401）"
        case (.openCodeGo, .unsupported):
            return "该 Key 或套餐不支持额度查询（403）"
        case (.openCodeGo, .unavailable):
            return "网络不可用或服务超时"
        }
    }

    static func backoff(failureCount: Int) -> TimeInterval {
        let exponent = min(max(failureCount - 1, 0), 6)
        return min(900, 30 * pow(2, Double(exponent)))
    }

    static func openCodeCacheKey(_ accountID: UUID) -> String {
        "opencodego|\(accountID.uuidString.lowercased())"
    }

    static func openCodeTargetID(_ accountID: UUID) -> String {
        "opencodego-\(accountID.uuidString.lowercased())"
    }

    static func antigravitySnapshotTargetID(_ snapshotID: UUID) -> String {
        "antigravity-snapshot-\(snapshotID.uuidString.lowercased())"
    }

    static func antigravitySnapshotCacheKey(_ snapshotID: UUID) -> String {
        "antigravity|snapshot|\(snapshotID.uuidString.lowercased())"
    }

    static func codexTargetID(_ profileID: UUID) -> String {
        "codex-\(profileID.uuidString)"
    }

    static func compatibilityKeys(_ settings: AppSettings, hasOpenCodeGoKey: Bool) -> [UUID: OpenCodeKeyState] {
        var keys: [UUID: OpenCodeKeyState] = [:]
        for account in settings.openCodeGoAccounts {
            if account.keySource.filePath != nil {
                keys[account.id] = .notChecked
            } else {
                keys[account.id] = hasOpenCodeGoKey ? .available(generation: "compat") : .missing
            }
        }
        return keys
    }

    static func makeTargets(settings: AppSettings, hasOpenCodeGoKey: Bool) -> [QuotaTarget] {
        makeTargets(
            settings: settings,
            openCodeKeys: compatibilityKeys(settings, hasOpenCodeGoKey: hasOpenCodeGoKey)
        )
    }

    static func makeTargets(settings: AppSettings, openCodeKey: OpenCodeKeyState) -> [QuotaTarget] {
        makeTargets(settings: settings, openCodeKeys: keys(settings, applying: openCodeKey))
    }

    /// Compatibility mapping for a caller that still holds one global OpenCode
    /// state: it applies to every Keychain-backed account. File-backed accounts
    /// stay unverified because their identity is per file.
    static func keys(_ settings: AppSettings, applying state: OpenCodeKeyState) -> [UUID: OpenCodeKeyState] {
        var keys: [UUID: OpenCodeKeyState] = [:]
        for account in settings.openCodeGoAccounts {
            keys[account.id] = account.keySource.filePath != nil ? .notChecked : state
        }
        return keys
    }

    static func makeTargets(settings: AppSettings, openCodeKeys: [UUID: OpenCodeKeyState]) -> [QuotaTarget] {
        var result: [QuotaTarget] = []
        let duplicates = CodexProfileIdentity.duplicates(in: settings.codexProfiles)

        for profile in settings.codexProfiles {
            let name = CodexProfileIdentity.displayName(for: profile)
            let home = profile.homePath.trimmedWhitespace
            let executable = profile.executablePath.trimmedWhitespace

            let note: String?
            if !profile.enabled {
                note = "已停用"
            } else if let owner = duplicates[profile.id] {
                note = "与「\(CodexProfileIdentity.displayName(for: owner))」使用同一目录，已跳过"
            } else if home.isEmpty {
                note = "未设置 CODEX_HOME 目录"
            } else if !PathChecks.isAbsolute(home) {
                note = "CODEX_HOME 必须是绝对路径"
            } else if CodexProfileIdentity.isReservedHome(home) {
                note = "默认或活动 Codex 目录不可用于查询，请按 README「Codex 隔离登录」创建空目录"
            } else if !PathChecks.isDirectory(home) {
                note = "目录不存在，请先在该目录完成 codex login"
            } else if let issue = PathChecks.privateDirectoryIssue(home) {
                note = issue
            } else if executable.isEmpty {
                note = "未设置 codex 可执行文件"
            } else if !PathChecks.isExecutable(executable) {
                note = "codex 可执行文件不可用"
            } else {
                note = nil
            }

            result.append(
                QuotaTarget(
                    id: codexTargetID(profile.id),
                    cacheKey: "codex|\(profile.id.uuidString)",
                    fingerprint: QuotaIdentity.codex(home: home, executable: executable),
                    kind: .codex(profile.id),
                    sourceTitle: "Codex",
                    profileName: name,
                    configurationNote: note,
                    configurationIsUnknown: false,
                    accountID: profile.id,
                    sourceDetail: home.isEmpty
                        ? "CODEX_HOME 未设置"
                        : "CODEX_HOME · \(AccountLabels.abbreviatedPath(home))",
                    isSnapshot: false
                )
            )
        }

        if let cli = settings.antigravityCLI {
            let agy = cli.trimmedExecutable
            let agyNote: String?
            if !cli.enabled {
                agyNote = "已停用"
            } else if agy.isEmpty {
                agyNote = "未设置 agy 可执行文件"
            } else if !PathChecks.isAbsolute(agy) {
                agyNote = "agy 路径必须是绝对路径"
            } else if !PathChecks.isExecutable(agy) {
                agyNote = "agy 不可执行"
            } else {
                agyNote = nil
            }
            result.append(
                QuotaTarget(
                    id: "antigravity",
                    cacheKey: "antigravity",
                    fingerprint: QuotaIdentity.executable(agy),
                    kind: .antigravity,
                    sourceTitle: "Antigravity",
                    profileName: cli.displayLabel,
                    configurationNote: agyNote,
                    configurationIsUnknown: false,
                    accountID: cli.id,
                    sourceDetail: "官方 CLI · 共享本机登录",
                    isSnapshot: false
                )
            )
        }

        for snapshot in settings.antigravitySnapshots {
            let detail: String
            if let fileUpdatedAt = snapshot.fileUpdatedAt {
                detail = "离线快照 · 采集 \(Display.dateTime(snapshot.capturedAt)) · 文件更新 \(Display.dateTime(fileUpdatedAt))"
            } else {
                detail = "离线快照 · 采集 \(Display.dateTime(snapshot.capturedAt))"
            }
            result.append(
                QuotaTarget(
                    id: antigravitySnapshotTargetID(snapshot.id),
                    cacheKey: antigravitySnapshotCacheKey(snapshot.id),
                    fingerprint: QuotaIdentity.antigravitySnapshot(id: snapshot.id, capturedAt: snapshot.capturedAt),
                    kind: .antigravity,
                    sourceTitle: "Antigravity",
                    profileName: snapshot.quotaDisplayLabel,
                    configurationNote: snapshot.enabled ? nil : "已停用",
                    configurationIsUnknown: false,
                    accountID: snapshot.id,
                    sourceDetail: detail,
                    isSnapshot: true
                )
            )
        }

        let fileDuplicates = openCodeFileDuplicates(in: settings.openCodeGoAccounts)

        for account in settings.openCodeGoAccounts {
            let state = openCodeKeys[account.id] ?? .notChecked
            let descriptor = openCodeDescriptor(
                account: account,
                state: state,
                duplicateOwner: fileDuplicates[account.id]
            )
            result.append(
                QuotaTarget(
                    id: openCodeTargetID(account.id),
                    cacheKey: openCodeCacheKey(account.id),
                    fingerprint: descriptor.fingerprint,
                    kind: .openCodeGo,
                    sourceTitle: "OpenCode Go",
                    profileName: account.displayLabel,
                    configurationNote: descriptor.note,
                    configurationIsUnknown: descriptor.isUnknown,
                    accountID: account.id,
                    sourceDetail: account.sourceDescription,
                    isSnapshot: false
                )
            )
        }

        return result
    }

    private struct OpenCodeDescriptor {
        let fingerprint: String
        let note: String?
        let isUnknown: Bool
    }

    private static func openCodeDescriptor(
        account: OpenCodeGoAccount,
        state: OpenCodeKeyState,
        duplicateOwner: OpenCodeGoAccount?
    ) -> OpenCodeDescriptor {
        let isFile = account.keySource.filePath != nil
        let fingerprint: String
        switch state {
        case .notChecked:
            fingerprint = QuotaIdentity.openCodeUnchecked
        case .missing:
            fingerprint = QuotaIdentity.openCodeMissing
        case let .available(generation):
            fingerprint = QuotaIdentity.openCode(generation: generation)
        case .accessDenied:
            fingerprint = QuotaIdentity.openCodeDenied
        case .unreadable:
            fingerprint = QuotaIdentity.openCodeUnreadable
        }

        if !account.enabled {
            return OpenCodeDescriptor(fingerprint: fingerprint, note: "已停用", isUnknown: false)
        }
        if let duplicateOwner {
            return OpenCodeDescriptor(
                fingerprint: fingerprint,
                note: "与「\(duplicateOwner.displayLabel)」使用同一来源记录，已跳过",
                isUnknown: false
            )
        }

        switch state {
        case .notChecked:
            return OpenCodeDescriptor(
                fingerprint: fingerprint,
                note: isFile ? "尚未校验绑定来源" : "尚未读取钥匙串",
                isUnknown: true
            )
        case .missing:
            return OpenCodeDescriptor(
                fingerprint: fingerprint,
                note: isFile ? "绑定来源不存在或已被移走，请重新选择" : "未保存 API Key",
                isUnknown: false
            )
        case .available:
            return OpenCodeDescriptor(fingerprint: fingerprint, note: nil, isUnknown: false)
        case .accessDenied:
            return OpenCodeDescriptor(
                fingerprint: fingerprint,
                note: "钥匙串待解锁",
                isUnknown: true
            )
        case .unreadable:
            return OpenCodeDescriptor(
                fingerprint: fingerprint,
                note: isFile
                    ? "绑定的来源不可读；若这是多账号数据库，请重新选择具体记录（不会改读活动 Key）"
                    : "无法读取钥匙串",
                isUnknown: !isFile
            )
        }
    }

    /// Two accounts pointed at the exact same file and credential row would
    /// show the same numbers twice under different labels. Keep the first,
    /// explain the rest. Two different rows in one V2 database are independent
    /// and must both remain visible.
    static func openCodeFileDuplicates(in accounts: [OpenCodeGoAccount]) -> [UUID: OpenCodeGoAccount] {
        var owners: [String: OpenCodeGoAccount] = [:]
        var duplicates: [UUID: OpenCodeGoAccount] = [:]
        for account in accounts {
            guard let identity = account.sourceIdentity else { continue }
            if let owner = owners[identity], owner.id != account.id {
                duplicates[account.id] = owner
            } else {
                owners[identity] = account
            }
        }
        return duplicates
    }
}

private extension QuotaTarget.Kind {
    func isSameKind(as other: QuotaTarget.Kind) -> Bool {
        switch (self, other) {
        case let (.codex(lhs), .codex(rhs)):
            return lhs == rhs
        case (.antigravity, .antigravity), (.openCodeGo, .openCodeGo):
            return true
        default:
            return false
        }
    }
}

extension String {
    var trimmedWhitespace: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
