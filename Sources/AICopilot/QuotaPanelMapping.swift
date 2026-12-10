import Foundation
import QuotaCore

// MARK: - Engine to presentation mapping
//
// This is the only file that knows both the engine and the panel model. Views
// below the mapping stay renderable from synthetic values.

@MainActor
enum QuotaPanelMapping {
    static func make(
        quota: QuotaEngine,
        settings: AppSettings,
        now: Date = Date()
    ) -> QuotaPanelSnapshot {
        var groups: [QuotaServiceGroup] = []
        let subscriptionDates = Dictionary(
            settings.codexProfiles.compactMap { profile in
                profile.subscriptionEndsAt.map { (profile.id, $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )

        for provider in QuotaProviderKind.allCases {
            let targets = quota.targets.filter { self.provider(for: $0.kind) == provider }
            guard !targets.isEmpty else { continue }

            let accounts = targets.map { target in
                account(
                    target: target,
                    quota: quota,
                    state: quota.state(for: target),
                    subscriptionEndsAt: target.accountID.flatMap { subscriptionDates[$0] },
                    status: quota.status(for: target, now: now),
                    retryAt: quota.retryNotBefore(for: target, now: now),
                    isRefreshing: quota.isRefreshing,
                    now: now
                )
            }
            groups.append(QuotaServiceGroup(provider: provider, accounts: accounts))
        }

        let accounts = groups.flatMap(\.accounts)
        let candidate = candidate(for: accounts)
        let focus = resolveFocus(
            stored: settings.quotaFocus,
            accounts: accounts,
            targets: quota.targets,
            candidate: candidate
        )

        return QuotaPanelSnapshot(
            groups: groups,
            generatedAt: now,
            isRefreshing: quota.isRefreshing,
            focus: focus,
            storedFocus: settings.quotaFocus.map(QuotaFocusSelection.init(focus:))
        )
    }

    static func provider(for kind: QuotaTarget.Kind) -> QuotaProviderKind {
        switch kind {
        case .codex:
            return .codex
        case .antigravity:
            return .antigravity
        case .openCodeGo:
            return .openCode
        }
    }

    // MARK: Account

    private static func account(
        target: QuotaTarget,
        quota: QuotaEngine,
        state: QuotaTargetState,
        subscriptionEndsAt: Date?,
        status: QuotaCardStatus,
        retryAt: Date?,
        isRefreshing: Bool,
        now: Date
    ) -> QuotaAccountSummary {
        let provider = provider(for: target.kind)
        let meters = state.windows.enumerated().map { index, window in
            meter(
                window,
                target: target,
                index: index,
                quota: quota,
                now: now
            )
        }

        // Highest-priority window BY LABEL, then the lowest usable reading for
        // the compact row. A focus candidate must not hide a lower window just
        // because its label happens to sort second.
        let byRank = meters.enumerated().sorted { lhs, rhs in
            if lhs.element.rank == rhs.element.rank { return lhs.offset < rhs.offset }
            return lhs.element.rank < rhs.element.rank
        }.map(\.element)

        let headline = headlineMeter(from: meters) ?? byRank.first

        let phase: QuotaAccountPhase
        if target.isSnapshot {
            // Offline snapshots stay snapshots even when their account is
            // disabled: the record exists, but it is not a live reading.
            phase = .snapshot
        } else {
            switch status {
            case .unconfigured:
                phase = .unconfigured
            case .loading:
                phase = .loading
            case .failed:
                phase = .failed
            case .empty:
                phase = .empty
            case .expired:
                phase = .cached
            case .current:
                phase = .current
            }
        }

        let failure: String?
        if case let .failed(message) = state.phase {
            failure = message
        } else {
            failure = nil
        }

        return QuotaAccountSummary(
            id: target.id,
            fingerprint: target.fingerprint,
            provider: provider,
            name: displayName(target),
            sourceTitle: target.sourceTitle,
            sourceDetail: target.sourceDetail,
            plan: provider == .codex ? planSummary(state.codexPlan) : nil,
            subscriptionEndsAt: provider == .codex ? subscriptionEndsAt : nil,
            openCodeRecovery: state.openCodeRecovery,
            phase: phase,
            configurationNote: target.configurationNote,
            windows: meters,
            primaryMeter: byRank.first,
            headlineMeter: headline,
            hiddenWindowCount: max(0, meters.count - 1),
            fetchedAt: state.fetchedAt,
            failureMessage: failure,
            retryAt: retryAt,
            isSnapshot: target.isSnapshot,
            isConfigured: target.isConfigured,
            canRefresh: target.isConfigured && target.canManuallyRefresh && !isRefreshing,
            resetCredits: provider == .codex ? ResetCreditMapping.summary(for: state, now: now) : nil
        )
    }

    private static func headlineMeter(from meters: [QuotaMeter]) -> QuotaMeter? {
        let numeric = meters.filter(\.hasPercent)
        let active = numeric.filter(\.isResetActive)
        let pool = active.isEmpty ? numeric : active
        if let lowest = pool.min(by: { lhs, rhs in
            guard let left = lhs.percent, let right = rhs.percent else { return lhs.rank < rhs.rank }
            if left == right { return lhs.rank < rhs.rank }
            return left < right
        }) {
            return lowest
        }
        if let text = meters.first(where: { ($0.remainingText?.isEmpty == false) }) {
            return text
        }
        return meters.min { $0.rank < $1.rank }
    }

    private static func displayName(_ target: QuotaTarget) -> String {
        let name = target.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? target.sourceTitle : name
    }

    /// Copies the official plan name verbatim. The mapping never infers a tier
    /// from window data, and a missing/blank name stays `nil` for the UI's
    /// explicit missing state.
    private static func planSummary(_ plan: CodexPlan?) -> QuotaPlanSummary? {
        guard let plan else { return nil }
        let name = plan.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return QuotaPlanSummary(displayName: name)
    }

    private static func meter(
        _ window: QuotaWindow,
        target: QuotaTarget,
        index: Int,
        quota: QuotaEngine,
        now: Date
    ) -> QuotaMeter {
        let parsed = QuotaLabel.parse(window.label)
        let percent = window.remainingPercent.flatMap { value in
            value.isFinite && (0...100).contains(value) ? value : nil
        }
        return QuotaMeter(
            id: "\(target.id)#\(index)",
            targetID: target.id,
            fingerprint: target.fingerprint,
            windowKey: window.historyKey,
            windowDurationMinutes: window.windowDurationMinutes,
            label: parsed.displayName,
            shortLabel: parsed.shortLabel,
            groupLabel: parsed.group,
            percent: percent,
            remainingText: window.remainingText,
            resetsAt: window.resetsAt,
            resetText: window.resetText,
            severity: QuotaSeverity.make(percent: percent),
            rank: parsed.rank,
            isResetActive: window.resetsAt.map { $0 > now } ?? true,
            canFocus: target.isConfigured && !target.isSnapshot,
            history: history(
                quota: quota,
                target: target,
                window: window,
                now: now
            )
        )
    }

    // MARK: Focus

    private struct FocusCandidate {
        let account: QuotaAccountSummary
        let meter: QuotaMeter
        /// Lower is better: live, cached/loading, failed, snapshot, no number.
        let quality: Int
    }

    private static func candidate(for accounts: [QuotaAccountSummary]) -> FocusCandidate? {
        let candidates: [FocusCandidate] = accounts.compactMap { account in
            guard account.isConfigured else { return nil }
            guard let meter = account.headlineMeter else { return nil }
            guard meter.hasPercent || meter.remainingText?.isEmpty == false else { return nil }

            let quality: Int
            if meter.hasPercent && meter.isResetActive {
                switch account.phase {
                case .current:
                    quality = 0
                case .cached, .loading:
                    quality = 1
                case .failed:
                    quality = 2
                case .snapshot:
                    quality = 3
                case .empty, .unconfigured:
                    quality = 5
                }
            } else if meter.hasPercent {
                quality = 4
            } else {
                quality = 6
            }
            return FocusCandidate(account: account, meter: meter, quality: quality)
        }

        return candidates.sorted { lhs, rhs in
            if lhs.quality != rhs.quality { return lhs.quality < rhs.quality }
            let left = lhs.meter.percent ?? 101
            let right = rhs.meter.percent ?? 101
            if left != right { return left < right }
            if lhs.account.provider.sortIndex != rhs.account.provider.sortIndex {
                return lhs.account.provider.sortIndex < rhs.account.provider.sortIndex
            }
            if lhs.account.name != rhs.account.name {
                return lhs.account.name.localizedStandardCompare(rhs.account.name) == .orderedAscending
            }
            return lhs.meter.rank < rhs.meter.rank
        }.first
    }

    private static func resolveFocus(
        stored: QuotaFocus?,
        accounts: [QuotaAccountSummary],
        targets: [QuotaTarget],
        candidate: FocusCandidate?
    ) -> QuotaFocusReading {
        let replacement = candidate.flatMap { QuotaFocusSelection(meter: $0.meter) }

        if let stored {
            let selection = QuotaFocusSelection(focus: stored)
            guard let target = targets.first(where: { $0.id == stored.targetID }) else {
                return unavailableFocus(
                    selection: selection,
                    account: nil,
                    reason: "该账号已从设置中移除。",
                    replacement: replacement
                )
            }

            let account = accounts.first { $0.id == target.id }
            let attemptedName = account?.name ?? displayName(target)

            guard target.fingerprint == stored.fingerprint else {
                return unavailableFocus(
                    selection: selection,
                    account: account,
                    attemptedName: attemptedName,
                    reason: "账号配置已变化，固定的窗口属于旧配置。",
                    replacement: replacement
                )
            }
            guard !target.isSnapshot else {
                return unavailableFocus(
                    selection: selection,
                    account: account,
                    attemptedName: attemptedName,
                    reason: "本地快照是固定记录，不能作为关注窗口。",
                    replacement: replacement
                )
            }
            guard target.isConfigured else {
                return unavailableFocus(
                    selection: selection,
                    account: account,
                    attemptedName: attemptedName,
                    reason: "该账号尚未完成配置。",
                    replacement: replacement
                )
            }
            guard let account else {
                return unavailableFocus(
                    selection: selection,
                    account: nil,
                    attemptedName: attemptedName,
                    reason: "没有找到该账号的当前读数。",
                    replacement: replacement
                )
            }

            let matches = account.windows.filter { $0.windowKey == stored.windowKey }
            if matches.count == 1, let meter = matches.first {
                return QuotaFocusReading(
                    kind: .pinned,
                    selection: selection,
                    account: account,
                    meter: meter,
                    reason: nil,
                    attemptedAccountName: nil,
                    attemptedWindowKey: nil,
                    replacement: nil
                )
            }
            if matches.isEmpty {
                return unavailableFocus(
                    selection: selection,
                    account: account,
                    attemptedName: account.name,
                    reason: "本次数据没有返回这个窗口。",
                    replacement: replacement
                )
            }
            return unavailableFocus(
                selection: selection,
                account: account,
                attemptedName: account.name,
                reason: "该窗口标识在当前数据中不唯一。",
                replacement: replacement
            )
        }

        if let candidate {
            return QuotaFocusReading(
                kind: .candidate,
                selection: QuotaFocusSelection(
                    targetID: candidate.meter.targetID,
                    fingerprint: candidate.meter.fingerprint,
                    windowKey: candidate.meter.windowKey
                ),
                account: candidate.account,
                meter: candidate.meter,
                reason: nil,
                attemptedAccountName: nil,
                attemptedWindowKey: nil,
                replacement: nil
            )
        }

        return QuotaFocusReading(
            kind: .empty,
            selection: nil,
            account: nil,
            meter: nil,
            reason: nil,
            attemptedAccountName: nil,
            attemptedWindowKey: nil,
            replacement: nil
        )
    }

    private static func unavailableFocus(
        selection: QuotaFocusSelection,
        account: QuotaAccountSummary?,
        attemptedName: String? = nil,
        reason: String,
        replacement: QuotaFocusSelection?
    ) -> QuotaFocusReading {
        QuotaFocusReading(
            kind: .unavailable,
            selection: selection,
            account: account,
            meter: nil,
            reason: reason,
            attemptedAccountName: attemptedName ?? account?.name,
            attemptedWindowKey: displayWindowKey(selection.windowKey),
            replacement: replacement
        )
    }

    private static func displayWindowKey(_ key: String) -> String {
        if key.hasPrefix("label:") {
            return String(key.dropFirst("label:".count))
        }
        if key.hasPrefix("id:") {
            return String(key.dropFirst("id:".count))
        }
        return key
    }

    // MARK: History

    private static func history(
        quota: QuotaEngine,
        target: QuotaTarget,
        window: QuotaWindow,
        now: Date
    ) -> QuotaHistoryPresentation {
        let series = quota.history(for: target, windowKey: window.historyKey)
        return makeHistory(series: series, window: window, now: now)
    }

    private struct RawHistoryPoint {
        let observedAt: Date
        let percent: Double
        let resetsAt: Date?
        let durationMinutes: Int?
    }

    private static func makeHistory(
        series: QuotaHistorySeries,
        window: QuotaWindow,
        now: Date
    ) -> QuotaHistoryPresentation {
        var raw: [RawHistoryPoint] = []
        raw.reserveCapacity(series.points.count)

        for point in series.points {
            let percent: Double? = point.remainingPercent
            guard let percent, percent.isFinite, (0...100).contains(percent) else { continue }
            let observed: Date = point.observedAt
            guard observed <= now.addingTimeInterval(90) else { continue }
            let resets: Date? = point.resetsAt
            let duration: Int? = point.windowDurationMinutes
            raw.append(
                RawHistoryPoint(
                    observedAt: observed,
                    percent: percent,
                    resetsAt: resets,
                    durationMinutes: duration
                )
            )
        }

        raw.sort { $0.observedAt < $1.observedAt }
        var deduped: [RawHistoryPoint] = []
        deduped.reserveCapacity(raw.count)
        for point in raw {
            if let last = deduped.last, abs(last.observedAt.timeIntervalSince(point.observedAt)) < 1 {
                deduped[deduped.count - 1] = point
            } else {
                deduped.append(point)
            }
        }

        let windowEnd = window.resetsAt ?? deduped.compactMap(\.resetsAt).max()
        let pointDuration = deduped.compactMap(\.durationMinutes).last
        let duration = window.windowDurationMinutes ?? pointDuration
        var windowStart: Date?
        if let windowEnd, let duration, duration > 0 {
            windowStart = windowEnd.addingTimeInterval(-Double(duration) * 60)
        }

        let hasKnownCycle = windowEnd != nil
        var currentCycle = true
        var isFallback = false
        var filtered: [RawHistoryPoint]
        if let windowEnd, windowStart != nil {
            let tolerance: TimeInterval = 2
            filtered = deduped.filter { point in
                if let resets = point.resetsAt,
                   abs(resets.timeIntervalSince(windowEnd)) > tolerance {
                    return false
                }
                if let windowStart,
                   point.observedAt < windowStart.addingTimeInterval(-60) {
                    return false
                }
                return point.observedAt <= windowEnd.addingTimeInterval(60)
            }
        } else if let windowEnd {
            // The reset is known but the rolling-window length is not. Keep
            // only the same cycle; the chart uses observation-relative x.
            filtered = deduped.filter { point in
                guard let resets = point.resetsAt else { return true }
                return abs(resets.timeIntervalSince(windowEnd)) <= 2
            }
        } else {
            filtered = deduped
        }

        if filtered.isEmpty, let last = deduped.last {
            // A new reset cycle can exist before its first observation. Showing
            // the most recent retained cycle is more useful than an empty
            // chart, but it is labelled as recent observations, not as this
            // window's budget.
            filtered = Array(deduped.reversed().prefix { point in
                switch (point.resetsAt, last.resetsAt) {
                case let (reset?, latestReset?):
                    return abs(reset.timeIntervalSince(latestReset)) <= 2
                case (nil, nil):
                    return true
                default:
                    return false
                }
            }.reversed())
            currentCycle = false
            isFallback = true
            windowStart = nil
        }

        var axisStart = windowStart
        var axisEnd = windowEnd
        var usesUniformBudget = windowStart != nil && windowEnd != nil
        var isCurrentCycleOnly = currentCycle && windowEnd != nil

        if axisStart == nil || axisEnd == nil || !usesUniformBudget {
            axisStart = filtered.first?.observedAt ?? deduped.first?.observedAt
            axisEnd = windowEnd ?? now
            if let start = axisStart, let end = axisEnd, end <= start {
                axisEnd = start.addingTimeInterval(60)
            }
            usesUniformBudget = false
        }
        isCurrentCycleOnly = currentCycle && hasKnownCycle

        let total = filtered.count
        let maxSamples = 180
        let truncated = total > maxSamples
        let visible = truncated ? Array(filtered.suffix(maxSamples)) : filtered

        var samples: [QuotaHistorySample] = []
        samples.reserveCapacity(visible.count)
        for (index, point) in visible.enumerated() {
            let progress: Double
            if usesUniformBudget, let start = axisStart, let end = axisEnd, end > start {
                progress = clamp((point.observedAt.timeIntervalSince(start)
                    / end.timeIntervalSince(start)), 0, 1)
            } else if let start = axisStart, let end = axisEnd, end > start {
                progress = clamp((point.observedAt.timeIntervalSince(start)
                    / end.timeIntervalSince(start)), 0, 1)
            } else {
                progress = visible.count == 1 ? 1 : Double(index) / Double(max(1, visible.count - 1))
            }
            samples.append(
                QuotaHistorySample(
                    id: "\(window.historyKey)#\(Int(point.observedAt.timeIntervalSince1970))#\(index)",
                    observedAt: point.observedAt,
                    remainingPercent: point.percent,
                    progress: progress,
                    resetsAt: point.resetsAt,
                    windowDurationMinutes: point.durationMinutes
                )
            )
        }

        let nowProgress: Double?
        if let start = axisStart, let end = axisEnd, end > start {
            nowProgress = clamp(now.timeIntervalSince(start) / end.timeIntervalSince(start), 0, 1)
        } else {
            nowProgress = nil
        }

        let projection: Date?
        if deduped.count >= 2, isCurrentCycleOnly,
           let projected = series.projectedExhaustion(at: now),
           projected > now.addingTimeInterval(60) {
            projection = projected
        } else {
            projection = nil
        }

        let latest = samples.last
        let earliest = samples.first
        let token = [
            window.historyKey,
            String(format: "%.3f", latest?.observedAt.timeIntervalSince1970 ?? 0),
            "\(samples.count)",
            String(format: "%.2f", latest?.remainingPercent ?? -1)
        ].joined(separator: "|")

        return QuotaHistoryPresentation(
            samples: samples,
            measuredPointCount: filtered.count,
            totalPointCount: series.points.count,
            projectedExhaustion: projection,
            windowStart: axisStart,
            windowEnd: axisEnd,
            windowDurationMinutes: usesUniformBudget ? duration : nil,
            usesUniformBudget: usesUniformBudget,
            latestObservedAt: latest?.observedAt,
            earliestObservedAt: earliest?.observedAt,
            nowProgress: nowProgress,
            sampleToken: token,
            isCurrentCycleOnly: isCurrentCycleOnly,
            isFallback: isFallback,
            hasKnownCycle: hasKnownCycle,
            truncated: truncated
        )
    }

    private static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        min(upper, max(lower, value))
    }
}

// MARK: - Reset credits
//
// `QuotaTargetState.resetCredits` is the display-safe Codex summary landed by
// the backend: an optional count plus optional per-opportunity expiries. A
// missing summary is "未提供"; a summary with count 0 is "暂无可用重置".

private enum ResetCreditMapping {
    static func summary(for state: QuotaTargetState, now: Date) -> QuotaResetCredits {
        guard let source = state.resetCredits else {
            return QuotaResetCredits(availability: .notProvided, availableCount: 0, credits: nil)
        }

        guard let rawCredits = source.credits else {
            if source.availableCount > 0 {
                return QuotaResetCredits(
                    availability: .available,
                    availableCount: source.availableCount,
                    credits: nil
                )
            }
            return QuotaResetCredits(availability: .none, availableCount: 0, credits: nil)
        }

        let active = rawCredits
            .enumerated()
            .filter { _, credit in
                guard let expiresAt = credit.expiresAt else { return true }
                return expiresAt > now
            }
            .map { index, credit in
                QuotaResetCredit(id: index, expiresAt: credit.expiresAt)
            }

        guard source.availableCount > 0 else {
            return QuotaResetCredits(availability: .none, availableCount: 0, credits: [])
        }

        return QuotaResetCredits(
            availability: .available,
            availableCount: source.availableCount,
            credits: Array(active.prefix(source.availableCount))
        )
    }
}
