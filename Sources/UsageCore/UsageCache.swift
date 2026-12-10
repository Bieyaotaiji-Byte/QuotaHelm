import Foundation

struct RootDescriptor: Sendable {
    let key: String
    let source: UsageSource
}

final class UsageCache {
    private let connection: SQLiteConnection

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("usage-core.sqlite3")
        self.connection = try SQLiteConnection.openCache(at: databaseURL)
        try connection.execute("PRAGMA journal_mode = WAL")
        try connection.execute("PRAGMA synchronous = NORMAL")
        try connection.execute(
            """
            CREATE TABLE IF NOT EXISTS usage_record_instances (
                source TEXT NOT NULL,
                stable_id TEXT NOT NULL,
                root_key TEXT NOT NULL,
                child_key TEXT NOT NULL,
                provider TEXT NOT NULL,
                model TEXT NOT NULL,
                timestamp REAL NOT NULL,
                input_tokens INTEGER NOT NULL,
                output_tokens INTEGER NOT NULL,
                cached_input_tokens INTEGER,
                reasoning_tokens INTEGER,
                duration_ms REAL,
                speed_tokens INTEGER,
                speed_basis TEXT,
                updated_at REAL NOT NULL,
                PRIMARY KEY (source, stable_id, root_key, child_key)
            );
            CREATE INDEX IF NOT EXISTS usage_instances_since
                ON usage_record_instances(timestamp, source, stable_id);
            CREATE INDEX IF NOT EXISTS usage_instances_child
                ON usage_record_instances(source, child_key);
            CREATE TABLE IF NOT EXISTS active_roots (
                root_key TEXT PRIMARY KEY,
                source TEXT NOT NULL,
                active INTEGER NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS location_children (
                root_key TEXT NOT NULL,
                child_key TEXT NOT NULL,
                source TEXT NOT NULL,
                active INTEGER NOT NULL,
                updated_at REAL NOT NULL,
                PRIMARY KEY (root_key, child_key)
            );
            CREATE INDEX IF NOT EXISTS location_children_child
                ON location_children(source, child_key, active);
            CREATE TABLE IF NOT EXISTS checkpoints (
                location_key TEXT PRIMARY KEY,
                source TEXT NOT NULL,
                identity TEXT NOT NULL,
                offset INTEGER NOT NULL,
                anchor_hash TEXT NOT NULL,
                cursor TEXT NOT NULL,
                state TEXT NOT NULL,
                diagnostic TEXT,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS codex_session_highwater (
                session_id TEXT PRIMARY KEY,
                state TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            """
        )
        try migrateDerivedCaches()
    }

    /// Versioned repair of data this cache itself derived. Source logs and
    /// application databases are untouched; only rebuildable cache state is
    /// cleared so the next refresh re-derives it under the current rules:
    /// - every importer gets a fresh checkpoint (an old Codex checkpoint could
    ///   sit inside a discarded oversized line, and old speed rows were derived
    ///   with the previous duration rules);
    /// - Codex records and session watermarks are dropped because their
    ///   positional ids and continuation baselines depend on the old scan state
    ///   and cannot be repaired by upsert alone.
    private func migrateDerivedCaches() throws {
        let statement = try connection.prepare("PRAGMA user_version")
        _ = try statement.step()
        let version = statement.int64(at: 0)
        guard version < 2 else { return }
        try connection.transaction {
            try connection.execute("DELETE FROM checkpoints")
            try connection.execute(
                "DELETE FROM usage_record_instances WHERE source = 'codex'"
            )
            try connection.execute("DELETE FROM codex_session_highwater")
            try connection.execute("PRAGMA user_version = 2")
        }
    }

    func setActiveRoots(_ roots: [RootDescriptor]) throws {
        try connection.transaction {
            try connection.execute("UPDATE active_roots SET active = 0")
            let statement = try connection.prepare(
                """
                INSERT INTO active_roots(root_key, source, active, updated_at)
                VALUES (?1, ?2, 1, ?3)
                ON CONFLICT(root_key) DO UPDATE SET
                    source = excluded.source,
                    active = 1,
                    updated_at = excluded.updated_at
                """
            )
            let now = Date().timeIntervalSince1970
            for root in roots {
                try statement.reset()
                try statement.bind(root.key, at: 1)
                try statement.bind(root.source.rawValue, at: 2)
                try statement.bind(now, at: 3)
                _ = try statement.step()
            }
        }
    }

    func activateChild(rootKey: String, source: UsageSource, childKey: String) throws {
        let check = try connection.prepare(
            "SELECT active FROM location_children WHERE root_key = ?1 AND child_key = ?2"
        )
        try check.bind(rootKey, at: 1)
        try check.bind(childKey, at: 2)
        if try check.step(), check.int64(at: 0) == 1 {
            return
        }
        let statement = try connection.prepare(
            """
            INSERT INTO location_children(root_key, child_key, source, active, updated_at)
            VALUES (?1, ?2, ?3, 1, ?4)
            ON CONFLICT(root_key, child_key) DO UPDATE SET
                source = excluded.source,
                active = 1,
                updated_at = excluded.updated_at
            """
        )
        try statement.bind(rootKey, at: 1)
        try statement.bind(childKey, at: 2)
        try statement.bind(source.rawValue, at: 3)
        try statement.bind(Date().timeIntervalSince1970, at: 4)
        _ = try statement.step()
    }

    /// A successful directory scan replaces the exact child set. Unchanged children
    /// are left untouched so a steady-state refresh performs one read, not N writes.
    func activateChildren(rootKey: String, source: UsageSource, childKeys: [String]) throws {
        let activeStatement = try connection.prepare(
            "SELECT child_key FROM location_children WHERE root_key = ?1 AND active = 1"
        )
        try activeStatement.bind(rootKey, at: 1)
        var existing: Set<String> = []
        while try activeStatement.step() {
            if let key = activeStatement.string(at: 0) {
                existing.insert(key)
            }
        }

        let wanted = Set(childKeys)
        let added = wanted.subtracting(existing)
        let removed = existing.subtracting(wanted)
        guard !added.isEmpty || !removed.isEmpty else { return }

        try connection.transaction {
            let deactivate = try connection.prepare(
                "UPDATE location_children SET active = 0, updated_at = ?2 WHERE root_key = ?1 AND child_key = ?3"
            )
            let upsert = try connection.prepare(
                """
                INSERT INTO location_children(root_key, child_key, source, active, updated_at)
                VALUES (?1, ?2, ?3, 1, ?4)
                ON CONFLICT(root_key, child_key) DO UPDATE SET
                    source = excluded.source,
                    active = 1,
                    updated_at = excluded.updated_at
                """
            )
            let now = Date().timeIntervalSince1970
            for child in removed {
                try deactivate.reset()
                try deactivate.bind(rootKey, at: 1)
                try deactivate.bind(now, at: 2)
                try deactivate.bind(child, at: 3)
                _ = try deactivate.step()
            }
            for child in added {
                try upsert.reset()
                try upsert.bind(rootKey, at: 1)
                try upsert.bind(child, at: 2)
                try upsert.bind(source.rawValue, at: 3)
                try upsert.bind(now, at: 4)
                _ = try upsert.step()
            }
        }
    }

    func checkpoint(for locationKey: String) throws -> Checkpoint? {
        let statement = try connection.prepare(
            """
            SELECT identity, offset, anchor_hash, cursor, state, diagnostic
            FROM checkpoints WHERE location_key = ?1
            """
        )
        try statement.bind(locationKey, at: 1)
        guard try statement.step() else { return nil }
        return Checkpoint(
            identity: statement.string(at: 0) ?? "",
            offset: statement.int64(at: 1),
            anchorHash: statement.string(at: 2) ?? "",
            cursor: statement.string(at: 3) ?? "",
            state: statement.string(at: 4) ?? "",
            diagnostic: statement.string(at: 5)
        )
    }

    func codexSessionHighWater(_ sessionID: String) throws -> String? {
        let statement = try connection.prepare(
            "SELECT state FROM codex_session_highwater WHERE session_id = ?1"
        )
        try statement.bind(sessionID, at: 1)
        return try statement.step() ? statement.string(at: 0) : nil
    }

    func saveCodexSessionHighWater(_ state: String, sessionID: String) throws {
        let statement = try connection.prepare(
            """
            INSERT INTO codex_session_highwater(session_id, state, updated_at)
            VALUES (?1, ?2, ?3)
            ON CONFLICT(session_id) DO UPDATE SET
                state = excluded.state,
                updated_at = excluded.updated_at
            """
        )
        try statement.bind(sessionID, at: 1)
        try statement.bind(state, at: 2)
        try statement.bind(Date().timeIntervalSince1970, at: 3)
        _ = try statement.step()
    }

    func commit(
        batch: ImportBatch,
        locationKey: String,
        rootKey: String,
        childKey: String,
        source: UsageSource
    ) throws {
        try connection.transaction {
            if batch.replacesChild {
                // The file at this child path was replaced or truncated. Its old
                // records are stale regardless of which root imported them; the
                // delete, the new rows, and the new checkpoint share one
                // transaction so a failed read never splits a file incarnation.
                let delete = try connection.prepare(
                    "DELETE FROM usage_record_instances WHERE source = ?1 AND child_key = ?2"
                )
                try delete.bind(source.rawValue, at: 1)
                try delete.bind(childKey, at: 2)
                _ = try delete.step()
            }
            let upsert = try connection.prepare(
                """
                INSERT INTO usage_record_instances (
                    source, stable_id, root_key, child_key, provider, model, timestamp,
                    input_tokens, output_tokens, cached_input_tokens, reasoning_tokens,
                    duration_ms, speed_tokens, speed_basis, updated_at
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)
                ON CONFLICT(source, stable_id, root_key, child_key) DO UPDATE SET
                    provider = excluded.provider,
                    model = excluded.model,
                    timestamp = excluded.timestamp,
                    input_tokens = excluded.input_tokens,
                    output_tokens = excluded.output_tokens,
                    cached_input_tokens = excluded.cached_input_tokens,
                    reasoning_tokens = excluded.reasoning_tokens,
                    duration_ms = excluded.duration_ms,
                    speed_tokens = excluded.speed_tokens,
                    speed_basis = excluded.speed_basis,
                    updated_at = excluded.updated_at
                """
            )
            let now = Date().timeIntervalSince1970
            for record in batch.records {
                guard record.inputTokens >= 0, record.outputTokens >= 0,
                      (record.cachedInputTokens ?? 0) >= 0,
                      (record.reasoningTokens ?? 0) >= 0,
                      record.timestamp.timeIntervalSince1970.isFinite else {
                    throw UsageCoreError.invalidStoredValue("negative or non-finite usage")
                }
                try upsert.reset()
                try upsert.bind(record.source.rawValue, at: 1)
                try upsert.bind(record.stableID, at: 2)
                try upsert.bind(rootKey, at: 3)
                try upsert.bind(childKey, at: 4)
                try upsert.bind(record.provider, at: 5)
                try upsert.bind(record.model, at: 6)
                try upsert.bind(record.timestamp.timeIntervalSince1970, at: 7)
                try upsert.bind(record.inputTokens, at: 8)
                try upsert.bind(record.outputTokens, at: 9)
                try upsert.bind(record.cachedInputTokens, at: 10)
                try upsert.bind(record.reasoningTokens, at: 11)
                try upsert.bind(record.durationMilliseconds, at: 12)
                try upsert.bind(record.speedTokens, at: 13)
                try upsert.bind(record.speedBasis, at: 14)
                try upsert.bind(now, at: 15)
                _ = try upsert.step()
            }
            try saveCheckpoint(
                batch.checkpoint,
                locationKey: locationKey,
                source: source,
                malformedLines: batch.malformedLines
            )
        }
    }

    func summaries(since: Date) throws -> [UsageSummary] {
        let winners = try deduplicatedRecords(since: since)

        struct Aggregate {
            var source: UsageSource
            var provider: String
            var model: String
            var requests: Int = 0
            var input: Int64 = 0
            var output: Int64 = 0
            var cached: Int64 = 0
            var cachedKnown = true
            var reasoning: Int64 = 0
            var reasoningKnown = true
            var speedTokens: Int64 = 0
            var durationMilliseconds: Double = 0
            var speedSamples = 0
            var bases: Set<String> = []
        }

        var aggregates: [String: Aggregate] = [:]
        for snapshot in winners {
            guard let source = UsageSource(rawValue: snapshot.source) else { continue }
            let key = "\(snapshot.source)|\(snapshot.provider)|\(snapshot.model)"
            var aggregate = aggregates[key] ?? Aggregate(
                source: source,
                provider: snapshot.provider,
                model: snapshot.model
            )
            aggregate.requests = try checkedCountAdd(aggregate.requests, 1)
            aggregate.input = try checkedAdd(aggregate.input, snapshot.inputTokens)
            aggregate.output = try checkedAdd(aggregate.output, snapshot.outputTokens)
            if let cached = snapshot.cachedInputTokens {
                if aggregate.cachedKnown { aggregate.cached = try checkedAdd(aggregate.cached, cached) }
            } else {
                aggregate.cachedKnown = false
            }
            if let reasoning = snapshot.reasoningTokens {
                if aggregate.reasoningKnown {
                    aggregate.reasoning = try checkedAdd(aggregate.reasoning, reasoning)
                }
            } else {
                aggregate.reasoningKnown = false
            }
            if let duration = snapshot.durationMilliseconds,
               verifyDuration(duration),
               let tokens = snapshot.speedTokens,
               tokens > 0 {
                aggregate.speedTokens = try checkedAdd(aggregate.speedTokens, tokens)
                let nextDuration = aggregate.durationMilliseconds + duration
                guard nextDuration.isFinite, nextDuration > 0 else {
                    throw UsageCoreError.numericOverflow
                }
                aggregate.durationMilliseconds = nextDuration
                aggregate.speedSamples = try checkedCountAdd(aggregate.speedSamples, 1)
                if let basis = snapshot.speedBasis, !basis.isEmpty {
                    aggregate.bases.insert(basis)
                }
            }
            aggregates[key] = aggregate
        }

        return aggregates.values.map { aggregate in
            let speed: Double?
            if aggregate.speedSamples > 0,
               aggregate.durationMilliseconds > 0,
               aggregate.bases.count <= 1 {
                speed = Double(aggregate.speedTokens) / (aggregate.durationMilliseconds / 1_000)
            } else {
                speed = nil
            }
            let speedBasis: String?
            if aggregate.speedSamples == 0 {
                speedBasis = nil
            } else if aggregate.bases.count == 1 {
                speedBasis = aggregate.bases.first
            } else if aggregate.bases.count > 1 {
                speedBasis = "no combined rate across basis=(\(aggregate.bases.sorted().joined(separator: "|")))"
            } else {
                speedBasis = "generated_tokens/sum(duration_seconds)"
            }
            return UsageSummary(
                source: aggregate.source,
                provider: aggregate.provider,
                model: aggregate.model,
                requests: aggregate.requests,
                inputTokens: aggregate.input,
                outputTokens: aggregate.output,
                cachedInputTokens: aggregate.cachedKnown ? aggregate.cached : nil,
                reasoningTokens: aggregate.reasoningKnown ? aggregate.reasoning : nil,
                outputTokensPerSecond: speed,
                speedSamples: aggregate.speedSamples,
                speedBasis: speedBasis
            )
        }.sorted {
            if $0.source.rawValue != $1.source.rawValue {
                return $0.source.rawValue < $1.source.rawValue
            }
            if $0.provider != $1.provider { return $0.provider < $1.provider }
            return $0.model < $1.model
        }
    }

    /// Request counts per local calendar day for one source. It uses the same
    /// active-root join and request identity selection as
    /// `summaries(since:)`, so a record imported under several roots is counted
    /// once here too. Bucketing goes through the caller's calendar, which is
    /// what makes DST days and local midnight correct.
    func dailyRequestCounts(
        source: UsageSource,
        since: Date,
        calendar: Calendar
    ) throws -> [UsageDailyRequestCount] {
        let winners = try deduplicatedRecords(since: since)
        var counts: [Date: Int] = [:]
        for snapshot in winners where snapshot.source == source.rawValue {
            let day = calendar.startOfDay(for: Date(timeIntervalSince1970: snapshot.timestamp))
            counts[day] = try checkedCountAdd(counts[day] ?? 0, 1)
        }
        return counts
            .map { UsageDailyRequestCount(source: source, day: $0.key, requests: $0.value) }
            .sorted { $0.day < $1.day }
    }

    /// Daily totals for several sources over an explicit half-open interval
    /// `[start, end)`.
    ///
    /// The interval is not assumed to be one day: the heatmap asks for its
    /// 30-local-day window in one read and the day detail asks for a single
    /// local day. Both go through `deduplicatedRecords`, so a request imported
    /// under multiple active roots is counted once here, exactly as in
    /// `summaries(since:)`.
    ///
    /// `cachedInputTokens` is nil for a row when any contributing request has
    /// no cached counter. Unknown counters are never turned into zero.
    func dailyTotals(
        sources: [UsageSource],
        start: Date,
        end: Date,
        calendar: Calendar
    ) throws -> [UsageDailyTotals] {
        try validateInterval(start: start, end: end)
        let allowed = Set(sources)
        guard !allowed.isEmpty else { return [] }
        let winners = try deduplicatedRecords(since: start)

        struct DayKey: Hashable {
            let source: UsageSource
            let day: Date
        }
        struct Aggregate {
            var requests = 0
            var input: Int64 = 0
            var output: Int64 = 0
            var cached: Int64 = 0
            var cachedKnown = true
        }

        var aggregates: [DayKey: Aggregate] = [:]
        for snapshot in winners {
            guard let source = UsageSource(rawValue: snapshot.source),
                  allowed.contains(source),
                  isInside(snapshot.timestamp, start: start, end: end) else {
                continue
            }
            let day = calendar.startOfDay(
                for: Date(timeIntervalSince1970: snapshot.timestamp)
            )
            let key = DayKey(source: source, day: day)
            var aggregate = aggregates[key] ?? Aggregate()
            aggregate.requests = try checkedCountAdd(aggregate.requests, 1)
            aggregate.input = try checkedAdd(aggregate.input, snapshot.inputTokens)
            aggregate.output = try checkedAdd(aggregate.output, snapshot.outputTokens)
            if let cached = snapshot.cachedInputTokens {
                if aggregate.cachedKnown {
                    aggregate.cached = try checkedAdd(aggregate.cached, cached)
                }
            } else {
                aggregate.cachedKnown = false
            }
            aggregates[key] = aggregate
        }

        return aggregates
            .map { key, aggregate in
                UsageDailyTotals(
                    source: key.source,
                    day: key.day,
                    requests: aggregate.requests,
                    inputTokens: aggregate.input,
                    outputTokens: aggregate.output,
                    cachedInputTokens: aggregate.cachedKnown ? aggregate.cached : nil
                )
            }
            .sorted {
                if $0.source.rawValue != $1.source.rawValue {
                    return $0.source.rawValue < $1.source.rawValue
                }
                return $0.day < $1.day
            }
    }

    /// Per source/provider/model usage over `[start, end)`, using the same
    /// deduplicated request identity set as `dailyTotals` and `summaries`.
    ///
    /// The interval is supplied by the caller instead of adding a day to a
    /// fixed 86,400-second constant, so a 23/25-hour DST day stays correct.
    func dailyModelUsage(
        sources: [UsageSource],
        start: Date,
        end: Date,
        historyStart: Date? = nil
    ) throws -> [UsageDailyModelUsage] {
        try validateInterval(start: start, end: end)
        let historyStart = historyStart ?? start
        guard historyStart <= start else { throw UsageCoreError.invalidInterval }
        try validateInterval(start: historyStart, end: end)
        let allowed = Set(sources)
        guard !allowed.isEmpty else { return [] }
        let winners = try deduplicatedRecords(since: historyStart)

        struct ModelKey: Hashable {
            let source: UsageSource
            let provider: String
            let model: String
        }
        struct Aggregate {
            var requests = 0
            var input: Int64 = 0
            var output: Int64 = 0
            var cached: Int64 = 0
            var cachedKnown = true
        }

        var aggregates: [ModelKey: Aggregate] = [:]
        for snapshot in winners {
            guard let source = UsageSource(rawValue: snapshot.source),
                  allowed.contains(source),
                  isInside(snapshot.timestamp, start: start, end: end) else {
                continue
            }
            let key = ModelKey(
                source: source,
                provider: snapshot.provider,
                model: snapshot.model
            )
            var aggregate = aggregates[key] ?? Aggregate()
            aggregate.requests = try checkedCountAdd(aggregate.requests, 1)
            aggregate.input = try checkedAdd(aggregate.input, snapshot.inputTokens)
            aggregate.output = try checkedAdd(aggregate.output, snapshot.outputTokens)
            if let cached = snapshot.cachedInputTokens {
                if aggregate.cachedKnown {
                    aggregate.cached = try checkedAdd(aggregate.cached, cached)
                }
            } else {
                aggregate.cachedKnown = false
            }
            aggregates[key] = aggregate
        }

        return aggregates
            .map { key, aggregate in
                UsageDailyModelUsage(
                    source: key.source,
                    provider: key.provider,
                    model: key.model,
                    requests: aggregate.requests,
                    inputTokens: aggregate.input,
                    outputTokens: aggregate.output,
                    cachedInputTokens: aggregate.cachedKnown ? aggregate.cached : nil
                )
            }
            .sorted {
                if $0.source.rawValue != $1.source.rawValue {
                    return $0.source.rawValue < $1.source.rawValue
                }
                if $0.provider != $1.provider { return $0.provider < $1.provider }
                return $0.model < $1.model
            }
    }

    private func validateInterval(start: Date, end: Date) throws {
        guard start.timeIntervalSince1970.isFinite,
              end.timeIntervalSince1970.isFinite,
              end > start else {
            throw UsageCoreError.invalidInterval
        }
    }

    private func isInside(_ timestamp: Double, start: Date, end: Date) -> Bool {
        timestamp >= start.timeIntervalSince1970
            && timestamp < end.timeIntervalSince1970
    }

    /// One row per request identity, shared across DSH's two client names.
    /// Shared by summaries and the daily heatmap so both views agree on which
    /// imported record is real.
    private func deduplicatedRecords(since: Date) throws -> [RecordSnapshot] {
        let statement = try connection.prepare(
            """
            SELECT
                r.source, r.stable_id, r.provider, r.model, r.timestamp,
                r.input_tokens, r.output_tokens, r.cached_input_tokens,
                r.reasoning_tokens, r.duration_ms, r.speed_tokens,
                r.speed_basis, r.updated_at, r.child_key
            FROM usage_record_instances r
            JOIN location_children c
              ON c.source = r.source AND c.child_key = r.child_key AND c.active = 1
            JOIN active_roots a
              ON a.root_key = c.root_key AND a.source = c.source AND a.active = 1
            WHERE r.timestamp >= ?1
            """
        )
        try statement.bind(since.timeIntervalSince1970, at: 1)

        var winners: [String: RecordSnapshot] = [:]
        while try statement.step() {
            let snapshot = RecordSnapshot(
                source: statement.string(at: 0) ?? "",
                stableID: statement.string(at: 1) ?? "",
                provider: statement.string(at: 2) ?? "unknown",
                model: statement.string(at: 3) ?? "unknown",
                timestamp: statement.double(at: 4),
                inputTokens: statement.int64(at: 5),
                outputTokens: statement.int64(at: 6),
                cachedInputTokens: statement.optionalInt64(at: 7),
                reasoningTokens: statement.optionalInt64(at: 8),
                durationMilliseconds: statement.optionalDouble(at: 9),
                speedTokens: statement.optionalInt64(at: 10),
                speedBasis: statement.string(at: 11),
                updatedAt: statement.double(at: 12),
                isCCSwitchMirror: statement.string(at: 13)?.hasPrefix("cc-switch-mirror:") == true
            )
            guard snapshot.inputTokens >= 0,
                  snapshot.outputTokens >= 0,
                  (snapshot.cachedInputTokens ?? 0) >= 0,
                  (snapshot.reasoningTokens ?? 0) >= 0,
                  snapshot.timestamp.isFinite,
                  snapshot.updatedAt.isFinite else {
                throw UsageCoreError.invalidStoredValue("negative or non-finite cached usage")
            }
            let identitySource = snapshot.source == UsageSource.dshNext.rawValue
                ? UsageSource.dsh.rawValue : snapshot.source
            let key = "\(identitySource)|\(snapshot.stableID)"
            if let current = winners[key] {
                if current.isCCSwitchMirror != snapshot.isCCSwitchMirror {
                    if !snapshot.isCCSwitchMirror { winners[key] = snapshot }
                } else if snapshot.rank > current.rank
                    || (snapshot.rank == current.rank && snapshot.source < current.source) {
                    winners[key] = snapshot
                }
            } else {
                winners[key] = snapshot
            }
        }
        return Array(winners.values)
    }

    private func saveCheckpoint(
        _ checkpoint: Checkpoint,
        locationKey: String,
        source: UsageSource,
        malformedLines: Int
    ) throws {
        let diagnostic = checkpoint.diagnostic
            ?? (malformedLines > 0 ? "malformed_lines=\(malformedLines)" : nil)
        let statement = try connection.prepare(
            """
            INSERT INTO checkpoints (
                location_key, source, identity, offset, anchor_hash, cursor,
                state, diagnostic, updated_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
            ON CONFLICT(location_key) DO UPDATE SET
                source = excluded.source,
                identity = excluded.identity,
                offset = excluded.offset,
                anchor_hash = excluded.anchor_hash,
                cursor = excluded.cursor,
                state = excluded.state,
                diagnostic = excluded.diagnostic,
                updated_at = excluded.updated_at
            """
        )
        try statement.bind(locationKey, at: 1)
        try statement.bind(source.rawValue, at: 2)
        try statement.bind(checkpoint.identity, at: 3)
        try statement.bind(checkpoint.offset, at: 4)
        try statement.bind(checkpoint.anchorHash, at: 5)
        try statement.bind(checkpoint.cursor, at: 6)
        try statement.bind(checkpoint.state, at: 7)
        try statement.bind(diagnostic, at: 8)
        try statement.bind(Date().timeIntervalSince1970, at: 9)
        _ = try statement.step()
    }
}

