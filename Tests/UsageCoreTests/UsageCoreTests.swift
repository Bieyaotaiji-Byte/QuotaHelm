import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import UsageCore

final class UsageCoreTests: XCTestCase {
    func testCodexPairsPendingByResponseIDAndAttributesModelSwitches() async throws {
        let tmp = try TemporaryDirectory()
        let file = tmp.url.appendingPathComponent("rollout.jsonl")
        let cache = tmp.url.appendingPathComponent("cache", isDirectory: true)

        let firstUsage = usage(input: 100, cached: 20, write: 0, output: 10, reasoning: 4)
        let secondUsage = usage(input: 60, cached: 10, write: 0, output: 10, reasoning: 8)
        let firstTotal = usage(input: 100, cached: 20, write: 0, output: 10, reasoning: 4)
        let secondTotal = usage(input: 160, cached: 30, write: 0, output: 20, reasoning: 12)
        let thirdUsage = usage(input: 50, cached: 5, write: 0, output: 12, reasoning: 6)

        try writeLines([
            codexLine("session_meta", timestamp: "2026-01-01T00:00:00.000Z", payload: [
                "id": "thread-codex-1",
                "session_id": "thread-codex-1",
                "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-01-01T00:00:01.000Z", payload: [
                "model": "gpt-test-a"
            ]),
            codexLine("event_msg", timestamp: "2026-01-01T00:00:02.000Z", payload: [
                "type": "token_count",
                "response_id": "response-a-1",
                "info": ["last_token_usage": firstUsage, "total_token_usage": firstTotal]
            ]),
            codexLine("event_msg", timestamp: "2026-01-01T00:00:03.000Z", payload: [
                "type": "token_count",
                "response_id": "response-a-1",
                "info": ["last_token_usage": firstUsage, "total_token_usage": firstTotal],
                "rate_limits": ["limit_id": "primary"]
            ]),
            codexLine("token_usage_record", timestamp: "2026-01-01T00:00:04.000Z", payload: [
                "response_id": "response-a-2",
                "turn_id": "turn-a-2",
                "usage": secondUsage
            ])
        ], to: file)

        let store = UsageStore(cacheDirectory: cache)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        var summaries = try await store.summaries(since: date("2025-12-31T00:00:00Z"))
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries[0].requests, 1)
        XCTAssertEqual(summaries[0].model, "gpt-test-a")

        try appendLines([
            codexLine("event_msg", timestamp: "2026-01-01T00:00:05.000Z", payload: [
                "type": "token_count",
                "response_id": "response-a-2",
                "info": ["last_token_usage": secondUsage, "total_token_usage": secondTotal]
            ]),
            codexLine("turn_context", timestamp: "2026-01-01T00:00:06.000Z", payload: [
                "model": "gpt-test-b"
            ]),
            codexLine("event_msg", timestamp: "2026-01-01T00:00:07.000Z", payload: [
                "type": "token_count",
                "response_id": "response-b-1",
                "info": ["last_token_usage": thirdUsage]
            ]),
            codexLine("token_usage_record", timestamp: "2026-01-01T00:00:08.000Z", payload: [
                "response_id": "response-b-1",
                "usage": thirdUsage
            ])
        ], to: file)

        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        summaries = try await store.summaries(since: date("2025-12-31T00:00:00Z"))
        let modelA = try XCTUnwrap(summaries.first { $0.model == "gpt-test-a" })
        let modelB = try XCTUnwrap(summaries.first { $0.model == "gpt-test-b" })
        XCTAssertEqual(modelA.provider, "openai")
        XCTAssertEqual(modelA.requests, 2)
        XCTAssertEqual(modelA.inputTokens, 130)
        XCTAssertEqual(modelA.outputTokens, 8)
        XCTAssertEqual(modelA.cachedInputTokens, 30)
        XCTAssertEqual(modelA.reasoningTokens, 12)
        XCTAssertNil(modelA.outputTokensPerSecond)
        XCTAssertEqual(modelB.requests, 1)
        XCTAssertEqual(modelB.inputTokens, 45)
        XCTAssertEqual(modelB.outputTokens, 6)
        XCTAssertEqual(modelB.cachedInputTokens, 5)
        XCTAssertEqual(modelB.reasoningTokens, 6)

        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        let repeated = try await store.summaries(since: date("2025-12-31T00:00:00Z"))
        XCTAssertEqual(repeated.reduce(0) { $0 + $1.requests }, 3)
    }

    func testCodexHalfLineTruncationRotationAndContinuationTotals() async throws {
        let tmp = try TemporaryDirectory()
        let sessions = tmp.url.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let firstFile = sessions.appendingPathComponent("01-rollout.jsonl")
        let secondFile = sessions.appendingPathComponent("02-rollout.jsonl")
        let cache = tmp.url.appendingPathComponent("cache", isDirectory: true)

        let total100 = usage(input: 100, cached: 0, write: 0, output: 20, reasoning: 4)
        let total150 = usage(input: 150, cached: 0, write: 0, output: 30, reasoning: 6)
        let total200 = usage(input: 200, cached: 0, write: 0, output: 40, reasoning: 8)

        try writeLines([
            codexLine("session_meta", timestamp: "2026-01-02T00:00:00.000Z", payload: [
                "id": "thread-cont", "session_id": "thread-cont", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-01-02T00:00:01.000Z", payload: [
                "model": "gpt-cont"
            ]),
            codexLine("event_msg", timestamp: "2026-01-02T00:00:02.000Z", payload: [
                "type": "token_count", "info": ["total_token_usage": total100]
            ])
        ], to: firstFile)
        try appendLines([
            codexLine("event_msg", timestamp: "2026-01-02T00:00:03.000Z", payload: [
                "type": "token_count", "info": ["total_token_usage": total150]
            ])
        ], to: firstFile)
        try writeLines([
            codexLine("session_meta", timestamp: "2026-01-02T00:01:00.000Z", payload: [
                "id": "thread-cont",
                "session_id": "thread-cont",
                "model_provider": "openai",
                "history_mode": "paginated"
            ]),
            codexLine("event_msg", timestamp: "2026-01-02T00:01:01.000Z", payload: [
                "type": "token_count", "info": ["total_token_usage": total200]
            ])
        ], to: secondFile)

        // A half-line is not imported until the newline arrives.
        let partialFile = sessions.appendingPathComponent("03-half.jsonl")
        let half = codexLine("session_meta", timestamp: "2026-01-02T00:02:00.000Z", payload: [
            "id": "thread-half", "session_id": "thread-half", "model_provider": "openai"
        ])
        try Data((half + "\n").utf8).write(to: partialFile)
        let secondHalf = codexLine("event_msg", timestamp: "2026-01-02T00:02:01.000Z", payload: [
            "type": "token_count",
            "info": ["last_token_usage": usage(input: 10, cached: 0, write: 0, output: 2, reasoning: 0)]
        ])
        do {
            let handle = try FileHandle(forWritingTo: partialFile)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(secondHalf.dropLast().utf8))
            try handle.close()
        }

