import Combine
import Foundation
import UsageCore

enum UsageRange: String, CaseIterable, Identifiable {
    case today
    case week
    case month

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today:
            return "今日"
        case .week:
            return "7 天"
        case .month:
            return "30 天"
        }
    }

    var caption: String {
        switch self {
        case .today:
            return "今日"
        case .week:
            return "最近 7 天"
        case .month:
            return "最近 30 天"
        }
    }

    func startDate(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        switch self {
        case .today:
            return startOfToday
        case .week:
            return calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? startOfToday
        case .month:
            return calendar.date(byAdding: .day, value: -29, to: startOfToday) ?? startOfToday
        }
    }
}

enum UsageScanPhase: Equatable {
    case idle
    case scanning
    case ready
}

/// State of the 30-day daily-detail query that backs the heatmap. It is kept
/// apart from the ordinary summary state so a failed or unsupported daily
/// query can never blank the totals the panel already has.
enum UsageDailyPhase: Equatable {
    case idle
    case loading
    case ready
    case unavailable
    case failed
}

struct UsageTotals {
    var requests: Int = 0
    var input: Int64 = 0
    var output: Int64 = 0
    var cached: Int64?
    var reasoning: Int64?
}

protocol UsageScanningStore: Sendable {
    func refresh(locations: [UsageLocation]) async throws
    func summaries(since: Date) async throws -> [UsageSummary]
    /// Daily request counts for one source, or `nil` when this store has no
    /// per-day detail. The default lets existing test stubs and narrow stores
    /// keep compiling; the panel then says the detail is unavailable instead
    /// of drawing invented buckets.
    func dailyRequestCounts(
        source: UsageSource,
        since: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyRequestCount]?

    /// Deduplicated totals over an explicit half-open interval. The default
    /// adapts a request-only store so older test doubles keep working; token
    /// counters then stay nil (unknown) instead of being invented as zero.
    func dailyTotals(
        sources: [UsageSource],
        start: Date,
        end: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyTotals]?

    /// Per source/provider/model rows for one explicit day interval. The
    /// default reports "no detail" so the heatmap can say so in place.
    func dailyModelUsage(
        sources: [UsageSource],
        start: Date,
        end: Date,
        historyStart: Date?
    ) async throws -> [UsageDailyModelUsage]?
}

extension UsageScanningStore {
    func dailyRequestCounts(
        source: UsageSource,
        since: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyRequestCount]? {
        nil
    }

    func dailyTotals(
        sources: [UsageSource],
        start: Date,
        end: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyTotals]? {
        guard !sources.isEmpty else { return [] }
        var totals: [UsageDailyTotals] = []
        var supported = false
        for source in sources {
            guard let rows = try await dailyRequestCounts(
                source: source,
                since: start,
                calendar: calendar
            ) else {
                continue
            }
            supported = true
            totals += rows.compactMap { row in
                guard row.source == source,
                      row.day >= start,
                      row.day < end else {
                    return nil
                }
                return UsageDailyTotals(
                    source: source,
                    day: row.day,
                    requests: row.requests,
                    inputTokens: nil,
                    outputTokens: nil,
                    cachedInputTokens: nil
                )
            }
        }
        return supported ? totals : nil
    }

    func dailyModelUsage(
        sources: [UsageSource],
        start: Date,
        end: Date,
        historyStart: Date?
    ) async throws -> [UsageDailyModelUsage]? {
        nil
    }
}

extension UsageStore: UsageScanningStore {}

/// Reads only paths the user enabled, and never sums across sources: the panel
/// shows one selected source at a time so overlapping exports cannot double count.
///
/// A scan is bound to the enabled `(source, canonical path)` set captured when it
/// starts. Configuration changes clear every derived value immediately, bump the
/// data epoch, and cancel the old scan. A replacement scan is only started after
/// the old one has actually returned, so the actor's `active_roots` cannot be
/// restored to an old configuration by an overlapping refresh.
@MainActor
final class UsageEngine: ObservableObject {
    static let scanTTL: TimeInterval = 300

    @Published var selectedRange: UsageRange = .today {
        didSet {
            guard oldValue != selectedRange else { return }
            summaries = []
            queryError = nil
            guard activeScan == nil, !needsScan else { return }
            querySummaries()
        }
    }

