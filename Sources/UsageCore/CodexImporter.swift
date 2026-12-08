import Foundation

final class CodexImporter {
    private let cache: UsageCache
    private let rootKey: String

    init(cache: UsageCache, rootKey: String) {
        self.cache = cache
        self.rootKey = rootKey
    }

    func refresh(directory: URL) async throws {
        let files = try codexJSONLFiles(in: directory)
        try cache.activateChildren(
            rootKey: rootKey,
            source: .codex,
            childKeys: files.map { StableKey.location($0, suffix: "child|codex") }
        )
        guard !files.isEmpty else {
            throw UsageCoreError.unsupportedInput(.codex, directory, "no .jsonl rollout files found")
        }
        for file in files {
            await Task.yield()
            try await refresh(file: file, activateChild: false)
        }
    }

    func refresh(file: URL, activateChild: Bool = true) async throws {
        guard file.pathExtension.lowercased() == "jsonl" else {
            let reason = file.pathExtension.lowercased() == "zst"
                ? "compressed .jsonl.zst rollouts require a zstd decoder"
                : "expected a Codex .jsonl rollout"
            throw UsageCoreError.unsupportedInput(.codex, file, reason)
        }

        let identity = try FileIdentity.read(file)
        let locationKey = StableKey.location(file)
        let childKey = StableKey.location(file, suffix: "child|codex")
        if activateChild {
            try cache.activateChild(rootKey: rootKey, source: .codex, childKey: childKey)
        }
        let previous = try cache.checkpoint(for: locationKey) ?? .empty
        let offsetAndReset = try FileCursor.validate(
            url: file,
            checkpoint: previous,
            identity: identity
        )
        let currentSize = try FileManager.default
            .attributesOfItem(atPath: file.path)[.size] as? NSNumber
        if !offsetAndReset.reset,
           currentSize?.int64Value == previous.offset {
            // FileCursor.validate already verified the existing cursor anchor.
            return
        }

        let fileKey = identity.storageKey
        let hadCheckpoint = !previous.identity.isEmpty || previous.offset > 0
        // A reset with an existing checkpoint means the file at this path is a
        // new incarnation (new inode, truncation, or a rewritten prefix), not a
        // first import. Its totals are a fresh baseline; the session watermark
        // from the old incarnation must not suppress them.
        let replacementReset = offsetAndReset.reset && hadCheckpoint
        let highWaterLoader: (String) -> CodexCounters? = { [cache] sessionID in
            guard let text = try? cache.codexSessionHighWater(sessionID),
                  let data = text.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(CodexCounters.self, from: data)
        }
        var parser: CodexLineParser
        if replacementReset {
            parser = CodexLineParser(
                fileKey: fileKey,
                highWaterLoader: nil,
                forceBaselineOnFirstTotal: true
            )
        } else if offsetAndReset.reset {
            parser = CodexLineParser(fileKey: fileKey, highWaterLoader: highWaterLoader)
        } else if let state = decodeState(previous.state) {
            parser = CodexLineParser(
                state: state,
                fileKey: fileKey,
                highWaterLoader: highWaterLoader
            )
        } else if previous.offset > 0 {
            parser = CodexLineParser(fileKey: fileKey, highWaterLoader: highWaterLoader)
        } else {
            parser = CodexLineParser(
                state: decodeState(previous.state) ?? .empty,
                fileKey: fileKey,
                highWaterLoader: highWaterLoader
            )
        }

        let endOffset = try FileCursor.scan(url: file, startingAt: offsetAndReset.offset) { data, _ in
            parser.consume(data)
        }
        if !offsetAndReset.reset && endOffset == previous.offset {
            // Only an incomplete tail was present. Preserve its cursor and parser state.
            return
        }
        let anchor = try FileCursor.anchorHash(file, endingAt: endOffset)
        let state = try encodeState(parser.state)
        let checkpoint = Checkpoint(
            identity: identity.storageKey,
            offset: endOffset,
            anchorHash: anchor,
            cursor: "",
            state: state,
            diagnostic: parser.malformedLines > 0 ? "malformed_lines=\(parser.malformedLines)" : nil
        )
        let batch = ImportBatch(
            records: parser.records,
            checkpoint: checkpoint,
            malformedLines: parser.malformedLines,
            replacesChild: replacementReset
        )
        try cache.commit(
            batch: batch,
            locationKey: locationKey,
            rootKey: rootKey,
            childKey: childKey,
            source: .codex
        )
        // A replacement file has its own watermark in the checkpoint. Do not
        // overwrite the shared session watermark used by sibling rollout files:
        // the old incarnation's (possibly higher) counter belongs to them, and
        // the new file must not lower it either.
        guard !replacementReset else { return }
        if let sessionID = parser.state.sessionID,
           let highWater = parser.state.highWater,
           let data = try? JSONEncoder().encode(highWater),
           let text = String(data: data, encoding: .utf8) {
            try cache.saveCodexSessionHighWater(text, sessionID: sessionID)
        }
    }

