import Foundation
import SQLite3

/// One decoded generation record from an Antigravity conversation database.
///
/// `timestamp` is optional because older databases can store a generation
/// without the `chatModel.#9.#4` timestamp. The caller can recover it from
/// `steps.metadata.#1`; when neither exists the record is not imported rather
/// than being stamped with the file modification time.
struct AGYGenerationRecord: Equatable, Sendable {
    /// `gen_metadata.idx` for a generation row. A step-derived fallback uses
    /// the generation index when one is known, otherwise the step index.
    let rowIndex: Int64
    /// Position of this generation inside one `gen_metadata.data` blob. Real
    /// databases normally store one record per row, but the field is repeated
    /// in the wire format.
    let recordIndex: Int
    /// `steps.idx` values associated with this generation. Empty when the
    /// database predates the packed reference field and the step metadata has
    /// no generation reference either.
    var stepIndices: [Int64]
    let responseID: String?
    /// `gen_metadata` root field 4. Older builds use a
    /// `<cascade-id>:<response-id>` generation UUID.
    let generationID: String?
    let model: String
    var timestamp: Date?
    let inputTokens: Int64
    let outputTokens: Int64
    let cachedInputTokens: Int64?
    let reasoningTokens: Int64?
    let durationSeconds: Double?
    /// True for a row reconstructed from `steps.metadata` because the
    /// corresponding generation row did not decode. Such rows do not advance
    /// the `gen_metadata.idx` cursor.
    let isStepFallback: Bool

    var primaryStepIndex: Int64? {
        stepIndices.first
    }
}

/// The narrow, timestamped view kept for existing callers and tests.
struct AGYGeneration: Equatable, Sendable {
    let index: Int64
    let responseID: String?
    let model: String
    let timestamp: Date
    /// Fresh, non-cached prompt input (`usage.#2`).
    let inputTokens: Int64
    /// Total generated output (`usage.#3`). This includes `reasoningTokens`;
    /// the importer derives visible output as `outputTokens - reasoningTokens`.
    let outputTokens: Int64
    /// Cache read plus cache write (`usage.#4 + usage.#5`), when either exists.
    let cachedInputTokens: Int64?
    /// Thinking/reasoning output (`usage.#9`), a subset of `outputTokens`.
    let reasoningTokens: Int64?
    /// Generation duration. Database rows expose the full window
    /// (`chatModel.#11 + #12`) only when both halves are present; `#11` is the
    /// wait for the first token and `#12` is the remaining stream. JSON exports
    /// provide their own single-window value on the same field.
    let durationSeconds: Double?
}

enum AGYGenerationTableError: Error, Equatable, Sendable {
    /// The file is not an Antigravity conversation database (no ordinary
    /// `gen_metadata` table). A caller may skip this file.
    case notAGYDatabase
    /// `gen_metadata` exists but cannot be read under the supported schema.
    case unsupportedSchema(String)
    /// SQLite could not open the file.
    case unreadableDatabase(String)
    /// A schema inspection or payload query failed.
    case queryFailed(String)
}

/// Read-only access to the `gen_metadata(idx, data)` table used by Antigravity
/// CLI/IDE conversation databases.
///
/// Supported wire layout (the layout with the strongest public evidence):
///
/// ```
/// root.#1                         chatModel message (may repeat)
///   chatModel.#4                  ModelUsageStats message
///     #2                          fresh input tokens
///     #3                          total output (visible + reasoning)
///     #4                          cache-write tokens
///     #5                          cache-read tokens
///     #9                          reasoning/thinking output tokens
///     #10                         visible output tokens
///     #11                         response id
///   chatModel.#9.#4               google.protobuf.Timestamp {#1 seconds, #2 nanos}
///   chatModel.#11                 first-token wait, google.protobuf.Duration
///   chatModel.#12                 streaming tail, google.protobuf.Duration
///   chatModel.#19                 response model id
///   chatModel.#21                 tiered model id or display label
/// root.#2                         packed/unpacked steps.idx references
/// root.#4                         generation UUID
/// steps.metadata.#1               google.protobuf.Timestamp fallback
/// steps.metadata.#9               ModelUsageStats fallback
/// steps.metadata.#20.#3           generation row reference
/// ```
///
/// `#11` and `#12` are two consecutive parts of one generation window: `#11` is
/// time to the first token and `#12` is the rest of the stream. Speed uses the
/// sum, and only when both parts are valid and the sum is positive.
///
/// Unknown fields (including large prompt snapshots in newer builds) are
/// skipped by length without being copied. Rows with a malformed envelope,
/// oversized payload, inconsistent output counters, or no supported timestamp
/// are excluded from `read`. `readRecords` returns the same rows with an
/// optional timestamp so the importer can use a step timestamp instead. In
/// particular, file mtime and session-level "last modified" values are never
/// used as a guess.
enum AGYGenerationTable {
    /// Hard cap for one `gen_metadata.data` blob. The cap bounds memory and
    /// prevents a malicious or runaway prompt snapshot from being materialized.
    /// Oversized rows are excluded rather than truncated into a different shape.
    static let maximumPayloadBytes = 16 * 1_024 * 1_024

    /// Cursor to pass for a database that has not been read yet. `read` uses a
    /// strictly exclusive `idx > after` comparison, so 0 would skip a row whose
    /// `idx` is 0.
    static let initialCursor: Int64 = -1

