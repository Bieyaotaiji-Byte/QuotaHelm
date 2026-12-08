import Foundation
import SQLite3
import XCTest
@testable import UsageCore

final class OpenCodeImporterCompatibilityTests: XCTestCase {
    func testSameMillisecondRowAfterRefreshIsImported() async throws {
        let fixture = try OpenCodeFixture()
        let writer = try fixture.openDatabase()
        defer { sqlite3_close(writer) }
        try fixture.execute(writer, """
            CREATE TABLE message(
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL,
                data TEXT NOT NULL
            );
            INSERT INTO message VALUES(
                'msg_a','ses_1',1700000000000,1700000001000,
                '\(fixture.v1Message(input: 10, output: 2, completed: 1700000000900))'
            );
            """)

        let store = UsageStore(cacheDirectory: fixture.cache)
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: fixture.database)])
        var summaries = try await store.summaries(since: fixture.since)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)

        // A later row can share the same time_updated millisecond. The
        // incremental cursor must use (time_updated, id), not time alone.
        try fixture.execute(writer, """
            INSERT INTO message VALUES(
                'msg_b','ses_1',1700000000500,1700000001000,
                '\(fixture.v1Message(input: 20, output: 4, completed: 1700000001100))'
            );
            """)

        try await store.refresh(locations: [UsageLocation(source: .openCode, url: fixture.database)])
        summaries = try await store.summaries(since: fixture.since)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 2)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 30)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.outputTokens }, 6)
    }

    func testLegacyBareIntegerCursorStillResumesWithoutDoubleCounting() async throws {
        let fixture = try OpenCodeFixture()
        let writer = try fixture.openDatabase()
        defer { sqlite3_close(writer) }
        try fixture.execute(writer, """
            CREATE TABLE message(
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL,
                data TEXT NOT NULL
            );
            INSERT INTO message VALUES(
                'msg_a','ses_1',1700000000000,1700000001000,
                '\(fixture.v1Message(input: 10, output: 2, completed: 1700000000900))'
            );
            """)

        let store = UsageStore(cacheDirectory: fixture.cache)
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: fixture.database)])

        // Simulate a checkpoint written by the previous release.
        let cache = try fixture.openDatabase(fixture.cache.appendingPathComponent("usage-core.sqlite3"))
        defer { sqlite3_close(cache) }
        let locationKey = StableKey.location(fixture.database, suffix: "v1")
        try fixture.execute(
            cache,
            "UPDATE checkpoints SET cursor='1700000001000' WHERE location_key='\(locationKey)'"
        )

        try fixture.execute(writer, """
            INSERT INTO message VALUES(
                'msg_b','ses_1',1700000000500,1700000001000,
                '\(fixture.v1Message(input: 20, output: 4, completed: 1700000001100))'
            );
            """)
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: fixture.database)])

        let summaries = try await store.summaries(since: fixture.since)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 2)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 30)
    }


    func testV2TerminalCompactionUsageIsCountedAsASeparateRequest() async throws {
        let fixture = try OpenCodeFixture()
        let writer = try fixture.openDatabase()
        defer { sqlite3_close(writer) }
        try fixture.execute(writer, """
            CREATE TABLE session_message(
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                type TEXT NOT NULL,
                seq INTEGER NOT NULL,
                time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL,
                data TEXT NOT NULL
            );
            INSERT INTO session_message VALUES(
                'msg_assistant','ses_1','assistant',1,1700000000000,1700000001000,
                '\(fixture.v2Message(input: 40, output: 8, reasoning: 2, read: 4, write: 1))'
            );
            INSERT INTO session_message VALUES(
                'msg_compaction','ses_1','compaction',2,1700000010000,1700000011000,
                '\(fixture.v2Compaction(input: 100, output: 20, reasoning: 0, read: 0, write: 0))'
            );
            """)

        let store = UsageStore(cacheDirectory: fixture.cache)
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: fixture.database)])
        let summaries = try await store.summaries(since: fixture.since)

        // `opencode stats` reads only user/assistant rows, but the official
        // export counts every model request. The importer keeps the terminal
        // compaction request instead of silently dropping real billed usage.
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 2)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 140)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.outputTokens }, 28)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + ($1.reasoningTokens ?? 0) }, 2)
    }

    func testV1AndV2RowsWithSameMessageIDAreCountedOnceAndV2Wins() async throws {
        let fixture = try OpenCodeFixture()
        let writer = try fixture.openDatabase()
        defer { sqlite3_close(writer) }
        try fixture.execute(writer, """
            CREATE TABLE message(
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL,
                data TEXT NOT NULL
            );
            CREATE TABLE session_message(
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                type TEXT NOT NULL,
                seq INTEGER NOT NULL,
                time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL,
                data TEXT NOT NULL
            );
            INSERT INTO message VALUES(
                'msg_shared','ses_1',1700000000000,1700000001000,
                '\(fixture.v1Message(input: 40, output: 8, completed: 1700000000900))'
            );
            INSERT INTO session_message VALUES(
                'msg_shared','ses_1','assistant',1,1700000000000,1700000001000,
                '\(fixture.v2Message(input: 40, output: 8, reasoning: 2, read: 4, write: 1))'
            );
            """)

        let store = UsageStore(cacheDirectory: fixture.cache)
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: fixture.database)])
        let summaries = try await store.summaries(since: fixture.since)

        XCTAssertEqual(summaries.count, 1)
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.provider, "provider-v2")
        XCTAssertEqual(summary.model, "model-v2")
        XCTAssertEqual(summary.inputTokens, 40)
        XCTAssertEqual(summary.outputTokens, 8)
        XCTAssertEqual(summary.cachedInputTokens, 5)
        XCTAssertEqual(summary.reasoningTokens, 2)
    }
}

