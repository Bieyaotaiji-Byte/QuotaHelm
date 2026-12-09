import Foundation
import QuotaCore

/// One successful observation of a quota window. It contains only display-safe
/// numbers and reset metadata; no credential, account, or backend text is kept.
struct QuotaHistoryPoint: Identifiable, Equatable, Codable {
    let observedAt: Date
    let remainingPercent: Double
    let resetsAt: Date?
    let windowDurationMinutes: Int?

    init(
        observedAt: Date,
        remainingPercent: Double,
        resetsAt: Date? = nil,
        windowDurationMinutes: Int? = nil
    ) {
        self.observedAt = observedAt
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.windowDurationMinutes = windowDurationMinutes.flatMap { $0 > 0 ? $0 : nil }
    }

    /// A series has at most one point per observation time, so the timestamp is
    /// a stable identifier for `ForEach` and needs no extra persisted field.
    var id: Date { observedAt }
}

/// Sorted observations of one window for one account.
///
/// The points can contain several reset windows. `projectedExhaustion(at:)`
/// deliberately looks only at the trailing run belonging to the latest known
/// reset, so an old window can never be mixed into a current estimate.
struct QuotaHistorySeries: Equatable {
    /// A projection is hidden when the latest observation is older than this.
    static let maximumObservationAge: TimeInterval = 15 * 60
    /// Three samples are the minimum for a slope rather than a single delta.
    static let minimumSampleCount = 3
    /// Require enough elapsed time for the slope not to be dominated by jitter.
    static let minimumSampleSpan: TimeInterval = 10 * 60
    /// A flat or nearly flat run does not predict exhaustion.
    static let minimumRemainingDrop = 0.5
    /// Numeric/rounding noise below this is treated as flat, not as a refill.
    static let increaseTolerance = 0.01

    let points: [QuotaHistoryPoint]

    init(points: [QuotaHistoryPoint] = []) {
        let sorted = points.sorted { $0.observedAt < $1.observedAt }
        var unique: [QuotaHistoryPoint] = []
        unique.reserveCapacity(sorted.count)
        for point in sorted {
            if let last = unique.last, last.observedAt == point.observedAt {
                unique[unique.count - 1] = point
            } else {
                unique.append(point)
            }
        }
        self.points = unique
    }

    static var empty: QuotaHistorySeries { QuotaHistorySeries() }

    var isEmpty: Bool { points.isEmpty }

    /// Estimates when the latest run reaches zero remaining, or `nil` when the
    /// evidence is not good enough to show an estimate.
    ///
    /// The returned date is an estimate, never an observed fact. It is only
    /// returned when:
    /// - the latest point is at most `maximumObservationAge` old;
    /// - the latest point has a known reset time that is still in the future;
    /// - at least three contiguous observations share that reset window (and
    ///   its known duration, when present);
    /// - no observation in the run increased, and no reset boundary is mixed in;
    /// - the run spans enough time and actually declined; and
    /// - exhaustion is projected before the reset. A point with zero remaining
    ///   returns its observation time, which is the last known upper bound.
    func projectedExhaustion(at now: Date) -> Date? {
        guard let latest = points.last,
              Self.isValid(latest),
              now >= latest.observedAt,
              now.timeIntervalSince(latest.observedAt) <= Self.maximumObservationAge,
              let reset = latest.resetsAt,
              reset > now else {
            return nil
        }

        let latestDuration = Self.knownDuration(latest.windowDurationMinutes)
        var run: [QuotaHistoryPoint] = [latest]

        // Walk backwards through the latest reset window. A changed reset time
        // starts a new run; an increase inside one run is not a consumption
        // curve and makes every estimate unsafe.
        for point in points.dropLast().reversed() {
            guard point.observedAt < latest.observedAt else { continue }
            guard let pointReset = point.resetsAt,
                  Self.sameInstant(pointReset, reset),
                  Self.knownDuration(point.windowDurationMinutes) == latestDuration else {
                break
            }
            guard Self.isValid(point) else { return nil }
            let newer = run[0]
            guard newer.remainingPercent <= point.remainingPercent + Self.increaseTolerance else {
                return nil
            }
            run.insert(point, at: 0)
        }

        guard run.count >= Self.minimumSampleCount,
              let first = run.first,
              let last = run.last,
              last.observedAt.timeIntervalSince(first.observedAt) >= Self.minimumSampleSpan,
              first.remainingPercent - last.remainingPercent >= Self.minimumRemainingDrop else {
            return nil
        }

        // If the provider exposed a duration, the observations must still fit
        // inside the window that ends at `reset`. Unknown durations are allowed:
        // the reset time alone is enough to bound the estimate.
        if let duration = latestDuration {
            let windowStart = reset.addingTimeInterval(-TimeInterval(duration) * 60)
            guard first.observedAt >= windowStart.addingTimeInterval(-60) else { return nil }
        }

        let origin = first.observedAt
        let xs = run.map { $0.observedAt.timeIntervalSince(origin) }
        let ys = run.map(\.remainingPercent)
        let count = Double(run.count)
        let meanX = xs.reduce(0, +) / count
        let meanY = ys.reduce(0, +) / count
        var covariance = 0.0
        var varianceX = 0.0
        for (x, y) in zip(xs, ys) {
            let dx = x - meanX
            covariance += dx * (y - meanY)
            varianceX += dx * dx
        }
        guard varianceX > 0 else { return nil }
        let slope = covariance / varianceX
        guard slope.isFinite, slope < 0 else { return nil }

        if last.remainingPercent <= 0 {
            return last.observedAt
        }

        let secondsToEmpty = last.remainingPercent / -slope
        guard secondsToEmpty.isFinite, secondsToEmpty >= 0 else { return nil }
        let projected = last.observedAt.addingTimeInterval(secondsToEmpty)
        guard projected > last.observedAt, projected < reset else { return nil }
        return projected
    }

