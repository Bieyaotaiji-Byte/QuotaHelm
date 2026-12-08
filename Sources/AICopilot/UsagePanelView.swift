import AppKit
import SwiftUI
import UsageCore

struct UsagePanelView: View {
    @EnvironmentObject private var usage: UsageEngine
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var visibility: BrandPanelVisibility

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            UsagePanelBody(usage: usage, model: model)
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

    @State private var isAutoConfiguring = false
    @State private var autoConfigMessage: String?
    @State private var autoConfigFailed = false

    var body: some View {
        LazyVStack(spacing: 10) {
            if !usage.hasEnabledSources {
                setupHint
            } else if usage.configuredSources.isEmpty {
                unavailableHint
            } else {
                controls

                if !usage.availabilityNotes.isEmpty {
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

                if !usage.visibleSummaries.isEmpty {
                    totalsCard
                }
                heatmapSection
                if !usage.visibleSummaries.isEmpty {
                    modelList
                } else if usage.hasScanned, usage.queryError == nil, usage.scanError == nil {
                    noDataHint
                }

                PanelFootnote(
                    text: "只读取已启用或手动发现后启用的本地路径；不后台扫描默认目录。",
                    help: "用量只从设置中明确启用的本地目录或数据库读取；自动配置也必须由你点按后才运行，不上传、不后台扫描默认目录。"
                )
            }

            zenLink
        }
        .padding(.horizontal, 11)
        .padding(.top, 9)
        .padding(.bottom, 10)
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
                Text("来源不可用")
                    .font(.system(size: 11, weight: .semibold))

                ForEach(UsageSource.allCases, id: \.rawValue) { source in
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
            HStack(spacing: 5) {
                ForEach(usage.configuredSources, id: \.rawValue) { source in
                    let isActive = source == usage.activeSource
                    Button {
                        usage.selectSource(source)
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(isActive ? tint(for: source) : Color.secondary.opacity(0.45))
                                .frame(width: 4.5, height: 4.5)
                            Text(source.title)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(isActive ? Color.primary : Color.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(isActive ? tint(for: source).opacity(0.11) : PanelPalette.surfaceQuiet)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(
                                    isActive ? tint(for: source).opacity(0.18) : PanelPalette.hairline,
                                    lineWidth: 0.5
                                )
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isActive ? [.isSelected] : [])
                }
                Spacer(minLength: 0)
                discoverEntry
            }

            // The header owns refresh; range and freshness share one line.
            HStack(spacing: 8) {
                UsageRangeControl(selection: $usage.selectedRange)

                Spacer(minLength: 4)

                Text(freshness)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(lastScanHelp)
            }

            autoConfigStatus
        }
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
        let lines = UsageSource.allCases.compactMap { source -> String? in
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
                source: usage.activeSource,
                state: state,
                onRetry: { usage.reloadDailyDetail() },
                calendar: Calendar.current,
                isUpdating: usage.dailyPhase == .loading && !usage.dailyCounts.isEmpty
            )
        }
    }

    private var heatmapState: UsageHeatmapCardState? {
        switch usage.dailyPhase {
        case .idle:
            return nil
        case .loading:
            // Keep the previous grid on screen while a same-source reload
            // runs; only an empty first load shows the compact loading row.
            return usage.dailyCounts.isEmpty ? .loading : .ready(heatmapGrid)
        case .ready:
            return .ready(heatmapGrid)
        case .unavailable:
            return .unsupported
        case .failed:
            return .failed
        }
    }

    private var heatmapGrid: UsageHeatmapGrid {
        UsageHeatmapGrid.make(
            counts: usage.dailyCounts,
            now: Date(),
            calendar: Calendar.current
        )
    }

    // MARK: Totals

    private var totalsCard: some View {
        let totals = usage.totals
        return PanelSurface {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(usage.activeSource.title) · \(usage.selectedRange.caption)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(usage.visibleSummaries.count) 个模型")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                }

                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8)
                    ],
                    spacing: 8
                ) {
                    UsageMetric(title: "请求 / 回合", value: "\(totals.requests)")
                    UsageMetric(title: "输入", value: Display.compactCount(totals.input))
                    UsageMetric(title: "输出", value: Display.compactCount(totals.output))
                    UsageMetric(
                        title: "缓存读取",
                        value: totals.cached.map { Display.compactCount($0) } ?? "—",
                        caption: totals.cached == nil ? "部分缺失" : nil
                    )
                    UsageMetric(
                        title: "推理",
                        value: totals.reasoning.map { Display.compactCount($0) } ?? "—",
                        caption: totals.reasoning == nil ? "部分缺失" : nil
                    )
                    UsageMetric(title: "速度", value: "按模型", caption: "需可靠时长")
                }
            }
            .padding(10)
        }
    }

    // MARK: Models

    private var modelList: some View {
        PanelSurface {
            VStack(spacing: 0) {
                ForEach(Array(usage.visibleSummaries.enumerated()), id: \.offset) { index, summary in
                    if index > 0 {
                        PanelDivider()
                    }
                    UsageModelRow(summary: summary)
                }
            }
        }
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
        .accessibilityElement(children: .combine)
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
    }
}
