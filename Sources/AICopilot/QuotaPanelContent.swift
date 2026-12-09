import SwiftUI

// MARK: - Quota panel content
//
// The focus card is the one number that matters: a pinned window, or the
// lowest live candidate when nothing is pinned. Compact account rows switch
// that focus without leaving the panel; the trailing chevron opens the full
// detail. The detail keeps the measured history, the uniform budget line, the
// optional projection, reset opportunities and the settings/refresh entries.

struct QuotaPanelContent: View {
    let snapshot: QuotaPanelSnapshot
    @Binding var selectedAccountID: String?
    let onSetFocus: (QuotaFocusSelection) -> Void
    let onClearFocus: () -> Void
    let onRefreshAll: () -> Void
    let onRefreshAccount: (String) -> Void
    let onRetryAccount: (String) -> Void
    let onOpenSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    var body: some View {
        ZStack {
            if let id = selectedAccountID, let account = snapshot.account(id: id) {
                QuotaAccountDetailView(
                    account: account,
                    now: snapshot.generatedAt,
                    storedFocus: snapshot.storedFocus,
                    initialWindowKey: initialWindowKey(for: account),
                    onBack: { select(nil) },
                    onRefresh: { onRefreshAccount(account.id) },
                    onRetry: { onRetryAccount(account.id) },
                    onOpenSettings: onOpenSettings,
                    onSetFocus: onSetFocus,
                    onClearFocus: onClearFocus
                )
                .id(account.id)
                .transition(detailTransition)
            } else {
                accountList
                    .transition(listTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: selectedAccountID)
        .onChange(of: snapshot.allAccounts.map(\.id)) { ids in
            if let selectedAccountID, !ids.contains(selectedAccountID) {
                self.selectedAccountID = nil
            }
        }
    }

    private var listTransition: AnyTransition {
        reduceMotion ? .identity : .opacity
    }

    private var detailTransition: AnyTransition {
        reduceMotion
            ? .identity
            : .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .opacity
            )
    }

    private func select(_ id: String?) {
        selectedAccountID = id
    }

    private func initialWindowKey(for account: QuotaAccountSummary) -> String? {
        if let stored = snapshot.storedFocus,
           stored.targetID == account.id,
           account.meter(windowKey: stored.windowKey) != nil {
            return stored.windowKey
        }
        if snapshot.focus.account?.id == account.id, let meter = snapshot.focus.meter {
            return meter.windowKey
        }
        return account.headlineMeter?.windowKey ?? account.windows.first?.windowKey
    }

    // MARK: List

    private var accountList: some View {
        ScrollView(.vertical, showsIndicators: false) {
            QuotaAccountListBody(
                snapshot: snapshot,
                onSetFocus: onSetFocus,
                onClearFocus: onClearFocus,
                onRefreshAll: onRefreshAll,
                onRefreshAccount: onRefreshAccount,
                onRetryAccount: onRetryAccount,
                onOpenSettings: onOpenSettings,
                onOpenDetail: { select($0) }
            )
        }
    }
}

// MARK: - Account list body
//
// Split from the scroll host so the offscreen QA renderer can lay out the real
// list without a window server. Production always wraps it in `ScrollView`.

struct QuotaAccountListBody: View {
    let snapshot: QuotaPanelSnapshot
    let onSetFocus: (QuotaFocusSelection) -> Void
    let onClearFocus: () -> Void
    let onRefreshAll: () -> Void
    let onRefreshAccount: (String) -> Void
    let onRetryAccount: (String) -> Void
    let onOpenSettings: () -> Void
    let onOpenDetail: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if snapshot.accountCount == 0 {
                setupCard
            } else {
                QuotaFocusHero(
                    reading: snapshot.focus,
                    now: snapshot.generatedAt,
                    isRefreshing: snapshot.isRefreshing,
                    configuredCount: snapshot.configuredCount,
                    failureCount: snapshot.failureCount,
                    onSetFocus: onSetFocus,
                    onClearFocus: onClearFocus,
                    onRefreshAll: onRefreshAll,
                    onRefreshAccount: onRefreshAccount,
                    onRetryAccount: onRetryAccount,
                    onOpenSettings: onOpenSettings,
                    onOpenDetail: onOpenDetail
                )

                accountListCard

                if snapshot.configuredCount == 0 {
                    setupHint
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.top, 9)
        .padding(.bottom, 10)
    }

    // MARK: Accounts

