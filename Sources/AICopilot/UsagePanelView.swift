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
        .task(id: visibility.isVisible) {
            guard visibility.isVisible else { return }
            await model.synchronizeUsageWhileVisible()
        }
    }
}

// MARK: - Frameless Usage Canvas Body

struct UsagePanelBody: View {
    @ObservedObject var usage: UsageEngine
    @ObservedObject var model: AppModel
    let isVisible: Bool

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.panelReduceTransparency) private var transparencyOverride
    @Namespace private var scopeNamespace
    @Namespace private var rangeNamespace

    @State private var isAutoConfiguring = false
    @State private var autoConfigMessage: String?
    @State private var autoConfigFailed = false
    @State private var showsOverview: Bool
    @State private var showsModelDetail: Bool
    @State private var showsDeepSeekOnly = false
    @State private var showsDeepSeekOverview = false
    @State private var showsOpenCodeGoUsage = false
    @State private var showsOpenCodeReport = false
    @State private var heatmapMetric: UsageHeatmapMetric = .requests

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    private var reduceTransparency: Bool {
        transparencyOverride ?? systemReduceTransparency
    }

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
        LazyVStack(spacing: 12) {
            if !usage.hasEnabledSources {
                setupHint
                    .padding(.top, 4)
            } else if eligibleSources.isEmpty {
                unavailableHint
                    .padding(.top, 4)
            } else {
                topDeck

                if heatmapState != nil && (isShowingOverview ? overview.hasRows : !usage.visibleSummaries.isEmpty) {
                    heatmapSection
                        .padding(.horizontal, 14)
                }

                if isShowingOverview ? overview.hasRows : !usage.visibleSummaries.isEmpty {
                    breakdownSurface(includeModelDetail: true, isOverview: isShowingOverview)
                }

                PanelFootnote(
                    text: "只读已启用的本地路径，不后台扫描默认目录。",
                    help: "用量只从设置中明确启用的本地目录或数据库读取；自动配置也必须由你点按后才运行，不上传、不后台扫描默认目录。"
                )
                .padding(.horizontal, 14)
            }

            if model.settingsStore.settings.openCodeGoAccounts.contains(where: \.enabled) {
                VStack(spacing: 0) {
                    PanelDivider(leadingInset: 14, trailingInset: 14, opacity: 0.7)
                    DisclosureGroup("OpenCode 工作区用量", isExpanded: $showsOpenCodeReport) {
                        if showsOpenCodeReport {
                            OpenCodeWorkspaceUsageView(model: model)
                        }
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            zenLink
        }
        .padding(.bottom, 12)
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

    private var overviewSummaries: [UsageSummary] {
        usage.summaries
            .filter { UsageOverviewAggregate.includedSources.contains($0.source) }
            .sorted { lhs, rhs in
                if lhs.requests != rhs.requests { return lhs.requests > rhs.requests }
                return lhs.inputTokens > rhs.inputTokens
            }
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

    private var openCodeGoSummaries: [UsageSummary] {
        usage.summaries.filter {
            UsageOverviewAggregate.includedSources.contains($0.source)
                && $0.provider.lowercased().replacingOccurrences(of: "_", with: "-") == "opencode-go"
        }
    }

    private func selectOverview() {
        usage.setHeatmapScope(.overview)
        if reduceMotion {
            showsOverview = true
            showsModelDetail = false
        } else {
            withAnimation(PanelMotion.snap) {
                showsOverview = true
                showsModelDetail = false
            }
        }
    }

    private func selectSource(_ source: UsageSource) {
        usage.setHeatmapScope(.source(source))
        if reduceMotion {
            showsOverview = false
            showsModelDetail = false
        } else {
            withAnimation(PanelMotion.snap) {
                showsOverview = false
                showsModelDetail = false
            }
        }
        usage.selectSource(source)
    }

    // MARK: Sculpted Asymmetric Overview Deck & States

    private var deckTint: Color {
        isShowingOverview ? PanelPalette.accent : tint(for: usage.activeSource)
    }

    private var topDeck: some View {
        ZStack(alignment: .topLeading) {
            usageOrbitalBackdrop(tint: deckTint)

            VStack(alignment: .leading, spacing: 11) {
                controls

                if hasAvailabilityNotes || usage.scanError != nil || usage.queryError != nil || !usage.failures.isEmpty {
                    noticeStack
                }

                if isShowingOverview {
                    if overview.hasRows {
                        overviewPlate
                    } else if overviewSources.isEmpty {
                        UsageEmptyState(
                            symbol: "square.stack.3d.up",
                            title: "总览来源未启用",
                            message: "在设置或通过自动配置启用本机会话来源后，这里会显示总计。",
                            actionTitle: "打开设置",
                            action: { model.openSettings?() }
                        )
                    } else if usage.hasScanned, usage.queryError == nil, usage.scanError == nil {
                        emptyPlate
                    }
                } else {
                    if !usage.visibleSummaries.isEmpty {
                        sourcePlate
                    } else if usage.hasScanned, usage.queryError == nil, usage.scanError == nil {
                        emptyPlate
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 9)
            .padding(.bottom, 18)
        }
    }

    private func usageOrbitalBackdrop(tint: Color) -> some View {
        let horizon = OrbitalHorizonFieldShape(leftRiseRatio: 0.96, rightRiseRatio: 0.89)
        return ZStack {
            if reduceTransparency {
                horizon.fill(tint.opacity(colorScheme == .dark ? 0.095 : 0.045))
            } else {
                horizon.fill(
                    RadialGradient(
                        colors: [
                            tint.opacity(colorScheme == .dark ? 0.14 : 0.088),
                            tint.opacity(colorScheme == .dark ? 0.04 : 0.022),
                            Color.clear
                        ],
                        center: UnitPoint(x: 0.18, y: 0.42),
                        startRadius: 10,
                        endRadius: 260
                    )
                )
            }
        }
        .overlay(alignment: .bottom) {
            GeometryReader { proxy in
                let rect = proxy.frame(in: .local)
                Path { path in
                    let leftY = rect.height * 0.96
                    let rightY = rect.height * 0.89
                    path.move(to: CGPoint(x: 0, y: leftY))
                    path.addCurve(
                        to: CGPoint(x: rect.width, y: rightY),
                        control1: CGPoint(x: rect.width * 0.30, y: leftY + rect.height * 0.045),
                        control2: CGPoint(x: rect.width * 0.68, y: rect.height * 1.005)
                    )
                }
                .stroke(PanelPalette.hairlineSoft, lineWidth: 0.65)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var overviewPlate: some View {
        VStack(alignment: .leading, spacing: 10) {
            totalsSection(
                title: "用量总览",
                aggregate: overview,
                coverage: overviewCoverage
            )

            if overviewSourceShares.count >= 2 {
                sourceShareBar(shares: overviewSourceShares)
                    .padding(.top, 2)
            }
        }
    }

    private var sourcePlate: some View {
        let aggregate = UsageOverviewAggregate.make(
            from: usage.visibleSummaries,
            sources: [usage.activeSource]
        )
        return totalsSection(
            title: usage.activeSource.title,
            aggregate: aggregate,
            coverage: nil
        )
    }

    private var emptyPlate: some View {
        VStack(alignment: .leading, spacing: 10) {
            if heatmapState != nil {
                heatmapSection
                PanelDivider(opacity: 0.65)
            }
            noDataNote
        }
    }

    private var noDataNote: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "tray")
                .font(.system(size: 13))
                .foregroundStyle(PanelPalette.accent)
                .frame(width: 18)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("没有用量记录")
                    .font(.system(size: 12, weight: .semibold))
                Text("已读取所选来源，但\(usage.selectedRange.caption)没有匹配记录。可切换时间范围或来源。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Empty setup states

    private var setupHint: some View {
        ZStack(alignment: .topLeading) {
            usageOrbitalBackdrop(tint: PanelPalette.accent)

            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        Circle()
                            .strokeBorder(PanelPalette.accent.opacity(0.24), lineWidth: 1)
                            .frame(width: 40, height: 40)
                        Circle()
                            .fill(PanelPalette.accent.opacity(0.09))
                            .frame(width: 34, height: 34)
                        Image(systemName: "folder.badge.gearshape")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(PanelPalette.accent)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("尚未启用用量来源")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("自动配置只读扫描常见的本地用量目录，命中后才写入设置；也可在设置中手动指定日志或数据库路径。")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineSpacing(1.5)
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
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
        }
    }

    private var unavailableHint: some View {
        ZStack(alignment: .topLeading) {
            usageOrbitalBackdrop(tint: PanelPalette.warning)

            VStack(alignment: .leading, spacing: 9) {
                Text(usage.configuredSources.isEmpty ? "来源不可用" : "没有可展示的用量来源")
                    .font(.system(size: 13, weight: .semibold))

                ForEach(UsageSource.configurableUsageSources, id: \.rawValue) { source in
                    if let note = usage.availabilityNotes[source] {
                        HStack(alignment: .top, spacing: 6) {
                            Circle()
                                .fill(tint(for: source).opacity(0.75))
                                .frame(width: 5, height: 5)
                                .padding(.top, 4)
                            Text(source.title)
                                .font(.system(size: 10, weight: .semibold))
                            Text(note)
                                .font(.system(size: 9.5))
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
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(PanelPalette.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(PanelPalette.selectedFill)
                    )
                }
                .padding(.top, 1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
        }
    }

    // MARK: Frameless Proportional Core Totals

    private func totalsSection(
        title: String,
        aggregate: UsageOverviewAggregate,
        coverage: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .tracking(-0.2)
                    .lineLimit(1)

                if let coverage {
                    Text(coverage)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityAddTraits(.isHeader)

            // Tier 1: 3 Frameless Core Columns with fine vertical hairlines
            HStack(alignment: .center, spacing: 10) {
                primaryMetricColumn(
                    label: "请求",
                    value: Display.count(Int64(aggregate.requests)),
                    unit: "次",
                    exact: "\(Display.count(Int64(aggregate.requests))) 次"
                )

                verticalRule

                primaryMetricColumn(
                    label: "输入 tokens",
                    value: Display.compactCount(aggregate.input),
                    unit: nil,
                    exact: "\(Display.count(aggregate.input)) tokens"
                )

                verticalRule

                primaryMetricColumn(
                    label: "输出 tokens",
                    value: Display.compactCount(aggregate.output),
                    unit: nil,
                    exact: "\(Display.count(aggregate.output)) tokens"
                )
            }
            .padding(.top, 2)

            PanelDivider(opacity: 0.65)

            // Tier 2: Quiet Secondary Metrics (frameless)
            HStack(spacing: 12) {
                secondaryMetric(
                    "缓存 tokens",
                    value: aggregate.cached.map { Display.compactCount($0) } ?? "—",
                    exact: aggregate.cached.map { "\(Display.count($0)) tokens" } ?? "无明细",
                    caption: aggregate.cached == nil ? "缺明细" : nil
                )
                secondaryMetric(
                    "推理 tokens",
                    value: aggregate.reasoning.map { Display.compactCount($0) } ?? "—",
                    exact: aggregate.reasoning.map { "\(Display.count($0)) tokens" } ?? "无明细",
                    caption: aggregate.reasoning == nil ? "缺明细" : nil
                )
                secondaryMetric(
                    "活跃模型",
                    value: "\(aggregate.modelCount)",
                    exact: "\(aggregate.modelCount) 个模型",
                    caption: nil
                )
            }

            if aggregate.didClamp {
                Text("合计超出 Int64 范围，已按上限饱和显示。")
                    .font(.system(size: 9.5))
                    .foregroundStyle(PanelPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var verticalRule: some View {
        Rectangle()
            .fill(PanelPalette.hairlineSoft)
            .frame(width: 0.5, height: 28)
            .accessibilityHidden(true)
    }

    private func primaryMetricColumn(
        label: String,
        value: String,
        unit: String?,
        exact: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2.5) {
            Text(label)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2.5) {
                Text(value)
                    .font(.system(size: 20.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .tracking(-0.4)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : PanelMotion.numeric, value: value)
                if let unit {
                    Text(unit)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("\(label)：\(exact)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(exact)
    }

    private func secondaryMetric(
        _ label: String,
        value: String,
        exact: String,
        caption: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : PanelMotion.numeric, value: value)
                if let caption {
                    Text(caption)
                        .font(.system(size: 8))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("\(label)：\(exact)\(caption.map { "，\($0)" } ?? "")")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(exact + (caption.map { "，\($0)" } ?? ""))
    }

    // MARK: Source Contribution Stacked Bar

    private struct SourceShare: Identifiable {
        let source: UsageSource
        let requests: Int
        let fraction: Double

        var id: String { source.rawValue }
    }

    private var overviewSourceShares: [SourceShare] {
        var counts: [UsageSource: Int] = [:]
        var total = 0
        for summary in overviewSummaries {
            counts[summary.source, default: 0] += max(0, summary.requests)
            total += max(0, summary.requests)
        }
        guard total > 0 else { return [] }
        return UsageSource.overviewSources.compactMap { source in
            guard let count = counts[source], count > 0 else { return nil }
            return SourceShare(
                source: source,
                requests: count,
                fraction: Double(count) / Double(total)
            )
        }
    }

    private func sourceShareBar(shares: [SourceShare]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            GeometryReader { proxy in
                let totalGap = CGFloat(max(0, shares.count - 1)) * 2
                let usableWidth = max(1, proxy.size.width - totalGap)
                HStack(spacing: 2) {
                    ForEach(shares) { item in
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(tint(for: item.source))
                            .frame(width: max(4, usableWidth * CGFloat(item.fraction)))
                    }
                }
            }
            .frame(height: 5.5)
            .accessibilityHidden(true)

            HStack(spacing: 8) {
                ForEach(shares) { item in
                    Button {
                        selectSource(item.source)
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(tint(for: item.source))
                                .frame(width: 5, height: 5)
                            Text(item.source.title)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text("\(Int((item.fraction * 100).rounded()))%")
                                .font(.system(size: 9, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("切换到 \(item.source.title) 详情（\(Display.count(Int64(item.requests))) 次请求）")
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var overviewCoverage: String? {
        guard overview.hasRows else { return nil }
        let included = overview.sourcesWithData.map(\.title).joined(separator: "、")
        var parts = ["已汇总 \(included)"]
        let activeDays = usage.dailyScope == .overview
            ? Set(usage.dailyTotals.filter { $0.requests > 0 }.map(\.source)) : []
        let outsideRange = missingOverviewSources.filter { activeDays.contains($0) }.map(\.title)
        let missing = missingOverviewSources.filter { !activeDays.contains($0) }.map(\.title)
        if !outsideRange.isEmpty {
            parts.append("近 30 天另有 \(outsideRange.joined(separator: "、"))")
        }
        if !missing.isEmpty {
            parts.append("范围内无 \(missing.joined(separator: "、"))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                sourceStrip
                Spacer(minLength: 4)
                rangeControl
            }

            HStack(spacing: 7) {
                freshnessView
                Spacer(minLength: 4)
                discoverEntry
            }

            autoConfigStatus
        }
    }

    @ViewBuilder
    private var sourceStrip: some View {
        if eligibleSources.count <= 3 {
            HStack(spacing: 3) {
                scopePill(
                    title: "总览",
                    tint: PanelPalette.accent,
                    isActive: isShowingOverview,
                    action: selectOverview
                )
                ForEach(eligibleSources, id: \.rawValue) { source in
                    scopePill(
                        title: source.title,
                        tint: tint(for: source),
                        isActive: !isShowingOverview && usage.activeSource == source,
                        action: { selectSource(source) }
                    )
                }
            }
        } else {
            HStack(spacing: 4) {
                scopePill(
                    title: "总览",
                    tint: PanelPalette.accent,
                    isActive: isShowingOverview,
                    action: selectOverview
                )
                sourceMenu
            }
        }
    }

    private func scopePill(
        title: String,
        tint: Color,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                Circle()
                    .fill(isActive ? tint : tint.opacity(0.45))
                    .frame(width: 5, height: 5)
                Text(title)
                    .font(.system(size: 10, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? Color.primary : Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background {
                if isActive {
                    Capsule(style: .continuous)
                        .fill(tint.opacity(0.13))
                        .matchedGeometryEffect(id: "usage-scope-pill", in: scopeNamespace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityLabel(title)
    }

    private var sourceMenu: some View {
        Menu {
            ForEach(eligibleSources, id: \.rawValue) { source in
                Button(source.title) { selectSource(source) }
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(
                        isShowingOverview
                            ? Color.secondary.opacity(0.42)
                            : tint(for: usage.activeSource)
                    )
                    .frame(width: 5, height: 5)
                Text(isShowingOverview ? "按来源" : usage.activeSource.title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isShowingOverview ? Color.secondary : Color.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(isShowingOverview ? Color.secondary : Color.primary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .background(
                Capsule(style: .continuous)
                    .fill(
                        isShowingOverview
                            ? PanelPalette.surfaceQuiet
                            : tint(for: usage.activeSource).opacity(0.14)
                    )
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isShowingOverview
                            ? PanelPalette.hairline
                            : tint(for: usage.activeSource).opacity(0.26),
                        lineWidth: 0.5
                    )
            )
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("选择一个本地来源，只看它自己的用量")
        .accessibilityLabel(isShowingOverview ? "按来源选择" : "来源：\(usage.activeSource.title)")
    }

    private var rangeControl: some View {
        HStack(spacing: 1.5) {
            ForEach(UsageRange.allCases) { range in
                let isSelected = range == usage.selectedRange
                Button {
                    if reduceMotion {
                        usage.selectedRange = range
                    } else {
                        withAnimation(PanelMotion.snap) {
                            usage.selectedRange = range
                        }
                    }
                } label: {
                    Text(range.title)
                        .font(.system(size: 9.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? PanelPalette.accent : Color.secondary)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3.5)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(PanelPalette.surfaceElevated)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .strokeBorder(PanelPalette.accent.opacity(0.24), lineWidth: 0.5)
                                    )
                                    .matchedGeometryEffect(id: "usage-range-pill", in: rangeNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .accessibilityLabel("时间范围：\(range.caption)")
            }
        }
        .padding(2)
        .background(
            Capsule(style: .continuous)
                .fill(PanelPalette.surfaceQuiet)
        )
    }

    private var freshnessView: some View {
        HStack(spacing: 4) {
            Image(systemName: "clock")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(freshness)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .help(lastScanHelp)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(lastScanHelp)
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
            HStack(spacing: 5) {
                if isAutoConfiguring {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.5)
                        .frame(width: 9, height: 9)
                } else {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 9))
                }
                Text(isAutoConfiguring ? "正在发现…" : title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(PanelPalette.accent)
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(PanelPalette.selectedFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(PanelPalette.accent.opacity(0.24), lineWidth: 0.6)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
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
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(PanelPalette.surfaceQuiet)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(PanelPalette.hairline, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var discoverEntry: some View {
        Button {
            startAutoConfigure()
        } label: {
            HStack(spacing: 4) {
                if isAutoConfiguring {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.45)
                        .frame(width: 8, height: 8)
                } else {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 8.5))
                }
                Text(isAutoConfiguring ? "发现中" : "发现来源")
                    .font(.system(size: 9.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 3.5)
            .background(Capsule(style: .continuous).fill(PanelPalette.surfaceQuiet))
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
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: autoConfigFailed ? "info.circle" : "checkmark.circle")
                    .font(.system(size: 9))
                    .foregroundStyle(autoConfigFailed ? PanelPalette.warning : PanelPalette.success)
                Text(message)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if autoConfigFailed, usage.hasEnabledSources {
                    Button("打开设置") {
                        model.openSettings?()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(PanelPalette.accent)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Notices

    @ViewBuilder
    private var noticeStack: some View {
        VStack(spacing: 6) {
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
        }
    }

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
            title: "部分读取失败 · \(usage.failures.count) 处",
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

    private var heatmapScope: UsageHeatmapScope {
        isShowingOverview ? .overview : .source(usage.activeSource)
    }

    private var heatmapState: UsageHeatmapCardState? {
        guard usage.dailyScope == heatmapScope else {
            return usage.dailyPhase == .idle ? nil : .loading
        }
        switch usage.dailyPhase {
        case .idle:
            return nil
        case .loading:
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

    // MARK: Breakdown & Always-Discoverable Model Details (Frameless)

    private func breakdownSurface(includeModelDetail: Bool, isOverview: Bool) -> some View {
        let baseSummaries = isOverview ? overviewSummaries : usage.visibleSummaries
        let hasModels = includeModelDetail && !baseSummaries.isEmpty
        let hasOpenCodeGo = (!isOverview ? usage.activeSource == .openCode : true) && !openCodeGoSummaries.isEmpty
        let hasDeepSeek = isOverview && !deepSeekSummaries.isEmpty

        return VStack(spacing: 0) {
            if hasModels || hasOpenCodeGo || hasDeepSeek {
                PanelDivider(leadingInset: 14, trailingInset: 14, opacity: 0.7)
            }
            if hasModels {
                modelDetailSection(baseSummaries: baseSummaries, showSourceCaption: isOverview)
            }
            if hasOpenCodeGo {
                if hasModels { PanelDivider(leadingInset: 14, trailingInset: 14, opacity: 0.7) }
                providerDisclosureRow(
                    title: "OpenCode Go 渠道汇总",
                    summaries: openCodeGoSummaries,
                    expanded: $showsOpenCodeGoUsage
                )
            }
            if hasDeepSeek {
                if hasModels || hasOpenCodeGo { PanelDivider(leadingInset: 14, trailingInset: 14, opacity: 0.7) }
                providerDisclosureRow(
                    title: "DeepSeek 汇总",
                    summaries: deepSeekSummaries,
                    expanded: $showsDeepSeekOverview
                )
            }
        }
    }

    private func providerDisclosureRow(
        title: String,
        summaries: [UsageSummary],
        expanded: Binding<Bool>
    ) -> some View {
        let aggregate = UsageOverviewAggregate.make(from: summaries)
        return DisclosureGroup(isExpanded: expanded) {
            VStack(alignment: .leading, spacing: 9) {
                providerTotalsRow(aggregate)
                ForEach(Array(summaries.enumerated()), id: \.offset) { index, summary in
                    if index > 0 {
                        PanelDivider(leadingInset: 2)
                    }
                    UsageModelRow(summary: summary, sourceCaption: summary.source.title)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 10)
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(Display.count(Int64(aggregate.requests)))
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("次")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .help("这些请求已按调用客户端计入总览。")
    }

    private func providerTotalsRow(_ aggregate: UsageOverviewAggregate) -> some View {
        HStack(alignment: .top, spacing: 10) {
            providerReading(
                "请求",
                value: Display.count(Int64(aggregate.requests)),
                exact: "\(Display.count(Int64(aggregate.requests))) 次"
            )
            providerReading(
                "输入",
                value: Display.compactCount(aggregate.input),
                exact: "\(Display.count(aggregate.input)) tokens"
            )
            providerReading(
                "输出",
                value: Display.compactCount(aggregate.output),
                exact: "\(Display.count(aggregate.output)) tokens"
            )
            providerReading(
                "缓存",
                value: aggregate.cached.map { Display.compactCount($0) } ?? "—",
                exact: aggregate.cached.map { "\(Display.count($0)) tokens" } ?? "无明细"
            )
        }
        .accessibilityElement(children: .contain)
    }

    private func providerReading(_ label: String, value: String, exact: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("\(label)：\(exact)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(exact)
    }

    // MARK: Models

    private func modelDetailSection(baseSummaries: [UsageSummary], showSourceCaption: Bool) -> some View {
        let filtered = showsDeepSeekOnly
            ? baseSummaries.filter(UsageOverviewAggregate.isDeepSeek)
            : baseSummaries
        let displayed = showsModelDetail ? filtered : Array(filtered.prefix(3))
        let peakRequests = max(1, filtered.map(\.requests).max() ?? 1)
        let hasDeepSeek = baseSummaries.contains(where: UsageOverviewAggregate.isDeepSeek)

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "cpu")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(PanelPalette.accent)
                Text("模型与来源明细")
                    .font(.system(size: 11.5, weight: .semibold))
                Text("\(filtered.count) 个")
                    .font(.system(size: 9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)

                if hasDeepSeek {
                    deepSeekFilterChip
                }

                if filtered.count > 3 {
                    Button {
                        if reduceMotion {
                            showsModelDetail.toggle()
                        } else {
                            withAnimation(PanelMotion.transition) {
                                showsModelDetail.toggle()
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(showsModelDetail ? "收起" : "全部 \(filtered.count)")
                                .font(.system(size: 9.5, weight: .semibold))
                            Image(systemName: showsModelDetail ? "chevron.up" : "chevron.down")
                                .font(.system(size: 7.5, weight: .bold))
                        }
                        .foregroundStyle(PanelPalette.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule(style: .continuous).fill(PanelPalette.selectedFill))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showsModelDetail ? "收起模型明细" : "展开全部模型明细")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)

            if displayed.isEmpty {
                Text("这个范围内没有 DeepSeek 模型记录")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            } else {
                ForEach(Array(displayed.enumerated()), id: \.offset) { index, summary in
                    if index > 0 {
                        PanelDivider(leadingInset: 14, trailingInset: 14, opacity: 0.65)
                    }
                    UsageModelRow(
                        summary: summary,
                        sourceCaption: showSourceCaption ? summary.source.title : nil,
                        shareFraction: Double(summary.requests) / Double(peakRequests),
                        shareTint: tint(for: summary.source)
                    )
                }
            }
        }
    }

    private var deepSeekFilterChip: some View {
        Button {
            showsDeepSeekOnly.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: showsDeepSeekOnly ? "checkmark.square.fill" : "square")
                    .font(.system(size: 9.5, weight: .medium))
                Text("仅 DeepSeek")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(showsDeepSeekOnly ? PanelPalette.accent : Color.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(showsDeepSeekOnly ? PanelPalette.selectedFill : PanelPalette.surfaceQuiet)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        showsDeepSeekOnly ? PanelPalette.accent.opacity(0.24) : PanelPalette.hairline,
                        lineWidth: 0.5
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(showsDeepSeekOnly ? [.isSelected] : [])
        .accessibilityLabel("仅显示 DeepSeek 模型")
        .help("只列出 DeepSeek 模型；请求与 token 的统计口径不变")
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
                    .font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 9.5))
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

// MARK: - Empty state

private struct UsageEmptyState: View {
    let symbol: String
    let title: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            ZStack {
                Circle()
                    .fill(PanelPalette.accent.opacity(0.10))
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(PanelPalette.accent)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(PanelPalette.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(PanelPalette.selectedFill)
                        )
                        .padding(.top, 1)
                }
            }
        }
    }
}

// MARK: - Model row

struct UsageModelRow: View {
    let summary: UsageSummary
    var sourceCaption: String?
    var shareFraction: Double?
    var shareTint: Color = PanelPalette.accent

    init(
        summary: UsageSummary,
        sourceCaption: String? = nil,
        shareFraction: Double? = nil,
        shareTint: Color = PanelPalette.accent
    ) {
        self.summary = summary
        self.sourceCaption = sourceCaption
        self.shareFraction = shareFraction
        self.shareTint = shareTint
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4.5) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(summary.model)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(summary.model)
                if let sourceCaption {
                    Text(sourceCaption)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(shareTint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule(style: .continuous)
                                .fill(shareTint.opacity(0.11))
                        )
                }
                Spacer(minLength: 4)
                Text("\(summary.requests)")
                    .font(.system(size: 11.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("次")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
            }

            if let shareFraction {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(PanelPalette.track)
                        Capsule(style: .continuous)
                            .fill(shareTint.opacity(0.85))
                            .frame(width: max(4, proxy.size.width * CGFloat(min(1, max(0, shareFraction)))))
                    }
                }
                .frame(height: 2.5)
                .accessibilityHidden(true)
            }

            HStack(spacing: 10) {
                tokenMetric("输入", summary.inputTokens)
                tokenMetric("输出", summary.outputTokens)
                tokenMetric("缓存", summary.cachedInputTokens)
                tokenMetric("推理", summary.reasoningTokens)
            }

            HStack(spacing: 5) {
                Text(summary.provider)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Text("·")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                if let speed = summary.outputTokensPerSecond, summary.speedSamples > 0 {
                    Text(Display.speed(speed))
                        .font(.system(size: 9, weight: .medium))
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
                    Text("速度 — 无可信时长")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityDetail)
    }

    private var accessibilityLabel: String {
        var label = "\(summary.model)，\(summary.provider)"
        if let sourceCaption {
            label += "，\(sourceCaption)"
        }
        return label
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
            parts.append("速度未计算，无可信时长")
        }
        return parts.joined(separator: "，")
    }

    private func tokenMetric(_ title: String, _ value: Int64?) -> some View {
        HStack(spacing: 3) {
            Text(title)
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
            Text(Display.compactCount(value))
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(value.map { "\(title)：\(Display.count($0)) tokens" } ?? "\(title)：无数据")
    }
}
