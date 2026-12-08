import Foundation

final class OpenCodeImporter {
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
            $0.pathExtension.lowercased() == "db"
                && $0.lastPathComponent.lowercased().hasPrefix("opencode")
        }.sorted { $0.path < $1.path }
        try cache.activateChildren(
            rootKey: rootKey,
            source: .openCode,
            childKeys: databases.map { StableKey.location($0, suffix: "child|openCode") }
        )
        guard !databases.isEmpty else {
            throw UsageCoreError.unsupportedInput(.openCode, directory, "no opencode*.db file found")
        }
        for database in databases {
            await Task.yield()
            try await refresh(database: database)
        }
    }

    func refresh(database: URL) async throws {
        guard database.pathExtension.lowercased() == "db" else {
            throw UsageCoreError.unsupportedInput(.openCode, database, "expected an OpenCode SQLite database")
        }
        let identity = try FileIdentity.read(database)
        let childKey = StableKey.location(database, suffix: "child|openCode")
        try cache.activateChild(rootKey: rootKey, source: .openCode, childKey: childKey)
        let connection: SQLiteConnection
        do {
            connection = try SQLiteConnection.openReadOnly(at: database)
        } catch {
            throw UsageCoreError.unreadableSQLite(.openCode, database, String(describing: error))
        }

        let hasV1 = try connection.tableExists("message")
        let hasV2 = try connection.tableExists("session_message")
        guard hasV1 || hasV2 else {
            throw UsageCoreError.unsupportedSchema(
                .openCode,
                database,
                "neither message nor session_message table exists"
            )
        }

        var malformedRows = 0
        if hasV1 {
            let result = try await readV1(
                connection: connection,
                database: database,
                identity: identity
            )
            malformedRows += result.malformedRows
        }
        if hasV2 {
            let result = try await readV2(
                connection: connection,
                database: database,
                identity: identity
            )
            malformedRows += result.malformedRows
        }

        let locationKey = StableKey.location(database)
        let batch = ImportBatch(
            records: [],
            checkpoint: Checkpoint(
                identity: identity.storageKey,
                offset: 0,
                anchorHash: "",
                cursor: "",
                state: "",
                diagnostic: malformedRows > 0 ? "malformed_rows=\(malformedRows)" : nil
            ),
            malformedLines: malformedRows
        )
        // Table-specific checkpoints are committed below. The aggregate row is intentionally
        // stateless; it exists only to keep one source/location visible in the cache.
        try cache.commit(
            batch: batch,
            locationKey: locationKey + ":combined",
            rootKey: rootKey,
            childKey: childKey,
            source: .openCode
        )
    }

    private struct ReadResult {
        var records: [NormalizedUsage]
        var malformedRows: Int
    }

    private enum RowOutcome {
        case incomplete(String)
        case complete(String)
        case invalid
    }

    private func readV1(
        connection: SQLiteConnection,
        database: URL,
        identity: FileIdentity
    ) async throws -> ReadResult {
        let columns = try connection.columns(in: "message")
        let required: Set<String> = ["id", "session_id", "time_created", "time_updated", "data"]
        guard required.isSubset(of: columns) else {
            throw UsageCoreError.unsupportedSchema(
                .openCode,
                database,
                "message table is missing \(required.subtracting(columns).sorted().joined(separator: ", "))"
            )
        }
        let locationKey = StableKey.location(database, suffix: "v1")
        let previous = try cache.checkpoint(for: locationKey) ?? .empty
        // Keep the full (time_updated, id) keyset position. A plain high-water
        // mark would silently skip a later row that shares the same
        // millisecond with the previous last row.
        var cursor = previous.identity == identity.storageKey
            ? OpenCodeScanCursor.decode(previous.cursor)
            : OpenCodeScanCursor()
        let pendingState = OpenCodePendingState.decode(previous.state)
        var pendingIDs = Set(pendingState.pendingIDs)
        var records: [NormalizedUsage] = []
        var seenIDs: Set<String> = []
        var malformed = 0

        let projection = """
            SELECT
                id,
                session_id,
                time_created,
                time_updated,
                json_extract(data, '$.model.id'),
                json_extract(data, '$.modelID'),
                json_extract(data, '$.model.providerID'),
                json_extract(data, '$.providerID'),
                json_extract(data, '$.tokens.input'),
                json_extract(data, '$.tokens.output'),
                json_extract(data, '$.tokens.reasoning'),
                json_extract(data, '$.tokens.cache.read'),
                json_extract(data, '$.tokens.cache.write'),
                json_extract(data, '$.time.created'),
                json_extract(data, '$.time.streamed'),
                json_extract(data, '$.time.completed')
            FROM message
        """

        func consume(_ statement: SQLiteStatement) throws -> RowOutcome {
            let messageID = statement.string(at: 0) ?? ""
            let completed = statement.optionalInt64(at: 15)
            guard !messageID.isEmpty else {
                malformed += 1
                return .invalid
            }
            guard completed.map({ $0 > 0 }) == true else {
                return .incomplete(messageID)
            }
            guard let record = makeRecord(
                messageID: messageID,
                table: "message",
                provider: statement.string(at: 6) ?? statement.string(at: 7),
                model: statement.string(at: 4) ?? statement.string(at: 5),
                rowCreatedMilliseconds: statement.int64(at: 2),
                messageCreatedMilliseconds: statement.optionalInt64(at: 13),
                streamedMilliseconds: statement.optionalInt64(at: 14),
                completedMilliseconds: completed,
                input: statement.optionalInt64(at: 8),
                output: statement.optionalInt64(at: 9),
                reasoning: statement.optionalInt64(at: 10),
                cacheRead: statement.optionalInt64(at: 11),
                cacheWrite: statement.optionalInt64(at: 12),
                locationKey: StableKey.location(database, suffix: "child|openCode")
            ) else {
                malformed += 1
                return .invalid
            }
            if seenIDs.insert(messageID).inserted {
                records.append(record)
            }
            return .complete(messageID)
        }

        pendingIDs = try await recheckPending(
            connection: connection,
            pendingIDs: pendingIDs,
            projection: projection,
            table: "message",
            consume: consume
        )

        while true {
            let statement = try connection.prepare(
                """
                \(projection)
                WHERE (time_updated > ?1 OR (time_updated = ?1 AND id > ?2))
                  AND id <> ''
                  AND json_valid(data)
                  AND json_type(data, '$.tokens') = 'object'
                  AND json_extract(data, '$.role') = 'assistant'
                ORDER BY time_updated, id
                LIMIT \(pageSize)
                """
            )
            try statement.bind(cursor.time, at: 1)
            try statement.bind(cursor.id, at: 2)
            var rows = 0
            while try statement.step() {
                rows += 1
                cursor.time = statement.int64(at: 3)
                if let rowID = statement.string(at: 0), !rowID.isEmpty {
                    cursor.id = rowID
                }
                switch try consume(statement) {
                case let .incomplete(id): pendingIDs.insert(id)
                case let .complete(id): pendingIDs.remove(id)
                case .invalid: break
                }
            }
            if rows < pageSize { break }
            await Task.yield()
        }

        let bounded = OpenCodePendingState.bounded(pendingIDs)
        let checkpoint = Checkpoint(
            identity: identity.storageKey,
            offset: 0,
            anchorHash: "",
            cursor: cursor.encoded,
            state: try bounded.state.encoded(),
            diagnostic: combinedDiagnostic(malformed: malformed, pendingState: bounded)
        )
        let batch = ImportBatch(records: records, checkpoint: checkpoint, malformedLines: malformed)
        try cache.commit(
            batch: batch,
            locationKey: locationKey,
            rootKey: rootKey,
            childKey: StableKey.location(database, suffix: "child|openCode"),
            source: .openCode
        )
        return ReadResult(records: records, malformedRows: malformed)
    }

    private func readV2(
        connection: SQLiteConnection,
        database: URL,
        identity: FileIdentity
    ) async throws -> ReadResult {
        let columns = try connection.columns(in: "session_message")
        let required: Set<String> = [
            "id", "session_id", "type", "time_created", "time_updated", "data"
        ]
        guard required.isSubset(of: columns) else {
            throw UsageCoreError.unsupportedSchema(
                .openCode,
                database,
                "session_message table is missing \(required.subtracting(columns).sorted().joined(separator: ", "))"
            )
        }
        let locationKey = StableKey.location(database, suffix: "v2")
        let previous = try cache.checkpoint(for: locationKey) ?? .empty
        // Keep the full (time_updated, id) keyset position. A plain high-water
        // mark would silently skip a later row that shares the same
        // millisecond with the previous last row.
        var cursor = previous.identity == identity.storageKey
            ? OpenCodeScanCursor.decode(previous.cursor)
            : OpenCodeScanCursor()
        let pendingState = OpenCodePendingState.decode(previous.state)
        var pendingIDs = Set(pendingState.pendingIDs)
        var records: [NormalizedUsage] = []
        var seenIDs: Set<String> = []
        var malformed = 0

        let projection = """
            SELECT
                id,
                session_id,
                type,
                time_created,
                time_updated,
                json_extract(data, '$.model.id'),
                json_extract(data, '$.model.providerID'),
                json_extract(data, '$.tokens.input'),
                json_extract(data, '$.tokens.output'),
                json_extract(data, '$.tokens.reasoning'),
                json_extract(data, '$.tokens.cache.read'),
                json_extract(data, '$.tokens.cache.write'),
                json_extract(data, '$.time.created'),
                json_extract(data, '$.time.streamed'),
                json_extract(data, '$.time.completed'),
                json_extract(data, '$.status')
            FROM session_message
        """

        func consume(_ statement: SQLiteStatement) throws -> RowOutcome {
            let messageID = statement.string(at: 0) ?? ""
            let messageType = statement.string(at: 2) ?? ""
            let completed = statement.optionalInt64(at: 14)
            let status = statement.string(at: 15)
            let isTerminal = completed.map({ $0 > 0 }) == true
                || (messageType == "compaction" && (status == "completed" || status == "failed"))
            guard !messageID.isEmpty else {
                malformed += 1
                return .invalid
            }
            guard isTerminal else {
                return .incomplete(messageID)
            }
            guard let record = makeRecord(
                messageID: messageID,
                table: "session_message",
                provider: statement.string(at: 6),
                model: statement.string(at: 5),
                rowCreatedMilliseconds: statement.int64(at: 3),
                messageCreatedMilliseconds: statement.optionalInt64(at: 12),
                streamedMilliseconds: statement.optionalInt64(at: 13),
                completedMilliseconds: completed,
                input: statement.optionalInt64(at: 7),
                output: statement.optionalInt64(at: 8),
                reasoning: statement.optionalInt64(at: 9),
                cacheRead: statement.optionalInt64(at: 10),
                cacheWrite: statement.optionalInt64(at: 11),
                locationKey: StableKey.location(database, suffix: "child|openCode")
            ) else {
                malformed += 1
                return .invalid
            }
            if seenIDs.insert(messageID).inserted {
                records.append(record)
            }
            return .complete(messageID)
        }

        pendingIDs = try await recheckPending(
            connection: connection,
            pendingIDs: pendingIDs,
            projection: projection,
            table: "session_message",
            consume: consume
        )

        while true {
            let statement = try connection.prepare(
                """
                \(projection)
                WHERE (time_updated > ?1 OR (time_updated = ?1 AND id > ?2))
                  AND id <> ''
                  -- V2 compaction is a separate terminal model request with
                  -- real tokens/cost. `opencode stats` omits it, but the
                  -- official usage export counts every model request.
                  AND type IN ('assistant', 'compaction')
                  AND json_valid(data)
                  AND json_type(data, '$.tokens') = 'object'
                ORDER BY time_updated, id
                LIMIT \(pageSize)
                """
            )
            try statement.bind(cursor.time, at: 1)
            try statement.bind(cursor.id, at: 2)
            var rows = 0
            while try statement.step() {
                rows += 1
                cursor.time = statement.int64(at: 4)
                if let rowID = statement.string(at: 0), !rowID.isEmpty {
                    cursor.id = rowID
                }
                switch try consume(statement) {
                case let .incomplete(id): pendingIDs.insert(id)
                case let .complete(id): pendingIDs.remove(id)
                case .invalid: break
                }
            }
            if rows < pageSize { break }
            await Task.yield()
        }

        let bounded = OpenCodePendingState.bounded(pendingIDs)
        let checkpoint = Checkpoint(
            identity: identity.storageKey,
            offset: 0,
            anchorHash: "",
            cursor: cursor.encoded,
            state: try bounded.state.encoded(),
            diagnostic: combinedDiagnostic(malformed: malformed, pendingState: bounded)
        )
        let batch = ImportBatch(records: records, checkpoint: checkpoint, malformedLines: malformed)
        try cache.commit(
            batch: batch,
            locationKey: locationKey,
            rootKey: rootKey,
            childKey: StableKey.location(database, suffix: "child|openCode"),
            source: .openCode
        )
        return ReadResult(records: records, malformedRows: malformed)
    }

    private func recheckPending(
        connection: SQLiteConnection,
        pendingIDs: Set<String>,
        projection: String,
        table: String,
        consume: (SQLiteStatement) throws -> RowOutcome
    ) async throws -> Set<String> {
        let ids = pendingIDs.sorted()
        guard !ids.isEmpty else { return [] }
        var stillPending: Set<String> = []
        for chunkStart in stride(from: 0, to: ids.count, by: 200) {
            let chunk = Array(ids[chunkStart..<min(chunkStart + 200, ids.count)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let filter = table == "message"
                ? "AND json_extract(data, '$.role') = 'assistant'"
                : "AND type IN ('assistant', 'compaction')"
            let statement = try connection.prepare(
                """
                \(projection)
                WHERE id IN (\(placeholders))
                  AND json_valid(data)
                  AND json_type(data, '$.tokens') = 'object'
                  \(filter)
                """
            )
            for (offset, id) in chunk.enumerated() {
                try statement.bind(id, at: Int32(offset + 1))
            }
            while try statement.step() {
                let id = statement.string(at: 0) ?? ""
                if case .incomplete = try consume(statement) {
                    stillPending.insert(id)
                }
            }
            // IDs absent from the table were deleted or changed shape and are resolved.
            await Task.yield()
        }
        return stillPending
    }

    private func combinedDiagnostic(
        malformed: Int,
        pendingState: OpenCodePendingState.Bounded
    ) -> String? {
        var parts: [String] = []
        if malformed > 0 { parts.append("malformed_rows=\(malformed)") }
        if let truncated = pendingState.truncated { parts.append("pending_ids_truncated=\(truncated)") }
        return parts.isEmpty ? nil : parts.joined(separator: ";")
    }

    private func makeRecord(
        messageID: String,
        table: String,
        provider: String?,
        model: String?,
        rowCreatedMilliseconds: Int64,
        messageCreatedMilliseconds: Int64?,
        streamedMilliseconds: Int64?,
        completedMilliseconds: Int64?,
        input: Int64?,
        output: Int64?,
        reasoning: Int64?,
        cacheRead: Int64?,
        cacheWrite: Int64?,
        locationKey: String
    ) -> NormalizedUsage? {
        guard let input, let output, input >= 0, output >= 0 else { return nil }
        guard (reasoning ?? 0) >= 0,
              (cacheRead ?? 0) >= 0,
              (cacheWrite ?? 0) >= 0 else {
            return nil
        }
        let createdMilliseconds = messageCreatedMilliseconds.flatMap { $0 > 0 ? $0 : nil }
            ?? (rowCreatedMilliseconds > 0 ? rowCreatedMilliseconds : nil)
        guard let createdMilliseconds else { return nil }
        let createdAt = Date(timeIntervalSince1970: Double(createdMilliseconds) / 1_000)

        var endMilliseconds: Int64?
        var basis: String?
        if let streamed = streamedMilliseconds, streamed > createdMilliseconds {
            endMilliseconds = streamed
            basis = SpeedBasis.openCodeStream
        } else if let completed = completedMilliseconds, completed > createdMilliseconds {
            endMilliseconds = completed
            basis = SpeedBasis.openCodeMessage
        }
        let duration = endMilliseconds.map { Double($0 - createdMilliseconds) }
        let normalizedReasoning = reasoning
        let speedTokens: Int64?
        if let normalizedReasoning {
            let (generated, overflow) = output.addingReportingOverflow(normalizedReasoning)
            guard !overflow else { return nil }
            speedTokens = generated > 0 ? generated : nil
        } else {
            speedTokens = output > 0 ? output : nil
        }
        let cached: Int64?
        if let cacheRead, let cacheWrite {
            let (sum, overflow) = max(0, cacheRead).addingReportingOverflow(max(0, cacheWrite))
            guard !overflow else { return nil }
            cached = sum
        } else {
            // Preserve the known side rather than inventing the missing half.
            cached = cacheRead ?? cacheWrite
        }

        return NormalizedUsage(
            source: .openCode,
            stableID: "opencode:\(messageID)",
            provider: StableKey.bounded(provider ?? "", fallback: "unknown"),
            model: StableKey.bounded(model ?? "", fallback: "unknown"),
            timestamp: createdAt,
            inputTokens: input,
            outputTokens: output,
            cachedInputTokens: cached,
            reasoningTokens: normalizedReasoning,
            durationMilliseconds: duration,
            speedTokens: speedTokens,
            speedBasis: duration == nil ? nil : basis,
            locationKey: locationKey
        )
    }
}

// Keyset position for the incremental scan. The legacy format was a bare
// `time_updated` integer; keeping it readable lets an upgrade resume without a
// full database re-read. The id half is what prevents a same-millisecond row
// inserted after the previous refresh from being skipped forever.
private struct OpenCodeScanCursor {
    var time: Int64 = 0
    var id: String = ""

    static func decode(_ text: String) -> OpenCodeScanCursor {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return OpenCodeScanCursor() }
        if let separator = trimmed.firstIndex(of: "|") {
            let timePart = trimmed[..<separator]
            let idPart = trimmed[trimmed.index(after: separator)...]
            guard let time = Int64(timePart), time >= 0,
                  idPart.utf8.count <= 256,
                  idPart.utf8.allSatisfy({
                      ($0 >= 0x30 && $0 <= 0x39)
                          || ($0 >= 0x41 && $0 <= 0x5A)
                          || ($0 >= 0x61 && $0 <= 0x7A)
                          || $0 == 0x5F
                  }) else {
                return OpenCodeScanCursor()
            }
            return OpenCodeScanCursor(time: time, id: String(idPart))
        }
        guard let time = Int64(trimmed), time >= 0 else {
            return OpenCodeScanCursor()
        }
        return OpenCodeScanCursor(time: time, id: "")
    }

    var encoded: String { "\(time)|\(id)" }
}

private struct OpenCodePendingState: Codable {
    var pendingIDs: [String] = []

    static func decode(_ text: String) -> OpenCodePendingState {
        guard !text.isEmpty, let data = text.data(using: .utf8),
              let state = try? JSONDecoder().decode(OpenCodePendingState.self, from: data) else {
            return OpenCodePendingState()
        }
        return state
    }

    func encoded() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }

    static func bounded(_ ids: Set<String>) -> Bounded {
        let limit = 8_192
        let sorted = ids.sorted()
        let kept = sorted.count > limit ? Array(sorted.suffix(limit)) : sorted
        return Bounded(
            state: OpenCodePendingState(pendingIDs: kept),
            truncated: max(0, sorted.count - kept.count)
        )
    }

    struct Bounded {
        let state: OpenCodePendingState
        let truncated: Int?
    }
}
