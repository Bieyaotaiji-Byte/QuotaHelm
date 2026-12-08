import Foundation
import XCTest
@testable import UsageCore

final class DSHUsageImporterTests: XCTestCase {
    func testFinalMessageReplacesStreamingChunkAndRefreshIsIdempotent() async throws {
        let tmp = try DSHTestDirectory()
        let sessions = tmp.url.appendingPathComponent("sessions", isDirectory: true)
        let file = dshSessionURL(sessions, id: "session-plain")
        let t0: Int64 = 1_767_225_600_000

        try dshWriteLines([
            dshHeader("session-plain"),
            dshEvent("request/context", seq: 0, time: t0, data: [
                "provider": "deepseek", "model": "deepseek-chat"
            ]),
            dshEvent("step/start", seq: 1, time: t0 + 1_000, data: ["turn": 1, "step": 1]),
            dshEvent("assistant/chunk", seq: 2, time: t0 + 1_500, data: [
                "turn": 1, "step": 1,
                "chunk": ["type": "usage", "usage": dshUsage(input: 80, output: 20, cacheRead: 4)]
            ]),
            dshEvent("assistant/message", seq: 3, time: t0 + 2_000, data: [
                "turn": 1, "step": 1,
                "message": dshAssistantMessage(provider: "deepseek", model: "deepseek-chat"),
                "usage": dshUsage(
                    input: 100,
                    output: 40,
                    cacheRead: 10,
                    cacheWrite: 5,
                    reasoning: 10
                ),
                "stream": []
            ]),
            // A replay of the same authoritative final must not add a request.
            dshEvent("assistant/message", seq: 4, time: t0 + 2_100, data: [
                "turn": 1, "step": 1,
                "message": dshAssistantMessage(provider: "deepseek", model: "deepseek-chat"),
                "usage": dshUsage(
                    input: 100,
                    output: 40,
                    cacheRead: 10,
                    cacheWrite: 5,
                    reasoning: 10
                )
            ]),
            dshEvent("step/end", seq: 5, time: t0 + 2_500, data: ["turn": 1, "step": 1])
        ], to: file)

        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .dsh, url: sessions)])
        var summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.count, 1)
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertEqual(summary.source, .dsh)
        XCTAssertEqual(summary.provider, "deepseek")
        XCTAssertEqual(summary.model, "deepseek-chat")
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.inputTokens, 100)
        // DSH's outputTokens already includes reasoning; normalize to visible output.
        XCTAssertEqual(summary.outputTokens, 30)
        XCTAssertEqual(summary.cachedInputTokens, 15)
        XCTAssertEqual(summary.reasoningTokens, 10)
        XCTAssertEqual(summary.speedSamples, 1)
        XCTAssertEqual(try XCTUnwrap(summary.outputTokensPerSecond), 40, accuracy: 0.0001)

        try await store.refresh(locations: [UsageLocation(source: .dsh, url: sessions)])
        summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)

        // Narrowing the root to the file itself must re-attach the same rows to
        // the new root, not return an empty batch because the checkpoint matched.
        try await store.refresh(locations: [UsageLocation(source: .dsh, url: file)])
        summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 100)

        try await store.refresh(locations: [UsageLocation(source: .dsh, url: sessions)])
        summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)

        // Both roots active at once: dedup by stable id, and the append path
        // must not delete the sibling root's rows.
        try await store.refresh(locations: [
            UsageLocation(source: .dsh, url: sessions),
            UsageLocation(source: .dsh, url: file)
        ])
        summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)

        try await store.refresh(locations: [UsageLocation(source: .dsh, url: sessions)])
        summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)
    }

    func testDSHNextStreamFallbackAndSourceLabel() async throws {
        let tmp = try DSHTestDirectory()
        let sessions = tmp.url.appendingPathComponent("sessions", isDirectory: true)
        let file = dshSessionURL(sessions, id: "session-next")
        let t0: Int64 = 1_767_225_700_000

        try dshWriteLines([
            dshHeader("session-next"),
            dshEvent("request/context", seq: 0, time: t0, data: [
                "provider": "deepseek", "model": "deepseek-reasoner"
            ]),
            dshEvent("step/start", seq: 1, time: t0 + 1_000, data: ["turn": 1, "step": 1]),
            dshEvent("assistant/message", seq: 2, time: t0 + 2_000, data: [
                "turn": 1, "step": 1,
                "message": dshAssistantMessage(provider: "deepseek", model: "deepseek-reasoner"),
                "stream": [
                    ["type": "chunk", "chunk": [
                        "type": "usage",
                        "usage": dshUsage(input: 50, output: 20, reasoning: 5)
                    ]]
                ]
            ]),
            dshEvent("step/end", seq: 3, time: t0 + 2_500, data: ["turn": 1, "step": 1])
        ], to: file)

        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .dshNext, url: sessions)])
        let summaries = try await store.summaries(since: dshSince)
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertEqual(summary.source, .dshNext)
        XCTAssertEqual(summary.provider, "deepseek")
        XCTAssertEqual(summary.model, "deepseek-reasoner")
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.inputTokens, 50)
        XCTAssertEqual(summary.outputTokens, 15)
        XCTAssertEqual(summary.reasoningTokens, 5)
    }

    func testRetryAttemptsCompactionAndDuplicatePhysicalCopyDoNotDoubleCount() async throws {
        let tmp = try DSHTestDirectory()
        let sessions = tmp.url.appendingPathComponent("sessions", isDirectory: true)
        let file = dshSessionURL(sessions, id: "session-retry")
        let copy = dshSessionURL(sessions, id: "session-retry-copy")
        let t0: Int64 = 1_767_225_800_000

        let lines = [
            dshHeader("session-retry"),
            dshEvent("request/context", seq: 0, time: t0, data: [
                "provider": "deepseek", "model": "deepseek-chat"
            ]),
            dshEvent("step/start", seq: 1, time: t0 + 1_000, data: ["turn": 1, "step": 1]),
            // Attempt zero reports an early sample and then fails.
            dshEvent("assistant/chunk", seq: 2, time: t0 + 1_500, data: [
                "turn": 1, "step": 1,
                "chunk": ["type": "usage", "usage": dshUsage(input: 10, output: 5)]
            ]),
            // The started retry is a new provider call, not a duplicate final.
            dshEvent("llm/retry-started", seq: 3, time: t0 + 1_700, data: [
                "turn": 1, "step": 1, "retry": 1, "retryId": "retry-1"
            ]),
            dshEvent("assistant/message", seq: 4, time: t0 + 2_000, data: [
                "turn": 1, "step": 1,
                "message": dshAssistantMessage(provider: "deepseek", model: "deepseek-chat"),
                "usage": dshUsage(input: 20, output: 10)
            ]),
            dshEvent("step/end", seq: 5, time: t0 + 2_500, data: ["turn": 1, "step": 1]),
            // Compaction is a separate request origin and never reuses a step id.
            dshEvent("compaction/summary", seq: 6, time: t0 + 3_000, data: [
                "provider": "deepseek", "model": "deepseek-chat",
                "usage": dshUsage(input: 7, output: 3, cacheRead: 2),
                "summary": [["type": "text", "text": "PRIVATE_SUMMARY_SENTINEL"]]
            ])
        ]
        try dshWriteLines(lines, to: file)
        try dshWriteLines(lines, to: copy)

        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .dsh, url: sessions)])
        let summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.count, 1)
        let summary = try XCTUnwrap(summaries.first)
        // 10 + 20 + 7: both provider attempts and the compaction call survive.
        XCTAssertEqual(summary.requests, 3)
        XCTAssertEqual(summary.inputTokens, 37)
        XCTAssertEqual(summary.outputTokens, 18)

        // No prompt/reply body is cached, and the duplicate copy's stable ids
        // collapse at query time.
        let cacheDirectory = tmp.url.appendingPathComponent("cache")
        for suffix in ["", "-wal", "-shm"] {
            let url = cacheDirectory.appendingPathComponent("usage-core.sqlite3" + suffix)
            guard let data = try? Data(contentsOf: url) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(text.contains("PRIVATE_SUMMARY_SENTINEL"))
        }
    }

    func testSeededForkDropsInheritedPrefixAndUnprovableSeedFailsClosed() async throws {
        let tmp = try DSHTestDirectory()
        let sessions = tmp.url.appendingPathComponent("sessions", isDirectory: true)
        let good = dshSessionURL(sessions, id: "session-seeded")
        let t0: Int64 = 1_767_225_900_000

        try dshWriteLines([
            dshHeader("session-seeded", seeded: true),
            dshEvent("request/context", seq: 0, time: t0, data: [
                "provider": "deepseek", "model": "deepseek-chat"
            ]),
            dshEvent("step/start", seq: 1, time: t0 + 1_000, data: ["turn": 1, "step": 1]),
            dshEvent("assistant/message", seq: 2, time: t0 + 2_000, data: [
                "turn": 1, "step": 1,
                "message": dshAssistantMessage(provider: "deepseek", model: "deepseek-chat"),
                "usage": dshUsage(input: 999, output: 99)
            ]),
            dshEvent("step/end", seq: 3, time: t0 + 2_500, data: ["turn": 1, "step": 1]),
            dshEvent("session/end-seed", seq: 4, time: t0 + 2_600, data: ["inherited": true]),
            dshEvent("step/start", seq: 5, time: t0 + 3_000, data: ["turn": 2, "step": 1]),
            dshEvent("assistant/message", seq: 6, time: t0 + 4_000, data: [
                "turn": 2, "step": 1,
                "message": dshAssistantMessage(provider: "deepseek", model: "deepseek-chat"),
                "usage": dshUsage(input: 20, output: 5)
            ]),
            dshEvent("step/end", seq: 7, time: t0 + 4_500, data: ["turn": 2, "step": 1])
        ], to: good)

        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .dsh, url: sessions)])
        var summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries[0].requests, 1)
        XCTAssertEqual(summaries[0].inputTokens, 20)

        let bad = dshSessionURL(sessions, id: "session-seeded-bad")
        try dshWriteLines([
            dshHeader("session-seeded-bad", seeded: true),
            dshEvent("session/title", seq: 0, time: t0 + 5_000, data: ["title": "seeded"])
        ], to: bad)
        do {
            try await store.refresh(locations: [UsageLocation(source: .dsh, url: sessions)])
            XCTFail("Expected a seeded session without an inherited marker to fail closed")
        } catch {
            XCTAssertTrue(
                String(describing: error).contains("no inherited session/end-seed marker"),
                String(describing: error)
            )
        }
        summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)
    }

    func testMultiFrameZstdAndTornTailKeepCompleteRecords() async throws {
        try XCTSkipUnless(DSHZstd.isAvailable, DSHZstd.unavailableReason)
        let tmp = try DSHTestDirectory()
        let sessions = tmp.url.appendingPathComponent("sessions", isDirectory: true)
        let file = sessions
            .appendingPathComponent("proj")
            .appendingPathComponent("session-zstd")
            .appendingPathComponent("session.v4.jsonl.zstd")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let t0: Int64 = 1_767_226_000_000

        // Each line is its own frame, mirroring DSH's append batches.
        let lines = [
            dshHeader("session-zstd"),
            dshEvent("request/context", seq: 0, time: t0, data: [
                "provider": "deepseek", "model": "deepseek-chat"
            ]),
            dshEvent("step/start", seq: 1, time: t0 + 1_000, data: ["turn": 1, "step": 1]),
            dshEvent("assistant/message", seq: 2, time: t0 + 2_000, data: [
                "turn": 1, "step": 1,
                "message": dshAssistantMessage(provider: "deepseek", model: "deepseek-chat"),
                "usage": dshUsage(input: 40, output: 12, reasoning: 2)
            ]),
            dshEvent("step/end", seq: 3, time: t0 + 2_500, data: ["turn": 1, "step": 1])
        ]
        var compressed = Data()
        for line in lines {
            compressed.append(try DSHZstd.compressFrame(Data((line + "\n").utf8)))
        }
        try compressed.write(to: file)

        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        try await store.refresh(locations: [UsageLocation(source: .dsh, url: sessions)])
        var summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries[0].inputTokens, 40)
        XCTAssertEqual(summaries[0].outputTokens, 10)
        XCTAssertEqual(summaries[0].reasoningTokens, 2)

        // A live append may leave a partial final frame; complete frames must
        // still import, and the next refresh must not double-count them.
        let torn = try DSHZstd.compressFrame(
            Data((dshEvent("session/title", seq: 4, time: t0 + 3_000, data: ["title": "torn"]) + "\n").utf8)
        )
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: torn.dropLast(3))
        try handle.close()

        try await store.refresh(locations: [UsageLocation(source: .dsh, url: sessions)])
        summaries = try await store.summaries(since: dshSince)
        XCTAssertEqual(summaries.reduce(0) { $0 + $1.requests }, 1)
        XCTAssertEqual(summaries.reduce(Int64(0)) { $0 + $1.inputTokens }, 40)
    }

    func testUnsupportedVersionFailsClosedWithClearMessage() async throws {
        let tmp = try DSHTestDirectory()
        let sessions = tmp.url.appendingPathComponent("sessions", isDirectory: true)
        let file = dshSessionURL(sessions, id: "session-future")
        try dshWriteLines([dshHeader("session-future", version: 9)], to: file)

        let store = UsageStore(cacheDirectory: tmp.url.appendingPathComponent("cache"))
        do {
            try await store.refresh(locations: [UsageLocation(source: .dsh, url: sessions)])
            XCTFail("Expected an unsupported version to fail")
        } catch {
            XCTAssertTrue(
                String(describing: error).contains("unsupported DSH session format version 9"),
                String(describing: error)
            )
        }
    }

    func testSessionLogNameRecognition() {
        XCTAssertTrue(DSHUsageImporter.isSessionLogName("session.jsonl"))
        XCTAssertTrue(DSHUsageImporter.isSessionLogName("session.jsonl.zstd"))
        XCTAssertTrue(DSHUsageImporter.isSessionLogName("session.v4.jsonl.zstd"))
        XCTAssertTrue(DSHUsageImporter.isSessionLogName("session.v10.jsonl"))
        XCTAssertFalse(DSHUsageImporter.isSessionLogName("session.v4.jsonl.zstd.tmp"))
        XCTAssertFalse(DSHUsageImporter.isSessionLogName("session.v.jsonl"))
        XCTAssertFalse(DSHUsageImporter.isSessionLogName("other.v4.jsonl.zstd"))
    }
}

