import Foundation
import XCTest
import SQLite3
@testable import UsageCore

final class AGYGenerationTableTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "AGYGenerationTableTests-\(UUID().uuidString)",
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

    // MARK: - Successful reads

    func testReadsValidGenerationAndHonorsCursor() throws {
        let database = try makeDatabase()
        defer { database.close() }

        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                display: "Gemini 3.6 Flash (High)",
                usage: UsageFixture(
                    input: 100,
                    totalOutput: 40,
                    cacheWrite: 7,
                    cacheRead: 20,
                    reasoning: 15,
                    visible: 25,
                    responseID: "resp-1"
                ),
                seconds: 1_700_000_000,
                nanos: 123_456_789,
                firstTokenSeconds: 2,
                streamingSeconds: 0,
                streamingNanos: 500_000_000
            ),
            at: 7
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1_700_000_001
            ),
            at: 9
        )

        let before = try Data(contentsOf: database.url)
        let rows = try AGYGenerationTable.read(database.url, after: 6)
        XCTAssertEqual(try Data(contentsOf: database.url), before)
        XCTAssertEqual(rows.map(\.index), [7, 9])

        let first = rows[0]
        XCTAssertEqual(first.responseID, "resp-1")
        XCTAssertEqual(first.model, "gemini-3.6-flash")
        XCTAssertEqual(first.inputTokens, 100)
        XCTAssertEqual(first.outputTokens, 40)
        XCTAssertEqual(first.cachedInputTokens, 27)
        XCTAssertEqual(first.reasoningTokens, 15)
        XCTAssertEqual(
            first.timestamp.timeIntervalSince1970,
            1_700_000_000.123456789,
            accuracy: 0.000_001
        )
        XCTAssertEqual(try XCTUnwrap(first.durationSeconds), 2.5, accuracy: 1e-9)

        XCTAssertEqual(try AGYGenerationTable.read(database.url, after: 7).map(\.index), [9])
        XCTAssertEqual(try AGYGenerationTable.read(database.url, after: 9), [])
        XCTAssertEqual(try AGYGenerationTable.read(database.url, after: Int64.max), [])
    }

    func testGenerationDurationRequiresBothFirstTokenAndStreaming() throws {
        let database = try makeDatabase()
        defer { database.close() }

        // Full window = first-token wait (#11) + streaming tail (#12).
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 10, totalOutput: 20, visible: 20),
                seconds: 1_700_000_000,
                firstTokenSeconds: 20,
                streamingSeconds: 0,
                streamingNanos: 400_000_000
            ),
            at: 1
        )
        // Streaming alone is not a full generation window.
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 10, totalOutput: 20, visible: 20),
                seconds: 1_700_000_001,
                streamingSeconds: 0,
                streamingNanos: 400_000_000
            ),
            at: 2
        )
        // First-token alone is not a full generation window.
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 10, totalOutput: 20, visible: 20),
                seconds: 1_700_000_002,
                firstTokenSeconds: 20
            ),
            at: 3
        )
        // Both halves present but zero: no positive window.
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 10, totalOutput: 20, visible: 20),
                seconds: 1_700_000_003,
                firstTokenSeconds: 0,
                streamingSeconds: 0
            ),
            at: 4
        )
        // A wrong wire type on #11 must not hide the valid #12 half.
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 10, totalOutput: 20, visible: 20),
                seconds: 1_700_000_004,
                streamingSeconds: 1,
                extraChatFields: fieldVarint(11, 42)
            ),
            at: 5
        )
        // Nanos carry across the sum.
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 10, totalOutput: 20, visible: 20),
                seconds: 1_700_000_005,
                firstTokenSeconds: 0,
                firstTokenNanos: 400_000_000,
                streamingSeconds: 20
            ),
            at: 6
        )

        // An empty Duration message is the protobuf default 0 s and is legal.
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 10, totalOutput: 20, visible: 20),
                seconds: 1_700_000_006,
                firstTokenSeconds: 20,
                extraChatFields: fieldBytes(12, [])
            ),
            at: 7
        )

        let rows = try AGYGenerationTable.read(database.url, after: 0)
        XCTAssertEqual(rows.map(\.index), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual(try XCTUnwrap(rows[0].durationSeconds), 20.4, accuracy: 1e-9)
        XCTAssertNil(rows[1].durationSeconds)
        XCTAssertNil(rows[2].durationSeconds)
        XCTAssertNil(rows[3].durationSeconds)
        XCTAssertNil(rows[4].durationSeconds)
        XCTAssertEqual(try XCTUnwrap(rows[5].durationSeconds), 20.4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(rows[6].durationSeconds), 20, accuracy: 1e-9)
        // The generated output numerator keeps reasoning in every case.
        XCTAssertEqual(rows.map(\.outputTokens), Array(repeating: 20, count: 7))
    }

    func testCursorIsStrictlyExclusiveAndReadsIndexZero() throws {
        let database = try makeDatabase()
        defer { database.close() }

        try database.insert(validBlob(input: 1), at: 0)

        XCTAssertEqual(
            try AGYGenerationTable.read(
                database.url,
                after: AGYGenerationTable.initialCursor
            ).map(\.index),
            [0]
        )
        XCTAssertEqual(
            try AGYGenerationTable.read(database.url, after: 0),
            []
        )
    }

    func testReadsWithoutRowIDAndExtraColumns() throws {
        let database = try makeDatabase(
            schema: """
                CREATE TABLE gen_metadata (
                    idx INTEGER PRIMARY KEY,
                    data BLOB NOT NULL,
                    extra TEXT
                ) WITHOUT ROWID
                """
        )
        defer { database.close() }

        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 10, totalOutput: 4, visible: 4),
                seconds: 1_700_000_000
            ),
            at: 3
        )

        let rows = try AGYGenerationTable.read(database.url, after: 0)
        XCTAssertEqual(rows.map(\.index), [3])
        XCTAssertEqual(rows[0].inputTokens, 10)
    }

    func testReadsCommittedRowsWhileWriterKeepsWALOpen() throws {
        let database = try makeDatabase()
        defer { database.close() }
        try database.execute("PRAGMA journal_mode = WAL")

        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1_700_000_000
            ),
            at: 1
        )
        XCTAssertEqual(
            try AGYGenerationTable.read(database.url, after: 0).map(\.index),
            [1]
        )

        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 2, totalOutput: 2, visible: 2),
                seconds: 1_700_000_001
            ),
            at: 2
        )
        XCTAssertEqual(
            try AGYGenerationTable.read(database.url, after: 1).map(\.index),
            [2]
        )
    }

    func testOptionalCountersAndModelFallback() throws {
        let database = try makeDatabase()
        defer { database.close() }

        // No visible output: #3 - #9 is the visible component.
        try database.insert(
            generationBlob(
                display: "Gemini 3.6 Flash (High)",
                usage: UsageFixture(
                    input: 5,
                    totalOutput: 9,
                    reasoning: 4
                ),
                seconds: 1_700_000_000
            ),
            at: 1
        )
        // Routing model name falls back to the display label.
        try database.insert(
            generationBlob(
                model: "gemini-default",
                display: "Gemini 3.5 Flash (Low)",
                usage: UsageFixture(
                    input: 5,
                    cacheRead: 20,
                    visible: 3
                ),
                seconds: 1_700_000_001
            ),
            at: 2
        )
        // No model evidence at all.
        try database.insert(
            generationBlob(
                usage: UsageFixture(input: 5, visible: 3),
                seconds: 1_700_000_002
            ),
            at: 3
        )
        // Cache write alone is still a known cached-input count.
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(
                    input: 5,
                    cacheWrite: 7,
                    cacheRead: 0,
                    visible: 3
                ),
                seconds: 1_700_000_003
            ),
            at: 4
        )

        let rows = try AGYGenerationTable.read(database.url, after: 0)
        XCTAssertEqual(rows.map(\.index), [1, 2, 3, 4])

        XCTAssertEqual(rows[0].model, "Gemini 3.6 Flash (High)")
        XCTAssertEqual(rows[0].outputTokens, 9)
        XCTAssertEqual(rows[0].reasoningTokens, 4)
        XCTAssertNil(rows[0].cachedInputTokens)
        XCTAssertNil(rows[0].responseID)
        XCTAssertNil(rows[0].durationSeconds)

        XCTAssertEqual(rows[1].model, "Gemini 3.5 Flash (Low)")
        XCTAssertEqual(rows[1].outputTokens, 3)
        XCTAssertEqual(rows[1].cachedInputTokens, 20)

        XCTAssertEqual(rows[2].model, "unknown")
        XCTAssertEqual(rows[2].outputTokens, 3)

        XCTAssertEqual(rows[3].cachedInputTokens, 7)
    }

    func testOutputTotalValidationAndDerivedOutput() throws {
        let database = try makeDatabase()
        defer { database.close() }

        let cases: [(Int64, UsageFixture)] = [
            (1, UsageFixture(input: 1, totalOutput: 40, reasoning: 15, visible: 25)),
            (2, UsageFixture(input: 1, totalOutput: 40, visible: 25)),
            (3, UsageFixture(input: 1, totalOutput: 40, reasoning: 15)),
            (4, UsageFixture(input: 1, totalOutput: 40)),
            (5, UsageFixture(input: 1, totalOutput: 40, reasoning: 15, visible: 26)),
            (6, UsageFixture(input: 1, totalOutput: 10, visible: 11))
        ]
        for (index, usage) in cases {
            try database.insert(
                generationBlob(
                    model: "gemini-3.6-flash",
                    usage: usage,
                    seconds: 1_700_000_000 + UInt64(index)
                ),
                at: index
            )
        }

        let rows = try AGYGenerationTable.read(database.url, after: 0)
        XCTAssertEqual(rows.map(\.index), [1, 2, 3, 4])
        XCTAssertEqual(rows.map(\.outputTokens), [40, 40, 40, 40])
        // The importer derives visible output as total - reasoning.
        XCTAssertEqual(rows[0].outputTokens - (rows[0].reasoningTokens ?? 0), 25)
        XCTAssertEqual(rows[2].reasoningTokens, 15)
        XCTAssertEqual(rows[1].reasoningTokens, 15)
        XCTAssertNil(rows[3].reasoningTokens)
    }

    // MARK: - Missing and malformed data

    func testSkipsMalformedOversizedAndUnknownRows() throws {
        let database = try makeDatabase()
        defer { database.close() }

        try database.insert(validBlob(input: 1), at: 1)
        try database.insert([0xFF, 0xFF, 0xFF, 0xFF], at: 2)
        try database.insertZeroBlob(
            length: AGYGenerationTable.maximumPayloadBytes + 1,
            at: 3
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 0
            ),
            at: 4
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1_700_000_000,
                nanos: 1_000_000_000
            ),
            at: 5
        )
        try database.insert(
            generationBlob(
                usage: UsageFixture(responseID: "zero"),
                seconds: 1_700_000_000
            ),
            at: 6
        )
        try database.insert(
            generationBlob(
                usage: UsageFixture(input: 5, totalOutput: 2, visible: 2),
                seconds: 1_700_000_000
            ),
            at: 7
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 2, reasoning: 2, visible: 2),
                seconds: 1_700_000_000
            ),
            at: 8
        )
        try database.insert(validBlob(input: 2), at: 9)

        let rows = try AGYGenerationTable.read(database.url, after: 0)
        XCTAssertEqual(rows.map(\.index), [1, 7, 9])
        XCTAssertEqual(rows[1].model, "unknown")
        XCTAssertEqual(rows[1].outputTokens, 2)
        XCTAssertEqual(rows[2].inputTokens, 2)
    }

    func testSkipsWrongWireAndTruncatedMessages() throws {
        let database = try makeDatabase()
        defer { database.close() }

        try database.insert(validBlob(input: 1), at: 1)

        var unsupportedWire = validBlob(input: 1)
        unsupportedWire.append(UInt8((9 << 3) | 3)) // deprecated group wire type
        try database.insert(unsupportedWire, at: 2)

        try database.insert([0x0A, 0x05, 0x01], at: 3)
        try database.insert([0x08, 0x80], at: 4)

        try database.insert(validBlob(input: 2), at: 5)

        // A wrong-wire model field must not be interpreted as a model; the
        // display fallback remains available.
        try database.insert(
            generationBlob(
                display: "Gemini 3.6 Flash (High)",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1_700_000_000,
                extraChatFields: fieldVarint(19, 42)
            ),
            at: 6
        )

        let rows = try AGYGenerationTable.read(database.url, after: 0)
        XCTAssertEqual(rows.map(\.index), [1, 5, 6])
        XCTAssertEqual(rows[2].model, "Gemini 3.6 Flash (High)")
    }

    func testFieldBombIsExcluded() throws {
        let database = try makeDatabase()
        defer { database.close() }

        var blob = validBlob(input: 1)
        for value in 0..<4_097 {
            blob += fieldVarint(30, UInt64(value))
        }
        try database.insert(blob, at: 1)

        XCTAssertEqual(try AGYGenerationTable.read(database.url, after: 0), [])
    }

    func testLargeUnknownPromptSnapshotDoesNotAffectKnownFields() throws {
        let database = try makeDatabase()
        defer { database.close() }

        let snapshot = [UInt8](repeating: 0x41, count: 1_048_576)
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 11, totalOutput: 7, visible: 7),
                seconds: 1_700_000_000,
                extraChatFields: fieldBytes(30, snapshot) + fieldBytes(31, snapshot),
                extraRootFields: fieldBytes(10, snapshot)
            ),
            at: 1
        )

        let rows = try AGYGenerationTable.read(database.url, after: 0)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].inputTokens, 11)
        XCTAssertEqual(rows[0].outputTokens, 7)
        XCTAssertEqual(rows[0].model, "gemini-3.6-flash")
    }

    // MARK: - Schema and isolation

    func testSchemaRejections() throws {
        let noTable = try makeDatabase(
            named: "no-table.db",
            schema: "CREATE TABLE other (x INTEGER)"
        )
        defer { noTable.close() }
        assertTableError(noTable.url, .notAGYDatabase)

        let view = try makeDatabase(
            named: "view.db",
            schema: "CREATE VIEW gen_metadata AS SELECT 1 AS idx, x'00' AS data"
        )
        defer { view.close() }
        assertTableError(view.url, .notAGYDatabase)

        let missing = try makeDatabase(
            named: "missing.db",
            schema: "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, payload BLOB)"
        )
        defer { missing.close() }
        assertUnsupportedSchema(missing.url)

        let generated = try makeDatabase(
            named: "generated.db",
            schema: """
                CREATE TABLE gen_metadata (
                    idx INTEGER PRIMARY KEY,
                    raw BLOB,
                    data BLOB GENERATED ALWAYS AS (raw) VIRTUAL
                )
                """
        )
        defer { generated.close() }
        assertUnsupportedSchema(generated.url)

        let virtual = try makeDatabase(
            named: "virtual.db",
            schema: "CREATE VIRTUAL TABLE gen_metadata USING fts5(data)"
        )
        defer { virtual.close() }
        assertUnsupportedSchema(virtual.url)
    }

    func testDoesNotTouchStepsOrAuthTables() throws {
        let database = try makeDatabase()
        defer { database.close() }
        try database.execute(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB, step_payload BLOB)"
        )
        try database.execute("CREATE TABLE auth (token TEXT)")
        try database.execute(
            "INSERT INTO steps (idx, metadata, step_payload) VALUES (1, x'FF', x'FF')"
        )
        try database.execute("INSERT INTO auth (token) VALUES ('secret')")

        try database.insert(validBlob(input: 5), at: 1)

        let rows = try AGYGenerationTable.read(database.url, after: 0)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].inputTokens, 5)
    }

    // MARK: - Field bounds

    func testModelAndResponseIDBounds() throws {
        let database = try makeDatabase()
        defer { database.close() }

        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(
                    input: 1,
                    totalOutput: 1,
                    visible: 1,
                    responseID: String(repeating: "a", count: 1_024)
                ),
                seconds: 1_700_000_000
            ),
            at: 1
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(
                    input: 1,
                    totalOutput: 1,
                    visible: 1,
                    responseID: String(repeating: "a", count: 1_025)
                ),
                seconds: 1_700_000_000
            ),
            at: 2
        )
        try database.insert(
            generationBlob(
                model: "bad model",
                display: "Good Display",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1_700_000_000
            ),
            at: 3
        )
        try database.insert(
            generationBlob(
                model: "bad model",
                display: "Bad\tDisplay",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1_700_000_000
            ),
            at: 4
        )
        try database.insert(
            generationBlob(
                model: String(repeating: "m", count: 257),
                display: "Good Display",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1_700_000_000
            ),
            at: 5
        )
        try database.insert(
            generationBlob(
                model: String(repeating: "m", count: 257),
                display: String(repeating: "d", count: 257),
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1_700_000_000
            ),
            at: 6
        )

        let rows = try AGYGenerationTable.read(database.url, after: 0)
        XCTAssertEqual(rows.map(\.index), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(rows[0].responseID?.count, 1_024)
        XCTAssertNil(rows[1].responseID)
        XCTAssertEqual(rows[2].model, "Good Display")
        XCTAssertEqual(rows[3].model, "unknown")
        XCTAssertEqual(rows[4].model, "Good Display")
        XCTAssertEqual(rows[5].model, "unknown")
    }

    func testTimestampBounds() throws {
        let database = try makeDatabase()
        defer { database.close() }

        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1,
                nanos: 0
            ),
            at: 1
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 0
            ),
            at: 2
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1_700_000_000,
                nanos: 1_000_000_000
            ),
            at: 3
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 253_402_300_799,
                nanos: 999_999_999
            ),
            at: 4
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 253_402_300_800
            ),
            at: 5
        )
        try database.insert(
            generationBlob(
                model: "gemini-3.6-flash",
                usage: UsageFixture(input: 1, totalOutput: 1, visible: 1),
                seconds: 1_700_000_000,
                nanos: 999_999_999
            ),
            at: 6
        )

        let rows = try AGYGenerationTable.read(database.url, after: 0)
        XCTAssertEqual(rows.map(\.index), [1, 4, 6])
        XCTAssertEqual(rows[0].timestamp.timeIntervalSince1970, 1, accuracy: 0.000_001)
        XCTAssertEqual(
            rows[1].timestamp.timeIntervalSince1970,
            253_402_300_799.999_999,
            accuracy: 0.001
        )
        XCTAssertEqual(
            rows[2].timestamp.timeIntervalSince1970,
            1_700_000_000.999_999,
            accuracy: 0.000_001
        )
    }

    // MARK: - Fixtures

    private struct UsageFixture {
        var input: UInt64 = 0
        var totalOutput: UInt64?
        var cacheWrite: UInt64?
        var cacheRead: UInt64?
        var reasoning: UInt64?
        var visible: UInt64?
        var responseID: String?
    }

    private func validBlob(input: UInt64) -> [UInt8] {
        generationBlob(
            model: "gemini-3.6-flash",
            usage: UsageFixture(input: input, totalOutput: input, visible: input),
            seconds: 1_700_000_000
        )
    }

    private func generationBlob(
        model: String? = nil,
        display: String? = nil,
        usage: UsageFixture,
        seconds: UInt64,
        nanos: UInt64 = 0,
        firstTokenSeconds: UInt64? = nil,
        firstTokenNanos: UInt64 = 0,
        streamingSeconds: UInt64? = nil,
        streamingNanos: UInt64 = 0,
        extraChatFields: [UInt8] = [],
        extraRootFields: [UInt8] = []
    ) -> [UInt8] {
        var timestamp: [UInt8] = []
        timestamp += fieldVarint(1, seconds)
        if nanos != 0 {
            timestamp += fieldVarint(2, nanos)
        }

        var generationInfo: [UInt8] = []
        generationInfo += fieldBytes(4, timestamp)

        var chat: [UInt8] = []
        chat += fieldBytes(4, usageBlob(usage))
        chat += fieldBytes(9, generationInfo)
        if let firstTokenSeconds {
            var duration: [UInt8] = []
            duration += fieldVarint(1, firstTokenSeconds)
            if firstTokenNanos != 0 {
                duration += fieldVarint(2, firstTokenNanos)
            }
            chat += fieldBytes(11, duration)
        }
        if let streamingSeconds {
            var duration: [UInt8] = []
            duration += fieldVarint(1, streamingSeconds)
            if streamingNanos != 0 {
                duration += fieldVarint(2, streamingNanos)
            }
            chat += fieldBytes(12, duration)
        }
        if let model {
            chat += fieldString(19, model)
        }
        if let display {
            chat += fieldString(21, display)
        }
        chat += extraChatFields

        var root: [UInt8] = []
        root += fieldBytes(1, chat)
        root += extraRootFields
        return root
    }

    private func usageBlob(_ usage: UsageFixture) -> [UInt8] {
        var bytes: [UInt8] = []
        if usage.input != 0 {
            bytes += fieldVarint(2, usage.input)
        }
        if let totalOutput = usage.totalOutput {
            bytes += fieldVarint(3, totalOutput)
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

    private func fieldVarint(_ field: Int, _ value: UInt64) -> [UInt8] {
        var bytes = varintBytes((UInt64(field) << 3) | 0)
        bytes += varintBytes(value)
        return bytes
    }

    private func fieldBytes(_ field: Int, _ value: [UInt8]) -> [UInt8] {
        var bytes = varintBytes((UInt64(field) << 3) | 2)
        bytes += varintBytes(UInt64(value.count))
        bytes += value
        return bytes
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

    private func makeDatabase(
        named name: String = "conversation.db",
        schema: String = "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB NOT NULL)"
    ) throws -> FixtureDatabase {
        let database = try FixtureDatabase(
            url: directory.appendingPathComponent(name)
        )
        if !schema.isEmpty {
            try database.execute(schema)
        }
        return database
    }

    private func assertTableError(
        _ url: URL,
        _ expected: AGYGenerationTableError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try AGYGenerationTable.read(url, after: -1),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? AGYGenerationTableError,
                expected,
                file: file,
                line: line
            )
        }
    }

    private func assertUnsupportedSchema(
        _ url: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try AGYGenerationTable.read(url, after: -1),
            file: file,
            line: line
        ) { error in
            guard let tableError = error as? AGYGenerationTableError else {
                XCTFail("unexpected error: \(error)", file: file, line: line)
                return
            }
            guard case .unsupportedSchema = tableError else {
                XCTFail(
                    "expected unsupportedSchema, got \(tableError)",
                    file: file,
                    line: line
                )
                return
            }
        }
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

        try bind(index, at: 1, to: statement, handle: handle)
        guard data.count <= Int(Int32.max) else {
            throw FixtureError.message("fixture payload is too large")
        }
        let bindCode: Int32
        if data.isEmpty {
            bindCode = sqlite3_bind_zeroblob(statement, 2, 0)
        } else {
            bindCode = data.withUnsafeBytes { raw in
                sqlite3_bind_blob(
                    statement,
                    2,
                    raw.baseAddress,
                    Int32(data.count),
                    fixtureSQLiteTransient
                )
            }
        }
        guard bindCode == SQLITE_OK else {
            throw FixtureError.message(
                "bind payload: \(String(cString: sqlite3_errmsg(handle)))"
            )
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw FixtureError.message(
                "insert row \(index): \(String(cString: sqlite3_errmsg(handle)))"
            )
        }
    }

    func insertZeroBlob(length: Int, at index: Int64) throws {
        guard let handle else {
            throw FixtureError.message("database is closed")
        }
        guard length >= 0, length <= Int(Int32.max) else {
            throw FixtureError.message("zero blob length is out of range")
        }
        let statement = try prepare(
            handle: handle,
            sql: "INSERT INTO gen_metadata (idx, data) VALUES (?1, ?2)"
        )
        defer { sqlite3_finalize(statement) }
        try bind(index, at: 1, to: statement, handle: handle)
        guard sqlite3_bind_zeroblob(statement, 2, Int32(length)) == SQLITE_OK else {
            throw FixtureError.message(
                "bind zero blob: \(String(cString: sqlite3_errmsg(handle)))"
            )
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw FixtureError.message(
                "insert zero row \(index): \(String(cString: sqlite3_errmsg(handle)))"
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

    private func bind(
        _ value: Int64,
        at index: Int32,
        to statement: OpaquePointer,
        handle: OpaquePointer
    ) throws {
        guard sqlite3_bind_int64(statement, index, value) == SQLITE_OK else {
            throw FixtureError.message(
                "bind index: \(String(cString: sqlite3_errmsg(handle)))"
            )
        }
    }
}

private enum FixtureError: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case .message(let message):
            return message
        }
    }
}

private let fixtureSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
