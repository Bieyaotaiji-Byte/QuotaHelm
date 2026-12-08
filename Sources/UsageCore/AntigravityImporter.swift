import Foundation

/// Antigravity usage importer.
///
/// Antigravity stores two independent local shapes:
///
/// * `brain/<conversation-id>/.system_generated/logs/transcript_full.jsonl`
///   (the CLI/IDE transcript). Completed `PLANNER_RESPONSE` rows carry
///   `input_tokens`, `output_tokens`, `cache_read_tokens`,
///   `cache_write_tokens`, `model`, and `created_at`.
/// * `conversations/<conversation-id>.db`, whose `gen_metadata` table stores
///   protobuf generations. Older builds add a `size` column and can omit the
///   generation timestamp; `steps.metadata` is used only as documented
///   evidence for a timestamp, a missing completed response, or a
///   step -> generation link.
///
/// Both shapes can describe the same response. The importer treats
/// `conversation-id + step_index` as the only shared identity: the transcript
/// wins when it has counters, the database fills steps the transcript does not
/// cover, and a database row without a step id is skipped whenever a transcript
/// exists for that conversation. Nothing is summed across the two shapes.
///
/// Only counters, model labels, timestamps, and stable ids are retained. Text,
/// `step_payload`, tool arguments, credentials, OAuth material, titles, and
/// previews are never selected or written to the usage cache.
final class AntigravityImporter {
    private static let brainParserVersion = "brain-v1"
    private static let databaseParserVersion = "agy-gen-v3"
    private static let maximumBrainLineBytes = 16 * 1_024 * 1_024
    private static let maximumTokenValue: Int64 = 1_000_000_000

    private let cache: UsageCache
    private let rootKey: String

    init(cache: UsageCache, rootKey: String) {
        self.cache = cache
        self.rootKey = rootKey
    }

    func refresh(directory: URL) async throws {
        let sources = try antigravitySources(in: directory)
        guard !sources.databases.isEmpty || !sources.transcripts.isEmpty else {
            throw UsageCoreError.unsupportedInput(
                .antigravity,
                directory,
                "no Antigravity conversations database or brain transcript"
            )
        }

        try cache.activateChildren(
            rootKey: rootKey,
            source: .antigravity,
            childKeys: sources.childKeys
        )

        var imported = false
        var failures: [String] = []

        var brainByConversation: [String: AntigravityBrainSession] = [:]
        for file in sources.transcripts {
            await Task.yield()
            do {
                let session = try readBrainTranscript(file)
                brainByConversation[file.conversationID] = session
                // A readable transcript is a valid source even when it has no
                // completed model response yet. It must not surface as a
                // schema failure just because a session is empty.
                imported = true
            } catch {
                failures.append(localizedDescription(error))
            }
        }

        var factsByConversation: [String: [Int64: AGYDatabaseFacts]] = [:]
        for database in sources.databases {
            await Task.yield()
            do {
                let conversationID = database.deletingPathExtension().lastPathComponent
                let result = try await refreshAGYDatabase(
                    database,
                    tolerateNonAGY: true,
                    brain: brainByConversation[conversationID]
                )
                imported = imported || result.recognized
                if !result.facts.isEmpty {
                    factsByConversation[conversationID, default: [:]].merge(
                        result.facts,
                        uniquingKeysWith: { existing, incoming in
                            AGYDatabaseFacts(
                                model: existing.model ?? incoming.model,
                                durationSeconds: existing.durationSeconds
                                    ?? incoming.durationSeconds
                            )
                        }
                    )
                }
            } catch {
                failures.append(localizedDescription(error))
            }
        }

        for session in brainByConversation.values {
            await Task.yield()
            do {
                try commitBrainSession(
                    session,
                    facts: factsByConversation[session.conversationID] ?? [:]
                )
            } catch {
                failures.append(localizedDescription(error))
            }
        }

        if !imported && failures.isEmpty {
            throw UsageCoreError.unsupportedInput(
                .antigravity,
                directory,
                "no database matched the supported Antigravity schema and no completed transcript usage was found"
            )
        }
        if !failures.isEmpty {
            throw UsageCoreError.partialRefresh(failures)
        }
    }

