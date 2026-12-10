import SwiftUI

struct PopoverRootView: View {
    @ObservedObject var updates: AppUpdateChecker
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var quota: QuotaEngine
    @EnvironmentObject private var usage: UsageEngine
    @EnvironmentObject private var visibility: BrandPanelVisibility
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride

    @Namespace private var tabNamespace
    @State private var transitionForward = true

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            content
            footer
        }
        .frame(width: BrandPanelMetrics.width, height: BrandPanelMetrics.height)
        .background(PanelBackdrop())
        .background(keyboardShortcuts)
        .onExitCommand {
            model.closePanel?()
        }
    }

    // MARK: Keyboard shortcuts

    private var keyboardShortcuts: some View {
        ZStack {
            Button("额度") { select(.quota) }
                .keyboardShortcut("1", modifiers: .command)
            Button("用量") { select(.usage) }
                .keyboardShortcut("2", modifiers: .command)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        PanelToolbar(
            subtitle: statusLine,
            statusTone: statusTone,
            tabTitles: PanelTab.allCases.map(\.title),
            selectedTabIndex: PanelTab.allCases.firstIndex(of: model.selectedTab) ?? 0,
            tabNamespace: tabNamespace,
            isRefreshing: isRefreshing,
            canRefresh: canRefresh,
            refreshHelp: refreshHelp,
            onSelectTab: { index in
                guard PanelTab.allCases.indices.contains(index) else { return }
                select(PanelTab.allCases[index])
            },
            onRefresh: refreshCurrent,
            onSettings: { model.openSettings?() }
        )
        .animation(reduceMotion ? nil : PanelMotion.snap, value: model.selectedTab)
    }

    private var statusLine: String {
        switch model.selectedTab {
        case .quota:
            if quota.isRefreshing { return "正在刷新额度…" }
            guard digest.hasTargets else { return "尚未配置额度来源" }
            if digest.liveCount > 0 {
                var parts = ["\(digest.liveCount) 个实时"]
                if digest.staleCount > 0 { parts.append("\(digest.staleCount) 个缓存") }
                return parts.joined(separator: " · ")
            }
            if digest.staleCount > 0 { return "显示缓存额度" }
            if digest.snapshotCount > 0 { return "本地快照 · 非实时" }
            return "只读本机 · 尚无读数"
        case .usage:
            if usage.isScanning { return "正在扫描本地用量…" }
            if let lastScanAt = usage.lastScanAt {
                return "\(Display.freshness(lastScanAt))同步"
            }
            if usage.configuredSources.isEmpty { return "尚未启用用量来源" }
            return "只读已启用的本地路径"
        }
    }

    private var statusTone: PanelHeaderStatusTone {
        switch model.selectedTab {
        case .quota:
            if quota.isRefreshing { return .active }
            guard digest.hasTargets else { return .neutral }
            let now = Date()
            let hasFailure = quota.targets.contains { quota.status(for: $0, now: now) == .failed }
            if hasFailure { return .attention }
            if digest.liveCount > 0 && digest.staleCount == 0 { return .live }
            if digest.staleCount > 0 { return .cached }
            return .neutral
        case .usage:
            if usage.isScanning { return .active }
            if usage.scanError != nil || usage.queryError != nil { return .attention }
            if !usage.failures.isEmpty || !usage.availabilityNotes.isEmpty { return .cached }
            return usage.lastScanAt != nil ? .live : .neutral
        }
    }

    private func select(_ tab: PanelTab) {
        guard tab != model.selectedTab else { return }
        transitionForward = tab == .usage
        if reduceMotion {
            model.select(tab)
        } else {
            withAnimation(PanelMotion.snap) {
                model.select(tab)
            }
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        ZStack {
            switch model.selectedTab {
            case .quota:
                QuotaPanelView()
                    .transition(PanelMotion.tabTransition(forward: transitionForward, reduceMotion: reduceMotion))
            case .usage:
                UsagePanelView()
                    .transition(PanelMotion.tabTransition(forward: transitionForward, reduceMotion: reduceMotion))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(reduceMotion ? nil : PanelMotion.transition, value: model.selectedTab)
    }

    // MARK: Footer

    private var footer: some View {
        PanelFooterBar(
            text: footerText,
            help: privacyNote,
            onQuit: { model.quit?() },
            update: updates.availableRelease.map { ("新版 \($0.versionLabel)", $0.pageURL) }
        )
    }

    private var privacyNote: String {
        switch model.selectedTab {
        case .quota:
            return "启动后按设置间隔在后台刷新已启用的额度来源；首次显示本地缓存，也可手动刷新。"
        case .usage:
            return "用量只在本机统计，用量页可见时增量同步。"
        }
    }

    private var footerText: String {
        switch model.selectedTab {
        case .quota:
            guard quota.hasConfiguredTargets else { return "只读本机 · 无云端上传" }
            return "每 \(model.settingsStore.settings.refreshIntervalMinutes) 分钟后台同步 · ⌘1/⌘2 切页"
        case .usage:
            return "本机用量 · 按记录去重 · ⌘1/⌘2 切页"
        }
    }

    // MARK: State

    private var digest: BrandQuotaDigest {
        BrandQuotaDigest.make(quota: quota, settings: model.settingsStore.settings)
    }

    private var isRefreshing: Bool {
        model.selectedTab == .quota ? quota.isRefreshing : usage.isScanning
    }

    private var canRefresh: Bool {
        model.selectedTab == .quota ? quota.hasConfiguredTargets : !usage.configuredSources.isEmpty
    }

    private var refreshHelp: String {
        model.selectedTab == .quota ? "手动刷新全部额度 (⌘R)" : "扫描已启用的用量来源 (⌘R)"
    }

    private func refreshCurrent() {
        switch model.selectedTab {
        case .quota:
            quota.manualRefresh()
        case .usage:
            usage.scan(manual: true)
        }
    }
}