        let store = UsageStore(cacheDirectory: cache)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        var summaries = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 3)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 200)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.outputTokens }, 32)

        try appendLines([String(secondHalf.suffix(1))], to: partialFile)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        summaries = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 4)

        // Truncate in place. The anchor mismatch resets the parser, while stable IDs
        // prevent old records from being counted twice.
        let newSession = [
            codexLine("session_meta", timestamp: "2026-01-02T00:03:00.000Z", payload: [
                "id": "thread-new", "session_id": "thread-new", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-01-02T00:03:01.000Z", payload: [
                "model": "gpt-new"
            ]),
            codexLine("event_msg", timestamp: "2026-01-02T00:03:02.000Z", payload: [
                "type": "token_count",
                "info": [
                    "last_token_usage": usage(input: 7, cached: 0, write: 0, output: 3, reasoning: 0)
                ]
            ])
        ]
        try writeLines(newSession, to: partialFile)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        summaries = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        // Truncation starts a new file incarnation: the old child's rows are
        // replaced, not stacked under the new content.
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 4)
        XCTAssertEqual(summaries.first { $0.model == "gpt-new" }?.requests, 1)

        // Rotation changes the file identity; the replacement's own rows
        // replace the old incarnation at that child path.
        let rotatedSource = sessions.appendingPathComponent("04-rotate.jsonl")
        try writeLines([
            codexLine("session_meta", timestamp: "2026-01-02T00:04:00.000Z", payload: [
                "id": "thread-rotate-old", "session_id": "thread-rotate-old", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-01-02T00:04:00.500Z", payload: [
                "model": "gpt-rotate"
            ]),
            codexLine("event_msg", timestamp: "2026-01-02T00:04:01.000Z", payload: [
                "type": "token_count",
                "info": ["last_token_usage": usage(input: 5, cached: 0, write: 0, output: 1, reasoning: 0)]
            ])
        ], to: rotatedSource)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        let replacement = sessions.appendingPathComponent("04-rotate.tmp")
        try writeLines([
            codexLine("session_meta", timestamp: "2026-01-02T00:05:00.000Z", payload: [
                "id": "thread-rotate-new", "session_id": "thread-rotate-new", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-01-02T00:05:00.500Z", payload: [
                "model": "gpt-rotate"
            ]),
            codexLine("event_msg", timestamp: "2026-01-02T00:05:01.000Z", payload: [
                "type": "token_count",
                "info": ["last_token_usage": usage(input: 6, cached: 0, write: 0, output: 2, reasoning: 0)]
            ])
        ], to: replacement)
        try FileManager.default.removeItem(at: rotatedSource)
        try FileManager.default.moveItem(at: replacement, to: rotatedSource)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        summaries = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        let rotatedSummary = summaries.first { $0.model == "gpt-rotate" }
        XCTAssertEqual(rotatedSummary?.requests, 1)
        XCTAssertEqual(rotatedSummary?.inputTokens, 6)
    }

    func testCodexLastOnlySnapshotsWithNoTotalAreNotFuzzyMerged() async throws {
        let tmp = try TemporaryDirectory()
        let file = tmp.url.appendingPathComponent("last-only.jsonl")
        let usage = usage(input: 10, cached: 0, write: 0, output: 2, reasoning: 0)
        try writeLines([
            codexLine("session_meta", timestamp: "2026-01-03T00:00:00.000Z", payload: [
                "id": "thread-last", "session_id": "thread-last", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-01-03T00:00:01.000Z", payload: ["model": "gpt-last"]),
            codexLine("event_msg", timestamp: "2026-01-03T00:00:02.000Z", payload: [
                "type": "token_count", "info": ["last_token_usage": usage]
            ]),
            codexLine("event_msg", timestamp: "2026-01-03T00:00:03.000Z", payload: [
                "type": "token_count", "info": ["last_token_usage": usage]
            ])
        ], to: file)
        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        let lastOnlySummaries = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        let summary = try XCTUnwrap(lastOnlySummaries.first)
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.inputTokens, 20)
        XCTAssertEqual(summary.outputTokens, 4)
    }

    func testOpenCodeWALProjectionLateCompletionAndStepFinishIgnored() async throws {
        let tmp = try TemporaryDirectory()
        let database = tmp.url.appendingPathComponent("opencode.db")
        let writer = try openSQLite(database)
        defer { sqlite3_close(writer) }
        try exec(writer, "PRAGMA journal_mode=WAL")
        try exec(writer, "PRAGMA wal_autocheckpoint=0")
        try exec(writer, """
            CREATE TABLE message(
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL,
                data TEXT NOT NULL
            );
            CREATE TABLE part(
                id TEXT PRIMARY KEY,
                message_id TEXT NOT NULL,
                data TEXT NOT NULL
            );
            """)
        let completeJSON = openCodeJSON(
            input: 100,
            output: 30,
            reasoning: 10,
            read: 20,
            write: 5,
            completed: 1_700_000_010_000,
            streamed: 1_700_000_002_000,
            sentinel: "PRIVATE_PROMPT_SENTINEL"
        )
        try exec(writer, """
            INSERT INTO message VALUES(
                'msg_complete','ses_1',1700000000000,1700000001000,'\(completeJSON)'
            );
            INSERT INTO message VALUES(
                'msg_late','ses_1',1700000005000,1700000006000,'\(openCodeJSON(
                    input: 50,
                    output: 20,
                    reasoning: 5,
                    read: 10,
                    write: nil,
                    completed: 0,
                    streamed: 0,
                    sentinel: "PRIVATE_LATE_SENTINEL"
                ))'
            );
            INSERT INTO part VALUES(
                'prt_step','msg_complete',
                '{"type":"step-finish","tokens":{"input":9999,"output":9999,"reasoning":9999,"cache":{"read":9999,"write":9999}}}'
            );
            """)

        let beforeDB = sha256(try Data(contentsOf: database))
        let wal = URL(fileURLWithPath: database.path + "-wal")
        let beforeWAL = sha256(try Data(contentsOf: wal))
        let cache = tmp.url.appendingPathComponent("cache", isDirectory: true)
        let store = UsageStore(cacheDirectory: cache)
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: database)])
        var summaries = try await store.summaries(since: date("2023-11-01T00:00:00Z"))
        let firstOpenCode = try XCTUnwrap(summaries.first)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(firstOpenCode.requests, 1)
        XCTAssertEqual(firstOpenCode.inputTokens, 100)
        XCTAssertEqual(firstOpenCode.outputTokens, 30)
        XCTAssertEqual(firstOpenCode.cachedInputTokens, 25)
        XCTAssertEqual(firstOpenCode.reasoningTokens, 10)
        XCTAssertEqual(firstOpenCode.speedSamples, 1)
        XCTAssertEqual(try XCTUnwrap(firstOpenCode.outputTokensPerSecond), 20, accuracy: 0.0001)

        XCTAssertEqual(sha256(try Data(contentsOf: database)), beforeDB)
        XCTAssertEqual(sha256(try Data(contentsOf: wal)), beforeWAL)

        // Completion updates the data without changing time_updated. Pending recheck
        // must still discover it on the next refresh.
        let lateCompleted = openCodeJSON(
            input: 50,
            output: 20,
            reasoning: 5,
            read: 10,
            write: nil,
            completed: 1_700_000_010_000,
            streamed: 1_700_000_009_000,
            sentinel: "PRIVATE_LATE_SENTINEL",
            created: 1_700_000_005_000
        )
        try exec(writer, "UPDATE message SET data='\(lateCompleted)' WHERE id='msg_late'")
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: database)])
        summaries = try await store.summaries(since: date("2023-11-01T00:00:00Z"))
        let completedOpenCode = try XCTUnwrap(summaries.first)
        XCTAssertEqual(completedOpenCode.requests, 2)
        XCTAssertEqual(completedOpenCode.inputTokens, 150)
        XCTAssertEqual(completedOpenCode.outputTokens, 50)
        XCTAssertEqual(completedOpenCode.cachedInputTokens, 35)
        XCTAssertEqual(completedOpenCode.reasoningTokens, 15)
        XCTAssertEqual(try XCTUnwrap(completedOpenCode.outputTokensPerSecond), 65.0 / 6.0, accuracy: 0.0001)

        try await store.refresh(locations: [UsageLocation(source: .openCode, url: database)])
        let repeatedOpenCode = try await store.summaries(since: date("2023-11-01T00:00:00Z"))
        XCTAssertEqual(repeatedOpenCode[0].requests, 2)

        let cacheBase = cache.appendingPathComponent("usage-core.sqlite3")
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: cacheBase.path + suffix)
            guard let data = try? Data(contentsOf: url) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(text.contains("PRIVATE_PROMPT_SENTINEL"))
            XCTAssertFalse(text.contains("PRIVATE_LATE_SENTINEL"))
        }
    }

    func testOpenCodeV2PendingCompletionWithoutTimestampChange() async throws {
        let tmp = try TemporaryDirectory()
        let database = tmp.url.appendingPathComponent("opencode.db")
        let writer = try openSQLite(database)
        defer { sqlite3_close(writer) }
        try exec(writer, "PRAGMA journal_mode=WAL")
        try exec(writer, """
            CREATE TABLE session_message(
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                type TEXT NOT NULL,
                seq INTEGER NOT NULL,
                time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL,
                data TEXT NOT NULL
            );
            CREATE TABLE session_part(
                message_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                data TEXT NOT NULL
            );
            """)
        let incomplete = openCodeV2JSON(completed: 0, streamed: 0)
        try exec(writer, """
            INSERT INTO session_message VALUES(
                'msg_v2','ses_v2','assistant',1,1700000000000,1700000001000,'\(incomplete)'
            );
            INSERT INTO session_part VALUES(
                'msg_v2',0,'{"type":"step-finish","tokens":{"input":8888,"output":8888}}'
            );
            """)
        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: database)])
        let beforeV2Completion = try await store.summaries(since: date("2023-11-01T00:00:00Z"))
        XCTAssertTrue(beforeV2Completion.isEmpty)

        let complete = openCodeV2JSON(completed: 1_700_000_004_000, streamed: 1_700_000_003_000)
        try exec(writer, "UPDATE session_message SET data='\(complete)' WHERE id='msg_v2'")
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: database)])
        let v2Summaries = try await store.summaries(since: date("2023-11-01T00:00:00Z"))
        let summary = try XCTUnwrap(v2Summaries.first)
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.inputTokens, 40)
        XCTAssertEqual(summary.outputTokens, 8)
        XCTAssertEqual(summary.reasoningTokens, 2)
        XCTAssertEqual(try XCTUnwrap(summary.outputTokensPerSecond), 10.0 / 3.0, accuracy: 0.0001)
    }

    func testCCSwitchSemanticsFirstTokenIsNotSpeedAndLifecycleIsBounded() async throws {
        let tmp = try TemporaryDirectory()
        let first = tmp.url.appendingPathComponent("cc-switch-1.db")
        let second = tmp.url.appendingPathComponent("cc-switch-2.db")
        try createCCSwitchDB(first)
        try createCCSwitchDB(second)
        let cache = tmp.url.appendingPathComponent("cache", isDirectory: true)
        let store = UsageStore(cacheDirectory: cache)
        let location1 = UsageLocation(source: .ccSwitch, url: first)
        let location2 = UsageLocation(source: .ccSwitch, url: second)

        try await store.refresh(locations: [location1])
        var summaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.provider, "provider-1")
        XCTAssertEqual(summary.model, "request-model")
        XCTAssertEqual(summary.inputTokens, 700)
        XCTAssertEqual(summary.outputTokens, 120)
        XCTAssertEqual(summary.cachedInputTokens, 560)
        XCTAssertEqual(summary.speedSamples, 2)
        // Only `latency_ms` is a confirmed request window. `duration_ms` in the
        // older schema row (5000) must not replace the 9999 ms latency.
        XCTAssertEqual(
            try XCTUnwrap(summary.outputTokensPerSecond),
            120_000.0 / 13_999.0,
            accuracy: 0.0001
        )

        // Two enabled roots import the same request IDs; summaries count them once.
        try await store.refresh(locations: [location1, location2])
        summaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 2)

        // Removing one root keeps the other owner's copy.
        try await store.refresh(locations: [location2])
        summaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 2)

        // Removing all roots hides cached data without deleting it.
        try await store.refresh(locations: [])
        let hiddenSummaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertTrue(hiddenSummaries.isEmpty)
        try await store.refresh(locations: [location1])
        let restoredSummaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertEqual(restoredSummaries.reduce(0) { $0 + $1.requests }, 2)

        // A schema failure retains the last valid snapshot while the source remains selected.
        let writer = try openSQLite(first)
        try exec(writer, "DROP TABLE proxy_request_logs")
        try exec(writer, """
            CREATE TABLE proxy_request_logs(
                request_id TEXT PRIMARY KEY,
                provider_id TEXT,
                app_type TEXT,
                model TEXT,
                request_model TEXT,
                input_tokens INTEGER,
                output_tokens INTEGER,
                cache_read_tokens INTEGER,
                cache_creation_tokens INTEGER,
                created_at INTEGER
            )
            """)
        sqlite3_close(writer)
        do {
            try await store.refresh(locations: [location1])
            XCTFail("Expected unsupported schema failure")
        } catch {
            // Expected.
        }
        let retainedAfterFailure = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertEqual(retainedAfterFailure.reduce(0) { $0 + $1.requests }, 2)
    }

    func testCCSwitchMirrorsSupplementNativeUsageWithoutCountingAnIdentityTwice() async throws {
        let tmp = try TemporaryDirectory()
        let mirror = tmp.url.appendingPathComponent("cc-switch.db")
        let writer = try openSQLite(mirror)
        try exec(writer, """
            CREATE TABLE proxy_request_logs (
                request_id TEXT PRIMARY KEY, provider_id TEXT, app_type TEXT, model TEXT,
                input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,
                input_token_semantics INTEGER, created_at INTEGER, data_source TEXT, session_id TEXT
            );
            INSERT INTO proxy_request_logs VALUES
                ('opencode_session:session-a:msg_a','_opencode_session','opencode','mirror-a',15,35,2,2,1700000000,'opencode_session','session-a'),
                ('agy:session-b:1','_agy_session','agy','mirror-b',20,10,3,2,1700000010,'agy_session','session-b'),
                ('agy:session-b:2','_agy_session','agy','mirror-c',25,11,4,2,1700000020,'agy_session','session-b'),
                ('opaque-proxy','provider','agy','ambiguous',99,99,0,2,1700000020,'proxy','session-b'),
                ('dsh-id','provider','dsh','duplicate-dsh',99,99,0,2,1700000020,'dsh_session','session-b');
            """)
        sqlite3_close(writer)

        let openCode = try XCTUnwrap(UsageLocation.ccSwitchMirror(of: .openCode, at: mirror))
        let antigravity = try XCTUnwrap(UsageLocation.ccSwitchMirror(of: .antigravity, at: mirror))
        let cache = tmp.url.appendingPathComponent("cache")
        let store = UsageStore(cacheDirectory: cache)
        try await store.refresh(locations: [openCode, antigravity])
        let since = Date(timeIntervalSince1970: 1_699_920_000)
        var summaries = try await store.summaries(since: since)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 3)

        let native = tmp.url.appendingPathComponent("opencode.db")
        let conn = try openSQLite(native)
        try exec(conn, """
            CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER,
                                 time_updated INTEGER, data TEXT);
            INSERT INTO message VALUES('msg_a','session-a',1700000000001,1700000003000,
                '{"role":"assistant","providerID":"native-provider","modelID":"native-model", "tokens":{"input":12,"output":30,"reasoning":5},"time":{"created":1700000000001,"completed":1700000003000}}');
            """)
        sqlite3_close(conn)
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: native), antigravity, openCode])
        summaries = try await store.summaries(since: since)
        let nativeSummary = try XCTUnwrap(summaries.first(where: { $0.source == .openCode }))
        XCTAssertEqual(nativeSummary.requests, 1)
        XCTAssertEqual(nativeSummary.model, "native-model")
        XCTAssertEqual(nativeSummary.reasoningTokens, 5)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 3)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let day = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_700_000_000))
        let details = try await store.dailyModelUsage(
            sources: [.openCode, .antigravity], start: day, end: day.addingTimeInterval(86_400)
        )
        let totals = try await store.dailyTotals(
            sources: [.openCode, .antigravity], start: day, end: day.addingTimeInterval(86_400), calendar: calendar
        )
        XCTAssertEqual(details?.reduce(0) { $0 + $1.requests }, 3)
        XCTAssertEqual(totals?.reduce(0) { $0 + $1.requests }, 3)

        try await store.refresh(locations: [antigravity, openCode])
        summaries = try await store.summaries(since: since)
        XCTAssertEqual(summaries.first(where: { $0.source == .openCode })?.model, "mirror-a")
    }

    func testCCSwitchDirectoryDropsRemovedChild() async throws {
        let tmp = try TemporaryDirectory()
        let directory = tmp.url.appendingPathComponent("cc-switch", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("cc-switch.db")
        try createCCSwitchDB(database)
        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        let location = UsageLocation(source: .ccSwitch, url: directory)
        try await store.refresh(locations: [location])
        let directorySummaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertEqual(directorySummaries[0].requests, 2)
        try FileManager.default.removeItem(at: database)
        do {
            try await store.refresh(locations: [location])
        } catch {
            // An empty successful directory scan is reported, but the child is inactive.
        }
        let removedChildSummaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertTrue(removedChildSummaries.isEmpty)
    }

    func testAntigravityDirectoryDBAndExplicitJSONExport() async throws {
        let tmp = try TemporaryDirectory()
        let root = tmp.url.appendingPathComponent("agy", isDirectory: true)
        let conversations = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        let goodDB = conversations.appendingPathComponent("conversation-good.db")
        try createAGYDatabase(goodDB, generations: [
            agyGenerationBlob(
                responseID: "agy-response-0",
                timestamp: 1_767_225_600,
                input: 100,
                visibleOutput: 30,
                reasoning: 10,
                cacheRead: 20,
                cacheWrite: 5,
                model: "gemini-db",
                firstTokenSeconds: 2,
                streamingSeconds: 1.5
            )
        ])
        let unrelated = conversations.appendingPathComponent("unrelated.db")
        let unrelatedHandle = try openSQLite(unrelated)
        try exec(unrelatedHandle, "CREATE TABLE other(value TEXT)")
        sqlite3_close(unrelatedHandle)

        // Directory discovery must ignore this JSON export and only read AGY DBs.
        let export = root.appendingPathComponent("agent-response.jsonl")
        let exportLine = jsonLine([
            "event": "step_update",
            "step_update": [
                "conversation_id": "conversation-json",
                "step_index": 1,
                "step_type": "agent_response",
                "state": "DONE",
                "model": "gemini-json",
                "created_at": "2026-01-04T00:00:00Z",
                "input_tokens": 50,
                "output_tokens": 20,
                "thinking_tokens": 5,
                "cache_read_tokens": 10,
                "duration_seconds": 2.0
            ]
        ])
        try writeLines([exportLine], to: export)

        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .antigravity, url: root)])
        var summaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)
        let dbSummary = try XCTUnwrap(summaries.first { $0.model == "gemini-db" })
        XCTAssertEqual(dbSummary.inputTokens, 100)
        XCTAssertEqual(dbSummary.outputTokens, 30)
        XCTAssertEqual(dbSummary.cachedInputTokens, 25)
        XCTAssertEqual(dbSummary.reasoningTokens, 10)
        XCTAssertEqual(try XCTUnwrap(dbSummary.outputTokensPerSecond), 40.0 / 3.5, accuracy: 0.0001)
        XCTAssertTrue(dbSummary.speedBasis?.contains("generation_duration") == true)
        XCTAssertFalse(summaries.contains { $0.model == "gemini-json" })

        try await store.refresh(locations: [
            UsageLocation(source: .antigravity, url: root),
            UsageLocation(source: .antigravity, url: export)
        ])
        summaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        let jsonSummary = try XCTUnwrap(summaries.first { $0.model == "gemini-json" })
        XCTAssertEqual(jsonSummary.inputTokens, 50)
        XCTAssertEqual(jsonSummary.outputTokens, 15)
        XCTAssertEqual(jsonSummary.reasoningTokens, 5)
        XCTAssertEqual(jsonSummary.cachedInputTokens, 10)
        XCTAssertEqual(try XCTUnwrap(jsonSummary.outputTokensPerSecond), 10, accuracy: 0.0001)
        XCTAssertTrue(jsonSummary.speedBasis?.contains("agent_response_duration_end_to_end") == true)
    }

    func testAntigravityMixedDurationBasisDoesNotEmitCombinedRate() async throws {
        let tmp = try TemporaryDirectory()
        let root = tmp.url.appendingPathComponent("agy", isDirectory: true)
        let conversations = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        let database = conversations.appendingPathComponent("mixed.db")
        try createAGYDatabase(database, generations: [
            agyGenerationBlob(
                responseID: "mixed-db",
                timestamp: 1_767_225_600,
                input: 10,
                visibleOutput: 4,
                reasoning: 1,
                cacheRead: 2,
                cacheWrite: 0,
                model: "gemini-mixed",
                firstTokenSeconds: 0.5,
                streamingSeconds: 0.5
            )
        ])
        let export = root.appendingPathComponent("mixed.jsonl")
        try writeLines([
            jsonLine([
                "event": "step_update",
                "step_update": [
                    "conversation_id": "mixed-json",
                    "step_index": 1,
                    "step_type": "agent_response",
                    "state": "DONE",
                    "model": "gemini-mixed",
                    "created_at": "2026-01-06T00:00:00Z",
                    "input_tokens": 10,
                    "output_tokens": 5,
                    "thinking_tokens": 1,
                    "cache_read_tokens": 2,
                    "duration_seconds": 2
                ]
            ])
        ], to: export)
        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [
            UsageLocation(source: .antigravity, url: root),
            UsageLocation(source: .antigravity, url: export)
        ])
        let summaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        let summary = try XCTUnwrap(summaries.first { $0.model == "gemini-mixed" })
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.speedSamples, 2)
        XCTAssertNil(summary.outputTokensPerSecond)
        XCTAssertTrue(summary.speedBasis?.contains("no combined rate") == true)
    }

    func testAntigravityGenerationCursorStartsAtMinusOne() async throws {
        let tmp = try TemporaryDirectory()
        let database = tmp.url.appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("conversation.db")
        try FileManager.default.createDirectory(
            at: database.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try createAGYDatabase(database, generations: [
            agyGenerationBlob(
                responseID: "idx-zero",
                timestamp: 1_767_225_600,
                input: 10,
                visibleOutput: 4,
                reasoning: 1,
                cacheRead: 2,
                cacheWrite: 0,
                model: "gemini-cursor",
                firstTokenSeconds: 0.5,
                streamingSeconds: 0.5
            )
        ])
        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .antigravity, url: database)])
        let cursorSummaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertEqual(cursorSummaries.reduce(0) { $0 + $1.requests }, 1)
    }

    func testCodexDirectoryThenFileRootKeepsHistory() async throws {
        let tmp = try TemporaryDirectory()
        let sessions = tmp.url.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let file = sessions.appendingPathComponent("rollout.jsonl")
        try writeLines([
            codexLine("session_meta", timestamp: "2026-02-01T00:00:00.000Z", payload: [
                "id": "thread-dir-file", "session_id": "thread-dir-file", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-02-01T00:00:01.000Z", payload: [
                "model": "gpt-dir-file"
            ]),
            codexLine("event_msg", timestamp: "2026-02-01T00:00:02.000Z", payload: [
                "type": "token_count", "response_id": "df-1",
                "info": [
                    "last_token_usage": usage(input: 100, cached: 0, write: 0, output: 10, reasoning: 0),
                    "total_token_usage": usage(input: 100, cached: 0, write: 0, output: 10, reasoning: 0)
                ]
            ]),
            codexLine("event_msg", timestamp: "2026-02-01T00:00:03.000Z", payload: [
                "type": "token_count", "response_id": "df-2",
                "info": [
                    "last_token_usage": usage(input: 50, cached: 0, write: 0, output: 5, reasoning: 0),
                    "total_token_usage": usage(input: 150, cached: 0, write: 0, output: 15, reasoning: 0)
                ]
            ])
        ], to: file)
        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))

        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        let directorySummaries = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        XCTAssertEqual(directorySummaries.reduce(0) { $0 + $1.requests }, 2)

        // The file checkpoint is shared by the directory child and the explicit
        // file location, so the narrowed root reuses the already imported rows.
        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        let fileRootSummaries = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        XCTAssertEqual(fileRootSummaries.reduce(0) { $0 + $1.requests }, 2)
        XCTAssertEqual(fileRootSummaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 150)

        // Both roots selected: the same child must not be counted twice.
        try await store.refresh(locations: [
            UsageLocation(source: .codex, url: sessions),
            UsageLocation(source: .codex, url: file)
        ])
        let bothRoots = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        XCTAssertEqual(bothRoots.reduce(0) { $0 + $1.requests }, 2)

        // Directory -> file -> directory: the shared child key keeps the
        // already-imported rows attached when the root narrows and widens again.
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        let backToDirectory = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        XCTAssertEqual(backToDirectory.reduce(0) { $0 + $1.requests }, 2)

        // Removing the file deactivates the child even though its rows remain
        // cached; an active root alone must not keep orphaned records visible.
        let survivor = sessions.appendingPathComponent("survivor.jsonl")
        try writeLines([
            codexLine("session_meta", timestamp: "2026-01-02T00:00:00.000Z", payload: [
                "id": "thread-survivor", "session_id": "thread-survivor", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-01-02T00:00:01.000Z", payload: ["model": "model-survivor"]),
            codexLine("event_msg", timestamp: "2026-01-02T00:00:02.000Z", payload: [
                "type": "token_count", "response_id": "survivor-1",
                "info": ["last_token_usage": usage(input: 30, cached: 0, write: 0, output: 3, reasoning: 0)]
            ])
        ], to: survivor)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        let withSurvivor = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        XCTAssertEqual(withSurvivor.reduce(0) { $0 + $1.requests }, 3)

        try FileManager.default.removeItem(at: file)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        let afterRemoval = try await store.summaries(since: date("2026-01-01T00:00:00Z"))
        XCTAssertEqual(afterRemoval.reduce(0) { $0 + $1.requests }, 1)
        XCTAssertEqual(afterRemoval.first?.model, "model-survivor")
    }

    func testOpenCodeDirectoryThenFileRootKeepsHistory() async throws {
        let tmp = try TemporaryDirectory()
        let directory = tmp.url.appendingPathComponent("opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("opencode.db")
        let writer = try openSQLite(database)
        try exec(writer, """
            CREATE TABLE message(
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL,
                data TEXT NOT NULL
            )
            """)
        let created = Int64(1_767_225_600_000)
        for index in 0..<3 {
            let json = openCodeJSON(
                input: Int64(10 + index),
                output: 5,
                reasoning: 0,
                read: 0,
                write: 0,
                completed: created + Int64(index + 1) * 5_000,
                streamed: created + Int64(index + 1) * 5_000,
                sentinel: "dir-file-\(index)",
                created: created + Int64(index) * 5_000
            )
            try exec(writer, """
                INSERT INTO message VALUES(
                    'msg_\(index)','ses-dir-file',\(created),\(created + Int64(index + 1) * 5_000),'\(json)'
                )
                """)
        }
        sqlite3_close(writer)

        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: directory)])
        let directorySummaries = try await store.summaries(since: date("2023-11-01T00:00:00Z"))
        XCTAssertEqual(directorySummaries.reduce(0) { $0 + $1.requests }, 3)

        try await store.refresh(locations: [UsageLocation(source: .openCode, url: database)])
        let fileSummaries = try await store.summaries(since: date("2023-11-01T00:00:00Z"))
        XCTAssertEqual(fileSummaries.reduce(0) { $0 + $1.requests }, 3)

        try await store.refresh(locations: [
            UsageLocation(source: .openCode, url: directory),
            UsageLocation(source: .openCode, url: database)
        ])
        let bothSummaries = try await store.summaries(since: date("2023-11-01T00:00:00Z"))
        XCTAssertEqual(bothSummaries.reduce(0) { $0 + $1.requests }, 3)

        try await store.refresh(locations: [UsageLocation(source: .openCode, url: directory)])
        let backToDirectory = try await store.summaries(since: date("2023-11-01T00:00:00Z"))
        XCTAssertEqual(backToDirectory.reduce(0) { $0 + $1.requests }, 3)
    }

    func testCodexSameNameReplacementResetsOnlyThatChild() async throws {
        let tmp = try TemporaryDirectory()
        let sessions = tmp.url.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let fileA = sessions.appendingPathComponent("a.jsonl")
        let fileB = sessions.appendingPathComponent("b.jsonl")
        let cache = tmp.url.appendingPathComponent("cache")

        let firstA = [
            codexLine("session_meta", timestamp: "2026-02-02T00:00:00.000Z", payload: [
                "id": "thread-a", "session_id": "thread-a", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-02-02T00:00:01.000Z", payload: ["model": "model-a"]),
            codexLine("event_msg", timestamp: "2026-02-02T00:00:02.000Z", payload: [
                "type": "token_count", "response_id": "a-1",
                "info": [
                    "last_token_usage": usage(input: 100, cached: 0, write: 0, output: 10, reasoning: 0),
                    "total_token_usage": usage(input: 100, cached: 0, write: 0, output: 10, reasoning: 0)
                ]
            ]),
            codexLine("event_msg", timestamp: "2026-02-02T00:00:03.000Z", payload: [
                "type": "token_count", "response_id": "a-2",
                "info": [
                    "last_token_usage": usage(input: 50, cached: 0, write: 0, output: 5, reasoning: 0),
                    "total_token_usage": usage(input: 150, cached: 0, write: 0, output: 15, reasoning: 0)
                ]
            ])
        ]
        try writeLines(firstA, to: fileA)
        try writeLines([
            codexLine("session_meta", timestamp: "2026-02-02T01:00:00.000Z", payload: [
                "id": "thread-b", "session_id": "thread-b", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-02-02T01:00:01.000Z", payload: ["model": "model-b"]),
            codexLine("event_msg", timestamp: "2026-02-02T01:00:02.000Z", payload: [
                "type": "token_count", "response_id": "b-1",
                "info": [
                    "last_token_usage": usage(input: 200, cached: 0, write: 0, output: 20, reasoning: 0),
                    "total_token_usage": usage(input: 200, cached: 0, write: 0, output: 20, reasoning: 0)
                ]
            ])
        ], to: fileB)

        let store = UsageStore(cacheDirectory: cache)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        let initialSummaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(initialSummaries.reduce(0) { $0 + $1.requests }, 3)

        // Same name, new inode, two replacement responses. Only A's child rows
        // may change; B's row must survive untouched.
        let replacementA = [
            codexLine("session_meta", timestamp: "2026-02-02T02:00:00.000Z", payload: [
                "id": "thread-a2", "session_id": "thread-a2", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-02-02T02:00:01.000Z", payload: ["model": "model-a"]),
            codexLine("event_msg", timestamp: "2026-02-02T02:00:02.000Z", payload: [
                "type": "token_count", "response_id": "a-3",
                "info": ["last_token_usage": usage(input: 7, cached: 0, write: 0, output: 3, reasoning: 0)]
            ]),
            codexLine("event_msg", timestamp: "2026-02-02T02:00:03.000Z", payload: [
                "type": "token_count", "response_id": "a-4",
                "info": ["last_token_usage": usage(input: 9, cached: 0, write: 0, output: 4, reasoning: 0)]
            ])
        ]
        try replaceWithNewInode(replacementA.joined(separator: "\n") + "\n", at: fileA)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        var summaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 3)
        let replacementSummaryA = try XCTUnwrap(summaries.first { $0.model == "model-a" })
        XCTAssertEqual(replacementSummaryA.requests, 2)
        XCTAssertEqual(replacementSummaryA.inputTokens, 16)
        let summaryB = try XCTUnwrap(summaries.first { $0.model == "model-b" })
        XCTAssertEqual(summaryB.requests, 1)
        XCTAssertEqual(summaryB.inputTokens, 200)
        XCTAssertEqual(summaryB.outputTokens, 20)

        // In-place truncation to one response: the replacement is not added on
        // top of the previous incarnation.
        try writeLines([
            codexLine("session_meta", timestamp: "2026-02-02T03:00:00.000Z", payload: [
                "id": "thread-a3", "session_id": "thread-a3", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-02-02T03:00:01.000Z", payload: ["model": "model-a"]),
            codexLine("event_msg", timestamp: "2026-02-02T03:00:02.000Z", payload: [
                "type": "token_count", "response_id": "a-5",
                "info": ["last_token_usage": usage(input: 11, cached: 0, write: 0, output: 1, reasoning: 0)]
            ])
        ], to: fileA)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: sessions)])
        summaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 2)
        let truncatedSummaryA = try XCTUnwrap(summaries.first { $0.model == "model-a" })
        XCTAssertEqual(truncatedSummaryA.requests, 1)
        XCTAssertEqual(truncatedSummaryA.inputTokens, 11)
        XCTAssertEqual(
            try XCTUnwrap(summaries.first { $0.model == "model-b" }).requests,
            1
        )
    }

    func testCodexTotalOnlyReplacementIsIdempotent() async throws {
        let tmp = try TemporaryDirectory()
        let file = tmp.url.appendingPathComponent("total-only.jsonl")
        let cache = tmp.url.appendingPathComponent("cache")
        let body = [
            codexLine("session_meta", timestamp: "2026-02-03T00:00:00.000Z", payload: [
                "id": "thread-total", "session_id": "thread-total", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-02-03T00:00:01.000Z", payload: ["model": "model-total"]),
            codexLine("event_msg", timestamp: "2026-02-03T00:00:02.000Z", payload: [
                "type": "token_count", "info": [
                    "total_token_usage": usage(input: 100, cached: 0, write: 0, output: 10, reasoning: 0)
                ]
            ]),
            codexLine("event_msg", timestamp: "2026-02-03T00:00:03.000Z", payload: [
                "type": "token_count", "info": [
                    "total_token_usage": usage(input: 150, cached: 0, write: 0, output: 15, reasoning: 0)
                ]
            ])
        ]
        try writeLines(body, to: file)
        let store = UsageStore(cacheDirectory: cache)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        var summaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 2)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 150)

        // Identical bytes, new inode: 2 -> 2, never 4.
        try replaceWithNewInode(body.joined(separator: "\n") + "\n", at: file)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        summaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 2)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 150)

        // Short replacement with one total snapshot: 2 -> 1.
        try writeLines([
            codexLine("session_meta", timestamp: "2026-02-03T01:00:00.000Z", payload: [
                "id": "thread-total-short", "session_id": "thread-total-short", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-02-03T01:00:01.000Z", payload: ["model": "model-total"]),
            codexLine("event_msg", timestamp: "2026-02-03T01:00:02.000Z", payload: [
                "type": "token_count", "info": [
                    "total_token_usage": usage(input: 60, cached: 0, write: 0, output: 6, reasoning: 0)
                ]
            ])
        ], to: file)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        summaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 60)
    }

    func testCodexTotalOnlyReplacementIgnoresOldSessionHighWater() async throws {
        let tmp = try TemporaryDirectory()
        let file = tmp.url.appendingPathComponent("highwater.jsonl")
        let cache = tmp.url.appendingPathComponent("cache")
        try writeLines([
            codexLine("session_meta", timestamp: "2026-02-04T00:00:00.000Z", payload: [
                "id": "thread-hw",
                "session_id": "thread-hw",
                "model_provider": "openai",
                "history_mode": "paginated"
            ]),
            codexLine("turn_context", timestamp: "2026-02-04T00:00:01.000Z", payload: ["model": "model-hw"]),
            codexLine("event_msg", timestamp: "2026-02-04T00:00:02.000Z", payload: [
                "type": "token_count", "response_id": "hw-old",
                "info": [
                    "last_token_usage": usage(input: 100, cached: 0, write: 0, output: 10, reasoning: 0),
                    "total_token_usage": usage(input: 100, cached: 0, write: 0, output: 10, reasoning: 0)
                ]
            ])
        ], to: file)
        let store = UsageStore(cacheDirectory: cache)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        let oldSummaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(oldSummaries.reduce(0) { $0 + $1.requests }, 1)

        // A shorter replacement with a single total-only snapshot. If the old
        // session high-water (100) were consulted, the 50-token baseline would
        // be treated as a reset and dropped.
        let replacement = [
            codexLine("session_meta", timestamp: "2026-02-04T01:00:00.000Z", payload: [
                "id": "thread-hw",
                "session_id": "thread-hw",
                "model_provider": "openai",
                "history_mode": "paginated"
            ]),
            codexLine("turn_context", timestamp: "2026-02-04T01:00:01.000Z", payload: ["model": "model-hw"]),
            codexLine("event_msg", timestamp: "2026-02-04T01:00:02.000Z", payload: [
                "type": "token_count", "info": [
                    "total_token_usage": usage(input: 50, cached: 0, write: 0, output: 5, reasoning: 0)
                ]
            ])
        ]
        try replaceWithNewInode(replacement.joined(separator: "\n") + "\n", at: file)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        var summaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 50)

        try appendLines([
            codexLine("event_msg", timestamp: "2026-02-04T01:00:03.000Z", payload: [
                "type": "token_count", "info": [
                    "total_token_usage": usage(input: 80, cached: 0, write: 0, output: 8, reasoning: 0)
                ]
            ])
        ], to: file)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        summaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 2)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 80)
    }

    func testFileCursorDiscardsOversizedLineAndPreservesOffsets() throws {
        let tmp = try TemporaryDirectory()
        let file = tmp.url.appendingPathComponent("oversized.jsonl")
        let firstLine = "{\"record\":\"first\"}\n"
        let secondLine = "{\"record\":\"second\"}\n"
        let partial = "{\"record\":\"partial\""
        let giant = String(repeating: "x", count: 5 * 1024 * 1024) + "\n"
        var content = Data(firstLine.utf8)
        content.append(Data(giant.utf8))
        content.append(Data(secondLine.utf8))
        content.append(Data(partial.utf8))
        try content.write(to: file)

        var delivered: [String] = []
        let firstOffset = try FileCursor.scan(url: file, startingAt: 0) { data, _ in
            delivered.append(String(decoding: data, as: UTF8.self))
        }
        XCTAssertEqual(delivered.count, 2)
        XCTAssertEqual(delivered[0], "{\"record\":\"first\"}")
        XCTAssertEqual(delivered[1], "{\"record\":\"second\"}")
        XCTAssertFalse(delivered.contains { $0.count > FileCursor.maxLineBytes })
        XCTAssertEqual(firstOffset, Int64(content.count - partial.utf8.count))

        // A repeated scan from the checkpoint sees only the unfinished tail.
        var repeated: [String] = []
        let repeatedOffset = try FileCursor.scan(url: file, startingAt: firstOffset) { data, _ in
            repeated.append(String(decoding: data, as: UTF8.self))
        }
        XCTAssertTrue(repeated.isEmpty)
        XCTAssertEqual(repeatedOffset, firstOffset)

        // Completing the tail consumes it exactly once.
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("}\n".utf8))
        try handle.close()
        var completed: [String] = []
        let finalOffset = try FileCursor.scan(url: file, startingAt: firstOffset) { data, _ in
            completed.append(String(decoding: data, as: UTF8.self))
        }
        XCTAssertEqual(completed, ["{\"record\":\"partial\"}"])
        XCTAssertEqual(finalOffset, Int64(content.count + 2))
    }

    func testCodexOversizedLineIsScannedOnce() async throws {
        let tmp = try TemporaryDirectory()
        let file = tmp.url.appendingPathComponent("oversized-rollout.jsonl")
        let giant = String(repeating: "x", count: 4_400_000)
        try writeLines([
            codexLine("session_meta", timestamp: "2026-02-05T00:00:00.000Z", payload: [
                "id": "thread-oversized", "session_id": "thread-oversized", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-02-05T00:00:01.000Z", payload: ["model": "model-oversized"]),
            codexLine("event_msg", timestamp: "2026-02-05T00:00:02.000Z", payload: [
                "type": "agent_message", "message": giant
            ]),
            codexLine("event_msg", timestamp: "2026-02-05T00:00:03.000Z", payload: [
                "type": "token_count", "response_id": "oversized-1",
                "info": ["last_token_usage": usage(input: 100, cached: 0, write: 0, output: 10, reasoning: 0)]
            ]),
            codexLine("event_msg", timestamp: "2026-02-05T00:00:04.000Z", payload: [
                "type": "token_count", "response_id": "oversized-2",
                "info": ["last_token_usage": usage(input: 200, cached: 0, write: 0, output: 20, reasoning: 0)]
            ])
        ], to: file)
        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        for _ in 0..<3 {
            try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
            let summaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
            XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 2)
            XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 300)
        }
    }

    func testAntigravityGenerationSpeedRequiresBothDurationHalves() async throws {
        let tmp = try TemporaryDirectory()
        let database = tmp.url.appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("duration.db")
        try FileManager.default.createDirectory(
            at: database.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try createAGYDatabase(database, generations: [
            agyGenerationBlob(
                responseID: "agy-full",
                timestamp: 1_767_225_600,
                input: 100,
                visibleOutput: 200,
                reasoning: 1_800,
                cacheRead: 20,
                cacheWrite: 5,
                model: "gemini-full",
                firstTokenSeconds: 20,
                streamingSeconds: 0.4
            ),
            agyGenerationBlob(
                responseID: "agy-tail-only",
                timestamp: 1_767_225_601,
                input: 100,
                visibleOutput: 50,
                reasoning: 0,
                cacheRead: 0,
                cacheWrite: 0,
                model: "gemini-tail-only",
                streamingSeconds: 0.4
            )
        ])
        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .antigravity, url: database)])
        let summaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        let full = try XCTUnwrap(summaries.first { $0.model == "gemini-full" })
        XCTAssertEqual(full.requests, 1)
        XCTAssertEqual(full.outputTokens, 200)
        XCTAssertEqual(full.reasoningTokens, 1_800)
        XCTAssertEqual(full.speedSamples, 1)
        // 2000 generated tokens (visible + reasoning) over 20 s + 0.4 s.
        XCTAssertEqual(try XCTUnwrap(full.outputTokensPerSecond), 2_000.0 / 20.4, accuracy: 0.0001)
        XCTAssertTrue(full.speedBasis?.contains("generation_duration") == true)

        let tailOnly = try XCTUnwrap(summaries.first { $0.model == "gemini-tail-only" })
        XCTAssertEqual(tailOnly.requests, 1)
        XCTAssertEqual(tailOnly.speedSamples, 0)
        XCTAssertNil(tailOnly.outputTokensPerSecond)
    }

    func testDerivedCacheMigrationReopensCodexCleanly() async throws {
        let tmp = try TemporaryDirectory()
        let file = tmp.url.appendingPathComponent("rollout.jsonl")
        let cache = tmp.url.appendingPathComponent("cache")
        try writeLines([
            codexLine("session_meta", timestamp: "2026-02-06T00:00:00.000Z", payload: [
                "id": "thread-migrate", "session_id": "thread-migrate", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-02-06T00:00:01.000Z", payload: ["model": "model-migrate"]),
            codexLine("event_msg", timestamp: "2026-02-06T00:00:02.000Z", payload: [
                "type": "token_count", "response_id": "migrate-1",
                "info": ["last_token_usage": usage(input: 10, cached: 0, write: 0, output: 1, reasoning: 0)]
            ]),
            codexLine("event_msg", timestamp: "2026-02-06T00:00:03.000Z", payload: [
                "type": "token_count", "response_id": "migrate-2",
                "info": ["last_token_usage": usage(input: 20, cached: 0, write: 0, output: 2, reasoning: 0)]
            ])
        ], to: file)
        let store = UsageStore(cacheDirectory: cache)
        try await store.refresh(locations: [UsageLocation(source: .codex, url: file)])
        let initialSummaries = try await store.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(initialSummaries.reduce(0) { $0 + $1.requests }, 2)

        // Simulate a cache written by the previous schema. The next open must
        // drop only derived Codex state, then rebuild it from the source file.
        let databaseURL = cache.appendingPathComponent("usage-core.sqlite3")
        let writer = try openSQLite(databaseURL)
        try exec(writer, "PRAGMA user_version = 0")
        sqlite3_close(writer)

        let migrated = UsageStore(cacheDirectory: cache)
        let beforeRefresh = try await migrated.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertTrue(beforeRefresh.isEmpty)
        try await migrated.refresh(locations: [UsageLocation(source: .codex, url: file)])
        let afterRefresh = try await migrated.summaries(since: date("2026-02-01T00:00:00Z"))
        XCTAssertEqual(afterRefresh.reduce(0) { $0 + $1.requests }, 2)
        XCTAssertEqual(afterRefresh.reduce(Int64(0)) { $0 + $1.inputTokens }, 30)
    }

    func testNumericOverflowAndMixedSpeedBasisFailClosed() async throws {
        XCTAssertNil(JSONValue.int64(1e300))
        XCTAssertNil(JSONValue.int64(-1e300))
        XCTAssertEqual(JSONValue.int64(9_007_199_254_740_991 as NSNumber), 9_007_199_254_740_991)

        let tmp = try TemporaryDirectory()
        let codexFile = tmp.url.appendingPathComponent("overflow.jsonl")
        try writeLines([
            codexLine("session_meta", timestamp: "2026-01-05T00:00:00.000Z", payload: [
                "id": "overflow", "session_id": "overflow", "model_provider": "openai"
            ]),
            codexLine("turn_context", timestamp: "2026-01-05T00:00:01.000Z", payload: ["model": "gpt-overflow"]),
            codexLine("event_msg", timestamp: "2026-01-05T00:00:02.000Z", payload: [
                "type": "token_count",
                "info": [
                    "last_token_usage": [
                        "input_tokens": 1e300,
                        "output_tokens": 1
                    ]
                ]
            ])
        ], to: codexFile)
        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .codex, url: codexFile)])
        let overflowSummaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertTrue(overflowSummaries.isEmpty)

        let database = tmp.url.appendingPathComponent("overflow.db")
        let handle = try openSQLite(database)
        try exec(handle, """
            CREATE TABLE message(
                id TEXT PRIMARY KEY,
                session_id TEXT,
                time_created INTEGER,
                time_updated INTEGER,
                data TEXT
            )
            """)
        let json = openCodeJSON(
            input: 10,
            output: 1,
            reasoning: 0,
            read: Int64.max,
            write: 1,
            completed: 1_700_000_002_000,
            streamed: 1_700_000_001_000,
            sentinel: "overflow"
        )
        try exec(handle, """
            INSERT INTO message VALUES(
                'msg_overflow','ses_overflow',1700000000000,1700000001000,'\(json)'
            )
            """)
        sqlite3_close(handle)
        try await store.refresh(locations: [UsageLocation(source: .openCode, url: database)])
        let openCodeOverflowSummaries = try await store.summaries(since: date("2025-01-01T00:00:00Z"))
        XCTAssertFalse(openCodeOverflowSummaries.contains { $0.source == .openCode })
    }
}

