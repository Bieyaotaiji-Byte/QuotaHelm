import Foundation

/// Importer for DeepSeek Harness session logs.
///
/// Supported public layouts (read-only):
/// - DSH: `<DSH_HOME>/sessions/<workspace>/<session-id>/session.vN.jsonl[.zstd]`
/// - DSH Next: the same `sessions/` layout under its configured data root
///   (Next shares `~/.dsh` by default; `DSH_DESKTOP_NEXT_HOME` only moves it).
///
/// The log is an append-only event stream. The header is one JSON line
/// (`type: "session"`, `version`, `id`, `createdAt`, `cwd`, optional lineage).
/// Every later line is `{type, seq, time, data}`. Token accounting lives in:
/// - `assistant/message.data.usage` (authoritative final),
/// - `assistant/message.data.stream[].chunk.usage` (fallback when the adapter
///   omitted the top-level usage),
/// - `assistant/attempt.data.stream[].chunk.usage` (failed/retried attempt),
/// - legacy `assistant/chunk.data.chunk.usage` (provisional streaming sample),
/// - `compaction/summary.data.usage` (separate summarization call).
///
/// `.jsonl.zstd` is a concatenation of independent, checksummed zstd frames,
/// not one zstd stream. Reading it with a one-shot decoder silently stops after
/// the header frame. This importer decodes every frame with `libzstd` (resolved
/// at runtime), bounds decompressed output, and never writes plaintext to disk.
///
/// Deduplication policy:
/// - One logical model call is keyed by `(session, turn, step, attempt)`.
///   A streaming usage chunk and the final assistant message for that call
///   share one stable id; the final message wins. Duplicate identical finals
///   are ignored. A started retry (`llm/retry-started`) is a new provider call
///   and gets its own `:r:<attempt>` id; previous attempts' bills are retained.
/// - Compaction usage is keyed by `(session, event time)` and never folded into
///   a step.
/// - Stable ids omit the file path and the DSH/DSH Next family on purpose:
///   the same session/turn/step copied to another root is one logical call.
///   `UsageCache` deduplicates both sources by that shared identity for
///   summaries and heatmaps. Child and checkpoint keys still include the
///   source so each configured root can update incrementally.
/// - Provider/model are recorded as route facts. DeepSeek is a provider view,
///   not a separate usage source; a DeepSeek request is never re-added under a
///   synthetic DeepSeek source.
///
/// The source parameter is intentionally passed in. `UsageSource` already has
/// `.dsh` and `.dshNext`; the parent integration owns wiring this importer into
/// `UsageStore`, and this file does not edit that enum or the store switch.
final class DSHUsageImporter {
    private let cache: UsageCache
    private let rootKey: String
    private let source: UsageSource

    private let maxFiles = 20_000

    init(cache: UsageCache, rootKey: String, source: UsageSource) {
        self.cache = cache
        self.rootKey = rootKey
        self.source = source
    }

    func refresh(directory: URL) async throws {
        let sessionsRoot = try resolveSessionsRoot(directory)
        let files = try sessionFiles(in: sessionsRoot)
        let childKeys = files.map {
            StableKey.location($0, suffix: "child|dsh|\(source.rawValue)")
        }
        try cache.activateChildren(rootKey: rootKey, source: source, childKeys: childKeys)

        guard !files.isEmpty else {
            throw UsageCoreError.unsupportedInput(
                source,
                directory,
                "no session.v*.jsonl[.zstd] logs were found under \(sessionsRoot.path)"
            )
        }

        var failures: [String] = []
        for file in files {
            await Task.yield()
            do {
                try await refresh(file: file)
            } catch {
                let message = localizedDescription(error)
                if !failures.contains(message), failures.count < 20 {
                    failures.append(message)
                }
            }
        }
        if !failures.isEmpty {
            throw UsageCoreError.partialRefresh(failures)
        }
    }