    @Published private(set) var activeSource: UsageSource = .codex {
        didSet {
            guard oldValue != activeSource else { return }
            guard case let .source(current) = heatmapScope, current == oldValue else {
                // The overview is independent of the source picker. The view
                // switches the scope explicitly when it leaves the overview.
                return
            }
            heatmapScope = .source(activeSource)
            clearDailyDetail()
            refreshDailyIfNeeded()
        }
    }
    @Published private(set) var summaries: [UsageSummary] = []
    /// Request-count compatibility view derived from `dailyTotals`. Existing
    /// callers and tests can keep reading it; the heatmap itself uses the
    /// richer rows below.
    @Published private(set) var dailyCounts: [UsageDailyRequestCount] = []
    @Published private(set) var dailyTotals: [UsageDailyTotals] = []
    @Published private(set) var dailyPhase: UsageDailyPhase = .idle
    /// Scope the current `dailyTotals` belong to. The view compares it with
    /// the page it is drawing so a fast overview/source switch cannot show
    /// one scope's rows under the other scope's heading for a frame.
    @Published private(set) var dailyScope: UsageHeatmapScope?
    @Published private(set) var dailyError: String?

    /// Which scope the heatmap is showing: the multi-source overview or one
    /// configured source. It is independent from `activeSource` so browsing
    /// the overview never loses the source the user last opened.
    @Published private(set) var heatmapScope: UsageHeatmapScope = .source(.codex)
    /// The selected local day (local midnight) and its source/model detail.
    @Published private(set) var selectedHeatmapDay: Date?
    @Published private(set) var dayDetail: [UsageDailyModelUsage] = []
    @Published private(set) var dayDetailPhase: UsageDayDetailPhase = .idle
    @Published private(set) var dayDetailError: String?
    /// Bumped only when the displayed rows really changed. The view uses it to
    /// run a short, optional transition; selection itself never animates.
    @Published private(set) var heatmapRevision = 0
    @Published private(set) var phase: UsageScanPhase = .idle
    @Published private(set) var lastScanAt: Date?
    @Published private(set) var failures: [String] = []
    @Published private(set) var scanError: String?
    @Published private(set) var queryError: String?
    @Published private(set) var hasScanned = false
    @Published private(set) var configuredSources: [UsageSource] = []
    @Published private(set) var availabilityNotes: [UsageSource: String] = [:]

    private struct ActiveScan {
        let id: UUID
        let epoch: Int
        let task: Task<Void, Never>
    }

    private struct DailyRequest {
        let generation: Int
        let epoch: Int
        let scopeKey: String
        let windowStart: Date
    }

    private struct DayDetailRequest {
        let generation: Int
        let epoch: Int
        let scopeKey: String
        let day: Date
        let end: Date
    }

    private let storeFactory: () -> any UsageScanningStore
    private let calendar: Calendar
    private let findCCSwitchUsageDatabase: () -> URL?
    private var store: (any UsageScanningStore)?
    private var settings = AppSettings()
    private var configuredPaths: [UsageSource: String] = [:]
    private var ccSwitchMirrors: [UsageLocation] = []
    private var configurationSignature = ""
    private var activeScan: ActiveScan?
    private var dailyTask: Task<Void, Never>?
    private var loadingDailyRequest: DailyRequest?
    private var loadedDailyWindowStart: Date?
    private var loadedDailyScopeKey: String?
    private var dailyGeneration = 0
    private var dayDetailTask: Task<Void, Never>?
    private var loadingDayDetailRequest: DayDetailRequest?
    private var loadedDayDetailKey: String?
    private var dayDetailGeneration = 0
    private var pendingScan = false
    private var needsScan = false
    private var dataEpoch = 0

    init(
        storeFactory: @escaping () -> any UsageScanningStore = {
            UsageStore(cacheDirectory: AppPaths.usageCacheDirectory)
        },
        calendar: Calendar = .current,
        findCCSwitchUsageDatabase: @escaping () -> URL? = { nil }
    ) {
        self.storeFactory = storeFactory
        self.calendar = calendar
        self.findCCSwitchUsageDatabase = findCCSwitchUsageDatabase
    }

    var isScanning: Bool { phase == .scanning }

    var hasEnabledSources: Bool {
        UsageSource.dashboardSources.contains { settings.usageSetting(for: $0).enabled }
    }

    var visibleSummaries: [UsageSummary] {
        summaries.filter { $0.source == activeSource }
    }

    var heatmapCalendar: Calendar { calendar }