    /// Reads generations whose `idx` is strictly greater than `index`, ordered by
    /// ascending `idx`. The caller supplies a per-database cursor and can use the
    /// last returned `idx` as the next cursor.
    ///
    /// This compatibility wrapper drops records without any timestamp evidence.
    /// New callers should use `readRecords` instead.
    static func read(_ url: URL, after index: Int64) throws -> [AGYGeneration] {
        try readRecords(url, after: index).compactMap { record in
            guard let timestamp = record.timestamp else { return nil }
            return AGYGeneration(
                index: record.rowIndex,
                responseID: record.responseID,
                model: record.model,
                timestamp: timestamp,
                inputTokens: record.inputTokens,
                outputTokens: record.outputTokens,
                cachedInputTokens: record.cachedInputTokens,
                reasoningTokens: record.reasoningTokens,
                durationSeconds: record.durationSeconds
            )
        }
    }

    /// Reads both timestamped and not-yet-timestamped generations. The latter
    /// can still be imported when the caller supplies a timestamp from the
    /// brain transcript for the same conversation and step.
    static func readRecords(_ url: URL, after index: Int64) throws -> [AGYGenerationRecord] {
        guard url.isFileURL else {
            throw AGYGenerationTableError.unreadableDatabase("not a file URL")
        }

        let database = try AGYDatabase(url: url)
        defer { database.close() }
        let handle = database.handle

        _ = sqlite3_busy_timeout(handle, 1_000)
        // Do not let schema-defined functions run while selecting the table.
        // Older SQLite builds may not know this pragma; failure is harmless.
        _ = sqlite3_exec(handle, "PRAGMA trusted_schema = OFF", nil, nil, nil)
        _ = sqlite3_exec(handle, "PRAGMA query_only = ON", nil, nil, nil)
        try execute(handle, "BEGIN DEFERRED")
        do {
            try validateSchema(handle)
            let rowResult = try readRows(handle, after: index)
            var records = rowResult.records
            // The step table is a fallback and association source, not a
            // second usage stream. Avoid scanning every step payload when the
            // generation rows already decoded completely.
            let needsSteps = rowResult.hadUndecodedRow
                || records.contains {
                    $0.timestamp == nil || $0.stepIndices.isEmpty
                }
                || (records.isEmpty && index == initialCursor)
            if needsSteps {
                let steps = readCompletedStepMetadata(handle)
                enrich(&records, with: steps)
                appendStepFallbackRecords(&records, steps: steps)
            }
            try execute(handle, "COMMIT")
            return sorted(records)
        } catch {
            _ = sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    // MARK: - Schema

    private static func validateSchema(_ database: OpaquePointer) throws {
        let table = try AGYStatement(
            database: database,
            sql: "SELECT type, sql FROM sqlite_master WHERE name = ?1 COLLATE NOCASE LIMIT 1"
        )
        try table.bind("gen_metadata", at: 1)
        let tableCode = table.step()
        if tableCode == SQLITE_DONE {
            throw AGYGenerationTableError.notAGYDatabase
        }
        guard tableCode == SQLITE_ROW else {
            throw queryError(database)
        }
        guard table.text(at: 0) == "table" else {
            throw AGYGenerationTableError.notAGYDatabase
        }
        guard let definition = table.text(at: 1) else {
            throw AGYGenerationTableError.unsupportedSchema(
                "gen_metadata has no table definition"
            )
        }
        if isVirtualTable(definition) {
            throw AGYGenerationTableError.unsupportedSchema(
                "gen_metadata is a virtual table"
            )
        }

        // `table_xinfo` exposes generated/hidden columns that `table_info`
        // omits. Reject them before any payload is selected.
        let columns = try AGYStatement(
            database: database,
            sql: "PRAGMA table_xinfo(\"gen_metadata\")"
        )
        var hasIndex = false
        var hasData = false
        while true {
            let code = columns.step()
            if code == SQLITE_DONE {
                break
            }
            guard code == SQLITE_ROW else {
                throw queryError(database)
            }
            let name = columns.text(at: 1) ?? ""
            let hidden = columns.int64(at: 6)
            if hidden != 0 {
                throw AGYGenerationTableError.unsupportedSchema(
                    "gen_metadata has a hidden or generated column"
                )
            }
            if name.caseInsensitiveCompare("idx") == .orderedSame {
                hasIndex = true
            } else if name.caseInsensitiveCompare("data") == .orderedSame {
                hasData = true
            }
        }
        guard hasIndex, hasData else {
            throw AGYGenerationTableError.unsupportedSchema(
                "gen_metadata must have stored idx and data columns"
            )
        }
    }

    private static func isVirtualTable(_ definition: String) -> Bool {
        let collapsed = definition
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .uppercased()
        return collapsed.hasPrefix("CREATE VIRTUAL TABLE")
    }

    // MARK: - Rows

    private static let rowsSQL = """
        SELECT idx, data
        FROM "gen_metadata"
        WHERE idx > ?1
          AND typeof(idx) = 'integer'
          AND typeof(data) = 'blob'
          AND length(data) <= ?2
        ORDER BY idx ASC
        """

    private struct AGYRowReadResult {
        var records: [AGYGenerationRecord]
        var hadUndecodedRow: Bool
    }

    private static func readRows(
        _ database: OpaquePointer,
        after index: Int64
    ) throws -> AGYRowReadResult {
        let statement = try AGYStatement(database: database, sql: rowsSQL)
        try statement.bind(index, at: 1)
        try statement.bind(Int64(maximumPayloadBytes), at: 2)

        var result: [AGYGenerationRecord] = []
        var hadUndecodedRow = false
        while true {
            let code = statement.step()
            if code == SQLITE_DONE {
                return AGYRowReadResult(
                    records: result,
                    hadUndecodedRow: hadUndecodedRow
                )
            }
            guard code == SQLITE_ROW else {
                throw queryError(database)
            }

            let rowIndex = statement.int64(at: 0)
            guard let blob = statement.blob(at: 1),
                  blob.count > 0,
                  blob.count <= maximumPayloadBytes else {
                hadUndecodedRow = true
                continue
            }

            do {
                let root = try AGYProtoMessage(blob)
                let stepIndices = decodeStepIndices(root)
                let generationID = rootFieldString(root, field: 4, limit: 1_024)
                let chats = root.allBytes(1)
                if chats.isEmpty {
                    hadUndecodedRow = true
                    continue
                }
                for (recordIndex, chatBytes) in chats.enumerated() {
                    do {
                        if let record = try parseGeneration(
                            chatBytes,
                            rowIndex: rowIndex,
                            recordIndex: recordIndex,
                            stepIndices: stepIndices,
                            generationID: generationID
                        ) {
                            result.append(record)
                        } else {
                            hadUndecodedRow = true
                        }
                    } catch {
                        // One malformed record must not hide the other
                        // records in the same blob.
                        hadUndecodedRow = true
                        continue
                    }
                }
            } catch {
                // A single malformed or opaque row must not contaminate the
                // valid rows from the same database. It is excluded entirely.
                hadUndecodedRow = true
                continue
            }
        }
    }

    private static func parseGeneration(
        _ chatBytes: UnsafeRawBufferPointer,
        rowIndex: Int64,
        recordIndex: Int,
        stepIndices: [Int64],
        generationID: String?
    ) throws -> AGYGenerationRecord? {
        let chat = try AGYProtoMessage(chatBytes)
        guard let usageBytes = try chat.bytes(4) else {
            return nil
        }
        let usage = try AGYProtoMessage(usageBytes)
        let decoded = try decodeUsage(usage)

        var timestamp: Date?
        if let generationBytes = (try? chat.bytes(9)) ?? nil,
           let generationInfo = try? AGYProtoMessage(generationBytes),
           let timestampBytes = (try? generationInfo.bytes(4)) ?? nil,
           let timestampMessage = try? AGYProtoMessage(timestampBytes) {
            timestamp = try? eventDate(timestampMessage)
        }

        var durationSeconds: Double?
        // A generation window is the first-token wait plus the streaming tail.
        // Both halves must decode independently; a wrong wire type in one field
        // must not hide the other evidence in this row. A missing or invalid
        // half leaves the row valid but without a speed window.
        if let firstTokenBytes = try? chat.bytes(11),
           let streamingBytes = try? chat.bytes(12),
           let firstToken = try? duration(from: AGYProtoMessage(firstTokenBytes)),
           let streaming = try? duration(from: AGYProtoMessage(streamingBytes)) {
            let total = firstToken + streaming
            if total.isFinite, total > 0 {
                durationSeconds = total
            }
        }

        return AGYGenerationRecord(
            rowIndex: rowIndex,
            recordIndex: recordIndex,
            stepIndices: stepIndices,
            responseID: decoded.responseID,
            generationID: generationID,
            model: modelLabel(from: chat),
            timestamp: timestamp,
            inputTokens: decoded.counters.input,
            outputTokens: decoded.counters.output,
            cachedInputTokens: decoded.counters.cached,
            reasoningTokens: decoded.counters.reasoning,
            durationSeconds: durationSeconds,
            isStepFallback: false
        )
    }

    // MARK: - Step metadata

    /// The subset of `steps.metadata` needed to recover a timestamp, a missing
    /// usage record, or the step -> generation link. Transcript text,
    /// `step_payload`, tool arguments, and permissions are never selected.
    private struct AGYStepMetadata {
        let index: Int64
        let timestamp: Date?
        let generationIndex: Int64?
        let counters: AGYCounters?
        let responseID: String?
    }

    /// Reads completed planner steps only (`step_type = 15`, `status = 3`).
    /// These are the rows Antigravity itself marks as a completed model
    /// response. A missing or incompatible table is not an error: the
    /// generation table remains usable on its own.
    private static func readCompletedStepMetadata(
        _ database: OpaquePointer
    ) -> [Int64: AGYStepMetadata] {
        guard let table = try? sqliteMasterEntry(database, name: "steps"),
              table.type == "table",
              !isVirtualTable(table.definition ?? ""),
              let columns = try? tableColumns(database, table: "steps"),
              columns.isSuperset(of: ["idx", "step_type", "status", "metadata"]) else {
            return [:]
        }

        let statement: AGYStatement
        do {
            statement = try AGYStatement(
                database: database,
                sql: """
                    SELECT idx, substr(metadata, 1, 65536)
                    FROM "steps"
                    WHERE step_type = 15 AND status = 3
                    ORDER BY idx ASC
                    LIMIT 50000
                    """
            )
        } catch {
            return [:]
        }

        var result: [Int64: AGYStepMetadata] = [:]
        while true {
            let code = statement.step()
            if code == SQLITE_DONE {
                break
            }
            guard code == SQLITE_ROW else {
                break
            }
            let index = statement.int64(at: 0)
            guard let blob = statement.blob(at: 1), blob.count > 0,
                  let metadata = try? AGYProtoMessage(
                      blob,
                      tolerateTruncatedTail: true
                  ) else {
                continue
            }

            var timestamp: Date?
            if let timestampBytes = (try? metadata.bytes(1)) ?? nil,
               let timestampMessage = try? AGYProtoMessage(timestampBytes) {
                timestamp = try? eventDate(timestampMessage)
            }

            var generationIndex: Int64?
            if let referenceBytes = (try? metadata.bytes(20)) ?? nil,
               let reference = try? AGYProtoMessage(
                   referenceBytes,
                   tolerateTruncatedTail: true
               ),
               let raw = (try? reference.varint(3)) ?? nil,
               raw <= 100_000_000 {
                generationIndex = Int64(raw)
            }

            var counters: AGYCounters?
            var responseID: String?
            if let usageBytes = (try? metadata.bytes(9)) ?? nil,
               let usageMessage = try? AGYProtoMessage(
                   usageBytes,
                   tolerateTruncatedTail: true
               ),
               let decoded = try? decodeUsage(usageMessage) {
                counters = decoded.counters
                responseID = decoded.responseID
            }

            result[index] = AGYStepMetadata(
                index: index,
                timestamp: timestamp,
                generationIndex: generationIndex,
                counters: counters,
                responseID: responseID
            )
        }
        return result
    }

    /// Fills step references and timestamps from `steps.metadata`. The packed
    /// reference on `gen_metadata` is preferred; the reverse link is used only
    /// when the generation row has no step reference of its own.
    private static func enrich(
        _ records: inout [AGYGenerationRecord],
        with steps: [Int64: AGYStepMetadata]
    ) {
        var stepsByGeneration: [Int64: [Int64]] = [:]
        for step in steps.values {
            guard let generation = step.generationIndex else { continue }
            stepsByGeneration[generation, default: []].append(step.index)
        }

        for index in records.indices {
            if records[index].stepIndices.isEmpty,
               let linked = stepsByGeneration[records[index].rowIndex] {
                records[index].stepIndices = linked.sorted()
            }
            if records[index].timestamp == nil {
                for stepIndex in records[index].stepIndices {
                    if let timestamp = steps[stepIndex]?.timestamp {
                        records[index].timestamp = timestamp
                        break
                    }
                }
            }
        }
    }

    /// Uses completed step usage only when the corresponding generation row
    /// did not decode. This is the fallback for old databases whose
    /// `gen_metadata` payload no longer matches the documented field map. A
    /// step whose generation row did decode is never counted twice.
    private static func appendStepFallbackRecords(
        _ records: inout [AGYGenerationRecord],
        steps: [Int64: AGYStepMetadata]
    ) {
        let decodedRows = Set(records.map(\.rowIndex))
        let coveredSteps = Set(records.flatMap(\.stepIndices))
        let modelsByRow = Dictionary(
            records.map { ($0.rowIndex, $0.model) },
            uniquingKeysWith: { first, _ in first }
        )

        for step in steps.values.sorted(by: { $0.index < $1.index }) {
            guard let counters = step.counters,
                  let timestamp = step.timestamp,
                  !coveredSteps.contains(step.index) else {
                continue
            }
            if let generation = step.generationIndex {
                guard !decodedRows.contains(generation) else { continue }
            } else if !records.isEmpty {
                // Without a generation reference there is no reliable way to
                // prove this step is not already represented by a decoded
                // generation record. Prefer a missing row over a duplicate.
                continue
            }

            let rowIndex = step.generationIndex ?? step.index
            let model = step.generationIndex.flatMap { modelsByRow[$0] } ?? "unknown"
            records.append(
                AGYGenerationRecord(
                    rowIndex: rowIndex,
                    recordIndex: 0,
                    stepIndices: [step.index],
                    responseID: step.responseID,
                    generationID: nil,
                    model: model,
                    timestamp: timestamp,
                    inputTokens: counters.input,
                    outputTokens: counters.output,
                    cachedInputTokens: counters.cached,
                    reasoningTokens: counters.reasoning,
                    durationSeconds: nil,
                    isStepFallback: true
                )
            )
        }
    }

    private static func sorted(
        _ records: [AGYGenerationRecord]
    ) -> [AGYGenerationRecord] {
        // Preserve the table's idx order for existing callers. Timestamps are
        // not a cursor and are not guaranteed to be monotonic across a
        // rewritten database.
        records.sorted { left, right in
            if left.rowIndex != right.rowIndex {
                return left.rowIndex < right.rowIndex
            }
            if left.recordIndex != right.recordIndex {
                return left.recordIndex < right.recordIndex
            }
            return (left.primaryStepIndex ?? -1) < (right.primaryStepIndex ?? -1)
        }
    }

    private struct AGYSQLiteMasterEntry {
        let type: String
        let definition: String?
    }

    private static func sqliteMasterEntry(
        _ database: OpaquePointer,
        name: String
    ) throws -> AGYSQLiteMasterEntry? {
        let statement = try AGYStatement(
            database: database,
            sql: "SELECT type, sql FROM sqlite_master WHERE name = ?1 COLLATE NOCASE LIMIT 1"
        )
        try statement.bind(name, at: 1)
        let code = statement.step()
        guard code == SQLITE_ROW else {
            if code == SQLITE_DONE { return nil }
            throw queryError(database)
        }
        return AGYSQLiteMasterEntry(
            type: statement.text(at: 0) ?? "",
            definition: statement.text(at: 1)
        )
    }

    private static func tableColumns(
        _ database: OpaquePointer,
        table: String
    ) throws -> Set<String> {
        let quoted = "\"\(table.replacingOccurrences(of: "\"", with: "\"\""))\""
        let statement = try AGYStatement(
            database: database,
            sql: "PRAGMA table_xinfo(\(quoted))"
        )
        var result: Set<String> = []
        while true {
            let code = statement.step()
            if code == SQLITE_DONE {
                return result
            }
            guard code == SQLITE_ROW else {
                throw queryError(database)
            }
            if let name = statement.text(at: 1) {
                result.insert(name.lowercased())
            }
        }
    }