    func refresh(file: URL) async throws {
        guard DSHUsageImporter.isSessionLogName(file.lastPathComponent) else {
            throw UsageCoreError.unsupportedInput(
                source,
                file,
                "expected session.jsonl[.zstd] or session.vN.jsonl[.zstd]"
            )
        }

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let modifiedMilliseconds = Int64((modified * 1_000).rounded(.towardZero))
        let signature = "\(size)|\(modifiedMilliseconds)"
        let identity = try FileIdentity.read(file)
        let locationKey = StableKey.location(file, suffix: "importer|dsh|\(source.rawValue)")
        let childKey = StableKey.location(file, suffix: "child|dsh|\(source.rawValue)")
        try cache.activateChild(rootKey: rootKey, source: source, childKey: childKey)

        // The checkpoint is shared by every root that names this file. Include
        // the current root key in `state` so narrowing a directory root to the
        // file itself (or widening it back) re-reads and attaches the rows to
        // the newly active root instead of returning an empty batch.
        let completionState = "complete|v1|\(rootKey)"
        let previous = try cache.checkpoint(for: locationKey) ?? .empty
        if previous.identity == identity.storageKey,
           previous.cursor == signature,
           previous.state == completionState {
            return
        }

        let parsed = try DSHSessionParser.parse(url: file, source: source)
        // DSH logs are append-only. A normal append only adds/updates stable
        // ids, so it must not delete the sibling rows another active root owns.
        // A new inode or a shorter file is a replacement/truncation and does
        // replace the child's prior incarnation.
        let replacesChild = previous.identity != identity.storageKey
            || size < previous.offset
        let checkpoint = Checkpoint(
            identity: identity.storageKey,
            offset: size,
            anchorHash: "",
            cursor: signature,
            state: completionState,
            diagnostic: parsed.diagnostic
        )
        let batch = ImportBatch(
            records: parsed.records,
            checkpoint: checkpoint,
            malformedLines: parsed.malformedLines,
            replacesChild: replacesChild
        )
        try cache.commit(
            batch: batch,
            locationKey: locationKey,
            rootKey: rootKey,
            childKey: childKey,
            source: source
        )
    }

    // MARK: - Discovery

    private func resolveSessionsRoot(_ directory: URL) throws -> URL {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw UsageCoreError.locationMissing(source, directory)
        }
        if directory.lastPathComponent == "sessions" {
            return directory
        }
        let nested = directory.appendingPathComponent("sessions", isDirectory: true)
        var nestedIsDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: nested.path, isDirectory: &nestedIsDirectory),
           nestedIsDirectory.boolValue {
            return nested
        }
        return directory
    }

    private func sessionFiles(in root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true,
                  DSHUsageImporter.isSessionLogName(url.lastPathComponent) else {
                continue
            }
            guard files.count < maxFiles else {
                throw UsageCoreError.unsupportedInput(
                    source,
                    root,
                    "more than \(maxFiles) DSH session logs"
                )
            }
            files.append(url)
        }
        return files.sorted { $0.path < $1.path }
    }

    static func isSessionLogName(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower == "session.jsonl" || lower == "session.jsonl.zstd" || lower == "session.jsonl.zst" {
            return true
        }
        guard lower.hasPrefix("session.v"),
              let firstDot = lower.dropFirst("session.v".count).firstIndex(of: ".") else {
            return false
        }
        let version = lower[lower.index(lower.startIndex, offsetBy: "session.v".count)..<firstDot]
        guard !version.isEmpty, version.allSatisfy(\.isNumber) else { return false }
        let suffix = lower[firstDot...]
        return suffix == ".jsonl" || suffix == ".jsonl.zstd" || suffix == ".jsonl.zst"
    }

    private func localizedDescription(_ error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return String(describing: error)
    }
}

// MARK: - Parsing

struct DSHParseResult {
    var records: [NormalizedUsage]
    var malformedLines: Int
    var diagnostic: String?
}

private enum DSHSessionParser {
    static func parse(url: URL, source: UsageSource) throws -> DSHParseResult {
        let kind = try fileKind(url)
        let fold = DSHFold(url: url, source: source)
        let lineBuffer = DSHLineBuffer(parser: fold)

        var decodeStats: DSHZstd.DecodeStats?
        switch kind {
        case .plain:
            var thrown: Error?
            _ = try FileCursor.scan(url: url, startingAt: 0) { data, _ in
                guard thrown == nil else { return }
                do {
                    try lineBuffer.consume(line: data)
                } catch {
                    thrown = error
                }
            }
            if let thrown { throw thrown }
        case .zstd:
            decodeStats = try DSHZstd.decode(url: url) { chunk in
                try lineBuffer.consume(chunk)
            }
            try lineBuffer.finish()
        }

        let folded = try fold.finish()
        var diagnostics = folded.diagnosticParts
        if let decodeStats {
            if decodeStats.frames > 0 {
                diagnostics.append("zstd_frames=\(decodeStats.frames)")
            }
            if decodeStats.tornTail {
                diagnostics.append("torn_tail=1")
            }
        }
        if fold.malformedLines > 0 {
            diagnostics.append("malformed_lines=\(fold.malformedLines)")
        }
        return DSHParseResult(
            records: folded.records,
            malformedLines: fold.malformedLines,
            diagnostic: diagnostics.isEmpty ? nil : diagnostics.joined(separator: ";")
        )
    }