    /// Sources the current heatmap scope may read. The overview is restricted
    /// to configured dashboard sources, which already excludes the legacy
    /// CC Switch database; the separate OpenCode workspace report is not part
    /// of this store at all. A single-source scope must still be configured,
    /// so a removed path cannot keep answering from stale cache rows.
    var heatmapSources: [UsageSource] {
        switch heatmapScope {
        case .overview:
            return configuredSources.filter { UsageSource.dashboardSources.contains($0) }
        case let .source(source):
            guard UsageSource.dashboardSources.contains(source),
                  configuredSources.contains(source) else {
                return []
            }
            return [source]
        }
    }

    var totals: UsageTotals {
        var totals = UsageTotals()
        var cachedTotal: Int64 = 0
        var reasoningTotal: Int64 = 0
        var cachedComplete = true
        var reasoningComplete = true
        var hasRows = false

        for summary in visibleSummaries {
            hasRows = true
            totals.requests += summary.requests
            totals.input += summary.inputTokens
            totals.output += summary.outputTokens
            if let cached = summary.cachedInputTokens {
                cachedTotal += cached
            } else {
                cachedComplete = false
            }
            if let reasoning = summary.reasoningTokens {
                reasoningTotal += reasoning
            } else {
                reasoningComplete = false
            }
        }

        totals.cached = !hasRows || !cachedComplete ? nil : cachedTotal
        totals.reasoning = !hasRows || !reasoningComplete ? nil : reasoningTotal
        return totals
    }

    func update(settings: AppSettings) {
        let oldSignature = configurationSignature
        self.settings = settings

        var configured: [UsageSource] = []
        var paths: [UsageSource: String] = [:]
        var notes: [UsageSource: String] = [:]
        var signatureParts: [String] = []
        var mirrors: [UsageLocation] = []
        let mirrorSources: [UsageSource] = [.openCode, .antigravity].filter {
            settings.usageSetting(for: $0).enabled
        }
        if !mirrorSources.isEmpty, let db = findCCSwitchUsageDatabase() {
            mirrors = mirrorSources.compactMap { UsageLocation.ccSwitchMirror(of: $0, at: db) }
            signatureParts.append("cc-switch-mirror|\(db.path)")
        }

        for source in UsageSource.dashboardSources {
            let setting = settings.usageSetting(for: source)
            guard setting.enabled else { continue }
            let path = setting.path.trimmedWhitespace
            let canonical = PathChecks.isAbsolute(path) ? PathChecks.canonical(path) : path
            let usable = PathChecks.exists(path)
            signatureParts.append("\(source.rawValue)|\(canonical)|\(usable ? 1 : 0)")

            if path.isEmpty {
                notes[source] = "未填写路径"
            } else if !PathChecks.isAbsolute(path) {
                notes[source] = "需要绝对路径"
            } else if !usable {
                notes[source] = "路径不存在"
            } else if source == .dshNext, paths[.dsh] == canonical {
                notes[source] = "与 DSH 共用会话目录，已计入 DSH"
            } else {
                configured.append(source)
                paths[source] = canonical
            }
            if mirrors.contains(where: { $0.source == source }), !configured.contains(source) {
                configured.append(source)
                notes[source] = "使用 CC Switch 的本机会话用量"
            }
        }

        configuredSources = configured
        configuredPaths = paths
        ccSwitchMirrors = mirrors
        availabilityNotes = notes

        let newSignature = signatureParts.joined(separator: "\u{1F}")
        configurationSignature = newSignature
        if newSignature != oldSignature {
            invalidateForConfigurationChange()
        }

        if !configured.contains(activeSource) {
            activeSource = configured.first ?? activeSource
        }
        if case let .source(source) = heatmapScope,
           !configured.contains(source) {
            heatmapScope = configured.isEmpty ? .overview : .source(activeSource)
        }
    }

    func selectSource(_ source: UsageSource) {
        guard source != activeSource else { return }
        activeSource = source
    }

    /// Switches the heatmap between the multi-source overview and one source.
    /// The selected day stays if it is still inside the 30-day window; only
    /// the query scope changes, and no source log is re-imported.
    func setHeatmapScope(_ scope: UsageHeatmapScope) {
        var normalized = scope
        if case let .source(source) = scope,
           !configuredSources.contains(source) {
            normalized = .overview
        }
        guard normalized != heatmapScope else {
            refreshDailyIfNeeded()
            return
        }
        clearDailyDetail()
        heatmapScope = normalized
        clampSelectedHeatmapDay()
        refreshDailyIfNeeded()
    }

