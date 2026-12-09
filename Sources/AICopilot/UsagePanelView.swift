import AppKit
import SwiftUI
import UsageCore

/// Aggregates model summaries after the usage store has deduplicated requests.
struct UsageOverviewAggregate {
    static let includedSources = Set(UsageSource.overviewSources)

    private(set) var requests = 0
    private(set) var input: Int64 = 0
    private(set) var output: Int64 = 0
    private(set) var cached: Int64?
    private(set) var reasoning: Int64?
    private(set) var modelCount = 0
    private(set) var sourcesWithData: [UsageSource] = []
    private(set) var didClamp = false

    var hasRows: Bool { modelCount > 0 }

    static func make(
        from summaries: [UsageSummary],
        sources: Set<UsageSource>? = nil
    ) -> UsageOverviewAggregate {
        let allowed = sources ?? includedSources
        var result = UsageOverviewAggregate()
        var cachedTotal: Int64 = 0
        var reasoningTotal: Int64 = 0
        var cachedComplete = true
        var reasoningComplete = true
        var seenSources = Set<UsageSource>()

        for summary in summaries where allowed.contains(summary.source) {
            result.modelCount += 1
            seenSources.insert(summary.source)

            let (requests, requestsOverflow) = result.requests.addingReportingOverflow(summary.requests)
            if requestsOverflow {
                result.requests = .max
                result.didClamp = true
            } else {
                result.requests = requests
            }

            if Self.add(summary.inputTokens, into: &result.input) { result.didClamp = true }
            if Self.add(summary.outputTokens, into: &result.output) { result.didClamp = true }

            if let cached = summary.cachedInputTokens {
                if Self.add(cached, into: &cachedTotal) { result.didClamp = true }
            } else {
                cachedComplete = false
            }
            if let reasoning = summary.reasoningTokens {
                if Self.add(reasoning, into: &reasoningTotal) { result.didClamp = true }
            } else {
                reasoningComplete = false
            }
        }

        result.cached = result.modelCount > 0 && cachedComplete ? cachedTotal : nil
        result.reasoning = result.modelCount > 0 && reasoningComplete ? reasoningTotal : nil
        result.sourcesWithData = UsageSource.allCases.filter {
            allowed.contains($0) && seenSources.contains($0)
        }
        return result
    }

    static func isDeepSeek(_ summary: UsageSummary) -> Bool {
        summary.provider.caseInsensitiveCompare("deepseek") == .orderedSame
            || summary.model.localizedCaseInsensitiveContains("deepseek")
    }

    /// Known counters are non-negative. Clamping at Int64.max keeps a corrupt
    /// or synthetic extreme from trapping the popover; the view states that the
    /// total saturated instead of pretending the clamped number is exact.
    private static func add(_ value: Int64, into total: inout Int64) -> Bool {
        let (sum, overflow) = total.addingReportingOverflow(value)
        if overflow {
            total = value >= 0 ? .max : .min
            return true
        }
        total = sum
        return false
    }
}

struct UsagePanelView: View {
    @EnvironmentObject private var usage: UsageEngine
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var visibility: BrandPanelVisibility

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            UsagePanelBody(usage: usage, model: model, isVisible: visibility.isVisible)
        }
        // The popover view exists even while closed, so a real visible pass is
        // required before asking AppModel to synchronize. Changing tabs or
        // closing the popover changes the id (or removes the view), which
        // cancels the awaiting task.
        .task(id: visibility.isVisible) {
            guard visibility.isVisible else { return }
            await model.synchronizeUsageWhileVisible()
        }
    }
}

// Split from the scroll host so the offscreen QA renderer can lay out the real
// usage content without a window server. Production always wraps it.

struct UsagePanelBody: View {
    @ObservedObject var usage: UsageEngine
    @ObservedObject var model: AppModel
    /// The popover view exists while closed; the heatmap only animates a real
    /// data replacement when it is actually on screen.
    let isVisible: Bool

    @State private var isAutoConfiguring = false
    @State private var autoConfigMessage: String?
    @State private var autoConfigFailed = false
    @State private var showsOverview: Bool
    @State private var showsModelDetail: Bool
    @State private var showsDeepSeekOnly = false
    @State private var showsDeepSeekOverview = false
    @State private var showsOpenCodeReport = false
    @State private var heatmapMetric: UsageHeatmapMetric = .requests