private struct RecordSnapshot {
    let source: String
    let stableID: String
    let provider: String
    let model: String
    let timestamp: Double
    let inputTokens: Int64
    let outputTokens: Int64
    let cachedInputTokens: Int64?
    let reasoningTokens: Int64?
    let durationMilliseconds: Double?
    let speedTokens: Int64?
    let speedBasis: String?
    let updatedAt: Double
    let isCCSwitchMirror: Bool

    var completeness: Int {
        var value = 0
        if provider != "unknown" { value += 1 }
        if model != "unknown" { value += 1 }
        if cachedInputTokens != nil { value += 1 }
        if reasoningTokens != nil { value += 1 }
        if durationMilliseconds != nil { value += 1 }
        if speedTokens != nil { value += 1 }
        return value
    }

    var tokenMagnitude: Int64 {
        let base = inputTokens
        let output = outputTokens
        let cached = cachedInputTokens ?? 0
        let reasoning = reasoningTokens ?? 0
        let (a, e1) = base.addingReportingOverflow(output)
        let (b, e2) = a.addingReportingOverflow(cached)
        let (c, e3) = b.addingReportingOverflow(reasoning)
        return e1 || e2 || e3 ? .max : c
    }

    var rank: Ranking {
        Ranking(
            completeness: completeness,
            timestamp: timestamp,
            tokenMagnitude: tokenMagnitude,
            updatedAt: updatedAt
        )
    }

    struct Ranking: Comparable {
        let completeness: Int
        let timestamp: Double
        let tokenMagnitude: Int64
        let updatedAt: Double

        static func < (lhs: Ranking, rhs: Ranking) -> Bool {
            if lhs.completeness != rhs.completeness { return lhs.completeness < rhs.completeness }
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            if lhs.tokenMagnitude != rhs.tokenMagnitude { return lhs.tokenMagnitude < rhs.tokenMagnitude }
            return lhs.updatedAt < rhs.updatedAt
        }
    }
}

private func checkedAdd(_ lhs: Int64, _ rhs: Int64) throws -> Int64 {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    guard !overflow else { throw UsageCoreError.numericOverflow }
    return sum
}

private func checkedCountAdd(_ lhs: Int, _ rhs: Int) throws -> Int {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    guard !overflow else { throw UsageCoreError.numericOverflow }
    return sum
}

private func verifyDuration(_ value: Double) -> Bool {
    value.isFinite && value > 0
}