    private static func isValid(_ point: QuotaHistoryPoint) -> Bool {
        point.remainingPercent.isFinite
            && point.remainingPercent >= 0
            && point.remainingPercent <= 100
            && point.observedAt.timeIntervalSince1970.isFinite
    }

    private static func knownDuration(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    /// Providers repeat the exact reset instant on every poll. A one-second
    /// tolerance also tolerates a JSON date round-trip without merging two
    /// genuinely different windows.
    private static func sameInstant(_ lhs: Date, _ rhs: Date) -> Bool {
        abs(lhs.timeIntervalSince(rhs)) < 1
    }
}

/// Bounded, identity-scoped persistence for quota history.
///
/// Storage is a separate file next to the quota cache. It is deliberately not
/// seeded from an old quota-cache entry or an offline snapshot: history starts
/// only from successful live reads observed by `QuotaEngine`.
@MainActor
final class QuotaHistoryStore {
    struct Limits {
        var maximumPointsPerWindow: Int = 240
        var maximumWindowsPerAccount: Int = 24
        var maximumAccounts: Int = 64
        /// A hard global cap so many accounts cannot make the file grow without
        /// bound even when each per-window cap is respected.
        var maximumTotalPoints: Int = 4_096
        var maximumAge: TimeInterval = 7 * 24 * 60 * 60
    }

    private struct StoredAccount: Codable {
        var identity: String
        var windows: [String: [QuotaHistoryPoint]]
    }

    private struct Document: Codable {
        var version: Int?
        var accounts: [String: StoredAccount]?
    }

    private static let schemaVersion = 1
    private static let maximumFileBytes = 4 * 1024 * 1024

    private let url: URL
    private let limits: Limits
    private var accounts: [String: StoredAccount] = [:]

    init(url: URL, limits: Limits = Limits()) {
        self.url = url
        self.limits = limits
        load()
    }

    var accountCount: Int { accounts.count }

    var totalPointCount: Int {
        accounts.values.reduce(0) { total, account in
            total + account.windows.values.reduce(0) { $0 + $1.count }
        }
    }