    func refresh(database: URL) async throws {
        _ = try await refreshAGYDatabase(
            database,
            tolerateNonAGY: false,
            brain: nil
        )
    }

    // MARK: - Conversation database

    private func refreshAGYDatabase(
        _ database: URL,
        tolerateNonAGY: Bool,
        brain: AntigravityBrainSession?
    ) async throws -> (recognized: Bool, facts: [Int64: AGYDatabaseFacts]) {
        let identity = try FileIdentity.read(database)
        let locationKey = StableKey.location(database, suffix: "agy-db")
        let childKey = StableKey.location(database, suffix: "child|antigravity")
        try cache.activateChild(rootKey: rootKey, source: .antigravity, childKey: childKey)
        let previous = try cache.checkpoint(for: locationKey) ?? .empty
        let identityMatches = previous.identity == identity.storageKey
        let stateMatches = previous.state == Self.databaseParserVersion
        var after = identityMatches && stateMatches
            ? (Int64(previous.cursor) ?? AGYGenerationTable.initialCursor)
            : AGYGenerationTable.initialCursor
        if after < AGYGenerationTable.initialCursor {
            after = AGYGenerationTable.initialCursor
        }

        let records: [AGYGenerationRecord]
        do {
            records = try AGYGenerationTable.readRecords(database, after: after)
        } catch AGYGenerationTableError.notAGYDatabase where tolerateNonAGY {
            return (false, [:])
        } catch {
            throw UsageCoreError.unsupportedSchema(
                .antigravity,
                database,
                String(describing: error)
            )
        }

        let conversationID = database.deletingPathExtension().lastPathComponent
        let brainByStep = brain?.recordsByStep ?? [:]
        let brainHasCounters = !brainByStep.isEmpty
        var facts: [Int64: AGYDatabaseFacts] = [:]
        var usage: [NormalizedUsage] = []
        var unresolvedRows: [Int64] = []

        for record in records {
            let step = record.primaryStepIndex
            for stepIndex in record.stepIndices {
                let previous = facts[stepIndex]
                facts[stepIndex] = AGYDatabaseFacts(
                    model: previous?.model ?? (record.model == "unknown" ? nil : record.model),
                    durationSeconds: previous?.durationSeconds
                        ?? record.durationSeconds
                )
            }

            if brainHasCounters {
                // A transcript record with counters owns every step it
                // covers. Database counters are used only for steps the
                // transcript does not cover; without a step id there is no
                // reliable way to prove that, so the row is skipped instead
                // of guessed. Any overlap skips the whole generation because
                // its counters are generation-level, not per-step.
                guard !record.stepIndices.isEmpty else { continue }
                if record.stepIndices.contains(where: { brainByStep[$0] != nil }) {
                    continue
                }
            }

            let brainRecord = step.flatMap { brainByStep[$0] }
            let timestamp = record.timestamp ?? brainRecord?.timestamp
            guard let timestamp,
                  timestamp.timeIntervalSince1970 > 0 else {
                if !record.isStepFallback {
                    unresolvedRows.append(record.rowIndex)
                }
                continue
            }
            guard record.inputTokens >= 0,
                  record.outputTokens >= 0,
                  (record.cachedInputTokens ?? 0) >= 0,
                  (record.reasoningTokens ?? 0) >= 0 else {
                continue
            }
            let output = record.outputTokens
            let reasoning = record.reasoningTokens
            let visibleOutput = reasoning.map { max(0, output - $0) } ?? output
            let cached = record.cachedInputTokens
            let input = record.inputTokens
            guard input > 0 || output > 0 || (cached ?? 0) > 0 else { continue }
            let model = record.model != "unknown"
                ? record.model
                : (brainRecord?.model ?? "unknown")
            let duration: Double? = record.durationSeconds.flatMap { value -> Double? in
                guard value.isFinite, value > 0 else { return nil }
                let milliseconds = value * 1_000
                return milliseconds.isFinite ? milliseconds : nil
            }

            usage.append(
                NormalizedUsage(
                    source: .antigravity,
                    stableID: agyStableID(
                        conversationID: conversationID,
                        step: step,
                        responseID: record.responseID,
                        rowIndex: record.rowIndex,
                        recordIndex: record.recordIndex
                    ),
                    provider: "google",
                    model: StableKey.bounded(model, fallback: "unknown"),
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
            )
        }

        // Do not advance past a generation row whose timestamp has not been
        // written yet: the next refresh may find `steps.metadata` or a brain
        // transcript for the same step. Advancing would otherwise drop that
        // usage permanently.
        if let firstUnresolved = unresolvedRows.min() {
            after = max(after, firstUnresolved - 1)
        } else if let last = records.lazy
            .filter({ !$0.isStepFallback })
            .map(\.rowIndex)
            .max() {
            after = max(after, last)
        }
        let checkpoint = Checkpoint(
            identity: identity.storageKey,
            offset: 0,
            anchorHash: "",
            cursor: String(after),
            state: Self.databaseParserVersion,
            diagnostic: nil
        )
        let batch = ImportBatch(
            records: usage,
            checkpoint: checkpoint,
            malformedLines: 0,
            replacesChild: !identityMatches || !stateMatches
        )
        try cache.commit(
            batch: batch,
            locationKey: locationKey,
            rootKey: rootKey,
            childKey: childKey,
            source: .antigravity
        )
        return (true, facts)
    }

    // MARK: - Brain transcript

    private struct AntigravityTranscriptFile {
        let url: URL
        let conversationID: String
        let isFull: Bool
    }

    private struct AntigravitySourceSet {
        let databases: [URL]
        let transcripts: [AntigravityTranscriptFile]

        var childKeys: [String] {
            databases.map {
                StableKey.location($0, suffix: "child|antigravity")
            } + transcripts.map {
                StableKey.location($0.url, suffix: "child|antigravity")
            }
        }
    }

    private struct AntigravityBrainSession {
        let file: URL
        let conversationID: String
        let locationKey: String
        let records: [AntigravityBrainRecord]
        let recordsByStep: [Int64: AntigravityBrainRecord]
        let checkpoint: Checkpoint
        let replacesChild: Bool

        init(
            file: URL,
            conversationID: String,
            locationKey: String,
            records: [AntigravityBrainRecord],
            checkpoint: Checkpoint,
            replacesChild: Bool
        ) {
            self.file = file
            self.conversationID = conversationID
            self.locationKey = locationKey
            self.records = records
            self.recordsByStep = Dictionary(
                records.map { ($0.step, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            self.checkpoint = checkpoint
            self.replacesChild = replacesChild
        }
    }

    private struct AntigravityBrainRecord {
        let step: Int64
        let timestamp: Date
        var model: String
        let input: Int64
        let output: Int64
        let cached: Int64?
    }

    private struct AntigravityBrainRow {
        let step: Int64
        let type: String
        let status: String
        let timestamp: Date?
        let input: Int64?
        let output: Int64?
        let cacheRead: Int64?
        let cacheWrite: Int64?
        let model: String?
        let selectionModel: String?
    }

    private func readBrainTranscript(
        _ file: AntigravityTranscriptFile
    ) throws -> AntigravityBrainSession {
        let identity = try FileIdentity.read(file.url)
        let locationKey = StableKey.location(file.url, suffix: "agy-brain")
        let previous = try cache.checkpoint(for: locationKey) ?? .empty
        let validated = try FileCursor.validate(
            url: file.url,
            checkpoint: previous,
            identity: identity
        )
        let stateMatches = previous.state == Self.brainParserVersion
        let reset = validated.reset || !stateMatches
        let start = reset ? 0 : validated.offset

        var rows: [Int64: AntigravityBrainRow] = [:]
        var malformedLines = 0
        let endOffset = try scanBrainLines(url: file.url, startingAt: start) { line in
            guard let object = JSONValue.object(line),
                  let step = JSONValue.int64(object["step_index"]),
                  step >= 0 else {
                malformedLines += 1
                return
            }

            let type = (JSONValue.string(object["type"]) ?? "").uppercased()
            let status = (JSONValue.string(object["status"]) ?? "").uppercased()
            var invalidToken = false
            func token(_ key: String) -> Int64? {
                guard let raw = object[key] else { return nil }
                guard let value = JSONValue.int64(raw),
                      value >= 0,
                      value <= Self.maximumTokenValue else {
                    invalidToken = true
                    return nil
                }
                return value
            }
            let input = token("input_tokens")
            let output = token("output_tokens")
            let cacheRead = token("cache_read_tokens")
            let cacheWrite = token("cache_write_tokens")
            guard !invalidToken else {
                malformedLines += 1
                return
            }

            var selectionModel: String?
            if type == "USER_INPUT",
               let content = JSONValue.string(object["content"]) {
                selectionModel = modelSelection(from: content)
            }
            let model = JSONValue.nonEmptyString(object["model"])

            rows[step] = AntigravityBrainRow(
                step: step,
                type: type,
                status: status,
                timestamp: antigravityDate(object["created_at"]),
                input: input,
                output: output,
                cacheRead: cacheRead,
                cacheWrite: cacheWrite,
                model: model,
                selectionModel: selectionModel
            )
        }

        var currentModel: String?
        var records: [AntigravityBrainRecord] = []
        for row in rows.values.sorted(by: { $0.step < $1.step }) {
            if let selection = row.selectionModel {
                currentModel = selection
            }
            guard row.type == "PLANNER_RESPONSE", row.status == "DONE" else {
                continue
            }
            guard let timestamp = row.timestamp,
                  timestamp.timeIntervalSince1970 > 0 else {
                continue
            }

            let input = row.input ?? 0
            let output = row.output ?? 0
            let cached: Int64?
            if row.cacheRead == nil, row.cacheWrite == nil {
                cached = nil
            } else {
                let read = row.cacheRead ?? 0
                let write = row.cacheWrite ?? 0
                let (sum, overflow) = read.addingReportingOverflow(write)
                guard !overflow else { continue }
                cached = sum
            }
            guard input > 0 || output > 0 || (cached ?? 0) > 0 else {
                continue
            }

            let model = validBrainModel(row.model) ?? currentModel ?? "unknown"
            records.append(
                AntigravityBrainRecord(
                    step: row.step,
                    timestamp: timestamp,
                    model: model,
                    input: input,
                    output: output,
                    cached: cached
                )
            )
        }

        let checkpoint = Checkpoint(
            identity: identity.storageKey,
            offset: endOffset,
            anchorHash: try FileCursor.anchorHash(file.url, endingAt: endOffset),
            cursor: "",
            state: Self.brainParserVersion,
            diagnostic: malformedLines > 0
                ? "malformed_lines=\(malformedLines)"
                : nil
        )
        return AntigravityBrainSession(
            file: file.url,
            conversationID: file.conversationID,
            locationKey: locationKey,
            records: records,
            checkpoint: checkpoint,
            replacesChild: reset
        )
    }

    private func commitBrainSession(
        _ session: AntigravityBrainSession,
        facts: [Int64: AGYDatabaseFacts]
    ) throws {
        let childKey = StableKey.location(
            session.file,
            suffix: "child|antigravity"
        )
        let records = session.records.map { record -> NormalizedUsage in
            let fact = facts[record.step]
            let model = record.model == "unknown"
                ? (fact?.model ?? "unknown")
                : record.model
            let duration: Double? = fact?.durationSeconds.flatMap { value -> Double? in
                guard value.isFinite, value > 0 else { return nil }
                let milliseconds = value * 1_000
                return milliseconds.isFinite ? milliseconds : nil
            }
            return NormalizedUsage(
                source: .antigravity,
                stableID: agyStableID(
                    conversationID: session.conversationID,
                    step: record.step,
                    responseID: nil,
                    rowIndex: record.step,
                    recordIndex: 0
                ),
                provider: "google",
                model: StableKey.bounded(model, fallback: "unknown"),
                timestamp: record.timestamp,
                inputTokens: record.input,
                outputTokens: record.output,
                cachedInputTokens: record.cached,
                reasoningTokens: nil,
                durationMilliseconds: duration,
                speedTokens: record.output > 0 ? record.output : nil,
                speedBasis: duration == nil ? nil : SpeedBasis.antigravityGeneration,
                locationKey: session.locationKey
            )
        }
        let batch = ImportBatch(
            records: records,
            checkpoint: session.checkpoint,
            malformedLines: 0,
            replacesChild: session.replacesChild
        )
        try cache.commit(
            batch: batch,
            locationKey: session.locationKey,
            rootKey: rootKey,
            childKey: childKey,
            source: .antigravity
        )
    }

    /// Reads complete newline-terminated JSONL records and leaves a partial
    /// tail for the next refresh. The per-line cap is larger than the shared
    /// Codex cursor because a full planner response can contain a large
    /// content field. Oversized lines are dropped without retaining content.
    private func scanBrainLines(
        url: URL,
        startingAt offset: Int64,
        lineHandler: (Data) -> Void
    ) throws -> Int64 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))

        var buffer = Data()
        var consumed = offset
        var lastComplete = offset
        var discardingOversizedLine = false

        while true {
            let chunk = try handle.read(upToCount: FileCursor.chunkSize) ?? Data()
            if chunk.isEmpty { break }
            buffer.append(chunk)

            while let newline = buffer.firstIndex(of: 0x0a) {
                let lineEnd = buffer.index(after: newline)
                var lineData = Data(buffer[..<newline])
                if lineData.last == 0x0d { lineData.removeLast() }
                let lineEndOffset = consumed + Int64(lineEnd - buffer.startIndex)
                if discardingOversizedLine {
                    discardingOversizedLine = false
                } else if !lineData.isEmpty {
                    lineHandler(lineData)
                }
                consumed = lineEndOffset
                lastComplete = lineEndOffset
                buffer.removeSubrange(..<lineEnd)
            }

            if buffer.count > Self.maximumBrainLineBytes {
                consumed += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: false)
                discardingOversizedLine = true
            }
        }
        return lastComplete
    }

