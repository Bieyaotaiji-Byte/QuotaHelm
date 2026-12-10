import Foundation

final class CCSwitchImporter {
    private let cache: UsageCache
    private let rootKey: String
    private let mirrorOf: UsageSource?
    private let pageSize = 500

    init(cache: UsageCache, rootKey: String, mirrorOf: UsageSource? = nil) {
        self.cache = cache
        self.rootKey = rootKey
        self.mirrorOf = mirrorOf
    }

    func refresh(directory: URL) async throws {
        let contents = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        let databases = contents.filter {
            let name = $0.lastPathComponent.lowercased()
            return $0.pathExtension.lowercased() == "db"
                && (name.contains("cc-switch") || name.contains("ccswitch"))
        }.sorted { $0.path < $1.path }
        try cache.activateChildren(
            rootKey: rootKey,
            source: .ccSwitch,
            childKeys: databases.map { StableKey.location($0, suffix: "child|ccSwitch") }
        )
        guard !databases.isEmpty else {
            throw UsageCoreError.unsupportedInput(.ccSwitch, directory, "no CC Switch database found")
        }
        for database in databases {
            await Task.yield()
            try await refresh(database: database)
        }
    }

    func refresh(database: URL) async throws {
        let source = mirrorOf ?? .ccSwitch
        guard database.pathExtension.lowercased() == "db" else {
            throw UsageCoreError.unsupportedInput(source, database, "expected a CC Switch SQLite database")
        }
        let identity = try FileIdentity.read(database)
        let childKey = if mirrorOf != nil {
            "cc-switch-mirror:" + StableKey.location(database, suffix: source.rawValue)
        } else {
            StableKey.location(database, suffix: "child|ccSwitch")
        }
        try cache.activateChild(rootKey: rootKey, source: source, childKey: childKey)
        let connection: SQLiteConnection
        do {
            connection = try SQLiteConnection.openReadOnly(at: database)
        } catch {
            throw UsageCoreError.unreadableSQLite(source, database, String(describing: error))
        }

        guard try connection.tableExists("proxy_request_logs") else {
            throw UsageCoreError.unsupportedSchema(
                source,
                database,
                "proxy_request_logs table does not exist"
            )
        }
        let columns = try connection.columns(in: "proxy_request_logs")
        var required: Set<String> = [
            "request_id", "provider_id", "app_type", "model",
            "input_tokens", "output_tokens", "created_at"
        ]
        if mirrorOf != nil { required.formUnion(["data_source", "session_id"]) }
        guard required.isSubset(of: columns) else {
            throw UsageCoreError.unsupportedSchema(
                source,
                database,
                "proxy_request_logs is missing \(required.subtracting(columns).sorted().joined(separator: ", "))"
            )
        }
        let hasCacheRead = columns.contains("cache_read_tokens")
        let hasCacheWrite = columns.contains("cache_creation_tokens")
        if (hasCacheRead || hasCacheWrite) && !columns.contains("input_token_semantics") {
            throw UsageCoreError.unsupportedSchema(
                source,
                database,
                "cache counters exist without input_token_semantics"
            )
        }

        let requestModelExpression = columns.contains("request_model")
            ? "request_model"
            : "NULL"
        let cacheReadExpression = hasCacheRead ? "cache_read_tokens" : "NULL"
        let cacheWriteExpression = hasCacheWrite ? "cache_creation_tokens" : "NULL"
        let semanticsExpression = columns.contains("input_token_semantics")
            ? "input_token_semantics"
            : "NULL"
        let latencyExpression = columns.contains("latency_ms") ? "latency_ms" : "NULL"

        let mirrorFilter: String
        switch mirrorOf {
        case .openCode:
            mirrorFilter = "AND app_type = 'opencode' AND data_source = 'opencode_session'"
        case .antigravity:
            mirrorFilter = "AND app_type = 'agy' AND data_source IN ('agy_session', 'proxy')"
        default:
            mirrorFilter = ""
        }
        let sessionExpression = mirrorOf == nil ? "NULL" : "session_id"
        let locationKey = mirrorOf == nil ? StableKey.location(database) : childKey
        let previous = try cache.checkpoint(for: locationKey) ?? .empty
        let identityMatches = previous.identity == identity.storageKey
        var cursor = identityMatches
            ? (Int64(previous.cursor) ?? 0)
            : 0
        var records: [NormalizedUsage] = []
        var malformed = 0

        while true {
            let statement = try connection.prepare(
                """
                SELECT
                    rowid,
                    request_id,
                    provider_id,
                    app_type,
                    model,
                    \(requestModelExpression),
                    input_tokens,
                    output_tokens,
                    \(cacheReadExpression),
                    \(cacheWriteExpression),
                    \(semanticsExpression),
                    \(latencyExpression),
                    created_at,
                    \(sessionExpression)
                FROM proxy_request_logs
                WHERE rowid > ?1
                \(mirrorFilter)
                ORDER BY rowid
                LIMIT \(pageSize)
                """
            )
            try statement.bind(cursor, at: 1)
            var rows = 0
            while try statement.step() {
                rows += 1
                cursor = statement.int64(at: 0)
                guard let requestID = statement.string(at: 1),
                      let providerID = statement.string(at: 2),
                      let appType = statement.string(at: 3),
                      let model = statement.string(at: 4) else {
                    malformed += 1
                    continue
                }
                let requestModel = statement.string(at: 5)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawInput = statement.int64(at: 6)
                let output = statement.int64(at: 7)
                let cacheRead = statement.optionalInt64(at: 8)
                let cacheWrite = statement.optionalInt64(at: 9)
                let semantics = statement.optionalInt64(at: 10)
                let latency = statement.optionalDouble(at: 11)
                let createdAtRaw = statement.int64(at: 12)
                let stableID: String
                if let mirrorOf {
                    guard let session = statement.string(at: 13),
                          let mirroredID = Self.mirroredID(source: mirrorOf, requestID: requestID, session: session) else {
                        continue
                    }
                    stableID = mirroredID
                } else {
                    stableID = "ccswitch:\(requestID)"
                }

                guard rawInput >= 0, output >= 0, createdAtRaw > 0 else {
                    malformed += 1
                    continue
                }
                guard (cacheRead ?? 0) >= 0, (cacheWrite ?? 0) >= 0 else {
                    malformed += 1
                    continue
                }
                let read = cacheRead ?? 0
                let write = cacheWrite ?? 0
                let (cacheSum, cacheOverflow) = read.addingReportingOverflow(write)
                guard !cacheOverflow else {
                    malformed += 1
                    continue
                }
                let normalizedInput: Int64
                if semantics == 2 {
                    normalizedInput = rawInput
                } else if semantics == 1 {
                    guard rawInput >= cacheSum else {
                        malformed += 1
                        continue
                    }
                    normalizedInput = rawInput - cacheSum
                } else if semantics == 0 && Self.cacheInclusiveAppTypes.contains(appType) {
                    guard rawInput >= read else {
                        malformed += 1
                        continue
                    }
                    normalizedInput = rawInput - read
                } else {
                    normalizedInput = rawInput
                }
                let cachedInput: Int64?
                if hasCacheRead || hasCacheWrite {
                    cachedInput = cacheSum
                } else {
                    cachedInput = nil
                }
                let createdSeconds = createdAtRaw > 100_000_000_000
                    ? Double(createdAtRaw) / 1_000
                    : Double(createdAtRaw)
                let durationMilliseconds: Double?
                // CC Switch records `latency_ms` as request start through stream
                // completion and `first_token_ms` as the time to first output.
                // `duration_ms` exists in older schemas but has no confirmed
                // same-window meaning, so it is never used as a speed window.
                if let latency, latency.isFinite, latency > 0 {
                    durationMilliseconds = latency
                } else {
                    durationMilliseconds = nil
                }
                let speedTokens = output > 0 ? output : nil

                if normalizedInput == 0 && output == 0 && (cachedInput ?? 0) == 0 {
                    continue
                }
                records.append(
                    NormalizedUsage(
                        source: source,
                        stableID: stableID,
                        provider: Self.providerLabel(providerID, mirrorOf: mirrorOf),
                        model: StableKey.bounded(
                            mirrorOf == nil ? (requestModel.flatMap { $0.isEmpty ? nil : $0 } ?? model) : model,
                            fallback: "unknown"
                        ),
                        timestamp: Date(timeIntervalSince1970: createdSeconds),
                        inputTokens: normalizedInput,
                        outputTokens: output,
                        cachedInputTokens: cachedInput,
                        reasoningTokens: nil,
                        durationMilliseconds: durationMilliseconds,
                        speedTokens: speedTokens,
                        speedBasis: durationMilliseconds == nil ? nil : SpeedBasis.ccSwitch,
                        locationKey: locationKey
                    )
                )
            }
            if rows < pageSize { break }
            await Task.yield()
        }

        let checkpoint = Checkpoint(
            identity: identity.storageKey,
            offset: 0,
            anchorHash: "",
            cursor: String(cursor),
            state: "",
            diagnostic: malformed > 0 ? "malformed_rows=\(malformed)" : nil
        )
        let batch = ImportBatch(
            records: records, checkpoint: checkpoint, malformedLines: malformed,
            replacesChild: !identityMatches && !previous.identity.isEmpty
        )
        try cache.commit(
            batch: batch,
            locationKey: locationKey,
            rootKey: rootKey,
            childKey: childKey,
            source: source
        )
    }

