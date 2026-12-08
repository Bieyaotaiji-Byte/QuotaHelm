import Foundation
import SQLite3
import XCTest
@testable import UsageCore

/// Synthetic-only coverage for the Antigravity CLI/IDE stores.
///
/// Fixtures use invented conversation ids, invented counters, and a fictional
/// model name. No real account, database, transcript, Keychain item, or OAuth
/// material is read.
final class AntigravitySessionFixtureTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "AntigravitySessionFixtureTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        directory = nil
    }

    // MARK: - Brain + database identity

    func testBrainWinsAndDatabaseOnlyFillsUncoveredSteps() async throws {
        let conversation = "11111111-2222-3333-4444-555555555555"
        let app = directory.appendingPathComponent("antigravity-cli", isDirectory: true)
        let logs = app.appendingPathComponent(
            "brain/\(conversation)/.system_generated/logs",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: logs,
            withIntermediateDirectories: true
        )

        let transcript = """
            {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-10-13T19:52:42Z","content":"changed setting `Model Selection` from None to gemini-4-neon-high. No need to comment"}
            {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-10-13T19:52:43Z","input_tokens":80,"cache_read_tokens":20,"output_tokens":12,"content":"first draft"}
            {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-10-13T19:52:44Z","input_tokens":81,"cache_read_tokens":21,"output_tokens":13,"content":"rewritten draft"}
            {"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"RUNNING","created_at":"2026-10-13T19:52:45Z","input_tokens":999,"output_tokens":999,"content":"not finished"}
            {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-10-13T19:52:46Z","input_tokens":5,"output_tokens":2,"content":"no model field"}
            """
        try Data(transcript.utf8).write(
            to: logs.appendingPathComponent("transcript_full.jsonl")
        )
        // The compact variant must be ignored when the full transcript exists.
        try Data(
            #"{"step_index":9,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-10-13T19:52:43Z","input_tokens":1,"output_tokens":1}"#.utf8
        ).write(to: logs.appendingPathComponent("transcript.jsonl"))
        // Titles and previews are deliberately present in the synthetic
        // catalog to prove that no code path copies them into summaries.
        try makeCatalog(
            at: app.appendingPathComponent("conversation_summaries.db"),
            conversation: conversation,
            title: "SYNTHETIC TITLE MUST NOT LEAK",
            preview: "SYNTHETIC PREVIEW MUST NOT LEAK"
        )

        let conversations = app.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(
            at: conversations,
            withIntermediateDirectories: true
        )
        let database = try FixtureDatabase(
            url: conversations.appendingPathComponent("\(conversation).db")
        )
        try database.execute(
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB NOT NULL, size INTEGER NOT NULL DEFAULT 0)"
        )
        try database.execute(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL, status INTEGER NOT NULL, metadata BLOB)"
        )

        // Same step as the transcript: the transcript counters win.
        try database.insert(
            generationBlob(
                model: "gemini-4-neon",
                usage: UsageFixture(input: 81, output: 13, cacheRead: 21),
                seconds: 1_700_000_044,
                steps: [1]
            ),
            at: 1
        )
        // Same step as the transcript but only here can supply the model.
        try database.insert(
            generationBlob(
                model: "gemini-4-hydrogen",
                usage: UsageFixture(input: 5, output: 2),
                seconds: 1_700_000_046,
                steps: [3]
            ),
            at: 3
        )
        // A database-only response with a shared step id.
        try database.insert(
            generationBlob(
                model: "gemini-4-hydrogen",
                usage: UsageFixture(input: 100, output: 30, cacheRead: 10),
                seconds: 1_700_000_100,
                steps: [4]
            ),
            at: 4
        )
        // No step id: with a transcript present there is no reliable shared
        // identity, so this row must be skipped rather than counted twice.
        try database.insert(
            generationBlob(
                model: "gemini-4-neon",
                usage: UsageFixture(input: 50, output: 5),
                seconds: 1_700_000_101,
                steps: []
            ),
            at: 5
        )
        database.close()

        let store = UsageStore(
            cacheDirectory: directory.appendingPathComponent("cache", isDirectory: true)
        )
        try await store.refresh(
            locations: [UsageLocation(source: .antigravity, url: app)]
        )
        let summaries = try await store.summaries(
            since: Date(timeIntervalSince1970: 0)
        )

        XCTAssertEqual(summaries.count, 2)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 3)

        let neon = try XCTUnwrap(
            summaries.first { $0.model == "gemini-4-neon-high" }
        )
        XCTAssertEqual(neon.requests, 1)
        XCTAssertEqual(neon.inputTokens, 81)
        XCTAssertEqual(neon.outputTokens, 13)
        XCTAssertEqual(neon.cachedInputTokens, 21)

        let hydrogen = try XCTUnwrap(
            summaries.first { $0.model == "gemini-4-hydrogen" }
        )
        XCTAssertEqual(hydrogen.requests, 2)
        XCTAssertEqual(hydrogen.inputTokens, 105)
        XCTAssertEqual(hydrogen.outputTokens, 32)

        // No catalog title/preview or transcript text is ever stored in a
        // usage summary.
        let rendered = String(describing: summaries)
        XCTAssertFalse(rendered.contains("SYNTHETIC TITLE"))
        XCTAssertFalse(rendered.contains("SYNTHETIC PREVIEW"))
        XCTAssertFalse(rendered.contains("first draft"))
        XCTAssertFalse(rendered.contains("rewritten draft"))

        // A second refresh is incremental and must not add the same steps.
        try await store.refresh(
            locations: [UsageLocation(source: .antigravity, url: app)]
        )
        let second = try await store.summaries(
            since: Date(timeIntervalSince1970: 0)
        )
        XCTAssertEqual(second.reduce(0) { $0 + $1.requests }, 3)
    }

    func testTranscriptWithoutCountersFallsBackToOldDatabase() async throws {
        let conversation = "99999999-8888-7777-6666-555555555555"
        let app = directory.appendingPathComponent("antigravity-cli", isDirectory: true)
        let logs = app.appendingPathComponent(
            "brain/\(conversation)/.system_generated/logs",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: logs,
            withIntermediateDirectories: true
        )
        // An older transcript can contain the turn text without any token
        // fields. The database is then the only counter source, and its old
        // shape has no step reference to share.
        try Data(
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-10-13T19:52:42Z","content":"hello"}"#.utf8 + Data("\n".utf8)
        ).write(to: logs.appendingPathComponent("transcript_full.jsonl"))

        let conversations = app.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(
            at: conversations,
            withIntermediateDirectories: true
        )
        let database = try FixtureDatabase(
            url: conversations.appendingPathComponent("\(conversation).db")
        )
        try database.execute(
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER NOT NULL DEFAULT 0)"
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.5-flash",
                usage: UsageFixture(input: 4, output: 2),
                seconds: 1_700_000_000,
                steps: []
            ),
            at: 1
        )
        database.close()

        let store = UsageStore(
            cacheDirectory: directory.appendingPathComponent("cache", isDirectory: true)
        )
        try await store.refresh(
            locations: [UsageLocation(source: .antigravity, url: app)]
        )
        let summaries = try await store.summaries(
            since: Date(timeIntervalSince1970: 0)
        )
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertEqual(summary.model, "gemini-3.5-flash")
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.inputTokens, 4)
        XCTAssertEqual(summary.outputTokens, 2)
    }

    func testTranscriptWithoutCompletedResponseIsEmptyButValid() async throws {
        let conversation = "12121212-3434-5656-7878-909090909090"
        let app = directory.appendingPathComponent("antigravity-cli", isDirectory: true)
        let logs = app.appendingPathComponent(
            "brain/\(conversation)/.system_generated/logs",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: logs,
            withIntermediateDirectories: true
        )
        try Data(
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-10-13T19:52:42Z","content":"hello"}"#.utf8 + Data("\n".utf8)
        ).write(to: logs.appendingPathComponent("transcript_full.jsonl"))

        let store = UsageStore(
            cacheDirectory: directory.appendingPathComponent("cache", isDirectory: true)
        )
        // No throw: an empty session is valid usage with zero rows.
        try await store.refresh(
            locations: [UsageLocation(source: .antigravity, url: app)]
        )
        let summaries = try await store.summaries(
            since: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(summaries.isEmpty)
    }

    func testCompactTranscriptIsUsedWhenFullTranscriptIsAbsent() async throws {
        let conversation = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let app = directory.appendingPathComponent("antigravity", isDirectory: true)
        let logs = app.appendingPathComponent(
            "brain/\(conversation)/.system_generated/logs",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: logs,
            withIntermediateDirectories: true
        )
        try Data(
            #"{"step_index":7,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-10-13T19:52:43Z","model":"gemini-4-carbon","input_tokens":9,"cache_write_tokens":2,"output_tokens":3}"#.utf8 + Data("\n".utf8)
        ).write(to: logs.appendingPathComponent("transcript.jsonl"))

        let store = UsageStore(
            cacheDirectory: directory.appendingPathComponent("cache", isDirectory: true)
        )
        try await store.refresh(
            locations: [UsageLocation(source: .antigravity, url: app)]
        )
        let summaries = try await store.summaries(
            since: Date(timeIntervalSince1970: 0)
        )
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertEqual(summary.model, "gemini-4-carbon")
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.inputTokens, 9)
        XCTAssertEqual(summary.outputTokens, 3)
        XCTAssertEqual(summary.cachedInputTokens, 2)
    }

    // MARK: - SQLite compatibility

    func testReadsWALDatabaseWithoutSidecars() throws {
        let url = directory.appendingPathComponent("conversation.db")
        let database = try FixtureDatabase(url: url)
        try database.execute("PRAGMA journal_mode = WAL")
        try database.execute(
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB NOT NULL)"
        )
        try database.insert(
            generationBlob(
                model: "gemini-4-neon",
                usage: UsageFixture(input: 5, output: 2),
                seconds: 1_700_000_000,
                steps: [1]
            ),
            at: 1
        )
        database.close()
        try? FileManager.default.removeItem(atPath: url.path + "-wal")
        try? FileManager.default.removeItem(atPath: url.path + "-shm")

        let before = try Data(contentsOf: url)
        let rows = try AGYGenerationTable.read(url, after: -1)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].inputTokens, 5)
        XCTAssertEqual(rows[0].model, "gemini-4-neon")
        // The fallback is read-only: immutable or a temporary copy, never a
        // write to the original database directory.
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: url.path + "-wal")
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: url.path + "-shm")
        )
    }

    func testOldShapeUsesStepTimestampForGeneration() throws {
        let url = directory.appendingPathComponent("old.db")
        let database = try FixtureDatabase(url: url)
        try database.execute(
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER NOT NULL DEFAULT 0)"
        )
        try database.execute(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL, status INTEGER NOT NULL, metadata BLOB)"
        )
        // No chatModel.#9.#4 timestamp in the generation payload.
        try database.insert(
            generationBlob(
                model: "gemini-3.5-flash",
                usage: UsageFixture(input: 10, output: 6),
                seconds: nil,
                steps: [4]
            ),
            at: 7
        )
        try database.insertStep(
            index: 4,
            stepType: 15,
            status: 3,
            metadata: stepMetadata(seconds: 1_700_000_123)
        )
        database.close()

        let rows = try AGYGenerationTable.readRecords(url, after: -1)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].stepIndices, [4])
        XCTAssertEqual(
            try XCTUnwrap(rows[0].timestamp).timeIntervalSince1970,
            1_700_000_123,
            accuracy: 0.000_001
        )
        XCTAssertEqual(try AGYGenerationTable.read(url, after: -1).count, 1)
    }

    func testUnresolvedTimestampIsRetriedOnNextRefresh() async throws {
        let url = directory.appendingPathComponent("conversation.db")
        let database = try FixtureDatabase(url: url)
        try database.execute(
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)"
        )
        try database.execute(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL, status INTEGER NOT NULL, metadata BLOB)"
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.5-flash",
                usage: UsageFixture(input: 11, output: 3),
                seconds: nil,
                steps: []
            ),
            at: 1
        )
        database.close()

        let store = UsageStore(
            cacheDirectory: directory.appendingPathComponent("cache", isDirectory: true)
        )
        try await store.refresh(
            locations: [UsageLocation(source: .antigravity, url: url)]
        )
        let first = try await store.summaries(
            since: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(first.isEmpty)

        // The step row can arrive after the generation row. The importer must
        // not have advanced past the unresolved generation.
        let writer = try FixtureDatabase(url: url)
        try writer.insertStep(
            index: 4,
            stepType: 15,
            status: 3,
            metadata: stepMetadata(seconds: 1_700_000_333, generation: 1)
        )
        writer.close()

        try await store.refresh(
            locations: [UsageLocation(source: .antigravity, url: url)]
        )
        let second = try await store.summaries(
            since: Date(timeIntervalSince1970: 0)
        )
        let summary = try XCTUnwrap(second.first)
        XCTAssertEqual(summary.model, "gemini-3.5-flash")
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.inputTokens, 11)
        XCTAssertEqual(summary.outputTokens, 3)
    }

    func testUndecodableGenerationUsesCompletedStepUsage() throws {
        let url = directory.appendingPathComponent("fallback.db")
        let database = try FixtureDatabase(url: url)
        try database.execute(
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER NOT NULL DEFAULT 0)"
        )
        try database.execute(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL, status INTEGER NOT NULL, metadata BLOB)"
        )
        try database.insert([0xFF, 0x00, 0xFF], at: 1)
        try database.insertStep(
            index: 2,
            stepType: 15,
            status: 3,
            metadata: stepMetadata(
                seconds: 1_700_000_222,
                usage: UsageFixture(input: 7, output: 4, cacheRead: 3),
                generation: 1
            )
        )
        database.close()

        let rows = try AGYGenerationTable.readRecords(url, after: -1)
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows[0].isStepFallback)
        XCTAssertEqual(rows[0].inputTokens, 7)
        XCTAssertEqual(rows[0].outputTokens, 4)
        XCTAssertEqual(rows[0].cachedInputTokens, 3)
        XCTAssertEqual(rows[0].stepIndices, [2])
    }

    func testIncompleteStepUsageIsIgnored() throws {
        let url = directory.appendingPathComponent("incomplete.db")
        let database = try FixtureDatabase(url: url)
        try database.execute(
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER NOT NULL DEFAULT 0)"
        )
        try database.execute(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL, status INTEGER NOT NULL, metadata BLOB)"
        )
        try database.insert([0xFF], at: 1)
        // RUNNING (2) is not a completed response.
        try database.insertStep(
            index: 2,
            stepType: 15,
            status: 2,
            metadata: stepMetadata(
                seconds: 1_700_000_222,
                usage: UsageFixture(input: 7, output: 4),
                generation: 1
            )
        )
        database.close()

        XCTAssertEqual(
            try AGYGenerationTable.readRecords(url, after: -1),
            []
        )
    }

    // MARK: - Fixtures

    private struct UsageFixture {
        var input: UInt64 = 0
        var output: UInt64 = 0
        var cacheWrite: UInt64?
        var cacheRead: UInt64?
        var reasoning: UInt64?
        var visible: UInt64?
        var responseID: String?
    }

    private func generationBlob(
        model: String? = nil,
        display: String? = nil,
        usage: UsageFixture,
        seconds: UInt64?,
        steps: [UInt64],
        generationID: String? = nil
    ) -> [UInt8] {
        var chat: [UInt8] = []
        chat += fieldBytes(4, usageBlob(usage))
        if let seconds {
            chat += fieldBytes(9, fieldBytes(4, timestamp(seconds: seconds)))
        }
        if let model {
            chat += fieldString(19, model)
        }
        if let display {
            chat += fieldString(21, display)
        }

        var root: [UInt8] = []
        root += fieldBytes(1, chat)
        if !steps.isEmpty {
            root += fieldBytes(2, steps.flatMap(varintBytes))
        }
        if let generationID {
            root += fieldString(4, generationID)
        }
        return root
    }

    private func usageBlob(_ usage: UsageFixture) -> [UInt8] {
        var bytes: [UInt8] = []
        if usage.input != 0 {
            bytes += fieldVarint(2, usage.input)
        }
        if usage.output != 0 {
            bytes += fieldVarint(3, usage.output)
        }
        if let cacheWrite = usage.cacheWrite {
            bytes += fieldVarint(4, cacheWrite)
        }
        if let cacheRead = usage.cacheRead {
            bytes += fieldVarint(5, cacheRead)
        }
        if let reasoning = usage.reasoning {
            bytes += fieldVarint(9, reasoning)
        }
        if let visible = usage.visible {
            bytes += fieldVarint(10, visible)
        }
        if let responseID = usage.responseID {
            bytes += fieldString(11, responseID)
        }
        return bytes
    }

    private func stepMetadata(
        seconds: UInt64,
        usage: UsageFixture? = nil,
        generation: UInt64? = nil
    ) -> [UInt8] {
        var bytes = fieldBytes(1, timestamp(seconds: seconds))
        if let usage {
            bytes += fieldBytes(9, usageBlob(usage))
        }
        if let generation {
            bytes += fieldBytes(20, fieldVarint(3, generation))
        }
        return bytes
    }

    private func timestamp(seconds: UInt64) -> [UInt8] {
        fieldVarint(1, seconds)
    }

    private func fieldVarint(_ field: Int, _ value: UInt64) -> [UInt8] {
        varintBytes((UInt64(field) << 3) | 0) + varintBytes(value)
    }

    private func fieldBytes(_ field: Int, _ value: [UInt8]) -> [UInt8] {
        varintBytes((UInt64(field) << 3) | 2)
            + varintBytes(UInt64(value.count))
            + value
    }

    private func fieldString(_ field: Int, _ value: String) -> [UInt8] {
        fieldBytes(field, Array(value.utf8))
    }

    private func varintBytes(_ value: UInt64) -> [UInt8] {
        var value = value
        var bytes: [UInt8] = []
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 {
                byte |= 0x80
            }
            bytes.append(byte)
        } while value != 0
        return bytes
    }

    private func makeCatalog(
        at url: URL,
        conversation: String,
        title: String,
        preview: String
    ) throws {
        let database = try FixtureDatabase(url: url)
        try database.execute(
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                preview TEXT NOT NULL,
                step_count INTEGER NOT NULL,
                last_modified_time TEXT NOT NULL
            )
            """
        )
        try database.execute(
            "INSERT INTO conversation_summaries VALUES ('\(conversation)', '\(title)', '\(preview)', 4, '2026-10-13 19:52:46+00:00')"
        )
        database.close()
    }
}

// MARK: - Synthetic SQLite fixture

private final class FixtureDatabase {
    let url: URL
    private var handle: OpaquePointer?

    init(url: URL) throws {
        self.url = url
        var database: OpaquePointer?
        let code = sqlite3_open_v2(
            url.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard code == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) }
                ?? "SQLite open failed"
            if let database {
                sqlite3_close(database)
            }
            throw FixtureError.message("open \(url.lastPathComponent): \(message)")
        }
        self.handle = database
    }

    deinit {
        close()
    }

    func close() {
        if let handle {
            sqlite3_close(handle)
        }
        handle = nil
    }

    func execute(_ sql: String) throws {
        guard let handle else {
            throw FixtureError.message("database is closed")
        }
        var message: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &message)
        guard code == SQLITE_OK else {
            let text = message.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(message)
            throw FixtureError.message("\(sql): \(text)")
        }
    }

    func insert(_ data: [UInt8], at index: Int64) throws {
        guard let handle else {
            throw FixtureError.message("database is closed")
        }
        let statement = try prepare(
            handle: handle,
            sql: "INSERT INTO gen_metadata (idx, data) VALUES (?1, ?2)"
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_int64(statement, 1, index) == SQLITE_OK else {
            throw FixtureError.message("bind index")
        }
        guard data.count <= Int(Int32.max) else {
            throw FixtureError.message("fixture payload is too large")
        }
        let code = data.withUnsafeBytes { raw in
            sqlite3_bind_blob(
                statement,
                2,
                raw.baseAddress,
                Int32(data.count),
                fixtureSQLiteTransient
            )
        }
        guard code == SQLITE_OK else {
            throw FixtureError.message("bind payload")
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw FixtureError.message(
                "insert row \(index): \(String(cString: sqlite3_errmsg(handle)))"
            )
        }
    }

    func insertStep(
        index: Int64,
        stepType: Int64,
        status: Int64,
        metadata: [UInt8]
    ) throws {
        guard let handle else {
            throw FixtureError.message("database is closed")
        }
        let statement = try prepare(
            handle: handle,
            sql: "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?1, ?2, ?3, ?4)"
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_int64(statement, 1, index) == SQLITE_OK,
              sqlite3_bind_int64(statement, 2, stepType) == SQLITE_OK,
              sqlite3_bind_int64(statement, 3, status) == SQLITE_OK else {
            throw FixtureError.message("bind step")
        }
        let code = metadata.withUnsafeBytes { raw in
            sqlite3_bind_blob(
                statement,
                4,
                raw.baseAddress,
                Int32(metadata.count),
                fixtureSQLiteTransient
            )
        }
        guard code == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else {
            throw FixtureError.message(
                "insert step \(index): \(String(cString: sqlite3_errmsg(handle)))"
            )
        }
    }

    private func prepare(
        handle: OpaquePointer,
        sql: String
    ) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            throw FixtureError.message(
                "prepare: \(String(cString: sqlite3_errmsg(handle)))"
            )
        }
        return statement
    }
}

private enum FixtureError: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case let .message(message):
            return message
        }
    }
}

private let fixtureSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