    // MARK: - Proto values

    private struct AGYCounters {
        let input: Int64
        let output: Int64
        let cached: Int64?
        let reasoning: Int64?
    }

    private struct AGYDecodedUsage {
        let counters: AGYCounters
        let responseID: String?
    }

    private static func decodeUsage(
        _ usage: AGYProtoMessage
    ) throws -> AGYDecodedUsage {
        let inputTokens = try int64(usage.varint(2) ?? 0)
        let totalOutput = try usage.varint(3).map { try int64($0) }
        let cacheWrite = try usage.varint(4).map { try int64($0) }
        let cacheRead = try usage.varint(5).map { try int64($0) }
        let reasoning = try usage.varint(9).map { try int64($0) }
        let visibleOutput = try usage.varint(10).map { try int64($0) }

        // `#3` is the stored total output (`#9 + #10`). It is exposed as
        // `outputTokens` because the importer derives visible output as
        // `outputTokens - reasoningTokens`. When one component is absent but
        // `#3` is present, the other is derived from the stored total. A
        // disagreement between `#3` and `#9 + #10` means the field meaning has
        // shifted, so drop the row instead of reporting a plausible but wrong
        // count.
        let outputTokens: Int64
        let reasoningTokens: Int64?
        if let totalOutput {
            if let visibleOutput, let reasoning {
                let (sum, overflow) = visibleOutput.addingReportingOverflow(reasoning)
                guard !overflow, sum == totalOutput else {
                    throw AGYProtoError.wireTypeMismatch
                }
                outputTokens = totalOutput
                reasoningTokens = reasoning
            } else if let visibleOutput {
                guard visibleOutput <= totalOutput else {
                    throw AGYProtoError.wireTypeMismatch
                }
                outputTokens = totalOutput
                reasoningTokens = totalOutput - visibleOutput
            } else if let reasoning {
                guard reasoning <= totalOutput else {
                    throw AGYProtoError.wireTypeMismatch
                }
                outputTokens = totalOutput
                reasoningTokens = reasoning
            } else {
                outputTokens = totalOutput
                reasoningTokens = nil
            }
        } else {
            let (sum, overflow) = (visibleOutput ?? 0)
                .addingReportingOverflow(reasoning ?? 0)
            guard !overflow else {
                throw AGYProtoError.overflow
            }
            outputTokens = sum
            reasoningTokens = reasoning
        }

        let cachedInputTokens: Int64?
        if cacheWrite == nil, cacheRead == nil {
            cachedInputTokens = nil
        } else {
            let (sum, overflow) = (cacheWrite ?? 0).addingReportingOverflow(cacheRead ?? 0)
            guard !overflow else {
                throw AGYProtoError.overflow
            }
            cachedInputTokens = sum
        }

        guard inputTokens > 0
            || outputTokens > 0
            || (cachedInputTokens ?? 0) > 0
            || (reasoningTokens ?? 0) > 0 else {
            throw AGYProtoError.wireTypeMismatch
        }

        let responseID = (try? string(from: usage, field: 11, limit: 1_024))
            .flatMap(validResponseID)

        return AGYDecodedUsage(
            counters: AGYCounters(
                input: inputTokens,
                output: outputTokens,
                cached: cachedInputTokens,
                reasoning: reasoningTokens
            ),
            responseID: responseID
        )
    }