    private func codexJSONLFiles(in root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            guard files.count < 10_000 else { break }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            if url.pathExtension.lowercased() == "jsonl" {
                files.append(url)
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    private func decodeState(_ text: String) -> CodexParserState? {
        guard !text.isEmpty, let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CodexParserState.self, from: data)
    }

    private func encodeState(_ state: CodexParserState) throws -> String {
        let data = try JSONEncoder().encode(state)
        return String(decoding: data, as: UTF8.self)
    }
}

private struct CodexCounters: Codable, Equatable {
    var input: Int64
    var cached: Int64?
    var cacheWrite: Int64?
    var output: Int64
    var reasoning: Int64?
    var total: Int64?

    var hasBillableValue: Bool {
        input > 0 || output > 0 || (cached ?? 0) > 0 || (cacheWrite ?? 0) > 0
    }

    var signature: String {
        let cachedText: String = cached.map(String.init) ?? "-"
        let cacheWriteText: String = cacheWrite.map(String.init) ?? "-"
        let reasoningText: String = reasoning.map(String.init) ?? "-"
        let totalText: String = total.map(String.init) ?? "-"
        let parts: [String] = [
            String(input),
            cachedText,
            cacheWriteText,
            String(output),
            reasoningText,
            totalText
        ]
        return parts.joined(separator: ":")
    }

    var withoutTotalSignature: String {
        let cachedText: String = cached.map(String.init) ?? "-"
        let cacheWriteText: String = cacheWrite.map(String.init) ?? "-"
        let reasoningText: String = reasoning.map(String.init) ?? "-"
        let parts: [String] = [
            String(input),
            cachedText,
            cacheWriteText,
            String(output),
            reasoningText
        ]
        return parts.joined(separator: ":")
    }

    func matches(_ other: CodexCounters) -> Bool {
        input == other.input
            && output == other.output
            && (cached ?? 0) == (other.cached ?? 0)
            && (cacheWrite ?? 0) == (other.cacheWrite ?? 0)
            && (reasoning ?? 0) == (other.reasoning ?? 0)
            && (total == nil || other.total == nil || total == other.total)
    }

    func delta(from previous: CodexCounters) -> CodexCounters {
        CodexCounters(
            input: max(0, input - previous.input),
            cached: cached.map { max(0, $0 - (previous.cached ?? 0)) },
            cacheWrite: cacheWrite.map { max(0, $0 - (previous.cacheWrite ?? 0)) },
            output: max(0, output - previous.output),
            reasoning: reasoning.map { max(0, $0 - (previous.reasoning ?? 0)) },
            total: nil
        )
    }

    func advanced(by other: CodexCounters) -> CodexCounters {
        CodexCounters(
            input: max(input, other.input),
            cached: cached.map { max($0, other.cached ?? 0) } ?? other.cached,
            cacheWrite: cacheWrite.map { max($0, other.cacheWrite ?? 0) } ?? other.cacheWrite,
            output: max(output, other.output),
            reasoning: reasoning.map { max($0, other.reasoning ?? 0) } ?? other.reasoning,
            total: total.map { max($0, other.total ?? 0) } ?? other.total
        )
    }

