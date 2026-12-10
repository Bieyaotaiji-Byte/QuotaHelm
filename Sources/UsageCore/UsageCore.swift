import Foundation

public enum UsageSource: String, Codable, CaseIterable, Sendable {
    case codex
    case openCode
    case ccSwitch
    case antigravity
    case dsh
    case dshNext

    /// Sources supported by the current usage panel. The legacy CC Switch
    /// case remains decodable for existing databases and compatibility tools.
    public static let dashboardSources: [UsageSource] = [.codex, .openCode, .antigravity, .dsh, .dshNext]
}

public struct UsageLocation: Sendable, Hashable {
    public let source: UsageSource
    public let url: URL
    let usesCCSwitchMirror: Bool

    public init(source: UsageSource, url: URL) {
        self.source = source
        self.url = url
        self.usesCCSwitchMirror = false
    }

    public static func ccSwitchMirror(of source: UsageSource, at url: URL) -> UsageLocation? {
        guard source == .openCode || source == .antigravity else { return nil }
        return UsageLocation(source: source, mirrorURL: url)
    }

    private init(source: UsageSource, mirrorURL: URL) {
        self.source = source
        self.url = mirrorURL
        self.usesCCSwitchMirror = true
    }
}

public struct UsageSummary: Sendable {
    public var source: UsageSource
    public var provider: String
    public var model: String
    public var requests: Int
    public var inputTokens: Int64
    public var outputTokens: Int64
    public var cachedInputTokens: Int64?
    public var reasoningTokens: Int64?
    public var outputTokensPerSecond: Double?
    public var speedSamples: Int
    public var speedBasis: String?

    public init(
        source: UsageSource,
        provider: String,
        model: String,
        requests: Int,
        inputTokens: Int64,
        outputTokens: Int64,
        cachedInputTokens: Int64? = nil,
        reasoningTokens: Int64? = nil,
        outputTokensPerSecond: Double? = nil,
        speedSamples: Int = 0,
        speedBasis: String? = nil
    ) {
        self.source = source
        self.provider = provider
        self.model = model
        self.requests = requests
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.reasoningTokens = reasoningTokens
        self.outputTokensPerSecond = outputTokensPerSecond
        self.speedSamples = speedSamples
        self.speedBasis = speedBasis
    }
}

/// One local calendar day of deduplicated request records for a single source.
///
/// `day` is the start of that day in the calendar passed to the query, so a
/// caller in a DST-observing zone gets 23/25-hour days bucketed correctly.
/// Counts are never combined across sources.
public struct UsageDailyRequestCount: Sendable, Equatable {
    public let source: UsageSource
    public let day: Date
    public let requests: Int

    public init(source: UsageSource, day: Date, requests: Int) {
        self.source = source
        self.day = day
        self.requests = requests
    }
}

/// Deduplicated daily totals for one source.
///
/// `day` is local midnight in the calendar given to the query. Requests are
/// always known. Token counters are optional because a store that only keeps
/// request counts (or a source that never reported a counter) must be shown as
/// unknown rather than as a fabricated zero.
///
/// `cachedInputTokens` is non-nil only when every request that contributes to
/// the row has a cached-input counter. Mixing a known partial sum with unknown
/// rows would silently understate the day.
public struct UsageDailyTotals: Sendable, Equatable {
    public let source: UsageSource
    public let day: Date
    public let requests: Int
    public let inputTokens: Int64?
    public let outputTokens: Int64?
    public let cachedInputTokens: Int64?

    public init(
        source: UsageSource,
        day: Date,
        requests: Int,
        inputTokens: Int64?,
        outputTokens: Int64?,
        cachedInputTokens: Int64?
    ) {
        self.source = source
        self.day = day
        self.requests = requests
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
    }
}

