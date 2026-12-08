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
}

extension UsageScanningStore {
    func dailyRequestCounts(
        source: UsageSource,
        since: Date,
        calendar: Calendar
    ) async throws -> [UsageDailyRequestCount]? {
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
            clearDailyDetail()
            refreshDailyIfNeeded()
        }
    }
    @Published private(set) var summaries: [UsageSummary] = []
    @Published private(set) var dailyCounts: [UsageDailyRequestCount] = []
    @Published private(set) var dailyPhase: UsageDailyPhase = .idle
    @Published private(set) var dailyError: String?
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
        let epoch: Int
        let source: UsageSource
        let windowStart: Date
    }

    private let storeFactory: () -> any UsageScanningStore
    private let calendar: Calendar
    private var store: (any UsageScanningStore)?
    private var settings = AppSettings()
    private var configuredPaths: [UsageSource: String] = [:]
    private var configurationSignature = ""
    private var activeScan: ActiveScan?
    private var dailyTask: Task<Void, Never>?
    private var loadingDailyRequest: DailyRequest?
    private var loadedDailyWindowStart: Date?
    private var pendingScan = false
    private var needsScan = false
    private var dataEpoch = 0

    init(
        storeFactory: @escaping () -> any UsageScanningStore = {
            UsageStore(cacheDirectory: AppPaths.usageCacheDirectory)
        },
        calendar: Calendar = .current
    ) {
        self.storeFactory = storeFactory
        self.calendar = calendar
    }

    var isScanning: Bool { phase == .scanning }

    var hasEnabledSources: Bool {
        UsageSource.dashboardSources.contains { settings.usageSetting(for: $0).enabled }
    }

    var visibleSummaries: [UsageSummary] {
        summaries.filter { $0.source == activeSource }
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
        }

        configuredSources = configured
        configuredPaths = paths
        availabilityNotes = notes

        let newSignature = signatureParts.joined(separator: "\u{1F}")
        configurationSignature = newSignature
        if newSignature != oldSignature {
            invalidateForConfigurationChange()
        }

        if !configured.contains(activeSource) {
            activeSource = configured.first ?? activeSource
        }
    }

    func selectSource(_ source: UsageSource) {
        guard source != activeSource else { return }
        activeSource = source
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

        var locations: [UsageLocation] = []
        for source in configuredSources {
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
        // after the scan, because the cache may have gained rows.
        dailyTask?.cancel()
        dailyTask = nil
        loadedDailyWindowStart = nil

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
    /// this source and local day window. A failed or unsupported query is
    /// retried on the next explicit appearance/retry, never in the background.
    private func refreshDailyIfNeeded() {
        guard activeScan == nil, !needsScan else { return }
        guard hasScanned else {
            clearDailyDetail()
            return
        }
        let start = UsageHeatmapWindow.startDate(now: Date(), calendar: calendar)
        if dailyPhase == .loading,
           let loading = loadingDailyRequest,
           loading.epoch == dataEpoch,
           loading.source == activeSource,
           loading.windowStart == start {
            // This exact query is already in flight.
            return
        }
        if dailyPhase == .idle || dailyPhase == .failed || loadedDailyWindowStart != start {
            refreshDailyDetail(windowStart: start)
        }
    }

    private func refreshDailyDetail(windowStart: Date) {
        guard activeScan == nil, !needsScan, hasScanned, let store else {
            clearDailyDetail()
            return
        }
        let source = activeSource
        let epoch = dataEpoch
        let calendar = calendar
        dailyTask?.cancel()
        dailyPhase = .loading
        dailyError = nil
        loadingDailyRequest = DailyRequest(epoch: epoch, source: source, windowStart: windowStart)

        dailyTask = Task { [weak self] in
            do {
                let result = try await store.dailyRequestCounts(
                    source: source,
                    since: windowStart,
                    calendar: calendar
                )
                guard let self, self.isCurrentDailyAttempt(source: source, epoch: epoch) else {
                    return
                }
                self.loadingDailyRequest = nil
                if let result {
                    // Never let a misbehaving store paint another source's
                    // rows into the current source's heatmap.
                    self.dailyCounts = result.filter { $0.source == source }
                    self.dailyPhase = .ready
                    self.loadedDailyWindowStart = windowStart
                } else {
                    self.dailyCounts = []
                    self.dailyPhase = .unavailable
                    self.loadedDailyWindowStart = windowStart
                }
            } catch is CancellationError {
                // A replaced query must not overwrite the newer state.
            } catch {
                guard let self, self.isCurrentDailyAttempt(source: source, epoch: epoch) else {
                    return
                }
                self.loadingDailyRequest = nil
                // Keep ordinary summaries intact: daily detail has its own
                // state and its own inline message.
                self.dailyCounts = []
                self.dailyPhase = .failed
                self.dailyError = "每日明细读取失败，普通汇总不受影响。"
            }
        }
    }

    private func isCurrentDailyAttempt(source: UsageSource, epoch: Int) -> Bool {
        guard dataEpoch == epoch,
              activeSource == source,
              activeScan == nil,
              !needsScan,
              !Task.isCancelled else {
            return false
        }
        return true
    }

    private func clearDailyDetail() {
        dailyTask?.cancel()
        dailyTask = nil
        loadingDailyRequest = nil
        dailyCounts = []
        dailyPhase = .idle
        dailyError = nil
        loadedDailyWindowStart = nil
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