    private static func int64(_ value: UInt64) throws -> Int64 {
        guard value <= UInt64(Int64.max) else {
            throw AGYProtoError.overflow
        }
        return Int64(value)
    }

    private static func string(
        from message: AGYProtoMessage,
        field: Int,
        limit: Int
    ) throws -> String? {
        guard let bytes = try message.bytes(field) else {
            return nil
        }
        // Reject oversized labels before decoding them: a hostile 16 MiB
        // string field must not become a 16 MiB Swift String.
        guard bytes.count <= limit else {
            return nil
        }
        guard let value = String(bytes: bytes, encoding: .utf8) else {
            throw AGYProtoError.invalidUTF8
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func rootFieldString(
        _ message: AGYProtoMessage,
        field: Int,
        limit: Int
    ) -> String? {
        guard let value = try? string(from: message, field: field, limit: limit) else {
            return nil
        }
        return value
    }

    private static func decodeStepIndices(
        _ root: AGYProtoMessage
    ) -> [Int64] {
        var values: [Int64] = []
        for raw in root.allVarints(2) where raw <= UInt64(Int64.max) {
            values.append(Int64(raw))
        }
        for buffer in root.allBytes(2) {
            values.append(contentsOf: decodePackedVarints(buffer))
        }

        var seen: Set<Int64> = []
        return values.prefix(4_096).filter {
            $0 >= 0 && $0 <= 100_000_000 && seen.insert($0).inserted
        }
    }

    private static func decodePackedVarints(
        _ buffer: UnsafeRawBufferPointer
    ) -> [Int64] {
        var values: [Int64] = []
        var offset = 0
        while offset < buffer.count, values.count < 4_096 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            var complete = false
            for index in 0..<10 {
                guard offset < buffer.count else { return values }
                let byte = buffer[offset]
                offset += 1
                if index == 9, byte > 1 {
                    return values
                }
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 {
                    complete = true
                    break
                }
                shift += 7
            }
            guard complete, result <= UInt64(Int64.max) else {
                return values
            }
            values.append(Int64(result))
        }
        return values
    }

    private static func modelLabel(from chat: AGYProtoMessage) -> String {
        let identifier = (try? string(from: chat, field: 19, limit: 256))
            .flatMap(validModelIdentifier)
        // Field 21 is a tiered identifier on newer builds
        // (`gemini-4-argon-high`) but a human display label on older ones.
        // Only a spacing-free, control-free value is treated as an identifier.
        let tieredIdentifier = (try? string(from: chat, field: 21, limit: 256))
            .flatMap(validModelIdentifier)
        let display = (try? string(from: chat, field: 21, limit: 256))
            .flatMap(validDisplayLabel)

        if let tieredIdentifier {
            return tieredIdentifier
        }
        if let identifier {
            return identifier
        }
        if let display {
            return display
        }
        return "unknown"
    }

    private static func validModelIdentifier(_ value: String) -> String? {
        guard value.utf8.count <= 256,
              value.caseInsensitiveCompare("unknown") != .orderedSame else {
            return nil
        }
        if value.caseInsensitiveCompare("gemini-default") == .orderedSame {
            // A router name, not a concrete model. Prefer the display label,
            // otherwise the explicit `unknown` fallback.
            return nil
        }
        guard !value.unicodeScalars.contains(where: { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
        }) else {
            return nil
        }
        return value
    }

    private static func validDisplayLabel(_ value: String) -> String? {
        guard value.utf8.count <= 256 else {
            return nil
        }
        guard !value.unicodeScalars.contains(where: { scalar in
            if scalar.value == 0x20 {
                return false
            }
            return CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
        }) else {
            return nil
        }
        return value
    }

    private static func validResponseID(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= 1_024 else {
            return nil
        }
        guard !value.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) else {
            return nil
        }
        return value
    }