    private enum FileKind {
        case plain
        case zstd
    }

    private static func fileKind(_ url: URL) throws -> FileKind {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 4) ?? Data()
        if head.count == 4, head.elementsEqual(DSHZstd.magic) {
            return .zstd
        }
        // Some deployments write uncompressed JSONL under a `.jsonl.zstd`
        // name. Treat a non-magic file as plain UTF-8 JSONL rather than
        // guessing at a broken zstd stream.
        return .plain
    }
}

/// Delivers complete newline-terminated lines and enforces the repository's
/// existing 4 MiB line ceiling. A partial tail is held until the next refresh;
/// a live DSH log may be observed mid-append.
private final class DSHLineBuffer {
    private let parser: DSHFold
    private var buffer = Data()

    init(parser: DSHFold) {
        self.parser = parser
    }

    func consume(_ data: Data) throws {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0a) {
            var line = Data(buffer[..<newline])
            if line.last == 0x0d { line.removeLast() }
            let consumed = buffer.distance(from: buffer.startIndex, to: newline) + 1
            buffer.removeFirst(consumed)
            if !line.isEmpty {
                try parser.consume(line: line)
            }
        }
        if buffer.count > FileCursor.maxLineBytes {
            throw UsageCoreError.unsupportedSchema(
                parser.source,
                parser.url,
                "a JSONL line exceeds \(FileCursor.maxLineBytes) bytes"
            )
        }
    }

    func consume(line: Data) throws {
        guard !line.isEmpty else { return }
        try parser.consume(line: line)
    }

    func finish() throws {
        // A torn final line is not imported. The next refresh re-reads the
        // complete record once the append finishes.
        buffer.removeAll(keepingCapacity: false)
    }
}

// MARK: - Fold

private final class DSHFold {
    let source: UsageSource
    let url: URL

    private var header: DSHHeader?

    private struct StepKey: Hashable, Comparable {
        let turn: Int64
        let step: Int64

        static func < (lhs: StepKey, rhs: StepKey) -> Bool {
            lhs.turn == rhs.turn ? lhs.step < rhs.step : lhs.turn < rhs.turn
        }
    }

    private struct Route {
        var provider: String
        var model: String

        var known: Bool {
            provider != "unknown" || model != "unknown"
        }
    }

    private struct Usage {
        var input: Int64
        var output: Int64
        var cacheRead: Int64?
        var cacheWrite: Int64?
        var reasoning: Int64?

        var signature: String {
            [
                String(input),
                String(output),
                cacheRead.map(String.init) ?? "-",
                cacheWrite.map(String.init) ?? "-",
                reasoning.map(String.init) ?? "-"
            ].joined(separator: ":")
        }

        var hasTokens: Bool {
            input > 0 || output > 0 || (cacheRead ?? 0) > 0
                || (cacheWrite ?? 0) > 0 || (reasoning ?? 0) > 0
        }
    }

    private enum CandidateKind: Int {
        case streaming = 1
        case attempt = 2
        case final = 3
    }

    private struct Candidate {
        var usage: Usage
        var timeMilliseconds: Int64
        var eventSeq: Int64
        var kind: CandidateKind
        var route: Route
        var attempt: Int
    }

    private struct AttemptState {
        var provisional: Candidate?
        var settled: Candidate?
        var hasAuthoritativeFinal = false
    }

    private struct StepState {
        var startMilliseconds: Int64?
        var attempts: [Int: AttemptState] = [:]
    }

    private struct PendingRecord {
        var stableID: String
        var provider: String
        var model: String
        var timestamp: Date
        var inputTokens: Int64
        var outputTokens: Int64
        var cachedInputTokens: Int64?
        var reasoningTokens: Int64?
        var durationMilliseconds: Double?
        var speedTokens: Int64?
        var speedBasis: String?
        var eventSeq: Int64
        var rank: Int

    }