    /// Selects one local day and asks the store for that day's deduplicated
    /// source/model rows over `[dayStart, nextDayStart)`. Selecting never calls
    /// `refresh(locations:)`; a cache that already has the data answers it.
    func selectHeatmapDay(_ date: Date?) {
        guard let date else {
            selectedHeatmapDay = nil
            clearDayDetail()
            return
        }
        let normalized = normalizedHeatmapDay(date)
        if selectedHeatmapDay == normalized,
           dayDetailPhase == .loading || dayDetailPhase == .ready || dayDetailPhase == .unavailable {
            return
        }
        selectedHeatmapDay = normalized
        clearDayDetail()
        refreshDayDetailIfNeeded(force: true)
    }

    /// Retries only the selected day's detail. Ordinary totals and the local
    /// usage cache stay untouched.
    func retryDayDetail() {
        guard selectedHeatmapDay != nil else { return }
        clearDayDetail()
        refreshDayDetailIfNeeded(force: true)
    }

    /// Called when the usage tab becomes visible. Scanning stays local-only and
    /// requires at least one explicitly enabled, existing source.
    func tabDidAppear() {
        guard !configuredSources.isEmpty else { return }
        if needsScan || activeScan != nil {
            requestScan()
            return
        }
        if let lastScanAt, Date().timeIntervalSince(lastScanAt) < Self.scanTTL {
            refreshDailyIfNeeded()
            refreshDayDetailIfNeeded()
            return
        }
        requestScan()
    }

    func scan(manual: Bool) {
        guard !configuredSources.isEmpty else { return }
        if !manual,
           !needsScan,
           activeScan == nil,
           let lastScanAt,
           Date().timeIntervalSince(lastScanAt) < Self.scanTTL {
            return
        }
        requestScan()
    }

    func stop() {
        dataEpoch &+= 1
        pendingScan = false
        needsScan = true
        activeScan?.task.cancel()
        clearDailyDetail()
        phase = .idle
    }

    /// Manual retry for the heatmap only. It never re-imports logs and never
    /// touches the ordinary totals.
    func reloadDailyDetail() {
        clearDailyDetail()
        refreshDailyIfNeeded()
    }

    private func invalidateForConfigurationChange() {
        dataEpoch &+= 1
        needsScan = true
        pendingScan = false
        summaries = []
        failures = []
        scanError = nil
        queryError = nil
        hasScanned = false
        lastScanAt = nil
        activeScan?.task.cancel()
        clearDailyDetail()
        phase = .idle
    }

    private func requestScan() {
        if let active = activeScan {
            if active.epoch == dataEpoch, phase == .scanning {
                // Repeated clicks while the same scan is running coalesce.
                return
            }
            pendingScan = true
            active.task.cancel()
            return
        }
        startScan()
    }