    private static func eventDate(_ message: AGYProtoMessage) throws -> Date? {
        guard let seconds = try message.varint(1) else {
            return nil
        }
        // Protobuf Timestamp's upper bound (9999-12-31T23:59:59Z). A zero,
        // negative, or out-of-range stamp is treated as unknown, never as mtime.
        guard seconds > 0, seconds <= 253_402_300_799 else {
            return nil
        }
        let nanos = try message.varint(2) ?? 0
        guard nanos < 1_000_000_000 else {
            return nil
        }
        let interval = Double(seconds) + Double(nanos) / 1_000_000_000
        guard interval.isFinite else {
            return nil
        }
        return Date(timeIntervalSince1970: interval)
    }

    private static func duration(from message: AGYProtoMessage) throws -> Double? {
        let seconds = try message.varint(1)
        let nanos = try message.varint(2)
        guard seconds != nil || nanos != nil else {
            // A present but empty Duration message is the protobuf default 0s.
            return 0
        }
        let secondsValue = seconds ?? 0
        let nanosValue = nanos ?? 0
        guard nanosValue < 1_000_000_000,
              secondsValue <= 9_007_199_254_740_991 else {
            return nil
        }
        let value = Double(secondsValue) + Double(nanosValue) / 1_000_000_000
        guard value.isFinite, value >= 0 else {
            return nil
        }
        return value
    }