    private func modelSelection(from content: String) -> String? {
        guard let marker = content.range(of: "Model Selection") else {
            return nil
        }
        let rest = content[marker.upperBound...]
        guard let separator = rest.range(of: " to ") else {
            return nil
        }
        let tail = rest[separator.upperBound...]
        let end = tail.range(of: ". ")?.lowerBound
            ?? tail.range(of: "\n")?.lowerBound
            ?? tail.range(of: "`")?.lowerBound
            ?? tail.endIndex
        let model = tail[..<end]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !model.isEmpty, model.caseInsensitiveCompare("none") != .orderedSame else {
            return nil
        }
        return model
    }

    private func validBrainModel(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 256,
              trimmed.caseInsensitiveCompare("unknown") != .orderedSame,
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }) else {
            return nil
        }
        return trimmed
    }

    private func antigravityDate(_ value: Any?) -> Date? {
        if let date = JSONValue.dateFromRFC3339(value) {
            return date
        }
        guard let text = JSONValue.nonEmptyString(value) else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [
            .withInternetDateTime,
            .withFractionalSeconds,
            .withSpaceBetweenDateAndTime
        ]
        if let date = formatter.date(from: text) {
            return date
        }
        formatter.formatOptions = [
            .withInternetDateTime,
            .withSpaceBetweenDateAndTime
        ]
        if let date = formatter.date(from: text) {
            return date
        }
        return JSONValue.dateFromUnixMilliseconds(value)
    }

    // MARK: - Discovery

    private func antigravitySources(
        in root: URL
    ) throws -> AntigravitySourceSet {
        var roots = [root]
        let name = root.lastPathComponent.lowercased()
        if name == "conversations" || name == "brain" {
            roots.append(root.deletingLastPathComponent())
        }

        var seenRoots: Set<String> = []
        var databasePaths: Set<String> = []
        var transcriptByConversation: [String: AntigravityTranscriptFile] = [:]
        for candidate in roots {
            let standardized = candidate.standardizedFileURL
            guard seenRoots.insert(standardized.path).inserted else { continue }
            for database in antigravityDatabaseFiles(in: standardized) {
                databasePaths.insert(database.standardizedFileURL.path)
            }
            for transcript in antigravityTranscriptFiles(in: standardized) {
                if let existing = transcriptByConversation[transcript.conversationID] {
                    // `transcript_full.jsonl` is the superset; keep it when both
                    // variants exist for one conversation.
                    if existing.isFull || !transcript.isFull {
                        continue
                    }
                }
                transcriptByConversation[transcript.conversationID] = transcript
            }
        }

        return AntigravitySourceSet(
            databases: databasePaths.sorted().map { URL(fileURLWithPath: $0) },
            transcripts: transcriptByConversation.values.sorted {
                $0.conversationID < $1.conversationID
            }
        )
    }

    private func antigravityDatabaseFiles(in root: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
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

    private func antigravityTranscriptFiles(in root: URL) -> [AntigravityTranscriptFile] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey
            ],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        var files: [AntigravityTranscriptFile] = []
        for case let url as URL in enumerator {
            guard files.count < 10_000 else { break }
            let values = try? url.resourceValues(forKeys: [
                .isDirectoryKey,
                .isRegularFileKey,
                .isSymbolicLinkKey
            ])
            if values?.isSymbolicLink == true {
                if values?.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            let name = url.lastPathComponent
            guard name == "transcript_full.jsonl" || name == "transcript.jsonl" else {
                continue
            }
            guard values?.isRegularFile == true else {
                continue
            }
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.path.hasPrefix(canonicalRoot.path + "/") else {
                continue
            }
            let components = url.standardizedFileURL.pathComponents
            guard let generated = components.lastIndex(of: ".system_generated"),
                  generated > 1,
                  components[generated - 2].caseInsensitiveCompare("brain") == .orderedSame else {
                continue
            }
            let conversationID = components[generated - 1]
            guard !conversationID.isEmpty,
                  conversationID != ".",
                  conversationID != ".." else {
                continue
            }
            files.append(
                AntigravityTranscriptFile(
                    url: url,
                    conversationID: conversationID,
                    isFull: name == "transcript_full.jsonl"
                )
            )
        }
        return files
    }

    // MARK: - Legacy explicit exports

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

    // MARK: - Shared ids

    private func agyStableID(
        conversationID: String,
        step: Int64?,
        responseID: String?,
        rowIndex: Int64,
        recordIndex: Int
    ) -> String {
        if let step {
            return "agy:" + StableKey.hash("\(conversationID)|step|\(step)")
        }
        if let responseID, !responseID.isEmpty {
            // Preserve the pre-step-id stable id for rows that only have a
            // response id, so upgrades do not duplicate those rows.
            return "agy:" + StableKey.hash(responseID)
        }
        if recordIndex == 0 {
            return "agy:" + StableKey.hash("\(conversationID):\(rowIndex)")
        }
        return "agy:" + StableKey.hash(
            "\(conversationID):\(rowIndex):\(recordIndex)"
        )
    }

    private func localizedDescription(_ error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return String(describing: error)
    }
}

private struct AGYDatabaseFacts {
    var model: String?
    var durationSeconds: Double?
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
