import Foundation
import QuotaCore

// MARK: - Engine to presentation mapping
//
// This is the only file that knows both the engine and the panel model. Views
// below the mapping stay renderable from synthetic values.

@MainActor
enum QuotaPanelMapping {
    static func make(quota: QuotaEngine, now: Date = Date()) -> QuotaPanelSnapshot {
        var groups: [QuotaServiceGroup] = []

        for provider in QuotaProviderKind.allCases {
            let targets = quota.targets.filter { self.provider(for: $0.kind) == provider }
            guard !targets.isEmpty else { continue }

            let accounts = targets.map { target in
                account(
                    target: target,
                    state: quota.state(for: target),
                    status: quota.status(for: target, now: now),
                    retryAt: quota.retryNotBefore(for: target, now: now),
                    isRefreshing: quota.isRefreshing,
                    now: now
                )
            }
            groups.append(QuotaServiceGroup(provider: provider, accounts: accounts))
        }

        return QuotaPanelSnapshot(
            groups: groups,
            generatedAt: now,
            isRefreshing: quota.isRefreshing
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
        state: QuotaTargetState,
        status: QuotaCardStatus,
        retryAt: Date?,
        isRefreshing: Bool,
        now: Date
    ) -> QuotaAccountSummary {
        let provider = provider(for: target.kind)
        let meters = state.windows.enumerated().map { index, window in
            meter(window, targetID: target.id, index: index)
        }

        // Short core window first, then the long window. Remaining windows are
        // one tap away in the detail screen rather than squeezed into the row.
        let ranked = meters.enumerated().sorted { lhs, rhs in
            if lhs.element.rank == rhs.element.rank { return lhs.offset < rhs.offset }
            return lhs.element.rank < rhs.element.rank
        }.map(\.element)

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
            provider: provider,
            name: displayName(target),
            sourceTitle: target.sourceTitle,
            sourceDetail: target.sourceDetail,
            phase: phase,
            configurationNote: target.configurationNote,
            windows: meters,
            primaryMeter: ranked.first,
            secondaryMeter: ranked.dropFirst().first,
            hiddenWindowCount: max(0, meters.count - 2),
            fetchedAt: state.fetchedAt,
            failureMessage: failure,
            retryAt: retryAt,
            isSnapshot: target.isSnapshot,
            isConfigured: target.isConfigured,
            canRefresh: target.isConfigured && target.canManuallyRefresh && !isRefreshing,
            resetCredits: provider == .codex ? ResetCreditMapping.summary(for: state, now: now) : nil
        )
    }

    private static func displayName(_ target: QuotaTarget) -> String {
        let name = target.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? target.sourceTitle : name
    }

    private static func meter(_ window: QuotaWindow, targetID: String, index: Int) -> QuotaMeter {
        let parsed = QuotaLabel.parse(window.label)
        return QuotaMeter(
            id: "\(targetID)#\(index)",
            label: parsed.displayName,
            shortLabel: parsed.shortLabel,
            groupLabel: parsed.group,
            percent: window.remainingPercent,
            remainingText: window.remainingText,
            resetsAt: window.resetsAt,
            resetText: window.resetText,
            severity: QuotaSeverity.make(percent: window.remainingPercent),
            rank: parsed.rank
        )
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
