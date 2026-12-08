import Foundation

final class AntigravityImporter {
    private let cache: UsageCache
    private let rootKey: String

    init(cache: UsageCache, rootKey: String) {
        self.cache = cache
        self.rootKey = rootKey
    }

    func refresh(directory: URL) async throws {
        let files = try antigravityDatabaseFiles(in: directory)
        try cache.activateChildren(
            rootKey: rootKey,
            source: .antigravity,
            childKeys: files.map { StableKey.location($0, suffix: "child|antigravity") }
        )
        guard !files.isEmpty else {
            throw UsageCoreError.unsupportedInput(
                .antigravity,
                directory,
                "no conversation database under a conversations directory"
            )
        }

        var imported = false
        var failures: [String] = []
        for file in files {
            await Task.yield()
            do {
                let didImport = try await refreshAGYDatabase(file, tolerateNonAGY: true)
                imported = imported || didImport
            } catch {
                failures.append(localizedDescription(error))
            }
        }
        if !imported && failures.isEmpty {
            throw UsageCoreError.unsupportedInput(
                .antigravity,
                directory,
                "no database matched the supported Antigravity schema"
            )
        }
        if !failures.isEmpty {
            throw UsageCoreError.partialRefresh(failures)
        }
    }

    func refresh(database: URL) async throws {
        _ = try await refreshAGYDatabase(database, tolerateNonAGY: false)
    }

    private func refreshAGYDatabase(
        _ database: URL,
        tolerateNonAGY: Bool
    ) async throws -> Bool {
        let identity = try FileIdentity.read(database)
        let locationKey = StableKey.location(database, suffix: "agy-db")
        let childKey = StableKey.location(database, suffix: "child|antigravity")
        try cache.activateChild(rootKey: rootKey, source: .antigravity, childKey: childKey)
        let previous = try cache.checkpoint(for: locationKey) ?? .empty
        let identityMatches = previous.identity == identity.storageKey
        var after = identityMatches
            ? (Int64(previous.cursor) ?? AGYGenerationTable.initialCursor)
            : AGYGenerationTable.initialCursor
        if after < AGYGenerationTable.initialCursor {
            after = AGYGenerationTable.initialCursor
        }

        let generations: [AGYGeneration]
        do {
            generations = try AGYGenerationTable.read(database, after: after)
        } catch AGYGenerationTableError.notAGYDatabase where tolerateNonAGY {
            return false
        } catch {
            throw UsageCoreError.unsupportedSchema(
                .antigravity,
                database,
                String(describing: error)
            )
        }

        let conversationID = database.deletingPathExtension().lastPathComponent
        let records = generations.compactMap { generation -> NormalizedUsage? in
            let timestamp = generation.timestamp
            guard timestamp.timeIntervalSince1970 > 0 else { return nil }
            guard generation.inputTokens >= 0,
                  generation.outputTokens >= 0,
                  (generation.cachedInputTokens ?? 0) >= 0,
                  (generation.reasoningTokens ?? 0) >= 0 else {
                return nil
            }
            let output = generation.outputTokens
            let reasoning = generation.reasoningTokens
            let visibleOutput = reasoning.map { max(0, output - $0) } ?? output
            let cached = generation.cachedInputTokens
            let input = generation.inputTokens
            guard input > 0 || output > 0 || (cached ?? 0) > 0 else { return nil }
            let stableTail = generation.responseID?.nonEmpty
                ?? "\(conversationID):\(generation.index)"
            let duration: Double? = generation.durationSeconds.flatMap { value -> Double? in
                guard value.isFinite, value > 0 else { return nil }
                let milliseconds = value * 1_000
                return milliseconds.isFinite ? milliseconds : nil
            }
            return NormalizedUsage(
                source: .antigravity,
                stableID: "agy:" + StableKey.hash(stableTail),
                provider: "google",
                model: StableKey.bounded(generation.model, fallback: "unknown"),
                timestamp: timestamp,
                inputTokens: input,
                outputTokens: visibleOutput,
                cachedInputTokens: cached,
                reasoningTokens: reasoning,
                durationMilliseconds: duration,
                speedTokens: output > 0 ? output : nil,
                speedBasis: duration == nil ? nil : SpeedBasis.antigravityGeneration,
                locationKey: locationKey
            )
        }
        if let last = generations.map(\.index).max() {
            after = max(after, last)
        }
        let checkpoint = Checkpoint(
            identity: identity.storageKey,
            offset: 0,
            anchorHash: "",
            cursor: String(after),
            state: "",
            diagnostic: nil
        )
        let batch = ImportBatch(records: records, checkpoint: checkpoint, malformedLines: 0)
        try cache.commit(
            batch: batch,
            locationKey: locationKey,
            rootKey: rootKey,
            childKey: childKey,
            source: .antigravity
        )
        return true
    }