/// Deduplicated per-model usage inside one explicit half-open day interval.
///
/// The interval is chosen by the caller (`[start, end)`), which keeps a DST day
/// 23 or 25 hours long instead of hard-coding 86,400 seconds. Rows are grouped
/// by source, provider, and model. `cachedInputTokens` is nil when any request
/// in the row lacks that counter; it is never replaced with zero.
public struct UsageDailyModelUsage: Sendable, Equatable {
    public let source: UsageSource
    public let provider: String
    public let model: String
    public let requests: Int
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cachedInputTokens: Int64?

    public init(
        source: UsageSource,
        provider: String,
        model: String,
        requests: Int,
        inputTokens: Int64,
        outputTokens: Int64,
        cachedInputTokens: Int64?
    ) {
        self.source = source
        self.provider = provider
        self.model = model
        self.requests = requests
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
    }
}

public enum UsageCoreError: Error, LocalizedError, Sendable {
    case cacheDirectoryUnavailable
    case locationMissing(UsageSource, URL)
    case unsupportedInput(UsageSource, URL, String)
    case unsupportedSchema(UsageSource, URL, String)
    case unreadableSQLite(UsageSource, URL, String)
    case invalidStoredValue(String)
    case invalidInterval
    case numericOverflow
    case partialRefresh([String])

    public var errorDescription: String? {
        switch self {
        case .cacheDirectoryUnavailable:
            return "Usage cache directory could not be created."
        case let .locationMissing(source, url):
            return "Usage location for \(source.rawValue) does not exist: \(url.path)"
        case let .unsupportedInput(source, url, reason):
            return "Unsupported \(source.rawValue) input at \(url.path): \(reason)"
        case let .unsupportedSchema(source, url, reason):
            return "Unsupported \(source.rawValue) schema at \(url.path): \(reason)"
        case let .unreadableSQLite(source, url, reason):
            return "Could not read \(source.rawValue) SQLite at \(url.path): \(reason)"
        case let .invalidStoredValue(reason):
            return "Invalid cached usage: \(reason)"
        case .invalidInterval:
            return "Usage interval must be finite and end after it starts."
        case .numericOverflow:
            return "Usage totals exceeded the supported 64-bit or floating-point range."
        case let .partialRefresh(messages):
            return messages.joined(separator: "\n")
        }
    }
}