    private var lastSeq: Int64 = -1
    private var seenSeqs = Set<Int64>()
    private var currentRoute: Route?
    private var selectedRoute: Route?
    private var retryOrdinal: [StepKey: Int] = [:]
    private var openSteps: [StepKey: StepState] = [:]
    private var compactionIDs = Set<String>()
    private var pending: [PendingRecord] = []
    private var keepFromSeq: Int64?
    private var sawInheritedMarker = false

    private(set) var malformedLines = 0
    private var duplicateFinals = 0
    private var conflictingFinals = 0
    private var lateChunks = 0
    private var duplicateSeqs = 0
    private var openStepsAtEOF = 0
    private var inheritedDropped = 0
    private var outOfOrderSeqs = 0

    private let maxEvents = 2_000_000

    init(url: URL, source: UsageSource) {
        self.url = url
        self.source = source
    }

    func consume(line: Data) throws {
        if header == nil {
            let decoded = try decodeHeader(line, source: source, url: url)
            header = decoded
            if decoded.version == 0, let seedLength = decoded.seedLength, seedLength > 0 {
                keepFromSeq = seedLength
            }
            return
        }
        try consumeEvent(line)
    }

    func finish() throws -> (records: [NormalizedUsage], diagnosticParts: [String]) {
        guard let header else {
            throw UsageCoreError.unsupportedSchema(
                source,
                url,
                "missing DSH session header"
            )
        }
        if header.isSeeded && header.version >= 3 && !sawInheritedMarker {
            throw UsageCoreError.unsupportedSchema(
                source,
                url,
                "seeded session has no inherited session/end-seed marker; refusing to double-count the parent prefix"
            )
        }
        if header.isSeeded && header.version == 0 && (header.seedLength ?? 0) <= 0 {
            throw UsageCoreError.unsupportedSchema(
                source,
                url,
                "v0 seeded session has no valid seedLength"
            )
        }

        for key in openSteps.keys.sorted() {
            if let state = openSteps[key], !state.attempts.isEmpty {
                openStepsAtEOF += 1
            }
            flush(step: key)
        }

        var winners: [String: PendingRecord] = [:]
        for record in pending {
            if let keepFromSeq, record.eventSeq < keepFromSeq {
                inheritedDropped += 1
                continue
            }
            if let current = winners[record.stableID] {
                if record.rank > current.rank
                    || (record.rank == current.rank && record.eventSeq > current.eventSeq) {
                    winners[record.stableID] = record
                }
            } else {
                winners[record.stableID] = record
            }
        }

        let records = winners.values
            .sorted {
                if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
                return $0.stableID < $1.stableID
            }
            .map {
                NormalizedUsage(
                    source: source,
                    stableID: $0.stableID,
                    provider: $0.provider,
                    model: $0.model,
                    timestamp: $0.timestamp,
                    inputTokens: $0.inputTokens,
                    outputTokens: $0.outputTokens,
                    cachedInputTokens: $0.cachedInputTokens,
                    reasoningTokens: $0.reasoningTokens,
                    durationMilliseconds: $0.durationMilliseconds,
                    speedTokens: $0.speedTokens,
                    speedBasis: $0.speedBasis,
                    locationKey: ""
                )
            }

        var parts: [String] = []
        if duplicateFinals > 0 { parts.append("duplicate_finals=\(duplicateFinals)") }
        if conflictingFinals > 0 { parts.append("conflicting_finals=\(conflictingFinals)") }
        if lateChunks > 0 { parts.append("late_chunks=\(lateChunks)") }
        if duplicateSeqs > 0 { parts.append("duplicate_seqs=\(duplicateSeqs)") }
        if outOfOrderSeqs > 0 { parts.append("out_of_order_seqs=\(outOfOrderSeqs)") }
        if openStepsAtEOF > 0 { parts.append("open_steps_at_eof=\(openStepsAtEOF)") }
        if inheritedDropped > 0 { parts.append("inherited_records=\(inheritedDropped)") }
        return (records, parts)
    }

    private var sessionID: String { header?.id ?? "" }
    private var version: Int64 { header?.version ?? 0 }
    private var isSeeded: Bool { header?.isSeeded ?? false }
    private var seedLength: Int64? { header?.seedLength }