    /// Records one successful live read. Windows without a numeric remaining
    /// value (for example an amount-only Antigravity bucket) are not history.
    func record(
        windows: [QuotaWindow],
        for cacheKey: String,
        identity: String,
        at observedAt: Date
    ) {
        guard !cacheKey.isEmpty,
              !identity.isEmpty,
              observedAt.timeIntervalSince1970.isFinite else {
            return
        }

        let hadDifferentIdentity = accounts[cacheKey].map { $0.identity != identity } ?? false
        var account: StoredAccount
        if let existing = accounts[cacheKey], existing.identity == identity {
            account = existing
        } else {
            account = StoredAccount(identity: identity, windows: [:])
        }

        var recorded = false
        for window in windows {
            guard let remaining = window.remainingPercent,
                  remaining.isFinite,
                  remaining >= 0,
                  remaining <= 100 else {
                continue
            }
            let key = window.historyKey
            guard !key.isEmpty else { continue }

            let point = QuotaHistoryPoint(
                observedAt: observedAt,
                remainingPercent: remaining,
                resetsAt: window.resetsAt,
                windowDurationMinutes: window.windowDurationMinutes
            )
            var points = account.windows[key] ?? []
            if let index = points.firstIndex(where: { $0.observedAt == observedAt }) {
                points[index] = point
            } else {
                points.append(point)
                points.sort { $0.observedAt < $1.observedAt }
            }
            account.windows[key] = points
            recorded = true
        }

        guard recorded else {
            // An identity change must not leave the previous account's points
            // reachable, even if the new read had no numeric windows.
            if hadDifferentIdentity {
                accounts.removeValue(forKey: cacheKey)
                save()
            }
            return
        }

        accounts[cacheKey] = account
        trim(now: observedAt)
        save()
    }

    func series(
        for cacheKey: String,
        identity: String,
        windowKey: String,
        now: Date = Date()
    ) -> QuotaHistorySeries {
        guard !identity.isEmpty,
              let account = accounts[cacheKey],
              account.identity == identity,
              let points = account.windows[windowKey] else {
            return .empty
        }
        let cutoff = now.addingTimeInterval(-limits.maximumAge)
        return QuotaHistorySeries(points: points.filter { $0.observedAt >= cutoff })
    }

    /// Drops an account whose identity changed. A still-unknown configuration
    /// is never passed here by the engine, so unverified cache entries keep
    /// their history until the key/path is actually verified.
    func discard(for cacheKey: String, unlessIdentity identity: String) {
        guard let account = accounts[cacheKey], account.identity != identity else { return }
        accounts.removeValue(forKey: cacheKey)
        save()
    }

    func remove(for cacheKey: String) {
        guard accounts.removeValue(forKey: cacheKey) != nil else { return }
        save()
    }

    /// Drops accounts that no longer have any target, including accounts that
    /// were removed while the app was not running.
    func retainOnly(cacheKeys: Set<String>) {
        let stale = Set(accounts.keys).subtracting(cacheKeys)
        guard !stale.isEmpty else { return }
        for key in stale {
            accounts.removeValue(forKey: key)
        }
        save()
    }

    func removeAll(cacheKeysWithPrefix prefix: String) {
        let keys = accounts.keys.filter { $0.hasPrefix(prefix) }
        guard !keys.isEmpty else { return }
        for key in keys {
            accounts.removeValue(forKey: key)
        }
        save()
    }

    func removeAll() {
        guard !accounts.isEmpty else { return }
        accounts.removeAll()
        save()
    }

    private func load() {
        guard let file = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: Self.maximumFileBytes + 1),
              !data.isEmpty,
              data.count <= Self.maximumFileBytes,
              let document = try? JSONDecoder().decode(Document.self, from: data),
              (document.version ?? Self.schemaVersion) == Self.schemaVersion,
              let stored = document.accounts else {
            return
        }

        let cutoff = Date().addingTimeInterval(-limits.maximumAge)
        var loaded: [String: StoredAccount] = [:]
        for (cacheKey, account) in stored where !cacheKey.isEmpty && !account.identity.isEmpty {
            var windows: [String: [QuotaHistoryPoint]] = [:]
            for (windowKey, points) in account.windows where !windowKey.isEmpty {
                let sanitized = points.compactMap(Self.sanitize)
                    .filter { $0.observedAt >= cutoff }
                let sorted = QuotaHistorySeries(points: sanitized).points
                if !sorted.isEmpty {
                    windows[windowKey] = sorted
                }
            }
            if !windows.isEmpty {
                loaded[cacheKey] = StoredAccount(identity: account.identity, windows: windows)
            }
        }
        accounts = loaded
        trim(now: Date())
    }

    private static func sanitize(_ point: QuotaHistoryPoint) -> QuotaHistoryPoint? {
        guard point.observedAt.timeIntervalSince1970.isFinite,
              point.remainingPercent.isFinite,
              point.remainingPercent >= 0,
              point.remainingPercent <= 100 else {
            return nil
        }
        return QuotaHistoryPoint(
            observedAt: point.observedAt,
            remainingPercent: point.remainingPercent,
            resetsAt: point.resetsAt,
            windowDurationMinutes: point.windowDurationMinutes
        )
    }