// MARK: - Helpers

private final class TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

private func date(_ string: String) -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: string)!
}

private func usage(
    input: Int64,
    cached: Int64,
    write: Int64,
    output: Int64,
    reasoning: Int64
) -> [String: Any] {
    [
        "input_tokens": input,
        "cached_input_tokens": cached,
        "cache_write_input_tokens": write,
        "output_tokens": output,
        "reasoning_output_tokens": reasoning,
        "total_tokens": input + output
    ]
}

private func codexLine(
    _ type: String,
    timestamp: String,
    payload: [String: Any]
) -> String {
    jsonLine(["timestamp": timestamp, "type": type, "payload": payload])
}

private func jsonLine(_ object: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

private func writeLines(_ lines: [String], to url: URL) throws {
    let text = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    try Data(text.utf8).write(to: url)
}

private func appendLines(_ lines: [String], to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    for line in lines {
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }
    try handle.close()
}

/// Same path, same bytes, new inode: the copy/restore/atomic-save pattern.
private func replaceWithNewInode(_ text: String, at url: URL) throws {
    let sibling = url.deletingLastPathComponent()
        .appendingPathComponent("replacement-\(UUID().uuidString).tmp")
    try Data(text.utf8).write(to: sibling)
    _ = try FileManager.default.replaceItemAt(url, withItemAt: sibling)
}

private func openCodeJSON(
    input: Int64,
    output: Int64,
    reasoning: Int64,
    read: Int64?,
    write: Int64?,
    completed: Int64,
    streamed: Int64,
    sentinel: String,
    created: Int64 = 1_700_000_000_000
) -> String {
    var cache: [String: Any] = [:]
    if let read { cache["read"] = read }
    if let write { cache["write"] = write }
    let object: [String: Any] = [
        "role": "assistant",
        "modelID": "model-opencode",
        "providerID": "provider-opencode",
        "tokens": [
            "input": input,
            "output": output,
            "reasoning": reasoning,
            "cache": cache
        ],
        "time": [
            "created": created,
            "streamed": streamed,
            "completed": completed
        ],
        "content": [["type": "text", "text": sentinel]]
    ]
    return jsonLine(object)
}

private func openCodeV2JSON(completed: Int64, streamed: Int64) -> String {
    var time: [String: Any] = ["created": 1_700_000_000_000 as Int64]
    if completed > 0 { time["completed"] = completed }
    if streamed > 0 { time["streamed"] = streamed }
    return jsonLine([
        "model": ["id": "model-v2", "providerID": "provider-v2"],
        "tokens": [
            "input": 40,
            "output": 8,
            "reasoning": 2,
            "cache": ["read": 4, "write": 1]
        ],
        "time": time,
        "content": []
    ])
}

private func createCCSwitchDB(_ url: URL) throws {
    let handle = try openSQLite(url)
    defer { sqlite3_close(handle) }
    try exec(handle, """
        CREATE TABLE proxy_request_logs(
            request_id TEXT PRIMARY KEY,
            provider_id TEXT NOT NULL,
            app_type TEXT NOT NULL,
            model TEXT NOT NULL,
            request_model TEXT,
            input_tokens INTEGER NOT NULL,
            output_tokens INTEGER NOT NULL,
            cache_read_tokens INTEGER NOT NULL,
            cache_creation_tokens INTEGER NOT NULL,
            input_token_semantics INTEGER NOT NULL,
            latency_ms INTEGER NOT NULL,
            duration_ms INTEGER,
            first_token_ms INTEGER,
            created_at INTEGER NOT NULL
        );
        INSERT INTO proxy_request_logs VALUES(
            'req-codex','provider-1','codex','actual-codex','request-model',
            1000,100,300,200,1,9999,5000,1,1767225600
        );
        INSERT INTO proxy_request_logs VALUES(
            'req-open','provider-1','opencode','actual-open','request-model',
            200,20,50,10,2,4000,NULL,1,1767225601
        );
        """)
}

private let TEST_SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func openSQLite(_ url: URL) throws -> OpaquePointer {
    var handle: OpaquePointer?
    let code = sqlite3_open_v2(
        url.path,
        &handle,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
        nil
    )
    guard code == SQLITE_OK, let handle else {
        throw NSError(domain: "UsageCoreTests.SQLite", code: Int(code))
    }
    return handle
}

private func exec(_ handle: OpaquePointer, _ sql: String) throws {
    var message: UnsafeMutablePointer<CChar>?
    let code = sqlite3_exec(handle, sql, nil, nil, &message)
    guard code == SQLITE_OK else {
        let text = message.map { String(cString: $0) } ?? "sqlite error"
        sqlite3_free(message)
        throw NSError(domain: "UsageCoreTests.SQLite", code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: text
        ])
    }
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Synthetic Antigravity protobuf fixture

private func createAGYDatabase(_ url: URL, generations: [Data]) throws {
    let handle = try openSQLite(url)
    defer { sqlite3_close(handle) }
    try exec(handle, "CREATE TABLE gen_metadata(idx INTEGER PRIMARY KEY, data BLOB NOT NULL)")
    let statement = try prepare(handle, "INSERT INTO gen_metadata(idx, data) VALUES(?1, ?2)")
    defer { sqlite3_finalize(statement) }
    for (index, blob) in generations.enumerated() {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        sqlite3_bind_int64(statement, 1, Int64(index))
        blob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(
                statement,
                2,
                raw.baseAddress,
                Int32(raw.count),
                TEST_SQLITE_TRANSIENT
            )
        }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }
}

