import Foundation
import SQLite3

/// One decoded `gen_metadata` generation from an Antigravity conversation DB.
///
/// The values are intentionally narrow: only the model label, token counters,
/// response id, event time, and the confirmed run duration are exposed. Prompt
/// snapshots, auth material, and `steps.step_payload` are never decoded or
/// copied.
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
/// root.#1                         chatModel message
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
///   chatModel.#21                 display model label
/// ```
///
/// `#11` and `#12` are two consecutive parts of one generation window: `#11` is
/// time to the first token and `#12` is the rest of the stream. Speed uses the
/// sum, and only when both parts are valid and the sum is positive.
///
/// Unknown fields (including large prompt snapshots in newer builds) are
/// skipped by length without being copied. Rows with a malformed envelope,
/// oversized payload, inconsistent output counters, or no supported
/// `chatModel.#9.#4` timestamp are excluded. In particular, file mtime and the
/// newer opaque timestamp layouts are never used as a guess.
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
    static func read(_ url: URL, after index: Int64) throws -> [AGYGeneration] {
        guard url.isFileURL else {
            throw AGYGenerationTableError.unreadableDatabase("not a file URL")
        }

        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        let openCode = sqlite3_open_v2(url.path, &database, flags, nil)
        guard openCode == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) }
                ?? String(cString: sqlite3_errstr(openCode))
            if let database {
                sqlite3_close_v2(database)
            }
            throw AGYGenerationTableError.unreadableDatabase(message)
        }
        defer { sqlite3_close_v2(database) }

        _ = sqlite3_busy_timeout(database, 1_000)
        // Do not let schema-defined functions run while selecting the table.
        // Older SQLite builds may not know this pragma; failure is harmless.
        _ = sqlite3_exec(database, "PRAGMA trusted_schema = OFF", nil, nil, nil)
        try execute(database, "BEGIN DEFERRED")
        do {
            try validateSchema(database)
            let generations = try readRows(database, after: index)
            try execute(database, "COMMIT")
            return generations
        } catch {
            _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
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

    private static func readRows(
        _ database: OpaquePointer,
        after index: Int64
    ) throws -> [AGYGeneration] {
        let statement = try AGYStatement(database: database, sql: rowsSQL)
        try statement.bind(index, at: 1)
        try statement.bind(Int64(maximumPayloadBytes), at: 2)

        var result: [AGYGeneration] = []
        while true {
            let code = statement.step()
            if code == SQLITE_DONE {
                return result
            }
            guard code == SQLITE_ROW else {
                throw queryError(database)
            }

            let rowIndex = statement.int64(at: 0)
            guard let blob = statement.blob(at: 1),
                  blob.count > 0,
                  blob.count <= maximumPayloadBytes else {
                continue
            }

            do {
                if let generation = try parseGeneration(blob, index: rowIndex) {
                    result.append(generation)
                }
            } catch {
                // A single malformed or opaque row must not contaminate the
                // valid rows from the same database. It is excluded entirely.
                continue
            }
        }
    }

    private static func parseGeneration(
        _ blob: UnsafeRawBufferPointer,
        index: Int64
    ) throws -> AGYGeneration? {
        let root = try AGYProtoMessage(blob)
        guard let chatBytes = try root.bytes(1) else {
            return nil
        }
        let chat = try AGYProtoMessage(chatBytes)
        guard let usageBytes = try chat.bytes(4) else {
            return nil
        }
        let usage = try AGYProtoMessage(usageBytes)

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
                    return nil
                }
                outputTokens = totalOutput
                reasoningTokens = reasoning
            } else if let visibleOutput {
                guard visibleOutput <= totalOutput else {
                    return nil
                }
                outputTokens = totalOutput
                reasoningTokens = totalOutput - visibleOutput
            } else if let reasoning {
                guard reasoning <= totalOutput else {
                    return nil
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
                return nil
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
                return nil
            }
            cachedInputTokens = sum
        }

        guard inputTokens > 0
            || outputTokens > 0
            || (cachedInputTokens ?? 0) > 0
            || (reasoningTokens ?? 0) > 0 else {
            return nil
        }

        guard let generationInfoBytes = try chat.bytes(9) else {
            return nil
        }
        let generationInfo = try AGYProtoMessage(generationInfoBytes)
        guard let timestampBytes = try generationInfo.bytes(4) else {
            return nil
        }
        let timestampMessage = try AGYProtoMessage(timestampBytes)
        guard let timestamp = try eventDate(timestampMessage) else {
            return nil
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

        let model = modelLabel(from: chat)
        let responseID = (try? string(from: usage, field: 11, limit: 1_024))
            .flatMap(validResponseID)

        return AGYGeneration(
            index: index,
            responseID: responseID,
            model: model,
            timestamp: timestamp,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cachedInputTokens: cachedInputTokens,
            reasoningTokens: reasoningTokens,
            durationSeconds: durationSeconds
        )
    }

    // MARK: - Proto values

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

    private static func modelLabel(from chat: AGYProtoMessage) -> String {
        if let identifier = try? string(from: chat, field: 19, limit: 256),
           validModelIdentifier(identifier) {
            return identifier
        }
        if let display = try? string(from: chat, field: 21, limit: 256),
           validDisplayLabel(display) {
            return display
        }
        return "unknown"
    }

    private static func validModelIdentifier(_ value: String) -> Bool {
        guard value.utf8.count <= 256 else {
            return false
        }
        if value.caseInsensitiveCompare("gemini-default") == .orderedSame {
            // A router name, not a concrete model. Prefer the display label,
            // otherwise the explicit `unknown` fallback.
            return false
        }
        return !value.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
        }
    }

    private static func validDisplayLabel(_ value: String) -> Bool {
        guard value.utf8.count <= 256 else {
            return false
        }
        return !value.unicodeScalars.contains { scalar in
            if scalar.value == 0x20 {
                return false
            }
            return CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
        }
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

    init(_ buffer: UnsafeRawBufferPointer) throws {
        var reader = AGYProtoReader(buffer: buffer)
        var count = 0
        while let (number, value) = try reader.next() {
            count += 1
            guard count <= Self.maximumFields else {
                throw AGYProtoError.tooManyFields
            }
            fields[number, default: []].append(value)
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