    private var orderedAccounts: [QuotaAccountSummary] {
        let focusID = snapshot.focus.account?.id
        return snapshot.allAccounts.sorted { lhs, rhs in
            let lhsFocus = lhs.id == focusID
            let rhsFocus = rhs.id == focusID
            if lhsFocus != rhsFocus { return lhsFocus }

            let left = lhs.headlineMeter?.percent
            let right = rhs.headlineMeter?.percent
            switch (left, right) {
            case let (left?, right?):
                if left != right { return left < right }
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                break
            }

            if lhs.provider.sortIndex != rhs.provider.sortIndex {
                return lhs.provider.sortIndex < rhs.provider.sortIndex
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private var accountListCard: some View {
        PanelSurface {
            VStack(spacing: 0) {
                HStack(spacing: 5) {
                    Text("账号")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.3)
                    Text("\(snapshot.accountCount)")
                        .font(.system(size: 8.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 4)
                    Text("按余量")
                        .font(.system(size: 8))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("账号，共 \(snapshot.accountCount) 个，按余量排序")
                .accessibilityAddTraits(.isHeader)

                ForEach(Array(orderedAccounts.enumerated()), id: \.element.id) { index, account in
                    if index > 0 {
                        PanelDivider(leadingInset: 39)
                    }
                    QuotaAccountRow(
                        account: account,
                        now: snapshot.generatedAt,
                        isFocused: snapshot.focus.account?.id == account.id
                            && !snapshot.focus.isUnavailable,
                        preferredWindowKey: snapshot.storedFocus?.targetID == account.id
                            ? snapshot.storedFocus?.windowKey
                            : nil,
                        onFocus: onSetFocus,
                        onOpenDetail: onOpenDetail
                    )
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Setup

    private var setupCard: some View {
        PanelSurface {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    Circle()
                        .fill(PanelPalette.accent.opacity(0.09))
                    Image(systemName: "speedometer")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(PanelPalette.accent)
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 3) {
                    Text("尚未配置额度来源")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("添加 Codex 配置档、Antigravity CLI 或 OpenCode 账号后，额度会按账号显示；最低余量会自动成为主读数。")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("打开设置", action: onOpenSettings)
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(PanelPalette.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(PanelPalette.accent.opacity(0.10))
                        )
                        .padding(.top, 2)
                        .accessibilityLabel("打开设置配置额度来源")
                }
            }
            .padding(11)
        }
    }

    private var setupHint: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            Text("以上账号尚未完成配置。补齐路径或凭据后即可查询；应用不会读取或复制登录凭据文件。")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("设置", action: onOpenSettings)
                .buttonStyle(.plain)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(PanelPalette.accent)
                .accessibilityLabel("打开设置")
        }
        .padding(.horizontal, 3)
    }
}

// MARK: - Focus hero

private struct QuotaFocusHero: View {
    let reading: QuotaFocusReading
    let now: Date
    let isRefreshing: Bool
    let configuredCount: Int
    let failureCount: Int
    let onSetFocus: (QuotaFocusSelection) -> Void
    let onClearFocus: () -> Void
    let onRefreshAll: () -> Void
    let onRefreshAccount: (String) -> Void
    let onRetryAccount: (String) -> Void
    let onOpenSettings: () -> Void
    let onOpenDetail: (String) -> Void

    var body: some View {
        switch reading.kind {
        case .pinned, .candidate:
            if let account = reading.account, let meter = reading.meter {
                QuotaReadingHero(
                    reading: reading,
                    account: account,
                    meter: meter,
                    now: now,
                    onRefresh: { onRefreshAccount(account.id) },
                    onRetry: { onRetryAccount(account.id) },
                    onOpenDetail: { onOpenDetail(account.id) }
                )
            } else {
                QuotaEmptyHero(
                    now: now,
                    isRefreshing: isRefreshing,
                    configuredCount: configuredCount,
                    failureCount: failureCount,
                    onRefreshAll: onRefreshAll,
                    onOpenSettings: onOpenSettings
                )
            }
        case .unavailable:
            QuotaUnavailableHero(
                reading: reading,
                onSetFocus: onSetFocus,
                onClearFocus: onClearFocus,
                onOpenDetail: onOpenDetail
            )
        case .empty:
            QuotaEmptyHero(
                now: now,
                isRefreshing: isRefreshing,
                configuredCount: configuredCount,
                failureCount: failureCount,
                onRefreshAll: onRefreshAll,
                onOpenSettings: onOpenSettings
            )
        }
    }
}

private struct QuotaReadingHero: View {
    let reading: QuotaFocusReading
    let account: QuotaAccountSummary
    let meter: QuotaMeter
    let now: Date
    let onRefresh: () -> Void
    let onRetry: () -> Void
    let onOpenDetail: () -> Void

    var body: some View {
        PanelHeroSurface(tint: heroTint) {
            VStack(alignment: .leading, spacing: 8) {
                identityRow
                readingRow
                PanelTrack(
                    percent: meter.percent,
                    tint: meter.severity.trackTint,
                    height: 4
                )
                .animation(
                    reduceMotion ? nil : .easeOut(duration: 0.28),
                    value: meter.history.sampleToken
                )
                metaRow
                footerRow
            }
        }
    }

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    private var heroTint: Color {
        if reading.isLow || meter.severity == .critical {
            return meter.severity.tint
        }
        return PanelPalette.accent
    }

    private var identityRow: some View {
        HStack(spacing: 8) {
            PanelGlyph(provider: account.provider, size: 26)

            VStack(alignment: .leading, spacing: 1) {
                Text(account.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(account.sourceIdentityLine)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            PanelTag(
                text: reading.badgeText,
                tint: badgeTint,
                dot: false,
                symbol: badgeSymbol,
                emphasised: true
            )
        }
        .accessibilityElement(children: .combine)
    }

    private var readingRow: some View {
        HStack(alignment: .bottom, spacing: 9) {
            VStack(alignment: .leading, spacing: 0.5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    QuotaReadingNumber(
                        meter: meter,
                        token: meter.history.sampleToken,
                        size: 34
                    )
                    PanelTag(
                        text: meter.severity.title,
                        tint: meter.severity.tint,
                        dot: false
                    )
                }

                Text(meter.displayTitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if meter.history.samples.count >= 2 {
                VStack(alignment: .trailing, spacing: 3) {
                    QuotaSparkline(
                        samples: meter.history.samples,
                        tint: meter.severity.tint
                    )
                    .frame(width: 76, height: 29)
                    Text("实测 \(meter.history.samples.count) 点")
                        .font(.system(size: 7))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
                .accessibilityHidden(true)
            }
        }
    }

    private var metaRow: some View {
        HStack(alignment: .top, spacing: 12) {
            QuotaMetaColumn(
                symbol: "arrow.clockwise",
                label: "重置",
                primary: resetPrimary,
                secondary: resetSecondary,
                tint: resetSecondaryTint
            )

            Rectangle()
                .fill(PanelPalette.hairline)
                .frame(width: 0.5, height: 31)
                .accessibilityHidden(true)

            QuotaMetaColumn(
                symbol: "clock.arrow.circlepath",
                label: "刷新",
                primary: refreshPrimary,
                secondary: refreshSecondary,
                tint: account.phase.tint
            )
        }
    }

    private var footerRow: some View {
        HStack(spacing: 6) {
            if let projection = meter.history.projectedExhaustion {
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(PanelPalette.projection)
                Text(projectionText(projection))
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if meter.history.isEmpty {
                Text("暂无实测历史")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
            } else {
                Text("\(meter.history.samples.count) 个实测点")
                    .font(.system(size: 8.5))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 4)

            if account.phase == .failed {
                QuotaSmallButton(
                    title: "重试",
                    symbol: "arrow.clockwise",
                    tint: PanelPalette.danger,
                    action: onRetry
                )
            }

            QuotaSmallButton(
                title: "详情",
                symbol: nil,
                tint: PanelPalette.accent,
                trailingChevron: true,
                action: onOpenDetail
            )
        }
    }

    private var badgeTint: Color {
        switch reading.kind {
        case .pinned:
            return PanelPalette.accent
        case .candidate:
            return reading.isLow ? PanelPalette.warning : PanelPalette.accent
        case .unavailable:
            return PanelPalette.warning
        case .empty:
            return PanelPalette.inkTertiary
        }
    }

    private var badgeSymbol: String {
        switch reading.kind {
        case .pinned:
            return "pin.fill"
        case .candidate:
            return "sparkles"
        case .unavailable:
            return "exclamationmark.triangle"
        case .empty:
            return "gauge"
        }
    }

    private var resetPrimary: String {
        if let resetsAt = meter.resetsAt {
            return Display.dateTime(resetsAt)
        }
        if let text = meter.resetText, !text.isEmpty {
            return text
        }
        return "未提供"
    }

    private var resetSecondary: String {
        if let resetsAt = meter.resetsAt {
            if !meter.isResetActive { return "已过重置时间，等待刷新" }
            return Display.reset(resetsAt, now: now)
        }
        if meter.resetText?.isEmpty == false {
            return "来源文本"
        }
        return "该窗口没有重置时间"
    }

    private var resetSecondaryTint: Color {
        if let resetsAt = meter.resetsAt, resetsAt <= now {
            return PanelPalette.warning
        }
        return .secondary
    }

    private var refreshPrimary: String {
        if let fetchedAt = account.fetchedAt {
            return Display.dateTime(fetchedAt)
        }
        if account.phase == .loading {
            return "正在查询"
        }
        return "尚未刷新"
    }

    private var refreshSecondary: String {
        if let retryAt = account.retryAt {
            return "下次重试 \(Display.stamp(retryAt, now: now))"
        }
        if let fetchedAt = account.fetchedAt {
            return "\(account.phase.title) · \(Display.freshness(fetchedAt, now: now))"
        }
        return account.phase.title
    }

    private func projectionText(_ projection: Date) -> String {
        if meter.history.projectionFallsAfterReset, let reset = meter.history.windowEnd {
            return "本窗口内不会耗尽 · 重置 \(Display.stamp(reset, now: now))"
        }
        if meter.history.projectionFallsBefore(now) {
            return "预计已耗尽"
        }
        return "预计 \(Display.stamp(projection, now: now)) 耗尽 · \(QuotaHistoryCopy.after(projection, now: now))"
    }
}

private struct QuotaUnavailableHero: View {
    let reading: QuotaFocusReading
    let onSetFocus: (QuotaFocusSelection) -> Void
    let onClearFocus: () -> Void
    let onOpenDetail: (String) -> Void

    var body: some View {
        PanelHeroSurface(tint: PanelPalette.warning) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .top, spacing: 9) {
                    ZStack {
                        Circle()
                            .fill(PanelPalette.warning.opacity(0.11))
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(PanelPalette.warning)
                    }
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("关注窗口不可用")
                            .font(.system(size: 12, weight: .semibold))
                        Text(attemptedLine)
                            .font(.system(size: 8.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(reading.reason ?? "原来的关注窗口已不可用。")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    PanelTag(
                        text: "已固定",
                        tint: PanelPalette.inkTertiary,
                        dot: false,
                        symbol: "pin.fill"
                    )
                }

                HStack(spacing: 6) {
                    if let replacement = reading.replacement {
                        QuotaSmallButton(
                            title: "改选最低余量",
                            symbol: "arrow.down.right",
                            tint: PanelPalette.accent,
                            action: { onSetFocus(replacement) }
                        )
                    }

                    QuotaSmallButton(
                        title: "取消固定",
                        symbol: "pin.slash",
                        tint: PanelPalette.inkSecondary,
                        action: onClearFocus
                    )

                    Spacer(minLength: 4)

                    if let account = reading.account {
                        QuotaSmallButton(
                            title: "查看账号",
                            symbol: nil,
                            tint: PanelPalette.inkSecondary,
                            trailingChevron: true,
                            action: { onOpenDetail(account.id) }
                        )
                    }
                }
            }
        }
    }

    private var attemptedLine: String {
        let name = reading.attemptedAccountName ?? "已移除的账号"
        guard let window = reading.attemptedWindowKey, !window.isEmpty else {
            return name
        }
        return "\(name) · \(window)"
    }
}

private struct QuotaEmptyHero: View {
    let now: Date
    let isRefreshing: Bool
    let configuredCount: Int
    let failureCount: Int
    let onRefreshAll: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        PanelHeroSurface(tint: PanelPalette.accent) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .top, spacing: 9) {
                    ZStack {
                        Circle()
                            .fill(PanelPalette.accent.opacity(0.09))
                        Image(systemName: "gauge")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(PanelPalette.accent)
                    }
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("暂无额度读数")
                            .font(.system(size: 12, weight: .semibold))
                        Text(detail)
                            .font(.system(size: 8.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 6) {
                    if isRefreshing {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.62)
                                .frame(width: 14, height: 14)
                            Text("正在刷新…")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        QuotaSmallButton(
                            title: "刷新全部",
                            symbol: "arrow.clockwise",
                            tint: PanelPalette.accent,
                            action: onRefreshAll
                        )
                    }

                    QuotaSmallButton(
                        title: "设置",
                        symbol: "gearshape",
                        tint: PanelPalette.inkSecondary,
                        action: onOpenSettings
                    )

                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var detail: String {
        if configuredCount == 0 {
            return "先完成一个额度来源的配置。"
        }
        if failureCount > 0 {
            return "上次刷新没有返回读数；可重试或检查来源配置。"
        }
        return "已配置的来源还没有返回窗口；刷新后会在这里显示最低余量。"
    }
}

private extension QuotaAccountSummary {
    /// The source line repeats the provider only when the provider's own
    /// title does not already start it ("Codex CLI", not "Codex · Codex CLI").
    var sourceIdentityLine: String {
        let source = sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return provider.title }
        if source.lowercased().hasPrefix(provider.title.lowercased()) {
            return source
        }
        return "\(provider.title) · \(source)"
    }
}

// MARK: - Account row

private struct QuotaAccountRow: View {
    let account: QuotaAccountSummary
    let now: Date
    let isFocused: Bool
    let preferredWindowKey: String?
    let onFocus: (QuotaFocusSelection) -> Void
    let onOpenDetail: (String) -> Void

    @State private var hovering = false

    private var switchMeter: QuotaMeter? {
        account.switchMeter(preferredWindowKey: preferredWindowKey)
    }

    private var focusSelection: QuotaFocusSelection? {
        switchMeter.flatMap(QuotaFocusSelection.init(meter:))
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: primaryAction) {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(PanelPalette.accent)
                        .frame(width: 2.5, height: 19)
                        .opacity(isFocused ? 1 : 0)
                        .accessibilityHidden(true)

                    PanelGlyph(provider: account.provider, size: 21)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(account.name)
                            .font(.system(size: 10.5, weight: isFocused ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        rowSubtitle
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    if let meter = account.headlineMeter {
                        CompactMeter(meter: meter, emphasised: isFocused)
                    }

                    if account.hiddenWindowCount > 0 {
                        Text("+\(account.hiddenWindowCount)")
                            .font(.system(size: 7.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.leading, isFocused ? 6.5 : 9)
                .padding(.trailing, 2)
                .padding(.vertical, 5.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(account.provider.title)，\(account.accessibilitySummary)")
            .accessibilityHint(primaryHint)

            Button {
                onOpenDetail(account.id)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(hovering ? Color.primary : Color.secondary)
                    .frame(width: 27, height: 31)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(hovering ? PanelPalette.surfaceHover : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 6)
            .help("查看 \(account.name) 的窗口与历史")
            .accessibilityLabel("打开 \(account.name) 详情")
        }
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(rowBackground)
        )
        .onHover { hovering = $0 }
    }

    private var rowBackground: Color {
        if isFocused { return PanelPalette.selectedFill.opacity(0.72) }
        if hovering { return PanelPalette.surfaceHover }
        return .clear
    }

    @ViewBuilder
    private var rowSubtitle: some View {
        HStack(spacing: 3) {
            Text(account.provider.title)
                .foregroundStyle(.secondary)
            if let note = account.compactNote {
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(note)
                    .foregroundStyle(account.phase.tint)
            } else if let fetchedAt = account.fetchedAt {
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(Display.freshness(fetchedAt, now: now))
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 8.2))
        .lineLimit(1)
    }

    private var primaryHint: String {
        if isFocused { return "打开详情" }
        if focusSelection != nil { return "切换为主读数" }
        return "打开详情"
    }

    private func primaryAction() {
        if isFocused {
            onOpenDetail(account.id)
            return
        }
        if let selection = focusSelection {
            onFocus(selection)
        } else {
            onOpenDetail(account.id)
        }
    }
}

private struct CompactMeter: View {
    let meter: QuotaMeter
    let emphasised: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 2.5) {
            HStack(spacing: 3) {
                Text(meter.shortLabel)
                    .font(.system(size: 7.8, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(meter.valueText)
                    .font(.system(size: emphasised ? 11.5 : 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(meter.hasPercent ? meter.severity.tint : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            if meter.hasPercent {
                PanelTrack(percent: meter.percent, tint: meter.severity.trackTint, height: 2.2)
                    .frame(width: 50)
            } else {
                Color.clear
                    .frame(width: 50, height: 2.2)
            }
        }
        .frame(width: 60, alignment: .trailing)
        .accessibilityHidden(true)
    }
}

// MARK: - Detail

struct QuotaAccountDetailView: View {
    let account: QuotaAccountSummary
    let now: Date
    let storedFocus: QuotaFocusSelection?
    let initialWindowKey: String?
    let onBack: () -> Void
    let onRefresh: () -> Void
    let onRetry: () -> Void
    let onOpenSettings: () -> Void
    let onSetFocus: (QuotaFocusSelection) -> Void
    let onClearFocus: () -> Void

    @State private var selectedWindowKey: String?

    init(
        account: QuotaAccountSummary,
        now: Date,
        storedFocus: QuotaFocusSelection?,
        initialWindowKey: String?,
        onBack: @escaping () -> Void,
        onRefresh: @escaping () -> Void,
        onRetry: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onSetFocus: @escaping (QuotaFocusSelection) -> Void,
        onClearFocus: @escaping () -> Void
    ) {
        self.account = account
        self.now = now
        self.storedFocus = storedFocus
        self.initialWindowKey = initialWindowKey
        self.onBack = onBack
        self.onRefresh = onRefresh
        self.onRetry = onRetry
        self.onOpenSettings = onOpenSettings
        self.onSetFocus = onSetFocus
        self.onClearFocus = onClearFocus
        _selectedWindowKey = State(initialValue: initialWindowKey)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            QuotaAccountDetailBody(
                account: account,
                now: now,
                storedFocus: storedFocus,
                selectedWindowKey: $selectedWindowKey,
                onBack: onBack,
                onRefresh: onRefresh,
                onRetry: onRetry,
                onOpenSettings: onOpenSettings,
                onSetFocus: onSetFocus,
                onClearFocus: onClearFocus
            )
        }
        .onAppear(perform: ensureSelection)
        .onChange(of: account.windows.map(\.windowKey)) { _ in
            ensureSelection()
        }
    }

    private func ensureSelection() {
        if let selectedWindowKey,
           account.meter(windowKey: selectedWindowKey) != nil {
            return
        }
        selectedWindowKey = account.headlineMeter?.windowKey
            ?? account.windows.first?.windowKey
    }
}

struct QuotaAccountDetailBody: View {
    let account: QuotaAccountSummary
    let now: Date
    let storedFocus: QuotaFocusSelection?
    @Binding var selectedWindowKey: String?
    let onBack: () -> Void
    let onRefresh: () -> Void
    let onRetry: () -> Void
    let onOpenSettings: () -> Void
    let onSetFocus: (QuotaFocusSelection) -> Void
    let onClearFocus: () -> Void

    private var selectedMeter: QuotaMeter? {
        guard let selectedWindowKey else { return account.headlineMeter }
        return account.meter(windowKey: selectedWindowKey) ?? account.headlineMeter
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            navigationRow
            identityRow

            if let failure = account.failureMessage {
                failureNotice(failure)
            }

            windowPicker

            if let meter = selectedMeter {
                windowAnalysis(meter)
            } else {
                emptyWindowsCard
            }

            if account.provider == .codex, account.phase != .unconfigured {
                ResetCreditsSection(
                    credits: account.resetCredits,
                    now: now
                )
            }

            if let note = account.configurationNote, !note.isEmpty {
                PanelNotice(
                    kind: .info,
                    title: note,
                    detail: account.isSnapshot
                        ? "该账号已停用，当前展示的是本地快照，不会刷新。"
                        : "补齐配置后可查询额度；应用不会读取或复制登录凭据文件。",
                    actionTitle: "设置",
                    action: onOpenSettings
                )
            }

            provenanceSection
        }
        .padding(.horizontal, 11)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    // MARK: Navigation and identity

    private var navigationRow: some View {
        HStack(spacing: 4) {
            Button(action: onBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 8.5, weight: .semibold))
                    Text("额度")
                        .font(.system(size: 9.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(PanelPalette.surfaceQuiet)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("返回额度列表")
            .accessibilityLabel("返回额度列表")

            Spacer(minLength: 4)

            if !account.isSnapshot, account.canRefresh {
                PanelIconButton(
                    symbol: "arrow.clockwise",
                    help: retryHelp,
                    isEnabled: account.retryAt == nil,
                    action: onRefresh
                )
                .accessibilityLabel("刷新\(account.name)额度")
            }

        }
    }

    private var identityRow: some View {
        HStack(alignment: .center, spacing: 9) {
            PanelGlyph(provider: account.provider, size: 32)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(account.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(account.sourceIdentityLine)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            PanelTag(text: account.phase.title, tint: account.phase.tint)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Windows

    private var windowPicker: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 6) {
                QuotaSectionLabel(title: "窗口", trailing: account.windows.isEmpty ? nil : "\(account.windows.count)")

                if account.windows.isEmpty {
                    Text(emptyWindowText)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 1)
                } else {
                    QuotaChipFlowLayout(spacing: 5, lineSpacing: 5) {
                        ForEach(account.windows) { meter in
                            WindowChip(
                                meter: meter,
                                isSelected: selectedMeter?.id == meter.id,
                                isPinned: storedFocus?.matches(meter) == true,
                                action: { selectedWindowKey = meter.windowKey }
                            )
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
            .padding(9)
        }
    }

    private var emptyWindowText: String {
        switch account.phase {
        case .loading:
            return "正在查询额度…"
        case .failed:
            return "本次刷新失败；没有可显示的历史窗口。"
        case .unconfigured:
            return "配置完成后显示额度窗口。"
        default:
            return "该来源没有返回额度窗口。"
        }
    }

    private func windowAnalysis(_ meter: QuotaMeter) -> some View {
        let isPinned = storedFocus?.matches(meter) == true
        return PanelSurface {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 0.5) {
                        Text(meter.displayTitle)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(isPinned ? "菜单栏同步显示此窗口" : "固定后菜单栏同步显示")
                            .font(.system(size: 7.5))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    PanelFocusButton(
                        isPinned: isPinned,
                        isEnabled: meter.canFocus,
                        help: focusHelp(isPinned: isPinned)
                    ) {
                        toggleFocus(meter, isPinned: isPinned)
                    }
                }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    QuotaReadingNumber(
                        meter: meter,
                        token: meter.history.sampleToken,
                        size: 28
                    )
                    PanelTag(
                        text: meter.severity.title,
                        tint: meter.severity.tint,
                        dot: false
                    )
                    Spacer(minLength: 4)
                }

                PanelTrack(
                    percent: meter.percent,
                    tint: meter.severity.trackTint,
                    height: 4
                )
                .animation(
                    reduceMotion ? nil : .easeOut(duration: 0.28),
                    value: meter.history.sampleToken
                )

                windowMeta(meter)

                PanelDivider()
                    .padding(.vertical, 1)

                QuotaHistorySection(
                    series: meter.history,
                    severity: meter.severity,
                    phase: account.phase,
                    now: now
                )
            }
            .padding(10)
        }
    }

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    private func windowMeta(_ meter: QuotaMeter) -> some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 7.5, weight: .medium))
                Text("重置 \(resetText(meter))")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(meter.isResetActive ? Color.secondary : PanelPalette.warning)

            HStack(spacing: 4) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 7.5, weight: .medium))
                Text("刷新 \(refreshText)")
                    .lineLimit(1)
                Text("·")
                Text(account.phase.title)
                    .foregroundStyle(account.phase.tint)
                if let retryAt = account.retryAt {
                    Text("· 冷却至 \(Display.stamp(retryAt, now: now))")
                }
            }
            .foregroundStyle(.tertiary)
        }
        .font(.system(size: 8.2))
        .accessibilityElement(children: .combine)
    }

    private func resetText(_ meter: QuotaMeter) -> String {
        if let resetsAt = meter.resetsAt {
            if resetsAt <= now {
                return "\(Display.dateTime(resetsAt)) · 已过重置时间"
            }
            return "\(Display.dateTime(resetsAt)) · \(Display.reset(resetsAt, now: now))"
        }
        if let text = meter.resetText, !text.isEmpty {
            return text
        }
        return "未提供"
    }

    private var refreshText: String {
        guard let fetchedAt = account.fetchedAt else {
            return account.phase == .loading ? "正在查询" : "尚未刷新"
        }
        return "\(Display.dateTime(fetchedAt)) · \(Display.freshness(fetchedAt, now: now))"
    }

    private func focusHelp(isPinned: Bool) -> String {
        if !selectedMeterCanFocus {
            return "本地快照或未配置账号不能作为关注窗口"
        }
        return isPinned
            ? "取消固定；菜单栏不再显示此窗口"
            : "固定此窗口；菜单栏同步显示"
    }

    private var selectedMeterCanFocus: Bool {
        selectedMeter?.canFocus ?? false
    }

    private func toggleFocus(_ meter: QuotaMeter, isPinned: Bool) {
        if isPinned {
            onClearFocus()
            return
        }
        guard let selection = QuotaFocusSelection(meter: meter) else { return }
        onSetFocus(selection)
    }

    private var emptyWindowsCard: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 3) {
                Text("没有可显示的窗口")
                    .font(.system(size: 10.5, weight: .medium))
                Text(emptyWindowText)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
        }
    }

    // MARK: Failure

    private func failureNotice(_ message: String) -> some View {
        PanelNotice(
            kind: .error,
            title: "刷新失败",
            detail: retryDetail(message),
            actionTitle: retryTitle,
            actionEnabled: account.retryAt == nil && account.canRefresh,
            action: onRetry
        )
    }

    private var retryTitle: String {
        if account.retryAt != nil { return "冷却中" }
        if !account.canRefresh { return "刷新中" }
        return "重试"
    }

    private func retryDetail(_ message: String) -> String {
        if let retryAt = account.retryAt {
            return message + "\n服务端要求 \(Display.dateTime(retryAt)) 后再试。"
        }
        return message
    }

    private var retryHelp: String {
        if let retryAt = account.retryAt {
            return "服务端要求 \(Display.dateTime(retryAt)) 后重试"
        }
        return "刷新此账号额度"
    }

    // MARK: Provenance

    private var provenanceSection: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 3) {
                QuotaSectionLabel(title: "数据")

                if account.isSnapshot {
                    Text("本地快照 · 采集于 \(fetchedText)")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                    Text("快照是固定记录，不会刷新，也不代表当前实时余量。")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if account.fetchedAt != nil {
                    HStack(spacing: 5) {
                        Text("获取于 \(fetchedText)")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                        if account.phase == .cached {
                            PanelTag(text: "缓存已过期", tint: PanelPalette.warning)
                        }
                    }
                } else {
                    Text("尚未获取额度")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                }

                if let sourceDetail = account.sourceDetail, !sourceDetail.isEmpty {
                    Text(sourceDetail)
                        .font(.system(size: 8.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
            }
            .padding(10)
        }
    }

    private var fetchedText: String {
        guard let fetchedAt = account.fetchedAt else { return "时间未知" }
        return "\(Display.dateTime(fetchedAt)) · \(Display.freshness(fetchedAt, now: now))"
    }
}

// MARK: - Window chip

/// Wraps window chips instead of hiding them behind a horizontal scroller.
/// Providers expose at most a handful of windows, and every one should stay
/// visible inside the compact detail card.
private struct QuotaChipFlowLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 5

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? 320
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct WindowChip: View {
    let meter: QuotaMeter
    let isSelected: Bool
    let isPinned: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle()
                    .fill(meter.severity.tint.opacity(meter.hasPercent ? 0.9 : 0.35))
                    .frame(width: 4, height: 4)
                Text(meter.shortLabel)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .lineLimit(1)
                Text(meter.valueText)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(meter.hasPercent ? meter.severity.tint : Color.secondary)
                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 6.5, weight: .semibold))
                        .foregroundStyle(PanelPalette.accent)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isSelected
                            ? PanelPalette.selectedFill
                            : (hovering ? PanelPalette.surfaceHover : PanelPalette.surfaceQuiet)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isSelected ? PanelPalette.accent.opacity(0.25) : PanelPalette.hairline,
                        lineWidth: 0.6
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(chipHelp)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var chipHelp: String {
        var parts = [meter.displayTitle]
        if let percent = meter.percent {
            parts.append("剩余 \(Int(percent.rounded()))%")
        }
        if let resetsAt = meter.resetsAt {
            parts.append("重置 \(Display.dateTime(resetsAt))")
        }
        if isPinned {
            parts.append("已固定")
        }
        return parts.joined(separator: " · ")
    }

    private var accessibilityText: String {
        var parts = [meter.displayTitle, "剩余 \(meter.valueText)"]
        if isPinned { parts.append("已固定") }
        if isSelected { parts.append("已选择") }
        return parts.joined(separator: "，")
    }
}

// MARK: - Shared pieces

private struct QuotaSectionLabel: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.3)
            if let trailing {
                Text(trailing)
                    .font(.system(size: 8.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityAddTraits(.isHeader)
    }
}

private struct QuotaMetaColumn: View {
    let symbol: String
    let label: String
    let primary: String
    let secondary: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 7.5, weight: .medium))
                Text(label)
                    .font(.system(size: 7.8, weight: .medium))
                    .tracking(0.2)
            }
            .foregroundStyle(.tertiary)

            Text(primary)
                .font(.system(size: 9.3, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
            Text(secondary)
                .font(.system(size: 7.8))
                .foregroundStyle(tint)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("\(label)：\(primary) · \(secondary)")
        .accessibilityElement(children: .combine)
    }
}

private struct QuotaReadingNumber: View {
    let meter: QuotaMeter
    let token: String
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    var body: some View {
        Group {
            if let percent = meter.percent {
                Text("\(Int(percent.rounded()))%")
                    .font(.system(size: size, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(meter.severity.tint)
                    .contentTransition(.numericText(countsDown: true))
                    .animation(
                        reduceMotion ? nil : .easeOut(duration: 0.28),
                        value: token
                    )
            } else {
                Text(meter.remainingText?.isEmpty == false ? meter.remainingText! : "—")
                    .font(.system(
                        size: max(16, size * (meter.remainingText?.isEmpty == false ? 0.68 : 0.9)),
                        weight: .semibold,
                        design: .rounded
                    ))
                    .foregroundStyle(meter.hasPercent ? meter.severity.tint : Color.primary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.62)
        .accessibilityLabel(meter.hasPercent ? "剩余 \(meter.valueText)" : "剩余 \(meter.valueText)")
    }
}

private struct QuotaSmallButton: View {
    let title: String
    var symbol: String?
    var tint: Color = PanelPalette.accent
    var trailingChevron: Bool = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 7.5, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 9, weight: .medium))
                if trailingChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 6.5, weight: .semibold))
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .fill(tint.opacity(hovering ? 0.15 : 0.09))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .strokeBorder(tint.opacity(0.12), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
    }
}

// MARK: - Reset credits (Codex)

private struct ResetCreditsSection: View {
    let credits: QuotaResetCredits?
    let now: Date

    var body: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.bottom, 6)

                switch state {
                case .notProvided:
                    stateLine(
                        symbol: "questionmark.circle",
                        title: "未提供",
                        detail: "此版本或该来源没有返回可用重置信息。"
                    )
                case .none:
                    stateLine(
                        symbol: "minus.circle",
                        title: "暂无可用重置",
                        detail: "当前没有未过期的重置机会。"
                    )
                case .available:
                    availableContent
                }

                Text("与上方额度窗口的例行重置时间无关；仅展示，不提供使用操作。")
                    .font(.system(size: 8))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 7)
            }
            .padding(10)
        }
    }