    /// Only mirror rows with the same stable request key as the direct reader.
    /// Generic CC Switch proxy IDs cannot be matched to client sessions.
    private static func mirroredID(source: UsageSource, requestID: String, session: String) -> String? {
        guard !session.isEmpty else { return nil }
        let prefix = (source == .antigravity ? "agy:" : "opencode_session:") + session + ":"
        guard requestID.hasPrefix(prefix) else { return nil }
        let suffix = requestID.dropFirst(prefix.count)
        guard !suffix.isEmpty else { return nil }
        if source == .antigravity {
            guard let step = Int64(suffix), step >= 0, String(step) == suffix else { return nil }
            return "agy:" + StableKey.hash("\(session)|step|\(step)")
        }
        return "opencode:\(suffix)"
    }

    private static func providerLabel(_ providerID: String, mirrorOf source: UsageSource?) -> String {
        if source == .antigravity, providerID == "_agy_session" { return "google" }
        if source == .openCode, providerID == "_opencode_session" { return "unknown" }
        return StableKey.bounded(providerID, fallback: "unknown")
    }

    // Mirrors CC Switch's documented cache-inclusive app set. OpenCode imports use
    // fresh input semantics and are stored with input_token_semantics = fresh.
    private static let cacheInclusiveAppTypes: Set<String> = [
        "codex", "gemini", "grokbuild", "agy"
    ]
}