private final class OpenCodeFixture {
    let url: URL
    let database: URL
    let cache: URL

    var since: Date {
        Date(timeIntervalSince1970: 1_699_000_000)
    }

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenCodeImporterCompatibility-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        database = url.appendingPathComponent("opencode.db")
        cache = url.appendingPathComponent("cache", isDirectory: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func openDatabase(_ urlOverride: URL? = nil) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(
            (urlOverride ?? database).path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard code == SQLITE_OK, let handle else {
            throw NSError(domain: "OpenCodeFixture.SQLite", code: Int(code))
        }
        return handle
    }

    func execute(_ handle: OpaquePointer, _ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &message)
        guard code == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? "sqlite error"
            sqlite3_free(message)
            throw NSError(domain: "OpenCodeFixture.SQLite", code: Int(code), userInfo: [
                NSLocalizedDescriptionKey: text
            ])
        }
    }

    func v1Message(input: Int64, output: Int64, completed: Int64) -> String {
        json([
            "role": "assistant",
            "modelID": "model-v1",
            "providerID": "provider-v1",
            "tokens": [
                "input": input,
                "output": output,
                "reasoning": 0,
                "cache": ["read": 0, "write": 0]
            ],
            "time": [
                "created": 1_700_000_000_000 as Int64,
                "completed": completed
            ]
        ])
    }

    func v2Message(
        input: Int64,
        output: Int64,
        reasoning: Int64,
        read: Int64,
        write: Int64
    ) -> String {
        json([
            "model": ["id": "model-v2", "providerID": "provider-v2"],
            "tokens": [
                "input": input,
                "output": output,
                "reasoning": reasoning,
                "cache": ["read": read, "write": write]
            ],
            "time": [
                "created": 1_700_000_000_000 as Int64,
                "streamed": 1_700_000_000_900 as Int64,
                "completed": 1_700_000_001_000 as Int64
            ]
        ])
    }

    func v2Compaction(input: Int64, output: Int64, reasoning: Int64, read: Int64, write: Int64) -> String {
        json([
            "status": "completed",
            "reason": "auto",
            "summary": "synthetic",
            "tokens": [
                "input": input,
                "output": output,
                "reasoning": reasoning,
                "cache": ["read": read, "write": write]
            ],
            "time": ["created": 1_700_000_010_000 as Int64]
        ])
    }

    private func json(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "'", with: "''")
    }
}