    private static func execute(_ database: OpaquePointer, _ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(database, sql, nil, nil, &message)
        guard code == SQLITE_OK else {
            let text = message.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(message)
            throw AGYGenerationTableError.queryFailed(text)
        }
    }

    private static func queryError(
        _ database: OpaquePointer
    ) -> AGYGenerationTableError {
        .queryFailed(String(cString: sqlite3_errmsg(database)))
    }
}

// MARK: - Read-only database with WAL fallback

/// Opens a live Antigravity database without ever writing to it.
///
/// A WAL-mode database whose `-wal`/`-shm` files were removed can fail a plain
/// read-only open with `SQLITE_CANTOPEN`, even though the main file contains all
/// committed pages. When no non-empty WAL is pending, `immutable=1` reads those
/// pages without creating sidecars. When a WAL is pending (or immutable is
/// unavailable), the database and its sidecars are copied into a private
/// temporary directory and the copy is opened read-only. The original file and
/// its directory are never modified.
private final class AGYDatabase {
    let handle: OpaquePointer
    private let snapshotDirectory: URL?
    private var closed = false

    init(url: URL) throws {
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        var database: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &database, flags, nil)
        if code == SQLITE_OK, let database, Self.isReadable(database) {
            self.handle = database
            self.snapshotDirectory = nil
            return
        }
        let message = database.map { String(cString: sqlite3_errmsg($0)) }
            ?? String(cString: sqlite3_errstr(code))
        if let database {
            sqlite3_close_v2(database)
        }

