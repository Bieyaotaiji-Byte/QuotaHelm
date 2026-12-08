import SwiftUI

// MARK: - Quota panel content
//
// The panel is a list of services, one row per account, and a detail screen
// behind a row. The list deliberately carries only the two core windows and an
// exceptional status note; timestamps, full window lists, failures, retries and
// reset opportunities live in the detail.

struct QuotaPanelContent: View {
    let snapshot: QuotaPanelSnapshot
    @Binding var selectedAccountID: String?
    let onRefreshAccount: (String) -> Void
    let onRetryAccount: (String) -> Void
    let onOpenSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let id = selectedAccountID, let account = snapshot.account(id: id) {
                QuotaAccountDetailView(
                    account: account,
                    now: snapshot.generatedAt,
                    onBack: { select(nil) },
                    onRefresh: { onRefreshAccount(account.id) },
                    onRetry: { onRetryAccount(account.id) },
                    onOpenSettings: onOpenSettings
                )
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

    // MARK: List

    private var accountList: some View {
        ScrollView(.vertical, showsIndicators: false) {
            QuotaAccountListBody(
                snapshot: snapshot,
                onSelect: { select($0) },
                onOpenSettings: onOpenSettings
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
    let onSelect: (String) -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 11) {
            if snapshot.accountCount == 0 {
                setupCard
            } else {
                ForEach(snapshot.groups) { group in
                    ServiceSection(
                        group: group,
                        onSelect: onSelect
                    )
                }

                if snapshot.configuredCount == 0 {
                    setupHint
                }
            }

        }
        .padding(.horizontal, 11)
        .padding(.top, 9)
        .padding(.bottom, 10)
    }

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
                    Text("添加 Codex 配置档、Antigravity CLI 或 OpenCode 账号后，额度会按服务分组显示在这里。")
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

// MARK: - Service section

private struct ServiceSection: View {
    let group: QuotaServiceGroup
    let onSelect: (String) -> Void

    var body: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                ForEach(Array(group.accounts.enumerated()), id: \.element.id) { index, account in
                    if index > 0 {
                        PanelDivider(leadingInset: 41)
                    }
                    AccountRow(account: account) {
                        onSelect(account.id)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(PanelPalette.tint(for: group.provider).opacity(0.85))
                .frame(width: 4, height: 4)
            Text(group.provider.title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.2)
            Text("\(group.accounts.count)")
                .font(.system(size: 8.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            Spacer(minLength: 4)
            if group.accounts.allSatisfy({ $0.phase == .unconfigured }) {
                PanelTag(text: "未配置", tint: PanelPalette.inkTertiary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(group.provider.title)，\(group.accounts.count) 个账号")
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Account row

private struct AccountRow: View {
    let account: QuotaAccountSummary
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                PanelGlyph(provider: account.provider, size: 22)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(account.name)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let note = account.compactNote {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(noteTint)
                                .frame(width: 3.5, height: 3.5)
                            Text(note)
                                .font(.system(size: 8.5))
                                .foregroundStyle(noteTint)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                if let primary = account.primaryMeter {
                    CompactMeter(meter: primary, emphasised: true)
                }

                if let secondary = account.secondaryMeter {
                    CompactMeter(meter: secondary, emphasised: false)
                }

                if account.hiddenWindowCount > 0 {
                    Text("+\(account.hiddenWindowCount)")
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(hovering ? PanelPalette.surfaceHover : Color.clear)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(account.provider.title)，\(account.accessibilitySummary)")
        .accessibilityHint("打开额度详情")
    }

    private var noteTint: Color {
        switch account.phase {
        case .failed:
            return PanelPalette.danger
        case .cached:
            return PanelPalette.warning
        case .loading:
            return PanelPalette.accent
        case .snapshot, .empty, .unconfigured:
            return PanelPalette.inkTertiary
        case .current:
            return PanelPalette.inkTertiary
        }
    }
}

private struct CompactMeter: View {
    let meter: QuotaMeter
    let emphasised: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 3) {
                Text(meter.shortLabel)
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(valueText)
                    .font(.system(size: emphasised ? 11.5 : 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            if meter.percent != nil {
                PanelTrack(percent: meter.percent, tint: trackTint, height: 2.5)
                    .frame(width: 54)
            } else {
                Color.clear
                    .frame(width: 54, height: 2.5)
            }
        }
        .frame(width: 64, alignment: .trailing)
        .accessibilityHidden(true)
    }

    private var valueText: String {
        if let percent = meter.percent {
            return Display.percent(percent)
        }
        if let text = meter.remainingText {
            return text
        }
        return "—"
    }

    private var valueTint: Color {
        switch meter.severity {
        case .critical:
            return PanelPalette.danger
        case .low:
            return PanelPalette.warning
        case .unknown:
            return .secondary
        case .normal:
            return .primary
        }
    }

    private var trackTint: Color {
        switch meter.severity {
        case .critical:
            return PanelPalette.danger
        case .low:
            return PanelPalette.warning
        case .unknown:
            return PanelPalette.track
        case .normal:
            return PanelPalette.accent.opacity(0.78)
        }
    }
}

// MARK: - Detail

struct QuotaAccountDetailView: View {
    let account: QuotaAccountSummary
    let now: Date
    let onBack: () -> Void
    let onRefresh: () -> Void
    let onRetry: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            QuotaAccountDetailBody(
                account: account,
                now: now,
                onBack: onBack,
                onRefresh: onRefresh,
                onRetry: onRetry,
                onOpenSettings: onOpenSettings
            )
        }
    }
}

struct QuotaAccountDetailBody: View {
    let account: QuotaAccountSummary
    let now: Date
    let onBack: () -> Void
    let onRefresh: () -> Void
    let onRetry: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            navigationRow
            identityRow

            if let failure = account.failureMessage {
                failureNotice(failure)
            }

            windowsSection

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

    private var identitySubtitle: String {
        let source = account.sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, source != account.provider.title else {
            return account.provider.title
        }
        return "\(account.provider.title) · \(source)"
    }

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
                Text(identitySubtitle)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            PanelTag(text: statusText, tint: statusTint)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Windows

    private var windowsSection: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 0) {
                sectionHeader("额度窗口", trailing: account.windows.isEmpty ? nil : "\(account.windows.count)")

                if account.windows.isEmpty {
                    Text(emptyWindowText)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 3)
                } else {
                    ForEach(Array(account.windows.enumerated()), id: \.element.id) { index, window in
                        if index > 0 {
                            PanelDivider(leadingInset: 0)
                                .padding(.vertical, 2)
                        }
                        WindowDetailRow(meter: window, now: now)
                    }
                }
            }
            .padding(10)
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

    // MARK: Provenance

    private var provenanceSection: some View {
        PanelSurface {
            VStack(alignment: .leading, spacing: 3) {
                Text("数据")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .tracking(0.3)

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

    // MARK: Labels

    private var statusText: String {
        switch account.phase {
        case .current:
            return "已更新"
        case .cached:
            return "缓存"
        case .loading:
            return "查询中"
        case .failed:
            return "错误"
        case .empty:
            return "无数据"
        case .unconfigured:
            return "未配置"
        case .snapshot:
            return "快照"
        }
    }

    private var statusTint: Color {
        switch account.phase {
        case .current:
            return PanelPalette.success
        case .cached:
            return PanelPalette.warning
        case .loading:
            return PanelPalette.accent
        case .failed:
            return PanelPalette.danger
        case .empty, .unconfigured, .snapshot:
            return PanelPalette.inkTertiary
        }
    }

    private var fetchedText: String {
        guard let fetchedAt = account.fetchedAt else { return "时间未知" }
        return "\(Display.dateTime(fetchedAt)) · \(Display.freshness(fetchedAt, now: now))"
    }

    private var retryHelp: String {
        if let retryAt = account.retryAt {
            return "服务端要求 \(Display.dateTime(retryAt)) 后重试"
        }
        return "刷新此账号额度"
    }

    private func sectionHeader(_ title: String, trailing: String?) -> some View {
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
        .padding(.bottom, 5)
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Window row (detail)

private struct WindowDetailRow: View {
    let meter: QuotaMeter
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                VStack(alignment: .leading, spacing: 0.5) {
                    Text(meter.label)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                    if let group = meter.groupLabel {
                        Text(group)
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Text(valueText)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueTint)
            }

            if meter.percent != nil {
                PanelTrack(percent: meter.percent, tint: trackTint, height: 4)
                    .padding(.top, 1)
            }

            if let reset = resetLine {
                Text(reset)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var valueText: String {
        if let percent = meter.percent {
            return Display.percent(percent)
        }
        if let text = meter.remainingText {
            return text
        }
        return "—"
    }

    private var valueTint: Color {
        switch meter.severity {
        case .critical:
            return PanelPalette.danger
        case .low:
            return PanelPalette.warning
        case .unknown:
            return .secondary
        case .normal:
            return .primary
        }
    }

    private var trackTint: Color {
        switch meter.severity {
        case .critical:
            return PanelPalette.danger
        case .low:
            return PanelPalette.warning
        case .unknown:
            return PanelPalette.track
        case .normal:
            return PanelPalette.accent.opacity(0.78)
        }
    }

    private var resetLine: String? {
        if let resetsAt = meter.resetsAt {
            return "窗口重置 \(Display.dateTime(resetsAt)) · \(Display.reset(resetsAt, now: now))"
        }
        if let resetText = meter.resetText, !resetText.isEmpty {
            return "窗口重置 \(resetText)"
        }
        return nil
    }

    private var accessibilityText: String {
        var parts: [String] = []
        parts.append(meter.groupLabel.map { "\($0) \(meter.label)" } ?? meter.label)
        if let percent = meter.percent {
            parts.append("剩余 \(Int(percent.rounded()))%")
        } else if let text = meter.remainingText {
            parts.append("剩余 \(text)")
        } else {
            parts.append("无数据")
        }
        if let resetLine {
            parts.append(resetLine)
        }
        return parts.joined(separator: "，")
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