/// Token counters are normalized into one public convention:
/// - `inputTokens` is fresh, non-cached prompt input.
/// - cache read/write counters are combined into `cachedInputTokens`.
/// - `outputTokens` is visible/completion output when the source separates it.
/// - `reasoningTokens` is separate when the source exposes it.
/// Speed is generated output (`output + reasoning` where separable) divided by the
/// summed matching wall-clock duration. TTFT is never used as a speed window.
public actor UsageStore {
    private let cacheDirectory: URL
    private var cache: UsageCache?

    public init(cacheDirectory: URL) {
        self.cacheDirectory = cacheDirectory
    }

    public func refresh(locations: [UsageLocation]) async throws {
        let cache = try openCache()
        var errors: [String] = []
        var seen: Set<String> = []
        var roots: [RootDescriptor] = []

        for location in locations {
            let key = rootKey(for: location)
            guard seen.insert(key).inserted else { continue }
            roots.append(RootDescriptor(key: key, source: location.source))
        }
        try cache.setActiveRoots(roots)

        for location in locations {
            let key = rootKey(for: location)
            guard seen.remove(key) != nil else { continue }
            do {
                try await refresh(location: location, rootKey: key, cache: cache)
            } catch {
                errors.append(localizedDescription(for: error))
            }
        }

        if !errors.isEmpty {
            throw UsageCoreError.partialRefresh(errors)
        }
    }

    public func summaries(since: Date) throws -> [UsageSummary] {
        try openCache().summaries(since: since)
    }

    /// Daily request counts for one source, read only from the local usage
    /// cache (never from the original logs). Rows are deduplicated across
    /// active roots exactly like `summaries(since:)`.
    public func dailyRequestCounts(
        source: UsageSource,
        since: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyRequestCount]? {
        try openCache().dailyRequestCounts(source: source, since: since, calendar: calendar)
    }

    /// Daily deduplicated totals over an explicit half-open interval
    /// `[start, end)`. It reads only the local usage cache, never the original
    /// logs, so selecting or refreshing a heatmap day cannot re-import a file.
    ///
    /// `UsageStore` always supports this query; the optional return exists so a
    /// narrow test double can report that it has no daily detail at all.
    public func dailyTotals(
        sources: [UsageSource],
        start: Date,
        end: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyTotals]? {
        try openCache().dailyTotals(
            sources: sources,
            start: start,
            end: end,
            calendar: calendar
        )
    }

    /// Per source/provider/model usage inside `[start, end)`, deduplicated with
    /// the same request identity rules as `summaries(since:)`. When the day
    /// belongs to a heatmap, use the heatmap's start to pick the same winners.
    public func dailyModelUsage(
        sources: [UsageSource],
        start: Date,
        end: Date,
        historyStart: Date? = nil
    ) async throws -> [UsageDailyModelUsage]? {
        try openCache().dailyModelUsage(sources: sources, start: start, end: end, historyStart: historyStart)
    }

    private func openCache() throws -> UsageCache {
        if let cache {
            return cache
        }
        do {
            try FileManager.default.createDirectory(
                at: cacheDirectory,
                withIntermediateDirectories: true
            )
            let cache = try UsageCache(directory: cacheDirectory)
            self.cache = cache
            return cache
        } catch {
            throw UsageCoreError.cacheDirectoryUnavailable
        }
    }

    private func refresh(
        location: UsageLocation,
        rootKey: String,
        cache: UsageCache
    ) async throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: location.url.path, isDirectory: &isDirectory) else {
            try? cache.activateChild(
                rootKey: rootKey,
                source: location.source,
                childKey: childKey(for: location.url, source: location.source)
            )
            throw UsageCoreError.locationMissing(location.source, location.url)
        }

        if location.usesCCSwitchMirror {
            try await CCSwitchImporter(cache: cache, rootKey: rootKey, mirrorOf: location.source)
                .refresh(database: location.url)
            return
        }

        switch location.source {
        case .codex:
            let importer = CodexImporter(cache: cache, rootKey: rootKey)
            if isDirectory.boolValue {
                try await importer.refresh(directory: location.url)
            } else {
                try await importer.refresh(file: location.url)
            }
        case .openCode:
            let importer = OpenCodeImporter(cache: cache, rootKey: rootKey)
            if isDirectory.boolValue {
                try await importer.refresh(directory: location.url)
            } else {
                try await importer.refresh(database: location.url)
            }
        case .ccSwitch:
            let importer = CCSwitchImporter(cache: cache, rootKey: rootKey)
            if isDirectory.boolValue {
                try await importer.refresh(directory: location.url)
            } else {
                try await importer.refresh(database: location.url)
            }
        case .antigravity:
            let importer = AntigravityImporter(cache: cache, rootKey: rootKey)
            if isDirectory.boolValue {
                try await importer.refresh(directory: location.url)
            } else if location.url.pathExtension.lowercased() == "db" {
                try await importer.refresh(database: location.url)
            } else {
                try await importer.refresh(export: location.url)
            }
        case .dsh, .dshNext:
            let importer = DSHUsageImporter(cache: cache, rootKey: rootKey, source: location.source)
            if isDirectory.boolValue {
                try await importer.refresh(directory: location.url)
            } else {
                try await importer.refresh(file: location.url)
            }
        }
    }

    private func rootKey(for location: UsageLocation) -> String {
        StableKey.location(
            location.url,
            suffix: "root|\(location.source.rawValue)\(location.usesCCSwitchMirror ? "|cc-switch-mirror" : "")"
        )
    }

    private func childKey(for url: URL, source: UsageSource) -> String {
        StableKey.location(url, suffix: "child|\(source.rawValue)")
    }

    private func localizedDescription(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return String(describing: error)
    }
}