    static func parse(_ value: Any?) -> CodexCounters? {
        guard let object = JSONValue.object(value) else { return nil }
        guard let input = JSONValue.int64(object["input_tokens"]),
              let output = JSONValue.int64(object["output_tokens"]) else {
            return nil
        }
        guard input >= 0, output >= 0 else { return nil }
        let cached = JSONValue.int64(
            object["cached_input_tokens"] ?? object["cache_read_input_tokens"]
        )
        let cacheWrite = JSONValue.int64(object["cache_write_input_tokens"])
        let reasoning = JSONValue.int64(object["reasoning_output_tokens"])
        let total = JSONValue.int64(object["total_tokens"])
        guard (cached ?? 0) >= 0,
              (cacheWrite ?? 0) >= 0,
              (reasoning ?? 0) >= 0,
              (total ?? 0) >= 0 else {
            return nil
        }
        return CodexCounters(
            input: input,
            cached: cached,
            cacheWrite: cacheWrite,
            output: output,
            reasoning: reasoning,
            total: total
        )
    }
}

private struct CodexPendingUsage: Codable {
    var stableID: String
    var responseID: String?
    var turnID: String?
    var counters: CodexCounters
    var timestamp: Date
    var model: String
    var provider: String
    var boundaryGeneration: Int64
}

private struct CodexParserState: Codable {
    var sessionID: String?
    var threadID: String?
    var provider: String?
    var model: String?
    var eventIndex: Int64 = 0
    var lineOrdinal: Int64 = 0
    var highWater: CodexCounters?
    var lastSignature: String?
    var lastTotalSignature: String?
    var lastResponseID: String?
    var pending: CodexPendingUsage?
    var isContinuation: Bool?
    var boundaryGeneration: Int64?

    static let empty = CodexParserState()

    enum CodingKeys: String, CodingKey {
        case sessionID
        case threadID
        case provider
        case model
        case eventIndex
        case lineOrdinal
        case highWater
        case lastSignature
        case lastTotalSignature
        case lastResponseID
        case pending
        case isContinuation
        case boundaryGeneration
    }
}

private final class CodexLineParser {
    var state: CodexParserState
    var records: [NormalizedUsage] = []
    var malformedLines = 0
    private let fileKey: String
    private let highWaterLoader: ((String) -> CodexCounters?)?
    /// A replacement file starts a new incarnation. Even when its own
    /// `session_meta` claims a continuation, the first total-only snapshot is
    /// this file's baseline and must be counted once; otherwise the previous
    /// incarnation's shared watermark would silently erase it.
    private var forceBaselineOnFirstTotal: Bool

    init(
        state: CodexParserState = .empty,
        fileKey: String,
        highWaterLoader: ((String) -> CodexCounters?)? = nil,
        forceBaselineOnFirstTotal: Bool = false
    ) {
        self.state = state
        self.fileKey = fileKey
        self.highWaterLoader = highWaterLoader
        self.forceBaselineOnFirstTotal = forceBaselineOnFirstTotal
    }

    func consume(_ data: Data) {
        state.lineOrdinal += 1

        // Do not decode large content/tool-output records that cannot affect usage.
        let textPrefix = String(decoding: data.prefix(512), as: UTF8.self)
        let possiblyRelevant = textPrefix.contains("\"session_meta\"")
            || textPrefix.contains("\"turn_context\"")
            || textPrefix.contains("\"token_count\"")
            || textPrefix.contains("\"token_usage_record\"")
            || textPrefix.contains("\"thread_settings_applied\"")
        guard possiblyRelevant, let object = JSONValue.object(data) else {
            if possiblyRelevant { malformedLines += 1 }
            return
        }

        let type = JSONValue.string(object["type"])
        let timestamp = JSONValue.dateFromRFC3339(object["timestamp"])
        let payload = JSONValue.object(object["payload"])

        switch type {
        case "session_meta":
            consumeSessionMeta(payload)
        case "turn_context":
            consumeContext(payload)
        case "event_msg":
            consumeEvent(payload, timestamp: timestamp)
        case "token_usage_record":
            consumeUsageRecord(payload, timestamp: timestamp)
        default:
            break
        }
    }