    /// `startsWithOverview` and `startsWithModelDetail` exist for offscreen QA
    /// snapshots. Production uses the defaults: overview first, models closed.
    init(
        usage: UsageEngine,
        model: AppModel,
        isVisible: Bool = true,
        startsWithOverview: Bool = true,
        startsWithModelDetail: Bool = false
    ) {
        _usage = ObservedObject(wrappedValue: usage)
        _model = ObservedObject(wrappedValue: model)
        self.isVisible = isVisible
        _showsOverview = State(initialValue: startsWithOverview)
        _showsModelDetail = State(initialValue: startsWithModelDetail)
    }

    var body: some View {
        LazyVStack(spacing: 10) {
            if !usage.hasEnabledSources {
                setupHint
            } else if eligibleSources.isEmpty {
                unavailableHint
            } else {
                controls

                if hasAvailabilityNotes {
                    availabilityNotice
                }
                if let scanError = usage.scanError {
                    PanelNotice(kind: .error, title: "扫描失败", detail: scanError)
                }
                if let queryError = usage.queryError {
                    PanelNotice(kind: .error, title: "读取失败", detail: queryError)
                }
                if !usage.failures.isEmpty {
                    partialNotice
                }

                if isShowingOverview {
                    overviewContent
                } else {
                    sourceContent
                }

                PanelFootnote(
                    text: "只读取已启用或手动发现后启用的本地路径；不后台扫描默认目录。",
                    help: "用量只从设置中明确启用的本地目录或数据库读取；自动配置也必须由你点按后才运行，不上传、不后台扫描默认目录。"
                )
            }

            if model.settingsStore.settings.openCodeGoAccounts.contains(where: \.enabled) {
                PanelSurface {
                    DisclosureGroup("OpenCode 工作区用量", isExpanded: $showsOpenCodeReport) {
                        if showsOpenCodeReport {
                            OpenCodeWorkspaceUsageView(model: model)
                        }
                    }
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                }
            }
            zenLink
        }
        .padding(.horizontal, 11)
        .padding(.top, 9)
        .padding(.bottom, 10)
        .onAppear {
            syncHeatmapScope()
        }
        .onChange(of: isShowingOverview) { _ in
            syncHeatmapScope()
        }
        .onChange(of: usage.activeSource) { _ in
            syncHeatmapScope()
        }
        .onChange(of: usage.configuredSources) { sources in
            let selectable = sources.filter { $0 != .ccSwitch }
            if !selectable.contains(usage.activeSource) {
                showsOverview = true
                showsModelDetail = false
            }
            syncHeatmapScope()
        }
    }

    /// Keeps the engine's heatmap scope aligned with what is actually on
    /// screen. The engine stays the single owner of the async daily queries,
    /// so a fast overview/source switch cannot leave the other scope's rows
    /// painted under the new heading.
    private func syncHeatmapScope() {
        let scope: UsageHeatmapScope = isShowingOverview
            ? .overview
            : .source(usage.activeSource)
        usage.setHeatmapScope(scope)
    }

    // MARK: Scope

    private var eligibleSources: [UsageSource] {
        usage.configuredSources.filter { UsageSource.dashboardSources.contains($0) }
    }

    private var overviewSources: [UsageSource] {
        eligibleSources.filter { UsageOverviewAggregate.includedSources.contains($0) }
    }

    private var isShowingOverview: Bool {
        showsOverview || !eligibleSources.contains(usage.activeSource)
    }

    private var overview: UsageOverviewAggregate {
        UsageOverviewAggregate.make(from: usage.summaries)
    }

    private var deepSeekSummaries: [UsageSummary] {
        usage.summaries.filter {
            UsageOverviewAggregate.includedSources.contains($0.source) && UsageOverviewAggregate.isDeepSeek($0)
        }
    }

    private var missingOverviewSources: [UsageSource] {
        let present = Set(overview.sourcesWithData)
        return overviewSources.filter { !present.contains($0) }
    }

    private func selectOverview() {
        // Retarget the engine before the page state changes so a frame can
        // never paint source rows under the overview heading (or the reverse).
        usage.setHeatmapScope(.overview)
        showsOverview = true
        showsModelDetail = false
    }