    func refresh(export: URL) async throws {
        let ext = export.pathExtension.lowercased()
        guard ["json", "jsonl", "ndjson"].contains(ext) else {
            throw UsageCoreError.unsupportedInput(
                .antigravity,
                export,
                "expected conversations/*.db, a JSON export, or JSONL/NDJSON stream export"
            )
        }
        let identity = try FileIdentity.read(export)
        let locationKey = StableKey.location(export, suffix: "agy-json")
        let childKey = StableKey.location(export, suffix: "child|antigravity")
        try cache.activateChild(rootKey: rootKey, source: .antigravity, childKey: childKey)
        let previous = try cache.checkpoint(for: locationKey) ?? .empty

        if ext == "json" {
            let data = try Data(contentsOf: export)
            guard let object = JSONValue.object(data) else {
                throw UsageCoreError.unsupportedInput(.antigravity, export, "invalid JSON object")
            }
            let modificationDate = try FileManager.default
                .attributesOfItem(atPath: export.path)[.modificationDate] as? Date
            let fileKey = StableKey.hash(export.standardizedFileURL.path)
            let parser = AntigravityJSONParser(
                state: .empty,
                fallbackTimestamp: modificationDate,
                fileKey: fileKey
            )
            parser.consume(object)
            let records = parser.records
            let checkpoint = Checkpoint(
                identity: identity.storageKey,
                offset: 0,
                anchorHash: "",
                cursor: "",
                state: try parser.encodedState(),
                diagnostic: nil
            )
            try cache.commit(
                batch: ImportBatch(records: records, checkpoint: checkpoint, malformedLines: 0),
                locationKey: locationKey,
                rootKey: rootKey,
                childKey: childKey,
                source: .antigravity
            )
            return
        }

        let validated = try FileCursor.validate(url: export, checkpoint: previous, identity: identity)
        let state: AntigravityParserState
        if validated.reset {
            state = .empty
        } else if let decoded = AntigravityParserState.decode(previous.state) {
            state = decoded
        } else {
            state = .empty
        }
        let modificationDate = try FileManager.default
            .attributesOfItem(atPath: export.path)[.modificationDate] as? Date
        let fileKey = StableKey.hash(export.standardizedFileURL.path)
        let parser = AntigravityJSONParser(
            state: state,
            fallbackTimestamp: modificationDate,
            fileKey: fileKey
        )
        let endOffset = try FileCursor.scan(url: export, startingAt: validated.offset) { data, _ in
            guard let object = JSONValue.object(data) else {
                parser.malformedLines += 1
                return
            }
            parser.consume(object)
        }
        let checkpoint = Checkpoint(
            identity: identity.storageKey,
            offset: endOffset,
            anchorHash: try FileCursor.anchorHash(export, endingAt: endOffset),
            cursor: "",
            state: try parser.encodedState(),
            diagnostic: parser.malformedLines > 0 ? "malformed_lines=\(parser.malformedLines)" : nil
        )
        try cache.commit(
            batch: ImportBatch(
                records: parser.records,
                checkpoint: checkpoint,
                malformedLines: parser.malformedLines
            ),
            locationKey: locationKey,
            rootKey: rootKey,
            childKey: childKey,
            source: .antigravity
        )
    }