    private func consumeSessionMeta(_ payload: [String: Any]?) {
        guard let payload else { return }
        if state.sessionID == nil {
            state.sessionID = JSONValue.nonEmptyString(payload["session_id"])
                ?? JSONValue.nonEmptyString(payload["thread_id"])
                ?? JSONValue.nonEmptyString(payload["id"])
        }
        if state.threadID == nil {
            state.threadID = JSONValue.nonEmptyString(payload["thread_id"])
                ?? JSONValue.nonEmptyString(payload["id"])
                ?? state.sessionID
        }
        if state.provider == nil {
            state.provider = JSONValue.nonEmptyString(payload["model_provider"])
                ?? JSONValue.nonEmptyString(payload["provider"])
        }
        let historyMode = JSONValue.nonEmptyString(payload["history_mode"])
        let hasHistoryBase = payload["history_base"] != nil && !(payload["history_base"] is NSNull)
        let hasFork = JSONValue.nonEmptyString(payload["forked_from_id"]) != nil
        let hasParent = JSONValue.nonEmptyString(payload["parent_thread_id"]) != nil
        state.isContinuation = historyMode == "paginated" || hasHistoryBase || hasFork || hasParent
        if state.isContinuation == true,
           state.highWater == nil,
           let sessionID = state.sessionID,
           let loaded = highWaterLoader?(sessionID) {
            state.highWater = loaded
        }
    }

    private func consumeContext(_ payload: [String: Any]?) {
        guard let payload else { return }
        if let pending = state.pending {
            _ = emit(pending)
            state.pending = nil
        }
        state.boundaryGeneration = currentBoundary &+ 1
        if let model = JSONValue.nonEmptyString(payload["model"])
            ?? JSONValue.nonEmptyString(JSONValue.object(payload["info"])?["model"]) {
            state.model = model
        }
        if let provider = JSONValue.nonEmptyString(payload["model_provider"])
            ?? JSONValue.nonEmptyString(payload["provider"]) {
            state.provider = provider
        }
    }