    private func trim(now: Date) {
        let cutoff = now.addingTimeInterval(-limits.maximumAge)
        let maximumPoints = max(0, limits.maximumPointsPerWindow)
        let maximumWindows = max(0, limits.maximumWindowsPerAccount)
        let maximumAccounts = max(0, limits.maximumAccounts)

        var normalized: [String: StoredAccount] = [:]
        for (cacheKey, account) in accounts {
            var windows: [String: [QuotaHistoryPoint]] = [:]
            for (windowKey, points) in account.windows {
                let sorted = QuotaHistorySeries(points: points.filter { $0.observedAt >= cutoff }).points
                guard !sorted.isEmpty, maximumPoints > 0 else { continue }
                windows[windowKey] = Array(sorted.suffix(maximumPoints))
            }
            guard !windows.isEmpty, maximumWindows > 0 else { continue }

            let keptWindows = windows
                .sorted { lhs, rhs in
                    let left = lhs.value.last?.observedAt ?? .distantPast
                    let right = rhs.value.last?.observedAt ?? .distantPast
                    if left != right { return left > right }
                    return lhs.key < rhs.key
                }
                .prefix(maximumWindows)
            var kept: [String: [QuotaHistoryPoint]] = [:]
            for window in keptWindows {
                kept[window.key] = window.value
            }
            normalized[cacheKey] = StoredAccount(identity: account.identity, windows: kept)
        }

        guard maximumAccounts > 0 else {
            accounts = [:]
            return
        }
        let keptAccounts = normalized
            .sorted { lhs, rhs in
                let left = Self.newest(lhs.value)
                let right = Self.newest(rhs.value)
                if left != right { return left > right }
                return lhs.key < rhs.key
            }
            .prefix(maximumAccounts)
        normalized = Dictionary(uniqueKeysWithValues: keptAccounts.map { ($0.key, $0.value) })

        trimGlobal(&normalized)
        accounts = normalized
    }

    private func trimGlobal(_ accounts: inout [String: StoredAccount]) {
        let maximumTotal = max(0, limits.maximumTotalPoints)
        var entries: [(account: String, window: String, point: QuotaHistoryPoint)] = []
        for (accountKey, account) in accounts {
            for (windowKey, points) in account.windows {
                for point in points {
                    entries.append((accountKey, windowKey, point))
                }
            }
        }
        guard entries.count > maximumTotal else { return }
        if maximumTotal == 0 {
            accounts.removeAll()
            return
        }

        let excess = entries.count - maximumTotal
        let oldest = entries
            .sorted { lhs, rhs in
                if lhs.point.observedAt != rhs.point.observedAt {
                    return lhs.point.observedAt < rhs.point.observedAt
                }
                if lhs.account != rhs.account { return lhs.account < rhs.account }
                return lhs.window < rhs.window
            }
            .prefix(excess)

        var removals: [String: [String: Set<Date>]] = [:]
        for entry in oldest {
            removals[entry.account, default: [:]][entry.window, default: []].insert(entry.point.observedAt)
        }
        for (accountKey, windows) in removals {
            guard var account = accounts[accountKey] else { continue }
            for (windowKey, timestamps) in windows {
                guard var points = account.windows[windowKey] else { continue }
                points.removeAll { timestamps.contains($0.observedAt) }
                if points.isEmpty {
                    account.windows.removeValue(forKey: windowKey)
                } else {
                    account.windows[windowKey] = points
                }
            }
            if account.windows.isEmpty {
                accounts.removeValue(forKey: accountKey)
            } else {
                accounts[accountKey] = account
            }
        }
    }

    private static func newest(_ account: StoredAccount) -> Date {
        account.windows.values.compactMap { $0.last?.observedAt }.max() ?? .distantPast
    }

    private func save() {
        guard !accounts.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }

        let document = Document(version: Self.schemaVersion, accounts: accounts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(document), data.count <= Self.maximumFileBytes else {
            return
        }

        do {
            let directory = url.deletingLastPathComponent()
            let directoryExisted = FileManager.default.fileExists(atPath: directory.path)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            if !directoryExisted {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o700],
                    ofItemAtPath: directory.path
                )
            }
            try data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        } catch {
            // History persistence is best effort and never blocks a refresh.
        }
    }
}