    private func selectSource(_ source: UsageSource) {
        usage.setHeatmapScope(.source(source))
        showsOverview = false
        showsModelDetail = false
        usage.selectSource(source)
    }

    @ViewBuilder
    private var overviewContent: some View {
        if overview.hasRows {
            overviewTotalsCard
            heatmapSection
            if !deepSeekSummaries.isEmpty {
                deepSeekOverviewCard
            }
        } else if overviewSources.isEmpty {
            PanelSurface {
                UsageEmptyState(
                    symbol: "square.stack.3d.up",
                    title: "总览来源未启用",
                    message: "在设置或通过自动配置启用本机会话来源后，这里会显示总计。",
                    actionTitle: "打开设置",
                    action: { model.openSettings?() }
                )
                .padding(11)
            }
        } else if usage.hasScanned, usage.queryError == nil, usage.scanError == nil {
            heatmapSection
            noDataHint
        }
    }

    private var deepSeekOverviewCard: some View {
        let summaries = deepSeekSummaries
        let aggregate = UsageOverviewAggregate.make(from: summaries)
        return PanelSurface {
            DisclosureGroup(isExpanded: $showsDeepSeekOverview) {
                if showsDeepSeekOverview {
                    totalsGrid(aggregate, modelCaption: nil)
                        .padding(.vertical, 5)
                    ForEach(Array(summaries.enumerated()), id: \.offset) { _, summary in
                        PanelDivider()
                        Text(summary.source.title)
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 5)
                        UsageModelRow(summary: summary)
                    }
                }
            } label: {
                HStack {
                    Text("DeepSeek 用量").font(.system(size: 10, weight: .semibold))
                    Spacer()
                    Text("\(Display.compactCount(Int64(aggregate.requests))) 次")
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .help("DeepSeek 模型在各本机来源的用量，已计入总览。")
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
    }

    @ViewBuilder
    private var sourceContent: some View {
        if !usage.visibleSummaries.isEmpty {
            sourceTotalsCard
        }
        heatmapSection
        if !usage.visibleSummaries.isEmpty {
            modelDetailCard
        } else if usage.hasScanned, usage.queryError == nil, usage.scanError == nil {
            noDataHint
        }
    }

    // MARK: Empty states

    private var setupHint: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 9) {
                    ZStack {
                        Circle()
                            .fill(PanelPalette.accent.opacity(0.09))
                        Image(systemName: "folder.badge.gearshape")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(PanelPalette.accent)
                    }
                    .frame(width: 30, height: 30)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("尚未启用用量来源")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("自动配置只读扫描常见的本地用量目录，命中后才写入设置；也可在设置中手动指定日志或数据库路径。")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 6) {
                    autoConfigButton(title: "自动配置")
                    secondaryAction("打开设置") {
                        model.openSettings?()
                    }
                }

                autoConfigStatus
            }
            .padding(11)
        }
    }

    private var unavailableHint: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 7) {
                Text(usage.configuredSources.isEmpty ? "来源不可用" : "没有可展示的用量来源")
                    .font(.system(size: 11, weight: .semibold))

                ForEach(UsageSource.configurableUsageSources, id: \.rawValue) { source in
                    if let note = usage.availabilityNotes[source] {
                        HStack(alignment: .top, spacing: 5) {
                            Circle()
                                .fill(tint(for: source).opacity(0.6))
                                .frame(width: 4, height: 4)
                                .padding(.top, 4)
                            Text(source.title)
                                .font(.system(size: 9.5, weight: .medium))
                            Text(note)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                    }
                }

                HStack(spacing: 6) {
                    autoConfigButton(title: "自动配置")
                    Button("检查路径") {
                        model.openSettings?()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(PanelPalette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(PanelPalette.accent.opacity(0.10))
                    )
                }
                .padding(.top, 1)
            }
            .padding(11)
        }
    }

    private var noDataHint: some View {
        PanelSurface {
            UsageEmptyState(
                symbol: "tray",
                title: "没有用量记录",
                message: "已读取所选来源，但\(usage.selectedRange.caption)没有匹配记录。可切换时间范围或来源。"
            )
            .padding(11)
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                scopeChip(
                    title: "总览",
                    tint: PanelPalette.accent,
                    isActive: isShowingOverview,
                    action: selectOverview
                )
                Menu {
                    ForEach(eligibleSources, id: \.rawValue) { source in
                        Button(source.title) { selectSource(source) }
                    }
                } label: {
                    Text(isShowingOverview ? "按来源" : usage.activeSource.title)
                        .font(.system(size: 10, weight: .medium))
                }
                .fixedSize()
                Spacer(minLength: 2)
            }

            // The header owns refresh; range, discovery, and freshness share
            // one line so four source chips still fit a narrow panel.
            HStack(spacing: 7) {
                UsageRangeControl(selection: $usage.selectedRange)

                Spacer(minLength: 4)

                discoverEntry

                Text(freshness)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(lastScanHelp)
            }

            autoConfigStatus
        }
    }

    private func scopeChip(
        title: String,
        tint: Color,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle()
                    .fill(isActive ? tint : Color.secondary.opacity(0.45))
                    .frame(width: 4.5, height: 4.5)
                Text(title)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(isActive ? Color.primary : Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 3.5)
            .background(
                Capsule(style: .continuous)
                    .fill(isActive ? tint.opacity(0.11) : PanelPalette.surfaceQuiet)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isActive ? tint.opacity(0.18) : PanelPalette.hairline,
                        lineWidth: 0.5
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityLabel(title)
    }

    private var hasAvailabilityNotes: Bool {
        UsageSource.configurableUsageSources.contains { usage.availabilityNotes[$0] != nil }
    }

    private var freshness: String {
        if usage.isScanning { return "扫描中…" }
        guard let lastScanAt = usage.lastScanAt else { return "尚未扫描" }
        return Display.freshness(lastScanAt)
    }

    private var lastScanHelp: String {
        guard let lastScanAt = usage.lastScanAt else { return "尚未扫描已启用的来源" }
        return "上次扫描 \(Display.dateTime(lastScanAt))"
    }

    // MARK: Auto configuration

    private func startAutoConfigure() {
        // One in-flight discovery at a time. The button is disabled while it
        // runs, so repeated clicks cannot queue duplicate writes.
        guard !isAutoConfiguring else { return }
        isAutoConfiguring = true
        autoConfigMessage = nil
        autoConfigFailed = false

        Task { @MainActor in
            let added = await model.configureUsageSourcesAutomatically()
            isAutoConfiguring = false
            if added > 0 {
                autoConfigFailed = false
                autoConfigMessage = "已启用 \(added) 个本地来源。"
                // AppModel starts the corresponding scan itself; the settings
                // change observer has already invalidated any previous rows.
            } else {
                autoConfigFailed = true
                autoConfigMessage = "未发现可用的本地用量来源。可在设置中手动指定日志或数据库路径。"
            }
        }
    }

    private func autoConfigButton(title: String) -> some View {
        Button {
            startAutoConfigure()
        } label: {
            HStack(spacing: 4) {
                if isAutoConfiguring {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.5)
                        .frame(width: 8, height: 8)
                } else {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 8))
                }
                Text(isAutoConfiguring ? "正在发现…" : title)
                    .font(.system(size: 9.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(PanelPalette.accent)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(PanelPalette.accent.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(PanelPalette.accent.opacity(0.18), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .opacity(isAutoConfiguring ? 0.65 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isAutoConfiguring)
        .help("只读扫描常见的本地用量目录；不会读取账号、密钥或发起网络请求")
        .accessibilityLabel(isAutoConfiguring ? "正在发现用量来源" : "自动配置用量来源")
    }

    private func secondaryAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(PanelPalette.surfaceQuiet)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(PanelPalette.hairline, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private var discoverEntry: some View {
        Button {
            startAutoConfigure()
        } label: {
            HStack(spacing: 3) {
                if isAutoConfiguring {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.45)
                        .frame(width: 7, height: 7)
                } else {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 7.5))
                }
                Text(isAutoConfiguring ? "发现中" : "发现来源")
                    .font(.system(size: 8.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Capsule(style: .continuous).fill(PanelPalette.surfaceQuiet))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(PanelPalette.hairline, lineWidth: 0.5)
            )
            .contentShape(Capsule(style: .continuous))
            .opacity(isAutoConfiguring ? 0.65 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isAutoConfiguring)
        .help("扫描本机已有的本地用量目录；不会读取账号、密钥或发起网络请求")
        .accessibilityLabel("发现本机用量来源")
    }

    @ViewBuilder
    private var autoConfigStatus: some View {
        if let message = autoConfigMessage {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: autoConfigFailed ? "info.circle" : "checkmark.circle")
                    .font(.system(size: 8))
                    .foregroundStyle(autoConfigFailed ? PanelPalette.warning : PanelPalette.success)
                Text(message)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if autoConfigFailed, usage.hasEnabledSources {
                    Button("打开设置") {
                        model.openSettings?()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(PanelPalette.accent)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Notices

    private var availabilityNotice: some View {
        let lines = UsageSource.configurableUsageSources.compactMap { source -> String? in
            guard let note = usage.availabilityNotes[source] else { return nil }
            return "\(source.title)：\(note)"
        }
        return PanelNotice(
            kind: .warning,
            title: "部分来源不可用",
            detail: lines.joined(separator: "\n")
        )
    }

    private var partialNotice: some View {
        PanelNotice(
            kind: .warning,
            title: "部分数据：\(usage.failures.count) 个位置读取失败",
            detail: usage.failures.prefix(2).joined(separator: "\n")
        )
    }

    // MARK: Daily heatmap

    @ViewBuilder
    private var heatmapSection: some View {
        if let state = heatmapState {
            UsageHeatmapCard(
                scope: heatmapScope,
                sourceCount: overviewSources.count,
                state: state,
                metric: $heatmapMetric,
                selectedDay: usage.selectedHeatmapDay,
                detail: dayDetailState,
                dataRevision: usage.heatmapRevision,
                isVisible: isVisible,
                isUpdating: usage.dailyPhase == .loading && !usage.dailyTotals.isEmpty,
                calendar: usage.heatmapCalendar,
                onSelectDay: { usage.selectHeatmapDay($0) },
                onRetry: { usage.reloadDailyDetail() },
                onRetryDetail: { usage.retryDayDetail() }
            )
        }
    }

    /// The heatmap's scope follows the visible page, not the source picker.
    /// The engine uses the same value for both its 30-day totals and the
    /// selected day's source/model query.
    private var heatmapScope: UsageHeatmapScope {
        isShowingOverview ? .overview : .source(usage.activeSource)
    }

    private var heatmapState: UsageHeatmapCardState? {
        // The engine owns the async query; only draw rows that are tagged with
        // the exact scope this page is showing. A mismatch means the switch is
        // still in flight, so show the compact loading row instead of the
        // previous scope's grid.
        guard usage.dailyScope == heatmapScope else {
            return usage.dailyPhase == .idle ? nil : .loading
        }
        switch usage.dailyPhase {
        case .idle:
            return nil
        case .loading:
            // Keep the previous grid on screen while a same-scope reload
            // runs; only an empty first load shows the compact loading row.
            return usage.dailyTotals.isEmpty ? .loading : .ready(heatmapGrid)
        case .ready:
            return .ready(heatmapGrid)
        case .unavailable:
            return .unsupported
        case .failed:
            return .failed
        }
    }

    private var dayDetailState: UsageDayDetailState {
        switch usage.dayDetailPhase {
        case .idle:
            return .idle
        case .loading:
            return .loading
        case .ready:
            return .ready(usage.dayDetail)
        case .unavailable:
            return .unavailable
        case .failed:
            return .failed
        }
    }

    private var heatmapGrid: UsageHeatmapGrid {
        UsageHeatmapGrid.make(
            totals: usage.dailyTotals,
            now: Date(),
            calendar: usage.heatmapCalendar
        )
    }

    // MARK: Totals

    private var overviewTotalsCard: some View {
        let aggregate = overview
        return PanelSurface {
            VStack(alignment: .leading, spacing: 8) {
                Text("总览 · \(usage.selectedRange.caption)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)

                totalsGrid(aggregate, modelCaption: "点击来源查看明细")

                if let coverage = overviewCoverage {
                    Text(coverage)
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if aggregate.didClamp {
                    Text("合计超出 Int64 范围，已按上限饱和显示。")
                        .font(.system(size: 8.5))
                        .foregroundStyle(PanelPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
        }
    }

    private var sourceTotalsCard: some View {
        let aggregate = UsageOverviewAggregate.make(
            from: usage.visibleSummaries,
            sources: [usage.activeSource]
        )
        return PanelSurface {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(usage.activeSource.title) · \(usage.selectedRange.caption)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)

                totalsGrid(aggregate, modelCaption: aggregate.modelCount > 0 ? "展开查看" : nil)

                if aggregate.didClamp {
                    Text("合计超出 Int64 范围，已按上限饱和显示。")
                        .font(.system(size: 8.5))
                        .foregroundStyle(PanelPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
        }
    }

    private func totalsGrid(
        _ aggregate: UsageOverviewAggregate,
        modelCaption: String?
    ) -> some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: 8),
                GridItem(.flexible(), spacing: 8),
                GridItem(.flexible(), spacing: 8)
            ],
            spacing: 8
        ) {
            UsageMetric(
                title: "请求 / 回合",
                value: Display.compactCount(Int64(aggregate.requests)),
                exact: Display.count(Int64(aggregate.requests)) + " 次"
            )
            UsageMetric(
                title: "输入",
                value: Display.compactCount(aggregate.input),
                exact: Display.count(aggregate.input) + " tokens"
            )
            UsageMetric(
                title: "输出",
                value: Display.compactCount(aggregate.output),
                exact: Display.count(aggregate.output) + " tokens"
            )
            UsageMetric(
                title: "缓存",
                value: aggregate.cached.map { Display.compactCount($0) } ?? "—",
                caption: aggregate.cached == nil ? "部分模型缺失" : nil,
                exact: aggregate.cached.map { Display.count($0) + " tokens" }
            )
            UsageMetric(
                title: "推理",
                value: aggregate.reasoning.map { Display.compactCount($0) } ?? "—",
                caption: aggregate.reasoning == nil ? "部分模型缺失" : nil,
                exact: aggregate.reasoning.map { Display.count($0) + " tokens" }
            )
            UsageMetric(
                title: "模型",
                value: "\(aggregate.modelCount)",
                caption: modelCaption,
                exact: "\(aggregate.modelCount) 个模型"
            )
        }
    }

    private var overviewCoverage: String? {
        guard overview.hasRows else { return nil }
        let included = overview.sourcesWithData.map(\.title).joined(separator: "、")
        var text = "已汇总 \(included)"
        let missing = missingOverviewSources.map(\.title)
        if !missing.isEmpty {
            text += "；暂无记录：\(missing.joined(separator: "、"))"
        }
        return text
    }

    // MARK: Models

    private var modelDetailCard: some View {
        PanelSurface {
            VStack(spacing: 0) {
                Button {
                    showsModelDetail.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "list.bullet.rectangle")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(PanelPalette.accent)
                        Text("模型明细")
                            .font(.system(size: 10, weight: .semibold))
                        Text("\(usage.visibleSummaries.count) 个")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text(showsModelDetail ? "收起" : "展开")
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(PanelPalette.accent)
                        Image(systemName: showsModelDetail ? "chevron.up" : "chevron.down")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(PanelPalette.accent)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("展开每个模型的请求、token 与速度口径")
                .accessibilityLabel(showsModelDetail ? "收起模型明细" : "展开模型明细")

                if showsModelDetail {
                    PanelDivider()
                    Toggle("仅 DeepSeek 模型", isOn: $showsDeepSeekOnly)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 9.5))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if modelDetails.isEmpty {
                        Text("这个范围内没有 DeepSeek 模型记录")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .padding(9)
                    }
                    ForEach(Array(modelDetails.enumerated()), id: \.offset) { index, summary in
                        if index > 0 {
                            PanelDivider()
                        }
                        UsageModelRow(summary: summary)
                    }
                }
            }
        }
    }

    private var modelDetails: [UsageSummary] {
        guard showsDeepSeekOnly else { return usage.visibleSummaries }
        return usage.visibleSummaries.filter(UsageOverviewAggregate.isDeepSeek)
    }

    // MARK: Footer link

    private var zenLink: some View {
        Button {
            if let url = URL(string: "https://opencode.ai/docs/console/billing/") {
                NSWorkspace.shared.open(url)
            }
        } label: {
            HStack(spacing: 3) {
                Text("OpenCode Zen 余额与账单")
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 7, weight: .semibold))
            }
            .font(.system(size: 8.5))
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("在默认浏览器打开 opencode.ai 的账单页面")
        .accessibilityLabel("在默认浏览器打开 OpenCode Zen 余额与账单")
    }

    // MARK: Helpers

    private func tint(for source: UsageSource) -> Color {
        switch source {
        case .codex:
            return PanelPalette.tint(for: .codex)
        case .openCode:
            return PanelPalette.tint(for: .openCode)
        case .ccSwitch:
            return PanelPalette.success
        case .antigravity:
            return PanelPalette.tint(for: .antigravity)
        default:
            return Color.secondary
        }
    }
}

// MARK: - Range control
//
// A small custom segmented control instead of AppKit's `Picker`: it keeps the
// panel's ink, renders in offscreen QA, and has the same keyboard/accessibility
// semantics.

private struct UsageRangeControl: View {
    @Binding var selection: UsageRange

    var body: some View {
        HStack(spacing: 1) {
            ForEach(UsageRange.allCases) { range in
                let isSelected = range == selection
                Button {
                    selection = range
                } label: {
                    Text(range.title)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(isSelected ? PanelPalette.accent : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(isSelected ? PanelPalette.selectedFill : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(1.5)
        .frame(width: 128)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(PanelPalette.surfaceQuiet)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(PanelPalette.hairline, lineWidth: 0.5)
        )
    }
}

// MARK: - Empty state

private struct UsageEmptyState: View {
    let symbol: String
    let title: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(PanelPalette.accent.opacity(0.09))
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(PanelPalette.accent)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(message)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .buttonStyle(.plain)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(PanelPalette.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(PanelPalette.accent.opacity(0.10))
                        )
                        .padding(.top, 1)
                }
            }
        }
    }
}

// MARK: - Metric

private struct UsageMetric: View {
    let title: String
    let value: String
    var caption: String?
    var exact: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0.5) {
            Text(title)
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let caption {
                Text(caption)
                    .font(.system(size: 7.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("\(title)：\(accessibilityText)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(accessibilityText)
    }

    private var accessibilityText: String {
        var text = exact ?? value
        if let caption {
            text += "，\(caption)"
        }
        return text
    }
}

// MARK: - Model row

struct UsageModelRow: View {
    let summary: UsageSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(summary.model)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(summary.model)
                Spacer(minLength: 4)
                Text("\(summary.requests)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                Text("请求")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
            }

            Text(summary.provider)
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            HStack(spacing: 8) {
                tokenMetric("输入", summary.inputTokens)
                tokenMetric("输出", summary.outputTokens)
                tokenMetric("缓存", summary.cachedInputTokens)
                tokenMetric("推理", summary.reasoningTokens)
            }

            HStack(spacing: 5) {
                if let speed = summary.outputTokensPerSecond, summary.speedSamples > 0 {
                    Text(Display.speed(speed))
                        .font(.system(size: 9.5, weight: .medium))
                        .monospacedDigit()
                    Text("· \(summary.speedSamples) 样本")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                    Text("· \(Display.speedBasis(summary.speedBasis))")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(summary.speedBasis ?? "")
                } else {
                    Text("速度：无可靠时长，不计算")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(summary.model)，\(summary.provider)")
        .accessibilityValue(accessibilityDetail)
    }

    private var accessibilityDetail: String {
        var parts = ["请求 \(summary.requests) 次"]
        parts.append("输入 \(Display.count(summary.inputTokens)) tokens")
        parts.append("输出 \(Display.count(summary.outputTokens)) tokens")
        parts.append("缓存 \(summary.cachedInputTokens.map { Display.count($0) + " tokens" } ?? "无数据")")
        parts.append("推理 \(summary.reasoningTokens.map { Display.count($0) + " tokens" } ?? "无数据")")
        if let speed = summary.outputTokensPerSecond, summary.speedSamples > 0 {
            parts.append("速度 \(Display.speed(speed))，\(summary.speedSamples) 个样本")
        } else {
            parts.append("速度未计算，无可靠时长")
        }
        return parts.joined(separator: "，")
    }

    private func tokenMetric(_ title: String, _ value: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 7.5))
                .foregroundStyle(.secondary)
            Text(Display.compactCount(value))
                .font(.system(size: 9.5, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(value.map { "\(title)：\(Display.count($0)) tokens" } ?? "\(title)：无数据")
    }
}