    private func consumeEvent(_ payload: [String: Any]?, timestamp: Date?) {
        guard let payload else { return }
        let eventType = JSONValue.string(payload["type"])
        if eventType == "thread_settings_applied" {
            let settings = JSONValue.object(payload["thread_settings"])
            if let model = JSONValue.nonEmptyString(settings?["model"])
                ?? JSONValue.nonEmptyString(payload["model"]) {
                state.model = model
            }
            return
        }
        guard eventType == "token_count",
              let info = JSONValue.object(payload["info"]) else {
            return
        }

        if let model = JSONValue.nonEmptyString(info["model"])
            ?? JSONValue.nonEmptyString(info["model_name"])
            ?? JSONValue.nonEmptyString(payload["model"]) {
            state.model = model
        }
        if let provider = JSONValue.nonEmptyString(info["provider"])
            ?? JSONValue.nonEmptyString(payload["provider"]) {
            state.provider = provider
        }

        let last = CodexCounters.parse(info["last_token_usage"])
        let total = CodexCounters.parse(info["total_token_usage"])
        let responseID = JSONValue.nonEmptyString(payload["response_id"])
            ?? JSONValue.nonEmptyString(info["response_id"])
        if reconcilePending(
            last: last,
            total: total,
            timestamp: timestamp,
            responseID: responseID,
            payload: payload
        ) {
            return
        }

        if let last, last.hasBillableValue {
            let sameSnapshot = last.withoutTotalSignature == state.lastSignature
                && total != nil
                && total?.signature == state.lastTotalSignature
            let sameResponse = responseID != nil && responseID == state.lastResponseID
            if sameSnapshot || sameResponse {
                updateHighWater(total ?? last)
                state.lastTotalSignature = total?.signature ?? state.lastTotalSignature
                return
            }

            let idSeed = responseID.map { "response|\(baseSessionID)|\($0)" }
                ?? "token-count|\(baseSessionID)|\(fileKey)|\(state.eventIndex)"
            let stableID = "tc:" + StableKey.hash(idSeed)
            if emit(
                counters: last,
                stableID: stableID,
                timestamp: timestamp,
                model: JSONValue.nonEmptyString(info["model"]) ?? state.model,
                provider: JSONValue.nonEmptyString(info["provider"]) ?? state.provider
            ) {
                state.eventIndex += 1
                state.lastSignature = last.withoutTotalSignature
                state.lastTotalSignature = total?.signature
                state.lastResponseID = responseID
                updateHighWater(total ?? last)
            }
            return
        }

        guard let total else { return }
        guard let highWater = state.highWater else {
            if state.isContinuation != true || forceBaselineOnFirstTotal {
                let stableID = "tc:" + StableKey.hash(
                    "total-baseline|\(baseSessionID)|\(fileKey)|\(state.eventIndex)"
                )
                if emit(
                    counters: total,
                    stableID: stableID,
                    timestamp: timestamp,
                    model: state.model,
                    provider: state.provider
                ) {
                    state.eventIndex += 1
                }
            }
            forceBaselineOnFirstTotal = false
            state.highWater = total
            return
        }

        if total.input < highWater.input
            || total.output < highWater.output
            || (total.cached ?? 0) < (highWater.cached ?? 0) {
            // A reset cannot be attributed to a single request. Rebase only.
            state.highWater = total
            return
        }

        let delta = total.delta(from: highWater)
        updateHighWater(total)
        guard delta.hasBillableValue else { return }
        let stableID = "tc:" + StableKey.hash(
            "total|\(baseSessionID)|\(fileKey)|\(state.eventIndex)"
        )
        if emit(
            counters: delta,
            stableID: stableID,
            timestamp: timestamp,
            model: state.model,
            provider: state.provider
        ) {
            state.eventIndex += 1
        }
    }

    private func consumeUsageRecord(_ payload: [String: Any]?, timestamp: Date?) {
        guard let payload,
              let usage = CodexCounters.parse(payload["usage"]),
              usage.hasBillableValue,
              let timestamp else {
            return
        }

        let responseID = JSONValue.nonEmptyString(payload["response_id"])
        if let responseID, responseID == state.lastResponseID {
            return
        }

        let newStableID: String
        if let responseID {
            newStableID = "response:" + StableKey.hash("\(baseSessionID)|\(responseID)")
        } else {
            newStableID = "response:" + StableKey.hash(
                "\(baseSessionID)|\(fileKey)|line|\(state.lineOrdinal)"
            )
        }
        if let old = state.pending, old.stableID != newStableID {
            _ = emit(old)
        }

        let turnID = JSONValue.nonEmptyString(payload["turn_id"])
            ?? JSONValue.nonEmptyString(payload["root_turn_id"])
        let model = JSONValue.nonEmptyString(payload["model"]) ?? state.model
        let provider = JSONValue.nonEmptyString(payload["provider"]) ?? state.provider
        state.pending = CodexPendingUsage(
            stableID: newStableID,
            responseID: responseID,
            turnID: turnID,
            counters: usage,
            timestamp: timestamp,
            model: model ?? "unknown",
            provider: provider ?? "unknown",
            boundaryGeneration: currentBoundary
        )
    }