// MARK: - Synthetic DSH fixture helpers

private let dshSince = Date(timeIntervalSince1970: 1_700_000_000)

private final class DSHTestDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DSHUsageImporterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

private func dshSessionURL(_ sessions: URL, id: String) -> URL {
    sessions
        .appendingPathComponent("project")
        .appendingPathComponent(id)
        .appendingPathComponent("session.v4.jsonl")
}

private func dshLine(_ object: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

private func dshHeader(
    _ id: String,
    version: Int = 4,
    seeded: Bool = false,
    seedLength: Int? = nil
) -> String {
    var object: [String: Any] = [
        "type": "session",
        "version": version,
        "id": id,
        "createdAt": 1_767_225_600_000,
        "cwd": "/tmp/project"
    ]
    if seeded { object["isSeeded"] = true }
    if let seedLength { object["seedLength"] = seedLength }
    return dshLine(object)
}

private func dshEvent(_ type: String, seq: Int, time: Int64, data: [String: Any]) -> String {
    dshLine(["type": type, "seq": seq, "time": time, "data": data])
}

private func dshUsage(
    input: Int64,
    output: Int64,
    cacheRead: Int64? = nil,
    cacheWrite: Int64? = nil,
    reasoning: Int64? = nil
) -> [String: Any] {
    var object: [String: Any] = ["inputTokens": input, "outputTokens": output]
    if let cacheRead { object["cacheReadTokens"] = cacheRead }
    if let cacheWrite { object["cacheWriteTokens"] = cacheWrite }
    if let reasoning { object["reasoningTokens"] = reasoning }
    return object
}

private func dshAssistantMessage(provider: String, model: String) -> [String: Any] {
    [
        "role": "assistant",
        "content": [],
        "source": ["kind": "model", "provider": provider, "model": model]
    ]
}

private func dshWriteLines(_ lines: [String], to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
}
