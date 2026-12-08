import Foundation

final class CCSwitchImporter {
    private let cache: UsageCache
    private let rootKey: String
    private let pageSize = 500

    init(cache: UsageCache, rootKey: String) {
        self.cache = cache
        self.rootKey = rootKey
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
        guard database.pathExtension.lowercased() == "db" else {
            throw UsageCoreError.unsupportedInput(.ccSwitch, database, "expected a CC Switch SQLite database")
        }
        let identity = try FileIdentity.read(database)
        let childKey = StableKey.location(database, suffix: "child|ccSwitch")
        try cache.activateChild(rootKey: rootKey, source: .ccSwitch, childKey: childKey)
        let connection: SQLiteConnection
        do {
            connection = try SQLiteConnection.openReadOnly(at: database)
        } catch {
            throw UsageCoreError.unreadableSQLite(.ccSwitch, database, String(describing: error))
        }

        guard try connection.tableExists("proxy_request_logs") else {
            throw UsageCoreError.unsupportedSchema(
                .ccSwitch,
                database,
                "proxy_request_logs table does not exist"
            )
        }
        let columns = try connection.columns(in: "proxy_request_logs")
        let required: Set<String> = [
            "request_id", "provider_id", "app_type", "model",
            "input_tokens", "output_tokens", "created_at"
        ]
        guard required.isSubset(of: columns) else {
            throw UsageCoreError.unsupportedSchema(
                .ccSwitch,
                database,
                "proxy_request_logs is missing \(required.subtracting(columns).sorted().joined(separator: ", "))"
            )
        }
        let hasCacheRead = columns.contains("cache_read_tokens")
        let hasCacheWrite = columns.contains("cache_creation_tokens")
        if (hasCacheRead || hasCacheWrite) && !columns.contains("input_token_semantics") {
            throw UsageCoreError.unsupportedSchema(
                .ccSwitch,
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

        let locationKey = StableKey.location(database)
        let previous = try cache.checkpoint(for: locationKey) ?? .empty
        var cursor = previous.identity == identity.storageKey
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
                    created_at
                FROM proxy_request_logs
                WHERE rowid > ?1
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
                        source: .ccSwitch,
                        stableID: "ccswitch:\(requestID)",
                        provider: StableKey.bounded(providerID, fallback: "unknown"),
                        model: StableKey.bounded(
                            requestModel.flatMap { $0.isEmpty ? nil : $0 } ?? model,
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
        let batch = ImportBatch(records: records, checkpoint: checkpoint, malformedLines: malformed)
        try cache.commit(
            batch: batch,
            locationKey: locationKey,
            rootKey: rootKey,
            childKey: childKey,
            source: .ccSwitch
        )
    }

    // Mirrors CC Switch's documented cache-inclusive app set. OpenCode imports use
    // fresh input semantics and are stored with input_token_semantics = fresh.
    private static let cacheInclusiveAppTypes: Set<String> = [
        "codex", "gemini", "grokbuild", "agy"
    ]
}