    private func startScan() {
        guard activeScan == nil else { return }
        pendingScan = false
        guard !configuredSources.isEmpty else {
            phase = .idle
            return
        }

        var locations = ccSwitchMirrors
        for source in configuredSources {
            if configuredPaths[source] == nil, ccSwitchMirrors.contains(where: { $0.source == source }) {
                continue
            }
            guard let path = configuredPaths[source],
                  PathChecks.isAbsolute(path),
                  PathChecks.exists(path) else {
                // A path disappeared between settings update and scan start.
                // Do not scan a partial source set under the old signature;
                // keep the mark so the next entry re-evaluates.
                needsScan = true
                phase = .idle
                return
            }
            locations.append(
                UsageLocation(source: source, url: URL(fileURLWithPath: path))
            )
        }
        guard !locations.isEmpty else {
            needsScan = true
            phase = .idle
            return
        }

        dataEpoch &+= 1
        let epoch = dataEpoch
        let range = selectedRange
        let id = UUID()
        let store = ensureStore()

        // A daily query started under the previous epoch cannot be applied to
        // the refreshed cache; drop it and let the post-scan pass reload. The
        // window marker is cleared so even an already-loaded grid is re-read
        // after the scan, because the cache may have gained rows. The previous
        // rows stay on screen, labelled 更新中, until the replacement lands.
        dailyGeneration &+= 1
        dailyTask?.cancel()
        dailyTask = nil
        loadingDailyRequest = nil
        loadedDailyWindowStart = nil
        loadedDailyScopeKey = nil
        dayDetailGeneration &+= 1
        dayDetailTask?.cancel()
        dayDetailTask = nil
        loadingDayDetailRequest = nil
        loadedDayDetailKey = nil

        needsScan = false
        phase = .scanning
        failures = []
        scanError = nil
        queryError = nil

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runScan(
                id: id,
                epoch: epoch,
                locations: locations,
                range: range,
                store: store
            )
        }
        activeScan = ActiveScan(id: id, epoch: epoch, task: task)
    }

    private func runScan(
        id: UUID,
        epoch: Int,
        locations: [UsageLocation],
        range: UsageRange,
        store: any UsageScanningStore
    ) async {
        var messages: [String] = []
        var fatalMessage: String?

        do {
            try await store.refresh(locations: locations)
        } catch let UsageCoreError.partialRefresh(list) {
            messages = list
        } catch is CancellationError {
            finishScan(id: id)
            return
        } catch {
            guard isCurrentScan(id: id, epoch: epoch) else {
                finishScan(id: id)
                return
            }
            fatalMessage = "扫描失败：请检查来源路径、文件权限或数据格式。"
        }

        guard isCurrentScan(id: id, epoch: epoch) else {
            finishScan(id: id)
            return
        }

        var result: [UsageSummary]?
        var queryFailure: String?
        do {
            let fetched = try await store.summaries(since: range.startDate())
            guard isCurrentScan(id: id, epoch: epoch) else {
                finishScan(id: id)
                return
            }
            result = fetched
        } catch {
            guard isCurrentScan(id: id, epoch: epoch) else {
                finishScan(id: id)
                return
            }
            queryFailure = "无法读取本地用量缓存。"
        }

        guard isCurrentScan(id: id, epoch: epoch) else {
            finishScan(id: id)
            return
        }

        scanError = fatalMessage
        if let queryFailure {
            summaries = []
            queryError = queryFailure
        } else if let result, selectedRange == range {
            // Never paint a result produced for an older range under the new
            // range label. If the range changed during the scan, query the
            // current range after the scan slot is released.
            summaries = result
            queryError = nil
        }
        failures = messages
        lastScanAt = Date()
        hasScanned = true
        needsScan = false
        phase = .ready

        finishScan(id: id)
        if activeScan == nil {
            if selectedRange != range {
                querySummaries()
            }
            refreshDailyIfNeeded()
            refreshDayDetailIfNeeded()
        }
    }

    private func finishScan(id: UUID) {
        guard let active = activeScan, active.id == id else { return }
        activeScan = nil

        if pendingScan {
            pendingScan = false
            if !configuredSources.isEmpty {
                // The previous actor refresh has fully returned, so this
                // replacement cannot race it for active_roots.
                startScan()
                return
            }
        }
        if phase == .scanning {
            phase = .idle
        }
    }

    private func isCurrentScan(id: UUID, epoch: Int) -> Bool {
        guard let active = activeScan, active.id == id, active.epoch == epoch else {
            return false
        }
        guard dataEpoch == epoch, !Task.isCancelled else { return false }
        return true
    }

    private func querySummaries() {
        guard activeScan == nil, !needsScan, hasScanned else {
            summaries = []
            return
        }
        guard let store else {
            summaries = []
            return
        }
        let range = selectedRange
        let epoch = dataEpoch
        Task { [weak self] in
            do {
                let result = try await store.summaries(since: range.startDate())
                guard let self,
                      self.dataEpoch == epoch,
                      self.selectedRange == range,
                      self.activeScan == nil,
                      !self.needsScan else {
                    return
                }
                self.summaries = result
                self.queryError = nil
            } catch {
                guard let self,
                      self.dataEpoch == epoch,
                      self.selectedRange == range,
                      self.activeScan == nil,
                      !self.needsScan else {
                    return
                }
                self.summaries = []
                self.queryError = "无法读取本地用量缓存。"
            }
        }
    }

    // MARK: - Daily detail (heatmap)

    /// Reloads only when the current panel session cannot already answer for
    /// this heatmap scope and local day window. A failed or unsupported query
    /// is retried on the next explicit appearance/retry, never in the
    /// background.
    private func refreshDailyIfNeeded() {
        guard activeScan == nil, !needsScan else { return }
        guard hasScanned else {
            clearDailyDetail()
            return
        }
        clampSelectedHeatmapDay()

        let now = Date()
        let start = UsageHeatmapWindow.startDate(now: now, calendar: calendar)
        let end = UsageHeatmapWindow.endDate(now: now, calendar: calendar)
        let sources = heatmapSources
        let scopeKey = Self.scopeKey(for: sources)

        if dailyPhase == .loading,
           let loading = loadingDailyRequest,
           loading.generation == dailyGeneration,
           loading.epoch == dataEpoch,
           loading.scopeKey == scopeKey,
           loading.windowStart == start {
            // This exact query is already in flight.
            refreshDayDetailIfNeeded()
            return
        }
        if dailyPhase == .idle
            || dailyPhase == .failed
            || loadedDailyWindowStart != start
            || loadedDailyScopeKey != scopeKey {
            refreshDailyDetail(
                windowStart: start,
                windowEnd: end,
                sources: sources,
                scopeKey: scopeKey
            )
        } else {
            refreshDayDetailIfNeeded()
        }
    }

    private func refreshDailyDetail(
        windowStart: Date,
        windowEnd: Date,
        sources: [UsageSource],
        scopeKey: String
    ) {
        guard activeScan == nil, !needsScan, hasScanned else {
            clearDailyDetail()
            return
        }
        guard let store, !sources.isEmpty else {
            dailyGeneration &+= 1
            dailyTask?.cancel()
            dailyTask = nil
            loadingDailyRequest = nil
            dailyTotals = []
            dailyCounts = []
            dailyPhase = .unavailable
            dailyScope = heatmapScope
            dailyError = nil
            loadedDailyWindowStart = windowStart
            loadedDailyScopeKey = scopeKey
            refreshDayDetailIfNeeded()
            return
        }

        let epoch = dataEpoch
        let calendar = calendar
        dailyGeneration &+= 1
        let generation = dailyGeneration
        dailyTask?.cancel()
        dailyPhase = .loading
        dailyScope = heatmapScope
        dailyError = nil
        loadingDailyRequest = DailyRequest(
            generation: generation,
            epoch: epoch,
            scopeKey: scopeKey,
            windowStart: windowStart
        )

        dailyTask = Task { [weak self] in
            do {
                let result = try await store.dailyTotals(
                    sources: sources,
                    start: windowStart,
                    end: windowEnd,
                    calendar: calendar
                )
                guard let self, self.isCurrentDailyAttempt(
                    generation: generation,
                    epoch: epoch,
                    scopeKey: scopeKey,
                    windowStart: windowStart
                ) else {
                    return
                }
                self.loadingDailyRequest = nil
                if let result {
                    // Never let a misbehaving store paint another source's
                    // rows into this scope. Totals are also kept inside the
                    // exact half-open interval that was requested.
                    let allowed = Set(sources)
                    let filtered = result
                        .filter {
                            allowed.contains($0.source)
                                && $0.day >= windowStart
                                && $0.day < windowEnd
                        }
                        .sorted {
                            if $0.source.rawValue != $1.source.rawValue {
                                return $0.source.rawValue < $1.source.rawValue
                            }
                            return $0.day < $1.day
                        }
                    if self.dailyTotals != filtered {
                        self.dailyTotals = filtered
                        self.heatmapRevision &+= 1
                    }
                    self.dailyCounts = Self.requestCounts(from: filtered, calendar: calendar)
                    self.dailyPhase = .ready
                    self.loadedDailyWindowStart = windowStart
                    self.loadedDailyScopeKey = scopeKey
                    self.refreshDayDetailIfNeeded()
                } else {
                    if !self.dailyTotals.isEmpty {
                        self.dailyTotals = []
                        self.dailyCounts = []
                        self.heatmapRevision &+= 1
                    }
                    self.dailyPhase = .unavailable
                    self.loadedDailyWindowStart = windowStart
                    self.loadedDailyScopeKey = scopeKey
                    self.refreshDayDetailIfNeeded()
                }
            } catch is CancellationError {
                // A replaced query must not overwrite the newer state.
            } catch {
                guard let self, self.isCurrentDailyAttempt(
                    generation: generation,
                    epoch: epoch,
                    scopeKey: scopeKey,
                    windowStart: windowStart
                ) else {
                    return
                }
                self.loadingDailyRequest = nil
                // Keep ordinary summaries intact: daily detail has its own
                // state and its own inline message.
                if !self.dailyTotals.isEmpty {
                    self.dailyTotals = []
                    self.dailyCounts = []
                    self.heatmapRevision &+= 1
                }
                self.dailyPhase = .failed
                self.dailyError = "每日明细读取失败，普通汇总不受影响。"
            }
        }
    }

    private func isCurrentDailyAttempt(
        generation: Int,
        epoch: Int,
        scopeKey: String,
        windowStart: Date
    ) -> Bool {
        guard generation == dailyGeneration,
              dataEpoch == epoch,
              Self.scopeKey(for: heatmapSources) == scopeKey,
              dailyPhase == .loading,
              activeScan == nil,
              !needsScan,
              !Task.isCancelled else {
            return false
        }
        return true
    }

    // MARK: - Selected day

    /// Re-reads only the selected day's source/model rows. The interval is
    /// explicit and half-open; `calendar.date(byAdding:)` is what keeps a DST
    /// day 23 or 25 hours long.
    private func refreshDayDetailIfNeeded(force: Bool = false) {
        guard hasScanned, activeScan == nil, !needsScan else { return }
        guard let day = selectedHeatmapDay else {
            clearDayDetail()
            return
        }
        let sources = heatmapSources
        let scopeKey = Self.scopeKey(for: sources)
        let key = Self.dayDetailKey(
            epoch: dataEpoch,
            scopeKey: scopeKey,
            day: day
        )
        let interval = UsageHeatmapWindow.dayInterval(for: day, calendar: calendar)
        guard interval.end > interval.start else {
            dayDetail = []
            dayDetailPhase = .unavailable
            dayDetailError = nil
            loadedDayDetailKey = key
            return
        }
        guard !sources.isEmpty else {
            dayDetail = []
            dayDetailPhase = .unavailable
            dayDetailError = nil
            loadedDayDetailKey = key
            return
        }
        if !force {
            if let loading = loadingDayDetailRequest,
               loading.generation == dayDetailGeneration,
               loading.epoch == dataEpoch,
               loading.scopeKey == scopeKey,
               loading.day == day {
                return
            }
            if loadedDayDetailKey == key,
               dayDetailPhase == .ready || dayDetailPhase == .unavailable {
                return
            }
        }
        loadDayDetail(
            day: interval.start,
            end: interval.end,
            sources: sources,
            scopeKey: scopeKey,
            key: key
        )
    }

    private func loadDayDetail(
        day: Date,
        end: Date,
        sources: [UsageSource],
        scopeKey: String,
        key: String
    ) {
        guard activeScan == nil, !needsScan, hasScanned else { return }
        guard let store else {
            dayDetail = []
            dayDetailPhase = .unavailable
            dayDetailError = nil
            loadedDayDetailKey = key
            return
        }
        let epoch = dataEpoch
        dayDetailGeneration &+= 1
        let generation = dayDetailGeneration
        dayDetailTask?.cancel()
        dayDetail = []
        dayDetailPhase = .loading
        dayDetailError = nil
        loadingDayDetailRequest = DayDetailRequest(
            generation: generation,
            epoch: epoch,
            scopeKey: scopeKey,
            day: day,
            end: end
        )

        let historyStart = min(loadedDailyWindowStart ?? UsageHeatmapWindow.startDate(calendar: calendar), day)
        dayDetailTask = Task { [weak self] in
            do {
                let result = try await store.dailyModelUsage(
                    sources: sources,
                    start: day,
                    end: end,
                    historyStart: historyStart
                )
                guard let self, self.isCurrentDayDetailAttempt(
                    generation: generation,
                    epoch: epoch,
                    scopeKey: scopeKey,
                    day: day,
                    end: end
                ) else {
                    return
                }
                self.loadingDayDetailRequest = nil
                if let result {
                    let allowed = Set(sources)
                    let filtered = result
                        .filter { allowed.contains($0.source) }
                        .sorted(by: Self.detailSort)
                    if self.dayDetail != filtered {
                        self.dayDetail = filtered
                        self.heatmapRevision &+= 1
                    }
                    self.dayDetailPhase = .ready
                    self.loadedDayDetailKey = key
                } else {
                    if !self.dayDetail.isEmpty {
                        self.dayDetail = []
                        self.heatmapRevision &+= 1
                    }
                    self.dayDetailPhase = .unavailable
                    self.loadedDayDetailKey = key
                }
            } catch is CancellationError {
                // A newer selection owns the state now.
            } catch {
                guard let self, self.isCurrentDayDetailAttempt(
                    generation: generation,
                    epoch: epoch,
                    scopeKey: scopeKey,
                    day: day,
                    end: end
                ) else {
                    return
                }
                self.loadingDayDetailRequest = nil
                if !self.dayDetail.isEmpty {
                    self.dayDetail = []
                    self.heatmapRevision &+= 1
                }
                self.dayDetailPhase = .failed
                self.dayDetailError = "当日明细读取失败；汇总数字不受影响。"
            }
        }
    }

    private func isCurrentDayDetailAttempt(
        generation: Int,
        epoch: Int,
        scopeKey: String,
        day: Date,
        end: Date
    ) -> Bool {
        guard generation == dayDetailGeneration,
              dataEpoch == epoch,
              selectedHeatmapDay == day,
              Self.scopeKey(for: heatmapSources) == scopeKey,
              dayDetailPhase == .loading,
              activeScan == nil,
              !needsScan,
              !Task.isCancelled else {
            return false
        }
        return true
    }

    private func clearDayDetail() {
        dayDetailGeneration &+= 1
        dayDetailTask?.cancel()
        dayDetailTask = nil
        loadingDayDetailRequest = nil
        dayDetail = []
        dayDetailPhase = .idle
        dayDetailError = nil
        loadedDayDetailKey = nil
    }

    private func clearDailyDetail() {
        dailyGeneration &+= 1
        dailyTask?.cancel()
        dailyTask = nil
        loadingDailyRequest = nil
        dailyTotals = []
        dailyCounts = []
        dailyPhase = .idle
        dailyScope = nil
        dailyError = nil
        loadedDailyWindowStart = nil
        loadedDailyScopeKey = nil
        clearDayDetail()
    }

    private func clampSelectedHeatmapDay(now: Date = Date()) {
        guard let selected = selectedHeatmapDay else { return }
        let normalized = normalizedHeatmapDay(selected, now: now)
        guard normalized != selected else { return }
        selectedHeatmapDay = normalized
        clearDayDetail()
    }

    private func normalizedHeatmapDay(_ date: Date, now: Date = Date()) -> Date {
        let windowStart = UsageHeatmapWindow.startDate(now: now, calendar: calendar)
        let today = calendar.startOfDay(for: now)
        let day = calendar.startOfDay(for: date)
        if day < windowStart { return windowStart }
        if day > today { return today }
        return day
    }

    // MARK: - Helpers

    private static func scopeKey(for sources: [UsageSource]) -> String {
        sources.map(\.rawValue).sorted().joined(separator: ",")
    }

    private static func dayDetailKey(
        epoch: Int,
        scopeKey: String,
        day: Date
    ) -> String {
        "\(epoch)|\(scopeKey)|\(day.timeIntervalSinceReferenceDate)"
    }

    private static func requestCounts(
        from totals: [UsageDailyTotals],
        calendar: Calendar
    ) -> [UsageDailyRequestCount] {
        struct Key: Hashable {
            let source: UsageSource
            let day: Date
        }
        var counts: [Key: Int] = [:]
        for total in totals {
            let key = Key(source: total.source, day: calendar.startOfDay(for: total.day))
            let (sum, overflow) = (counts[key] ?? 0).addingReportingOverflow(max(0, total.requests))
            counts[key] = overflow ? Int.max : sum
        }
        return counts
            .map { UsageDailyRequestCount(source: $0.key.source, day: $0.key.day, requests: $0.value) }
            .sorted {
                if $0.source.rawValue != $1.source.rawValue {
                    return $0.source.rawValue < $1.source.rawValue
                }
                return $0.day < $1.day
            }
    }

    private static func detailSort(
        _ lhs: UsageDailyModelUsage,
        _ rhs: UsageDailyModelUsage
    ) -> Bool {
        if lhs.requests != rhs.requests { return lhs.requests > rhs.requests }
        if lhs.inputTokens != rhs.inputTokens { return lhs.inputTokens > rhs.inputTokens }
        if lhs.outputTokens != rhs.outputTokens { return lhs.outputTokens > rhs.outputTokens }
        if lhs.source.rawValue != rhs.source.rawValue {
            return lhs.source.rawValue < rhs.source.rawValue
        }
        if lhs.provider != rhs.provider { return lhs.provider < rhs.provider }
        return lhs.model < rhs.model
    }

    private func ensureStore() -> any UsageScanningStore {
        if let store {
            return store
        }
        let created = storeFactory()
        store = created
        return created
    }
}