private func prepare(_ handle: OpaquePointer, _ sql: String) throws -> OpaquePointer {
    var statement: OpaquePointer?
    let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
    guard code == SQLITE_OK, let statement else {
        throw NSError(domain: "UsageCoreTests.SQLite", code: Int(code))
    }
    return statement
}

private func agyGenerationBlob(
    responseID: String,
    timestamp: Int64,
    input: Int64,
    visibleOutput: Int64,
    reasoning: Int64,
    cacheRead: Int64,
    cacheWrite: Int64,
    model: String,
    firstTokenSeconds: Double? = nil,
    streamingSeconds: Double? = nil
) -> Data {
    var usage = Data()
    usage += protoVarint(field: 2, value: UInt64(input))
    usage += protoVarint(field: 3, value: UInt64(visibleOutput + reasoning))
    if cacheWrite > 0 { usage += protoVarint(field: 4, value: UInt64(cacheWrite)) }
    if cacheRead > 0 { usage += protoVarint(field: 5, value: UInt64(cacheRead)) }
    if reasoning > 0 { usage += protoVarint(field: 9, value: UInt64(reasoning)) }
    usage += protoVarint(field: 10, value: UInt64(visibleOutput))
    usage += protoBytes(field: 11, data: Data(responseID.utf8))

    let timestampBody = protoVarint(field: 1, value: UInt64(timestamp))
    let generationInfo = protoBytes(field: 4, data: timestampBody)

    var chat = Data()
    chat += protoBytes(field: 4, data: usage)
    chat += protoBytes(field: 9, data: generationInfo)
    if let firstTokenSeconds {
        chat += protoBytes(field: 11, data: protoSeconds(firstTokenSeconds))
    }
    if let streamingSeconds {
        chat += protoBytes(field: 12, data: protoSeconds(streamingSeconds))
    }
    chat += protoBytes(field: 19, data: Data(model.utf8))
    return protoBytes(field: 1, data: chat)
}

private func protoSeconds(_ value: Double) -> Data {
    let seconds = Int64(value.rounded(.down))
    let nanos = Int64(((value - Double(seconds)) * 1_000_000_000).rounded())
    return protoVarint(field: 1, value: UInt64(seconds))
        + protoVarint(field: 2, value: UInt64(nanos))
}

private func protoVarint(field: Int, value: UInt64) -> Data {
    var data = encodeVarint(UInt64(field << 3))
    data.append(encodeVarint(value))
    return data
}

private func protoBytes(field: Int, data: Data) -> Data {
    var result = encodeVarint(UInt64((field << 3) | 2))
    result.append(encodeVarint(UInt64(data.count)))
    result.append(data)
    return result
}

private func encodeVarint(_ value: UInt64) -> Data {
    var value = value
    var bytes: [UInt8] = []
    repeat {
        var byte = UInt8(value & 0x7f)
        value >>= 7
        if value != 0 { byte |= 0x80 }
        bytes.append(byte)
    } while value != 0
    return Data(bytes)
}