        if !Self.hasPendingWAL(url),
           let immutable = Self.openImmutable(url) {
            self.handle = immutable
            self.snapshotDirectory = nil
            return
        }

        if let snapshot = try? Self.openSnapshot(url) {
            self.handle = snapshot.handle
            self.snapshotDirectory = snapshot.directory
            return
        }

        throw AGYGenerationTableError.unreadableDatabase(message)
    }

    func close() {
        guard !closed else { return }
        closed = true
        sqlite3_close_v2(handle)
        if let snapshotDirectory {
            try? FileManager.default.removeItem(at: snapshotDirectory)
        }
    }

    deinit {
        close()
    }

    /// A plain read-only open can succeed and still fail on the first page
    /// read when a WAL-mode database lost its `-wal`/`-shm` files. Force one
    /// metadata read so the fallback runs before the caller starts a
    /// transaction.
    private static func isReadable(_ database: OpaquePointer) -> Bool {
        func executes(_ sql: String) -> Bool {
            var message: UnsafeMutablePointer<CChar>?
            let code = sqlite3_exec(database, sql, nil, nil, &message)
            sqlite3_free(message)
            return code == SQLITE_OK
        }
        guard executes("PRAGMA schema_version"),
              executes("BEGIN DEFERRED") else {
            return false
        }
        _ = executes("ROLLBACK")
        return true
    }

    /// True when the main database has a non-empty WAL or rollback journal.
    /// `immutable=1` deliberately ignores both, so it is only safe when every
    /// committed page is already in the main file.
    private static func hasPendingWAL(_ url: URL) -> Bool {
        for suffix in ["-wal", "-journal"] {
            let attributes = try? FileManager.default.attributesOfItem(
                atPath: url.path + suffix
            )
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            if size > 0 { return true }
        }
        return false
    }

    private static func openImmutable(_ url: URL) -> OpaquePointer? {
        guard var components = URLComponents(
            url: url,
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        components.queryItems = [URLQueryItem(name: "immutable", value: "1")]
        guard let uri = components.string else {
            return nil
        }
        var database: OpaquePointer?
        let code = sqlite3_open_v2(
            uri,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI,
            nil
        )
        guard code == SQLITE_OK, let database, isReadable(database) else {
            if let database {
                sqlite3_close_v2(database)
            }
            return nil
        }
        return database
    }

    private static func openSnapshot(
        _ url: URL
    ) throws -> (handle: OpaquePointer, directory: URL) {
        let manager = FileManager.default
        for _ in 0..<2 {
            let directory = manager.temporaryDirectory.appendingPathComponent(
                "quotahelm-agy-\(UUID().uuidString)",
                isDirectory: true
            )
            try manager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            do {
                let copy = directory.appendingPathComponent("database.sqlite")
                let walSizeBefore = fileSize(url.path + "-wal")
                try manager.copyItem(at: url, to: copy)
                for suffix in ["-wal", "-shm", "-journal"] {
                    let sidecar = URL(fileURLWithPath: url.path + suffix)
                    if manager.fileExists(atPath: sidecar.path) {
                        try manager.copyItem(
                            at: sidecar,
                            to: URL(fileURLWithPath: copy.path + suffix)
                        )
                    }
                }
                // A writer may append to the WAL while it is being copied. In
                // that case the copied database+WAL pair can be inconsistent;
                // retry once instead of importing a torn snapshot.
                if fileSize(url.path + "-wal") != walSizeBefore {
                    try? manager.removeItem(at: directory)
                    continue
                }

                var database: OpaquePointer?
                let code = sqlite3_open_v2(
                    copy.path,
                    &database,
                    SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
                    nil
                )
                guard code == SQLITE_OK, let database, isReadable(database) else {
                    if let database {
                        sqlite3_close_v2(database)
                    }
                    try? manager.removeItem(at: directory)
                    continue
                }
                return (database, directory)
            } catch {
                try? manager.removeItem(at: directory)
                throw error
            }
        }
        throw AGYGenerationTableError.unreadableDatabase(
            "could not copy a stable WAL snapshot"
        )
    }

    private static func fileSize(_ path: String) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

// MARK: - Minimal protobuf wire reader

private enum AGYProtoError: Error {
    case truncated
    case overflow
    case invalidTag
    case unsupportedWireType
    case wireTypeMismatch
    case invalidUTF8
    case tooManyFields
}

private enum AGYProtoValue {
    case varint(UInt64)
    case fixed64
    case bytes(UnsafeRawBufferPointer)
    case fixed32
}

private struct AGYProtoMessage {
    /// Real Antigravity messages carry a handful of fields. The bound prevents
    /// a 16 MiB blob made of millions of tiny unknown fields from turning into
    /// millions of dictionary entries.
    private static let maximumFields = 4_096

    private var fields: [Int: [AGYProtoValue]] = [:]

    init(
        _ buffer: UnsafeRawBufferPointer,
        tolerateTruncatedTail: Bool = false
    ) throws {
        var reader = AGYProtoReader(buffer: buffer)
        var count = 0
        while true {
            do {
                guard let (number, value) = try reader.next() else {
                    break
                }
                count += 1
                guard count <= Self.maximumFields else {
                    throw AGYProtoError.tooManyFields
                }
                fields[number, default: []].append(value)
            } catch {
                if tolerateTruncatedTail {
                    // A bounded prefix of a large step payload can end in the
                    // middle of an unknown field, or a deprecated group can
                    // appear after the fields we need. The fields already read
                    // remain trustworthy; the unread tail is ignored.
                    break
                }
                throw error
            }
        }
    }

    func varint(_ number: Int) throws -> UInt64? {
        guard let values = fields[number], let last = values.last else {
            return nil
        }
        guard case .varint(let value) = last else {
            throw AGYProtoError.wireTypeMismatch
        }
        return value
    }

    func bytes(_ number: Int) throws -> UnsafeRawBufferPointer? {
        guard let values = fields[number], let last = values.last else {
            return nil
        }
        guard case .bytes(let value) = last else {
            throw AGYProtoError.wireTypeMismatch
        }
        return value
    }

    func allBytes(_ number: Int) -> [UnsafeRawBufferPointer] {
        guard let values = fields[number] else { return [] }
        return values.compactMap { value in
            guard case .bytes(let buffer) = value else { return nil }
            return buffer
        }
    }

    func allVarints(_ number: Int) -> [UInt64] {
        guard let values = fields[number] else { return [] }
        return values.compactMap { value in
            guard case .varint(let number) = value else { return nil }
            return number
        }
    }
}

private struct AGYProtoReader {
    private let buffer: UnsafeRawBufferPointer
    private var offset = 0

    init(buffer: UnsafeRawBufferPointer) {
        self.buffer = buffer
    }

    mutating func next() throws -> (Int, AGYProtoValue)? {
        guard offset < buffer.count else {
            return nil
        }
        let tag = try readVarint()
        guard tag != 0 else {
            throw AGYProtoError.invalidTag
        }
        let number = Int(tag >> 3)
        guard number > 0, number <= 0x1FFF_FFFF else {
            throw AGYProtoError.invalidTag
        }

        switch tag & 7 {
        case 0:
            return (number, .varint(try readVarint()))
        case 1:
            guard buffer.count - offset >= 8 else {
                throw AGYProtoError.truncated
            }
            offset += 8
            return (number, .fixed64)
        case 2:
            let length = try readVarint()
            let remaining = buffer.count - offset
            guard length <= UInt64(remaining) else {
                throw AGYProtoError.truncated
            }
            let start = offset
            let end = start + Int(length)
            offset = end
            return (
                number,
                .bytes(UnsafeRawBufferPointer(rebasing: buffer[start..<end]))
            )
        case 5:
            guard buffer.count - offset >= 4 else {
                throw AGYProtoError.truncated
            }
            offset += 4
            return (number, .fixed32)
        default:
            // Groups (3/4) and reserved wire types (6/7) are not part of the
            // supported Antigravity layout. Fail the message rather than skip
            // an unknown amount of data.
            throw AGYProtoError.unsupportedWireType
        }
    }

    private mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        for index in 0..<10 {
            guard offset < buffer.count else {
                throw AGYProtoError.truncated
            }
            let byte = buffer[offset]
            offset += 1
            if index == 9 {
                // The tenth byte may carry only bit 63.
                guard byte <= 1 else {
                    throw AGYProtoError.overflow
                }
            }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 {
                return result
            }
            shift += 7
        }
        throw AGYProtoError.overflow
    }
}