    private func antigravityDatabaseFiles(in root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let rootIsConversations = root.lastPathComponent.lowercased() == "conversations"
        var files: [URL] = []
        for case let url as URL in enumerator {
            guard files.count < 10_000 else { break }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true,
                  url.pathExtension.lowercased() == "db" else { continue }
            let parentIsConversations = url.deletingLastPathComponent()
                .lastPathComponent
                .lowercased() == "conversations"
            if rootIsConversations || parentIsConversations {
                files.append(url)
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    private func localizedDescription(_ error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return String(describing: error)
    }

}

private struct AntigravityParserState: Codable {
    var conversationID: String?
    var model: String?
    var eventIndex: Int64 = 0

    static let empty = AntigravityParserState()

    static func decode(_ text: String) -> AntigravityParserState? {
        guard !text.isEmpty, let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AntigravityParserState.self, from: data)
    }

    func encoded() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}

private final class AntigravityJSONParser {
    var state: AntigravityParserState
    var records: [NormalizedUsage] = []
    var malformedLines = 0

    private let fallbackTimestamp: Date?
    private let fileKey: String

    init(state: AntigravityParserState, fallbackTimestamp: Date?, fileKey: String) {
        self.state = state
        self.fallbackTimestamp = fallbackTimestamp
        self.fileKey = fileKey
    }

    func consume(_ object: [String: Any]) {
        updateConversation(from: object)

        if let event = JSONValue.string(object["event"]) {
            switch event {
            case "init":
                if let initObject = JSONValue.object(object["init"]),
                   let id = JSONValue.nonEmptyString(initObject["conversation_id"])
                    ?? JSONValue.nonEmptyString(initObject["session_id"]) {
                    state.conversationID = id
                }
            case "step_update":
                if let update = JSONValue.object(object["step_update"]) {
                    consumeStepUpdate(update)
                }
            default:
                break
            }
            return
        }

        if let stepIndex = JSONValue.int64(object["step_index"]) {
            consumeTranscriptStep(object, stepIndex: stepIndex)
        } else if JSONValue.object(object["usage"]) != nil {
            consumeOneShotResult(object)
        }
    }

    func encodedState() throws -> String {
        try state.encoded()
    }

    private func updateConversation(from object: [String: Any]) {
        if let id = JSONValue.nonEmptyString(object["conversation_id"])
            ?? JSONValue.nonEmptyString(object["session_id"]) {
            state.conversationID = id
        }
        if let model = JSONValue.nonEmptyString(object["model"])
            ?? JSONValue.nonEmptyString(JSONValue.object(object["result"])?["model"]) {
            state.model = model
        }
    }

    private func consumeStepUpdate(_ update: [String: Any]) {
        let stepType = (JSONValue.string(update["step_type"])
            ?? JSONValue.string(update["type"])
            ?? "").lowercased()
        guard stepType == "agent_response" else { return }
        let terminalState = (JSONValue.string(update["state"]) ?? "done").lowercased()
        guard ["done", "completed", "success"].contains(terminalState) else { return }

        let timestamp = eventTimestamp(update)
        let usage = JSONValue.object(update["usage"]) ?? update
        guard let counters = counters(from: usage) else { return }
        let stepIndex = JSONValue.int64(update["step_index"])
        let model = JSONValue.nonEmptyString(update["model"]) ?? state.model

        if let id = JSONValue.nonEmptyString(update["conversation_id"]) {
            state.conversationID = id
        }
        emit(
            counters: counters,
            timestamp: timestamp,
            model: model,
            durationSeconds: JSONValue.double(update["duration_seconds"]),
            stableSuffix: stepIndex.map(String.init)
        )
        state.eventIndex += 1
    }

    private func consumeTranscriptStep(_ object: [String: Any], stepIndex: Int64) {
        let type = (JSONValue.string(object["type"]) ?? "").uppercased()
        guard type == "PLANNER_RESPONSE" else { return }
        if let status = JSONValue.string(object["status"]), status.uppercased() != "DONE" {
            return
        }
        guard let counters = counters(from: object) else { return }
        let model = JSONValue.nonEmptyString(object["model"])
            ?? JSONValue.nonEmptyString(JSONValue.object(object["model_info"])?["model"])
            ?? state.model
        if let model { state.model = model }
        emit(
            counters: counters,
            timestamp: eventTimestamp(object),
            model: model,
            durationSeconds: JSONValue.double(object["duration_seconds"]),
            stableSuffix: String(stepIndex)
        )
        state.eventIndex += 1
    }

    private func consumeOneShotResult(_ object: [String: Any]) {
        guard let usage = JSONValue.object(object["usage"]),
              let counters = counters(from: usage) else { return }
        let model = JSONValue.nonEmptyString(object["model"]) ?? state.model
        emit(
            counters: counters,
            timestamp: eventTimestamp(object),
            model: model,
            durationSeconds: JSONValue.double(object["duration_seconds"]),
            stableSuffix: nil
        )
    }

    private func emit(
        counters: AntigravityCounters,
        timestamp: Date?,
        model: String?,
        durationSeconds: Double?,
        stableSuffix: String?
    ) {
        guard let timestamp = timestamp ?? fallbackTimestamp,
              timestamp.timeIntervalSince1970 > 0 else {
            return
        }
        guard counters.input >= 0,
              counters.output >= 0,
              (counters.cached ?? 0) >= 0,
              (counters.reasoning ?? 0) >= 0 else {
            return
        }
        let output = counters.output
        let reasoning = counters.reasoning
        let visibleOutput = reasoning.map { max(0, output - $0) } ?? output
        let cached = counters.cached
        let input = counters.input
        guard input > 0 || output > 0 || (cached ?? 0) > 0 else { return }

        let conversation = state.conversationID ?? "export"
        let suffix = stableSuffix ?? "event:\(state.eventIndex)"
        let duration: Double? = durationSeconds.flatMap { value -> Double? in
            guard value.isFinite, value > 0 else { return nil }
            let milliseconds = value * 1_000
            return milliseconds.isFinite ? milliseconds : nil
        }
        records.append(
            NormalizedUsage(
                source: .antigravity,
                stableID: "agy-json:" + StableKey.hash("\(fileKey)|\(conversation)|\(suffix)"),
                provider: "google",
                model: StableKey.bounded(model ?? "", fallback: "unknown"),
                timestamp: timestamp,
                inputTokens: input,
                outputTokens: visibleOutput,
                cachedInputTokens: cached,
                reasoningTokens: reasoning,
                durationMilliseconds: duration,
                speedTokens: output > 0 ? output : nil,
                speedBasis: duration == nil ? nil : SpeedBasis.antigravityAgentResponse,
                locationKey: ""
            )
        )
    }

    private func counters(from object: [String: Any]) -> AntigravityCounters? {
        guard let input = JSONValue.int64(object["input_tokens"]),
              let output = JSONValue.int64(object["output_tokens"]) else {
            return nil
        }
        let reasoning = JSONValue.int64(
            object["thinking_tokens"] ?? object["reasoning_tokens"] ?? object["reasoning_output_tokens"]
        )
        let cacheRead = JSONValue.int64(object["cache_read_tokens"])
        let cacheWrite = JSONValue.int64(object["cache_write_tokens"])
        guard input >= 0, output >= 0,
              (reasoning ?? 0) >= 0,
              (cacheRead ?? 0) >= 0,
              (cacheWrite ?? 0) >= 0 else {
            return nil
        }
        let cached: Int64?
        if let cacheRead, let cacheWrite {
            let (sum, overflow) = max(0, cacheRead).addingReportingOverflow(max(0, cacheWrite))
            if overflow { return nil }
            cached = sum
        } else if let cacheRead {
            cached = max(0, cacheRead)
        } else if let cacheWrite {
            cached = max(0, cacheWrite)
        } else {
            cached = nil
        }
        return AntigravityCounters(
            input: input,
            output: output,
            cached: cached,
            reasoning: reasoning
        )
    }

    private func eventTimestamp(_ object: [String: Any]) -> Date? {
        JSONValue.dateFromRFC3339(object["created_at"])
            ?? JSONValue.dateFromRFC3339(object["timestamp"])
            ?? JSONValue.dateFromRFC3339(object["time"])
            ?? JSONValue.dateFromUnixMilliseconds(object["created_at"])
            ?? JSONValue.dateFromUnixMilliseconds(object["timestamp"])
            ?? JSONValue.dateFromUnixMilliseconds(object["time"])
    }
}

private struct AntigravityCounters {
    var input: Int64
    var output: Int64
    var cached: Int64?
    var reasoning: Int64?

    var signature: String {
        [
            String(input),
            String(output),
            cached.map(String.init) ?? "-",
            reasoning.map(String.init) ?? "-"
        ].joined(separator: ":")
    }
}

private extension String {
    var nonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