    // MARK: - Events

    private func consumeEvent(_ line: Data) throws {
        guard let object = JSONValue.object(line),
              let type = JSONValue.string(object["type"]),
              let seq = JSONValue.int64(object["seq"]),
              let time = JSONValue.int64(object["time"]),
              time > 0 else {
            malformedLines += 1
            return
        }
        guard seq >= 0 else {
            malformedLines += 1
            return
        }
        if seenSeqs.contains(seq) {
            duplicateSeqs += 1
            return
        }
        guard seenSeqs.count < maxEvents else {
            throw UsageCoreError.unsupportedSchema(
                source,
                url,
                "more than \(maxEvents) events"
            )
        }
        if seq < lastSeq {
            outOfOrderSeqs += 1
            return
        }
        lastSeq = seq
        seenSeqs.insert(seq)

        let data = JSONValue.object(object["data"]) ?? [:]
        switch type {
        case "request/context":
            updateRoute(from: data)
        case "model/selection":
            if let route = route(from: data) {
                selectedRoute = route
                currentRoute = route
            }
        case "step/start":
            if let key = stepKey(from: data) {
                var state = openSteps[key] ?? StepState()
                if state.startMilliseconds == nil {
                    state.startMilliseconds = time
                }
                openSteps[key] = state
            } else {
                malformedLines += 1
            }
        case "step/end":
            if let key = stepKey(from: data) {
                flush(step: key)
            } else {
                malformedLines += 1
            }
        case "turn/end":
            if let turn = JSONValue.int64(data["turn"]) {
                for key in openSteps.keys.filter({ $0.turn == turn }).sorted() {
                    flush(step: key)
                }
            }
        case "llm/retry-started":
            guard let key = stepKey(from: data) else {
                malformedLines += 1
                return
            }
            retryOrdinal[key, default: 0] += 1
            if openSteps[key] == nil {
                openSteps[key] = StepState()
            }
        case "assistant/chunk":
            consumeChunk(data: data, time: time, seq: seq)
        case "assistant/message":
            consumeMessage(data: data, time: time, seq: seq)
        case "assistant/attempt":
            consumeAttempt(data: data, time: time, seq: seq)
        case "compaction/summary":
            consumeCompaction(data: data, time: time, seq: seq)
        case "session/end-seed":
            if (data["inherited"] as? Bool) == true {
                sawInheritedMarker = true
                keepFromSeq = max(keepFromSeq ?? seq, seq)
            }
        default:
            break
        }
    }

    private func consumeChunk(data: [String: Any], time: Int64, seq: Int64) {
        guard let key = stepKey(from: data),
              let chunk = JSONValue.object(data["chunk"]),
              JSONValue.string(chunk["type"]) == "usage",
              let usage = usage(from: JSONValue.object(chunk["usage"]) ?? [:]) else {
            return
        }
        let attempt = retryOrdinal[key, default: 0]
        var state = openSteps[key] ?? StepState()
        var attemptState = state.attempts[attempt] ?? AttemptState()
        if attemptState.hasAuthoritativeFinal {
            lateChunks += 1
            return
        }
        attemptState.provisional = Candidate(
            usage: usage,
            timeMilliseconds: time,
            eventSeq: seq,
            kind: .streaming,
            route: currentRoute ?? selectedRoute ?? Route(provider: "unknown", model: "unknown"),
            attempt: attempt
        )
        state.attempts[attempt] = attemptState
        openSteps[key] = state
    }

    private func consumeMessage(data: [String: Any], time: Int64, seq: Int64) {
        guard let key = stepKey(from: data) else {
            malformedLines += 1
            return
        }
        let message = JSONValue.object(data["message"]) ?? [:]
        let messageSource = JSONValue.object(message["source"]) ?? [:]
        let route = route(from: messageSource) ?? currentRoute ?? selectedRoute
            ?? Route(provider: "unknown", model: "unknown")
        if route.known { currentRoute = route }

        let parsedUsage: Usage
        if let topLevel = usage(from: JSONValue.object(data["usage"]) ?? [:]) {
            parsedUsage = topLevel
        } else if let streamed = usage(fromStream: data["stream"]) {
            parsedUsage = streamed
        } else {
            return
        }

        let attempt = retryOrdinal[key, default: 0]
        var state = openSteps[key] ?? StepState()
        var attemptState = state.attempts[attempt] ?? AttemptState()
        let candidate = Candidate(
            usage: parsedUsage,
            timeMilliseconds: time,
            eventSeq: seq,
            kind: .final,
            route: route,
            attempt: attempt
        )
        if attemptState.hasAuthoritativeFinal {
            if attemptState.settled?.usage.signature == parsedUsage.signature {
                duplicateFinals += 1
            } else {
                conflictingFinals += 1
                attemptState.settled = candidate
            }
        } else {
            attemptState.settled = candidate
            attemptState.hasAuthoritativeFinal = true
            attemptState.provisional = nil
        }
        state.attempts[attempt] = attemptState
        openSteps[key] = state
    }

