import Foundation

// MARK: - Presentation model
//
// Everything the quota panel draws is described here in plain values. The live
// engine is mapped once per body evaluation in `QuotaPanelMapping`; the views
// themselves never read `QuotaEngine`, which keeps the same layout renderable
// against isolated synthetic data.

enum QuotaProviderKind: String, CaseIterable, Identifiable {
    case codex
    case antigravity
    case openCode

    var id: String { rawValue }

    var title: String {
        switch self {
        case .codex:
            return "Codex"
        case .antigravity:
            return "Antigravity"
        case .openCode:
            return "OpenCode Go"
        }
    }
}

enum QuotaSeverity {
    case normal
    case low
    case critical
    case unknown

    static func make(percent: Double?) -> QuotaSeverity {
        guard let percent else { return .unknown }
        if percent < 8 { return .critical }
        if percent < 20 { return .low }
        return .normal
    }
}

struct QuotaMeter: Identifiable {
    let id: String
    /// Localized full name, for the detail screen.
    let label: String
    /// Two or three characters for the compact account row.
    let shortLabel: String
    /// Provider slot such as `Primary`, when the source exposes one.
    let groupLabel: String?
    let percent: Double?
    let remainingText: String?
    let resetsAt: Date?
    let resetText: String?
    let severity: QuotaSeverity
    /// 0 = short/core window, 1 = long window, 2 = other. Kept from the raw
    /// label so ranking never depends on a localized display name.
    let rank: Int
}

struct QuotaResetCredit: Identifiable {
    let id: Int
    /// `nil` means the source reported an opportunity without a fixed expiry.
    let expiresAt: Date?
}

struct QuotaResetCredits {
    enum Availability {
        /// The source or this build did not return reset-credit information.
        case notProvided
        /// The source answered, and nothing is available.
        case none
        case available
    }

    let availability: Availability
    let availableCount: Int
    /// `nil` means the count is known but per-opportunity expiries are not.
    let credits: [QuotaResetCredit]?

    var hasDetails: Bool { credits != nil }

    /// Credits that still count at `now`. A missing expiry is a valid,
    /// non-expiring opportunity, not missing data.
    func activeCredits(now: Date) -> [QuotaResetCredit] {
        guard let credits else { return [] }
        return credits.filter { credit in
            guard let expiresAt = credit.expiresAt else { return true }
            return expiresAt > now
        }
    }
}

enum QuotaAccountPhase: Equatable {
    case current
    case cached
    case loading
    case failed
    case empty
    case unconfigured
    case snapshot

    /// Only exceptional states earn a second line in the compact row. A normal
    /// reading keeps its exact timestamp for the detail screen.
    var compactNote: String? {
        switch self {
        case .current:
            return nil
        case .cached:
            return "缓存"
        case .loading:
            return "查询中"
        case .failed:
            return "刷新失败"
        case .empty:
            return "暂无数据"
        case .unconfigured:
            return "未配置"
        case .snapshot:
            return "本地快照"
        }
    }
}

struct QuotaAccountSummary: Identifiable {
    let id: String
    let provider: QuotaProviderKind
    let name: String
    let sourceTitle: String
    let sourceDetail: String?
    let phase: QuotaAccountPhase
    let configurationNote: String?
    let windows: [QuotaMeter]
    let primaryMeter: QuotaMeter?
    let secondaryMeter: QuotaMeter?
    let hiddenWindowCount: Int
    let fetchedAt: Date?
    let failureMessage: String?
    let retryAt: Date?
    let isSnapshot: Bool
    let isConfigured: Bool
    let canRefresh: Bool
    let resetCredits: QuotaResetCredits?

    var compactNote: String? {
        if let configurationNote, !configurationNote.isEmpty {
            return configurationNote
        }
        return phase.compactNote
    }

    var accessibilitySummary: String {
        var parts = [name]
        if let primaryMeter {
            parts.append(meterAccessibility(primaryMeter))
        }
        if let secondaryMeter {
            parts.append(meterAccessibility(secondaryMeter))
        }
        if hiddenWindowCount > 0 {
            parts.append("另有 \(hiddenWindowCount) 个窗口")
        }
        if let compactNote {
            parts.append(compactNote)
        }
        if provider == .codex, let resetCredits {
            switch resetCredits.availability {
            case .notProvided:
                parts.append("重置机会未提供")
            case .none:
                parts.append("暂无可用重置")
            case .available:
                parts.append("可用重置 \(resetCredits.availableCount) 次")
            }
        }
        return parts.joined(separator: "，")
    }

    private func meterAccessibility(_ meter: QuotaMeter) -> String {
        if let percent = meter.percent {
            return "\(meter.shortLabel)剩余 \(Int(percent.rounded()))%"
        }
        if let text = meter.remainingText {
            return "\(meter.shortLabel)剩余 \(text)"
        }
        return "\(meter.shortLabel)无数据"
    }
}

struct QuotaServiceGroup: Identifiable {
    let provider: QuotaProviderKind
    let accounts: [QuotaAccountSummary]

    var id: String { provider.rawValue }
}

struct QuotaPanelSnapshot {
    let groups: [QuotaServiceGroup]
    let generatedAt: Date
    let isRefreshing: Bool

    var allAccounts: [QuotaAccountSummary] {
        groups.flatMap(\.accounts)
    }

    var accountCount: Int { allAccounts.count }
    var configuredCount: Int { allAccounts.filter(\.isConfigured).count }
    var currentCount: Int {
        allAccounts.filter { $0.phase == .current || $0.phase == .snapshot }.count
    }
    var cachedCount: Int {
        allAccounts.filter { $0.phase == .cached }.count
    }
    var failureCount: Int {
        allAccounts.filter { $0.phase == .failed }.count
    }

    func account(id: String) -> QuotaAccountSummary? {
        allAccounts.first { $0.id == id }
    }
}

// MARK: - Label parsing

enum QuotaLabel {
    struct Parsed {
        let group: String?
        let displayName: String
        let shortLabel: String
        /// 0 = short/core window, 1 = long window, 2 = other.
        let rank: Int
    }

    static func parse(_ raw: String) -> Parsed {
        let parts = raw.components(separatedBy: " · ")
        let group = parts.count >= 2 ? parts.first : nil
        let name = parts.count >= 2
            ? parts.dropFirst().joined(separator: " · ")
            : raw
        let normalized = name.lowercased()

        func result(_ display: String, _ short: String, _ rank: Int) -> Parsed {
            Parsed(group: group, displayName: display, shortLabel: short, rank: rank)
        }

        if normalized.contains("rolling") {
            return result("滚动 5 小时", "5 小时", 0)
        }
        if normalized.contains("5-hour") || normalized.contains("5 小时") || normalized.contains("5小时") {
            return result("5 小时", "5 小时", 0)
        }
        if normalized.contains("weekly") || normalized.contains("7-day") ||
            normalized.contains("7 天") || normalized.contains("7天") ||
            normalized.contains("week") || normalized.contains("周") {
            return result("周", "周", 1)
        }
        if normalized.contains("monthly") || normalized.contains("30-day") ||
            normalized.contains("month") || normalized.contains("月") {
            return result("月", "月", 1)
        }
        if normalized.contains("daily") || normalized.contains("24-hour") ||
            normalized.contains("day") || normalized.contains("日") {
            return result("日", "日", 0)
        }
        if normalized.contains("hour") || normalized.contains("小时") {
            return result(name, "小时", 0)
        }
        return result(name, name, 2)
    }
}