    private func reconcilePending(
        last: CodexCounters?,
        total: CodexCounters?,
        timestamp: Date?,
        responseID: String?,
        payload: [String: Any]
    ) -> Bool {
        guard let pending = state.pending else { return false }
        let tokenTurnID = JSONValue.nonEmptyString(payload["turn_id"])
            ?? JSONValue.nonEmptyString(payload["root_turn_id"])
        let totalDelta: CodexCounters? = state.highWater.flatMap {
            (highWater: CodexCounters) -> CodexCounters? in
            guard let total else { return nil }
            return total.delta(from: highWater)
        }
        let countersMatch: Bool
        if let last, last.hasBillableValue {
            countersMatch = last.matches(pending.counters)
        } else if let totalDelta {
            countersMatch = totalDelta.matches(pending.counters)
        } else {
            countersMatch = false
        }

        let explicitResponseMatch = responseID != nil
            && pending.responseID != nil
            && responseID == pending.responseID
        let explicitTurnMatch = tokenTurnID != nil
            && pending.turnID != nil
            && tokenTurnID == pending.turnID
        let temporalSeconds = timestamp.map {
            abs($0.timeIntervalSince(pending.timestamp))
        } ?? .infinity
        let sameRoute = (pending.model == (state.model ?? pending.model))
            && (pending.provider == (state.provider ?? pending.provider))
        let adjacentSingleTurn = pending.boundaryGeneration == currentBoundary
            && countersMatch
            && temporalSeconds >= 0
            && temporalSeconds <= 300
            && sameRoute
        let canPair = explicitResponseMatch || explicitTurnMatch || adjacentSingleTurn

        if canPair {
            _ = emit(pending)
            state.pending = nil
            if let last {
                state.lastSignature = last.withoutTotalSignature
                state.lastTotalSignature = total?.signature
                state.lastResponseID = responseID
            }
            if let total { updateHighWater(total) }
            return true
        }

        // The count mismatch is evidence that these are different requests (or a
        // non-pairable remote-compaction usage record). Keep both rather than
        // suppressing a real neighboring request with the same counters.
        _ = emit(pending)
        state.pending = nil
        return false
    }

    @discardableResult
    private func emit(_ pending: CodexPendingUsage) -> Bool {
        emit(
            counters: pending.counters,
            stableID: pending.stableID,
            timestamp: pending.timestamp,
            model: pending.model,
            provider: pending.provider
        )
    }

    @discardableResult
    private func emit(
        counters: CodexCounters,
        stableID: String,
        timestamp: Date?,
        model: String?,
        provider: String?
    ) -> Bool {
        guard let timestamp, counters.hasBillableValue else { return false }

        let cacheTotal: Int64?
        if let cached = counters.cached {
            let write = counters.cacheWrite ?? 0
            let (sum, overflow) = cached.addingReportingOverflow(write)
            guard !overflow, sum <= counters.input else { return false }
            cacheTotal = sum
        } else if let cacheWrite = counters.cacheWrite {
            guard cacheWrite <= counters.input else { return false }
            cacheTotal = cacheWrite
        } else {
            cacheTotal = nil
        }
        let freshInput = cacheTotal.map { max(0, counters.input - $0) } ?? counters.input
        let reasoning = counters.reasoning
        let visibleOutput = reasoning.map { max(0, counters.output - $0) } ?? counters.output
        let speedTokens = counters.output > 0 ? counters.output : nil

        let record = NormalizedUsage(
            source: .codex,
            stableID: stableID,
            provider: StableKey.bounded(provider ?? state.provider ?? "", fallback: "unknown"),
            model: StableKey.bounded(model ?? state.model ?? "", fallback: "unknown"),
            timestamp: timestamp,
            inputTokens: freshInput,
            outputTokens: visibleOutput,
            cachedInputTokens: cacheTotal,
            reasoningTokens: reasoning,
            durationMilliseconds: nil,
            speedTokens: speedTokens,
            speedBasis: nil,
            locationKey: ""
        )
        records.append(record)
        return true
    }

    private func updateHighWater(_ total: CodexCounters) {
        if let highWater = state.highWater {
            state.highWater = highWater.advanced(by: total)
        } else {
            state.highWater = total
        }
    }

    private var currentBoundary: Int64 {
        state.boundaryGeneration ?? 0
    }

    private var baseSessionID: String {
        state.threadID ?? state.sessionID ?? "rollout-\(state.lineOrdinal)"
    }
}