    private func consumeAttempt(data: [String: Any], time: Int64, seq: Int64) {
        guard let key = stepKey(from: data),
              let usage = usage(fromStream: data["stream"]) else {
            return
        }
        let attempt = retryOrdinal[key, default: 0]
        var state = openSteps[key] ?? StepState()
        var attemptState = state.attempts[attempt] ?? AttemptState()
        guard !attemptState.hasAuthoritativeFinal else { return }
        attemptState.settled = Candidate(
            usage: usage,
            timeMilliseconds: time,
            eventSeq: seq,
            kind: .attempt,
            route: currentRoute ?? selectedRoute ?? Route(provider: "unknown", model: "unknown"),
            attempt: attempt
        )
        state.attempts[attempt] = attemptState
        openSteps[key] = state
    }

    private func consumeCompaction(data: [String: Any], time: Int64, seq: Int64) {
        guard let usage = usage(from: JSONValue.object(data["usage"]) ?? [:]) else {
            return
        }
        let route = route(from: data) ?? currentRoute ?? selectedRoute
            ?? Route(provider: "unknown", model: "unknown")
        let stableID = "dsh:\(sessionID):c:\(time)"
        guard compactionIDs.insert(stableID).inserted else { return }
        append(
            stableID: stableID,
            usage: usage,
            route: route,
            time: time,
            eventSeq: seq,
            attempt: 0,
            kind: .final,
            stepStart: nil
        )
    }

    // MARK: - Flush / record construction

    private func flush(step key: StepKey) {
        guard let state = openSteps.removeValue(forKey: key) else { return }
        for attempt in state.attempts.keys.sorted() {
            guard let attemptState = state.attempts[attempt] else { continue }
            let candidate = attemptState.settled ?? attemptState.provisional
            guard let candidate, candidate.usage.hasTokens else { continue }
            let suffix = attempt == 0 ? "" : ":r:\(attempt)"
            let stableID = "dsh:\(sessionID):\(key.turn):\(key.step)\(suffix)"
            append(
                stableID: stableID,
                usage: candidate.usage,
                route: candidate.route,
                time: candidate.timeMilliseconds,
                eventSeq: candidate.eventSeq,
                attempt: attempt,
                kind: candidate.kind,
                stepStart: state.startMilliseconds
            )
        }
    }

    private func append(
        stableID: String,
        usage: Usage,
        route: Route,
        time: Int64,
        eventSeq: Int64,
        attempt: Int,
        kind: CandidateKind,
        stepStart: Int64?
    ) {
        guard time > 0 else { return }
        let reasoning = usage.reasoning
        let visibleOutput: Int64
        if let reasoning, reasoning > 0, reasoning < usage.output {
            visibleOutput = usage.output - reasoning
        } else if let reasoning, reasoning >= usage.output {
            visibleOutput = 0
        } else {
            visibleOutput = usage.output
        }

        var cached: Int64?
        switch (usage.cacheRead, usage.cacheWrite) {
        case let (read?, write?):
            let (sum, overflow) = read.addingReportingOverflow(write)
            guard !overflow else { return }
            cached = sum
        case let (read?, nil):
            cached = read
        case let (nil, write?):
            cached = write
        case (nil, nil):
            cached = nil
        }

        let duration: Double?
        if kind != .streaming,
           let stepStart,
           time > stepStart {
            duration = Double(time - stepStart)
        } else {
            duration = nil
        }
        let speedTokens: Int64?
        if duration != nil, usage.output > 0 {
            speedTokens = usage.output
        } else {
            speedTokens = nil
        }
        let timestamp = Date(timeIntervalSince1970: Double(time) / 1_000)
        guard timestamp.timeIntervalSince1970.isFinite else { return }

        pending.append(
            PendingRecord(
                stableID: stableID,
                provider: StableKey.bounded(route.provider, fallback: "unknown"),
                model: StableKey.bounded(route.model, fallback: "unknown"),
                timestamp: timestamp,
                inputTokens: usage.input,
                outputTokens: visibleOutput,
                cachedInputTokens: cached,
                reasoningTokens: reasoning,
                durationMilliseconds: duration,
                speedTokens: speedTokens,
                speedBasis: duration == nil
                    ? nil
                    : "generated_tokens/sum(duration_seconds); basis=dsh_step_model_span",
                eventSeq: eventSeq,
                rank: kind.rawValue
            )
        )
    }