    private enum State {
        case notProvided
        case none
        case available
    }

    private var state: State {
        guard let credits else { return .notProvided }
        switch credits.availability {
        case .notProvided:
            return .notProvided
        case .none:
            return .none
        case .available:
            return credits.availableCount > 0 ? .available : .none
        }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Text("重置机会")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.3)
            Spacer(minLength: 4)
            Text("Codex")
                .font(.system(size: 7.5, weight: .medium))
                .foregroundStyle(.tertiary)
        }
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var availableContent: some View {
        if let credits {
            let active = credits.activeCredits(now: now)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("可用 \(credits.availableCount) 次")
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("每次机会独立过期")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
                Spacer(minLength: 0)
            }
            .padding(.bottom, 5)

            if credits.hasDetails {
                if active.isEmpty {
                    Text("可用次数已返回，但没有可展示的未过期机会。")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(active.enumerated()), id: \.element.id) { index, credit in
                            if index > 0 {
                                PanelDivider(leadingInset: 24)
                            }
                            creditRow(index: index, credit: credit)
                        }
                    }
                    if active.count < credits.availableCount {
                        Text("仅列出 \(active.count) 次机会的过期时间。")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 4)
                    }
                }
            } else {
                Text("可用次数已返回，但未提供每次机会的过期时间。")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func creditRow(index: Int, credit: QuotaResetCredit) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "arrow.counterclockwise.circle")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(PanelPalette.accent.opacity(0.85))
                .frame(width: 16)
                .accessibilityHidden(true)

            Text("第 \(index + 1) 次")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)

            Spacer(minLength: 4)

            if let expiresAt = credit.expiresAt {
                VStack(alignment: .trailing, spacing: 0.5) {
                    Text(Display.dateTime(expiresAt))
                        .font(.system(size: 9.5, weight: .medium))
                        .monospacedDigit()
                    Text(Self.expiryText(expiresAt, now: now))
                        .font(.system(size: 8))
                        .foregroundStyle(expiryTint(expiresAt))
                }
            } else {
                Text("无固定期限")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(index: index, credit: credit))
    }

    private func stateLine(symbol: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(detail)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func expiryTint(_ date: Date) -> Color {
        let interval = date.timeIntervalSince(now)
        if interval <= 0 { return PanelPalette.danger }
        if interval < 3 * 86_400 { return PanelPalette.warning }
        return PanelPalette.inkTertiary
    }

    private func accessibilityText(index: Int, credit: QuotaResetCredit) -> String {
        if let expiresAt = credit.expiresAt {
            return "第 \(index + 1) 次重置机会，\(Display.dateTime(expiresAt)) 过期，\(Self.expiryText(expiresAt, now: now))"
        }
        return "第 \(index + 1) 次重置机会，无固定期限"
    }

    static func expiryText(_ date: Date, now: Date) -> String {
        let interval = date.timeIntervalSince(now)
        if interval <= 0 { return "已过期" }
        let minutes = max(1, Int(interval / 60))
        if minutes < 60 { return "\(minutes) 分后过期" }
        let hours = minutes / 60
        if hours < 24 {
            let remainder = minutes % 60
            return remainder == 0 ? "\(hours) 小时后过期" : "\(hours) 小时 \(remainder) 分后过期"
        }
        let days = hours / 24
        return "\(days) 天后过期"
    }
}
