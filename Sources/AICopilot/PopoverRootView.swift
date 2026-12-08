import SwiftUI

struct PopoverRootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var quota: QuotaEngine
    @EnvironmentObject private var usage: UsageEngine
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride

    @Namespace private var tabNamespace

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            tabRail
            content
            footer
        }
        .frame(width: BrandPanelMetrics.width, height: BrandPanelMetrics.height)
        .background(PanelBackdrop())
        .onExitCommand {
            model.closePanel?()
        }
    }

    // MARK: Header

    private var header: some View {
        PanelHeaderBar(
            subtitle: statusLine,
            isRefreshing: isRefreshing,
            canRefresh: canRefresh,
            refreshHelp: refreshHelp,
            onRefresh: refreshCurrent,
            onSettings: { model.openSettings?() }
        )
    }

    private var statusLine: String {
        switch model.selectedTab {
        case .quota:
            if quota.isRefreshing { return "正在刷新额度…" }
            guard digest.hasTargets else { return "尚未配置额度来源" }
            if let minimum = digest.minimum {
                var parts = ["最低 \(Int(minimum.rounded()))%"]
                if digest.liveCount > 0 { parts.append("\(digest.liveCount) 个服务实时") }
                if digest.staleCount > 0 { parts.append("\(digest.staleCount) 个缓存") }
                return parts.joined(separator: " · ")
            }
            if digest.staleCount > 0 { return "显示缓存额度" }
            if digest.snapshotCount > 0 { return "本地快照 · 无实时额度" }
            return "只读本机 · 尚无额度"
        case .usage:
            if usage.isScanning { return "正在扫描本地用量…" }
            if let lastScanAt = usage.lastScanAt {
                return "\(Display.freshness(lastScanAt))扫描 · \(usage.activeSource.title)"
            }
            if usage.configuredSources.isEmpty { return "尚未启用用量来源" }
            return "只读已启用的本地路径"
        }
    }

    // MARK: Tabs

    private var tabRail: some View {
        PanelTabBar(
            titles: PanelTab.allCases.map(\.title),
            selectedIndex: PanelTab.allCases.firstIndex(of: model.selectedTab) ?? 0,
            namespace: tabNamespace,
            onSelect: { index in
                guard PanelTab.allCases.indices.contains(index) else { return }
                select(PanelTab.allCases[index])
            }
        )
    }

    private func select(_ tab: PanelTab) {
        guard tab != model.selectedTab else { return }
        if reduceMotion {
            model.select(tab)
        } else {
            withAnimation(.easeInOut(duration: 0.20)) {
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
                    .transition(pageTransition)
            case .usage:
                UsagePanelView()
                    .transition(pageTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: model.selectedTab)
    }

    private var pageTransition: AnyTransition {
        reduceMotion ? .identity : .opacity.combined(with: .offset(y: 5))
    }

    // MARK: Footer

    private var footer: some View {
        PanelFooterBar(
            text: footerText,
            help: privacyNote,
            onQuit: { model.quit?() }
        )
    }

    private var privacyNote: String {
        switch model.selectedTab {
        case .quota:
            return "首次打开面板后，额度按设置间隔查询；也可手动刷新。"
        case .usage:
            return "用量只在本机统计，用量页可见时增量同步。"
        }
    }

    private var footerText: String {
        switch model.selectedTab {
        case .quota:
            let configured = quota.targets.filter(\.isConfigured).count
            guard configured > 0 else { return "只读本机 · 尚未配置额度来源" }
            return "\(configured) 个来源 · 额度按设置间隔刷新"
        case .usage:
            return "只读本机 · 按来源显示，不跨来源加总"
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
        model.selectedTab == .quota ? "手动刷新全部额度" : "扫描已启用的用量来源"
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