    // MARK: - Field parsing

    private func stepKey(from data: [String: Any]) -> StepKey? {
        guard let turn = JSONValue.int64(data["turn"]),
              let step = JSONValue.int64(data["step"]),
              turn >= 0,
              step >= 0 else {
            return nil
        }
        return StepKey(turn: turn, step: step)
    }

    private func updateRoute(from data: [String: Any]) {
        guard let route = route(from: data) else { return }
        currentRoute = route
    }

    private func route(from data: [String: Any]) -> Route? {
        let provider = JSONValue.nonEmptyString(data["provider"])
        let model = JSONValue.nonEmptyString(data["model"])
        guard provider != nil || model != nil else { return nil }
        return Route(
            provider: provider ?? "unknown",
            model: model ?? "unknown"
        )
    }

    private func usage(from data: [String: Any]) -> Usage? {
        guard !data.isEmpty else { return nil }
        guard let input = JSONValue.int64(data["inputTokens"] ?? data["input_tokens"]),
              let output = JSONValue.int64(data["outputTokens"] ?? data["output_tokens"]),
              input >= 0,
              output >= 0 else {
            return nil
        }

        let cacheReadRaw = JSONValue.int64(data["cacheReadTokens"] ?? data["cache_read_tokens"])
        let cacheWriteRaw = JSONValue.int64(data["cacheWriteTokens"] ?? data["cache_write_tokens"])
        let reasoningRaw = JSONValue.int64(data["reasoningTokens"] ?? data["reasoning_tokens"])
        if let cacheReadRaw, cacheReadRaw < 0 { return nil }
        if let cacheWriteRaw, cacheWriteRaw < 0 { return nil }
        if let reasoningRaw, reasoningRaw < 0 { return nil }

        return Usage(
            input: input,
            output: output,
            cacheRead: cacheReadRaw,
            cacheWrite: cacheWriteRaw,
            reasoning: reasoningRaw
        )
    }

    private func usage(fromStream stream: Any?) -> Usage? {
        guard let records = stream as? [[String: Any]] else { return nil }
        for record in records.reversed() {
            let type = JSONValue.string(record["type"])
            if type == "usage",
               let usage = usage(from: JSONValue.object(record["usage"]) ?? [:]) {
                return usage
            }
            if type == "chunk",
               let chunk = JSONValue.object(record["chunk"]),
               JSONValue.string(chunk["type"]) == "usage",
               let usage = usage(from: JSONValue.object(chunk["usage"]) ?? [:]) {
                return usage
            }
        }
        return nil
    }
}

// MARK: - Header

private struct DSHHeader {
    var id: String
    var version: Int64
    var isSeeded: Bool
    var seedLength: Int64?
}

private func decodeHeader(_ line: Data, source: UsageSource, url: URL) throws -> DSHHeader {
    guard let object = JSONValue.object(line),
          JSONValue.string(object["type"]) == "session",
          let version = JSONValue.int64(object["version"]),
          let id = JSONValue.nonEmptyString(object["id"]) else {
        throw UsageCoreError.unsupportedSchema(
            source,
            url,
            "first line is not a DSH session header"
        )
    }
    guard [0, 3, 4].contains(version) else {
        throw UsageCoreError.unsupportedSchema(
            source,
            url,
            "unsupported DSH session format version \(version); supported versions are 0, 3, and 4"
        )
    }
    let isSeeded = (object["isSeeded"] as? Bool) ?? false
    let seedLength = JSONValue.int64(object["seedLength"])
    return DSHHeader(
        id: id,
        version: version,
        isSeeded: isSeeded,
        seedLength: seedLength
    )
}