// MARK: - SQLite statement

private final class AGYStatement {
    private let database: OpaquePointer
    private let handle: OpaquePointer

    init(database: OpaquePointer, sql: String) throws {
        self.database = database
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            throw AGYGenerationTableError.queryFailed(
                String(cString: sqlite3_errmsg(database))
            )
        }
        self.handle = statement
    }

    deinit {
        sqlite3_finalize(handle)
    }

    func bind(_ value: String, at index: Int32) throws {
        try check(
            sqlite3_bind_text(handle, index, value, -1, agySQLiteTransient)
        )
    }

    func bind(_ value: Int64, at index: Int32) throws {
        try check(sqlite3_bind_int64(handle, index, value))
    }

    func step() -> Int32 {
        sqlite3_step(handle)
    }

    func int64(at index: Int32) -> Int64 {
        sqlite3_column_int64(handle, index)
    }

    func text(at index: Int32) -> String? {
        guard sqlite3_column_type(handle, index) != SQLITE_NULL,
              let pointer = sqlite3_column_text(handle, index) else {
            return nil
        }
        return String(cString: pointer)
    }

    func blob(at index: Int32) -> UnsafeRawBufferPointer? {
        let count = sqlite3_column_bytes(handle, index)
        guard count > 0, let pointer = sqlite3_column_blob(handle, index) else {
            return nil
        }
        return UnsafeRawBufferPointer(start: pointer, count: Int(count))
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else {
            throw AGYGenerationTableError.queryFailed(
                String(cString: sqlite3_errmsg(database))
            )
        }
    }
}

private let agySQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
