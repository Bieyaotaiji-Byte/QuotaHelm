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

    var sortIndex: Int {
        switch self {
        case .codex:
            return 0
        case .antigravity:
            return 1
        case .openCode:
            return 2
        }
    }
}

enum QuotaSeverity {
    case normal
    case low
    case critical
    case unknown

    static func make(percent: Double?) -> QuotaSeverity {
        guard let percent, percent.isFinite else { return .unknown }
        if percent < 8 { return .critical }
        if percent < 20 { return .low }
        return .normal
    }

    /// A stable ordering for "most urgent first" lists.
    var sortRank: Int {
        switch self {
        case .critical:
            return 0
        case .low:
            return 1
        case .normal:
            return 2
        case .unknown:
            return 3
        }
    }

    var title: String {
        switch self {
        case .normal:
            return "充足"
        case .low:
            return "偏低"
        case .critical:
            return "临界"
        case .unknown:
            return "未知"
        }
    }
}

// MARK: - History

/// One drawable observation inside a quota window. `progress` is measured from
/// the start of that reset cycle, not from the oldest retained sample, so the
/// uniform budget line can stay a single honest diagonal.
struct QuotaHistorySample: Identifiable {
    let id: String
    let observedAt: Date
    let remainingPercent: Double
    /// Clamped 0...1 within the window cycle (or the observed range when the
    /// provider does not expose a window duration).
    let progress: Double
    let resetsAt: Date?
    let windowDurationMinutes: Int?
}

/// A render-ready slice of `QuotaHistorySeries`.
///
/// The engine decides whether a projection is defensible; this type only
/// carries it. The mapping additionally refuses a projection with fewer than
/// two measured points, so a single reading can never become a forecast.
struct QuotaHistoryPresentation {
    let samples: [QuotaHistorySample]
    /// Number of valid points used by the projection, before cycle filtering.
    let measuredPointCount: Int
    /// Number of points the engine retained for this window.
    let totalPointCount: Int
    let projectedExhaustion: Date?
    let windowStart: Date?
    let windowEnd: Date?
    let windowDurationMinutes: Int?
    /// True only when both the reset time and the rolling-window duration are
    /// known. Without both, no uniform budget line is drawn.
    let usesUniformBudget: Bool
    let latestObservedAt: Date?
    let earliestObservedAt: Date?
    /// Position of "now" on the same 0...1 axis as `samples`.
    let nowProgress: Double?
    /// Changes when a new visible sample arrives; drives the one light motion.
    let sampleToken: String
    /// The chart contains the current reset cycle, not a mixture of cycles.
    let isCurrentCycleOnly: Bool
    /// True when the current cycle has no usable sample yet and the most recent
    /// retained observations are shown instead.
    let isFallback: Bool
    /// True when the provider supplied a reset boundary for this window.
    let hasKnownCycle: Bool
    /// Some valid points were omitted to keep the path legible.
    let truncated: Bool

    init(
        samples: [QuotaHistorySample] = [],
        measuredPointCount: Int = 0,
        totalPointCount: Int = 0,
        projectedExhaustion: Date? = nil,
        windowStart: Date? = nil,
        windowEnd: Date? = nil,
        windowDurationMinutes: Int? = nil,
        usesUniformBudget: Bool = false,
        latestObservedAt: Date? = nil,
        earliestObservedAt: Date? = nil,
        nowProgress: Double? = nil,
        sampleToken: String = "empty",
        isCurrentCycleOnly: Bool = true,
        isFallback: Bool = false,
        hasKnownCycle: Bool = false,
        truncated: Bool = false
    ) {
        self.samples = samples
        self.measuredPointCount = measuredPointCount
        self.totalPointCount = totalPointCount
        self.projectedExhaustion = projectedExhaustion
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.windowDurationMinutes = windowDurationMinutes
        self.usesUniformBudget = usesUniformBudget
        self.latestObservedAt = latestObservedAt
        self.earliestObservedAt = earliestObservedAt
        self.nowProgress = nowProgress
        self.sampleToken = sampleToken
        self.isCurrentCycleOnly = isCurrentCycleOnly
        self.isFallback = isFallback
        self.hasKnownCycle = hasKnownCycle
        self.truncated = truncated
    }

    static let empty = QuotaHistoryPresentation()

    var isEmpty: Bool { samples.isEmpty }
    var hasMeasuredHistory: Bool { !samples.isEmpty }
    var canDrawLine: Bool { samples.count >= 2 }
    var hasProjection: Bool { projectedExhaustion != nil }

    /// True when the projection would fall after this window resets. The UI
    /// then says so instead of implying that the window will be exhausted.
    var projectionFallsAfterReset: Bool {
        guard let projectedExhaustion, let windowEnd else { return false }
        return projectedExhaustion >= windowEnd
    }

    func projectionFallsBefore(_ now: Date) -> Bool {
        guard let projectedExhaustion else { return false }
        return projectedExhaustion <= now
    }
}

// MARK: - Account rows

struct QuotaMeter: Identifiable {
    /// Unique inside the panel. Window keys can repeat in malformed provider
    /// data, so the index is part of this identifier while `windowKey` remains
    /// the stable identity used for focus.
    let id: String
    let targetID: String
    let fingerprint: String
    /// `QuotaWindow.historyKey`; stable across label rewording.
    let windowKey: String
    let windowDurationMinutes: Int?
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
    /// False after the reported reset time, until the next successful refresh.
    let isResetActive: Bool
    /// Offline snapshots and unconfigured targets cannot become menu-bar focus.
    let canFocus: Bool
    let history: QuotaHistoryPresentation

    var displayTitle: String {
        guard let groupLabel, !groupLabel.isEmpty else { return label }
        return "\(groupLabel) · \(label)"
    }

    var hasPercent: Bool {
        guard let percent else { return false }
        return percent.isFinite && (0...100).contains(percent)
    }

    var valueText: String {
        if let percent, percent.isFinite {
            return "\(Int(percent.rounded()))%"
        }
        if let remainingText, !remainingText.isEmpty {
            return remainingText
        }
        return "—"
    }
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

    var title: String {
        switch self {
        case .current:
            return "实时"
        case .cached:
            return "缓存"
        case .loading:
            return "查询中"
        case .failed:
            return "刷新失败"
        case .empty:
            return "无数据"
        case .unconfigured:
            return "未配置"
        case .snapshot:
            return "快照"
        }
    }

    var isLive: Bool { self == .current }
}

/// Display-safe official subscription tier for a Codex account.
///
/// `displayName` is the source's complete name (for example "ChatGPT Plus").
/// The panel copies it verbatim and never derives a tier from usage, dates, or
/// profile text; a missing plan stays missing.
struct QuotaPlanSummary: Equatable {
    let displayName: String
}

struct QuotaAccountSummary: Identifiable {
    let id: String
    let fingerprint: String
    let provider: QuotaProviderKind
    let name: String
    let sourceTitle: String
    let sourceDetail: String?
    /// Official subscription tier, Codex only. `nil` means the source did not
    /// report one, not that the account is on a free tier.
    let plan: QuotaPlanSummary?
    let subscriptionEndsAt: Date?
    let openCodeRecovery: OpenCodeRecovery?
    let phase: QuotaAccountPhase
    let configurationNote: String?
    let windows: [QuotaMeter]
    /// Highest-priority BY LABEL (short core window first). Kept for callers
    /// that want a stable "primary" window.
    let primaryMeter: QuotaMeter?
    /// Lowest usable reading, used by the compact row and the focus fallback.
    let headlineMeter: QuotaMeter?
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

    /// The complete plan name exactly as the source reported it. Blank values
    /// collapse to `nil` so the detail shows the explicit missing state.
    var planDisplayName: String? {
        guard let plan else { return nil }
        let name = plan.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Provenance of the plan text. A cached or snapshot reading must not
    /// present the tier as a live value.
    var planProvenanceNote: String? {
        switch phase {
        case .cached:
            return "缓存"
        case .snapshot:
            return "本地快照"
        case .failed, .loading:
            return plan != nil ? "上次读取" : nil
        default:
            return nil
        }
    }

    var planAccessibilityText: String {
        guard let planDisplayName else {
            if let note = planProvenanceNote {
                return "订阅档位未提供，\(note)"
            }
            return "订阅档位未提供"
        }
        if let note = planProvenanceNote {
            return "订阅 \(planDisplayName)，\(note)"
        }
        return "订阅 \(planDisplayName)"
    }

    var isLive: Bool {
        phase == .current && isConfigured && !isSnapshot
    }

    var isOfflineSnapshot: Bool {
        isSnapshot || phase == .snapshot
    }

    var requiresAttention: Bool {
        phase == .failed || phase == .unconfigured || openCodeRecovery != nil
    }

    var visualBadge: QuotaAccountVisualBadge {
        if let recovery = openCodeRecovery {
            switch recovery {
            case .unlock, .settings:
                return .authRequired
            }
        }
        switch phase {
        case .current:
            return .live
        case .cached:
            return .cached
        case .loading:
            return .loading
        case .snapshot:
            return .snapshot
        case .failed:
            return .failed
        case .unconfigured:
            return .unconfigured
        case .empty:
            return .empty
        }
    }

    var shortRecoveryTitle: String? {
        if let recovery = openCodeRecovery {
            switch recovery {
            case .unlock:
                return "解锁钥匙串"
            case .settings:
                return "检查绑定"
            }
        }
        if retryAt != nil {
            return "冷却中"
        }
        switch phase {
        case .failed, .empty:
            return canRefresh ? "重试" : "详情"
        case .unconfigured:
            return "去设置"
        default:
            return nil
        }
    }

    var canFocus: Bool {
        isConfigured && !isSnapshot && windows.contains(where: \.canFocus)
    }

    func meter(windowKey: String) -> QuotaMeter? {
        windows.first { $0.windowKey == windowKey }
    }

    /// The meter a row click should promote. A specific pinned window keeps
    /// its window; otherwise the lowest reading wins so the row and the hero
    /// never disagree about which number matters.
    func switchMeter(preferredWindowKey: String? = nil) -> QuotaMeter? {
        if let preferredWindowKey, let preferred = meter(windowKey: preferredWindowKey) {
            return preferred
        }
        return headlineMeter ?? primaryMeter ?? windows.first
    }

    var accessibilitySummary: String {
        var parts = [name, provider.title]
        if let planDisplayName {
            parts.append("订阅 \(planDisplayName)")
        }
        if let headlineMeter {
            parts.append(meterAccessibility(headlineMeter))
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

enum QuotaAccountVisualBadge: Equatable {
    case live
    case cached
    case loading
    case snapshot
    case authRequired
    case failed
    case unconfigured
    case empty
}

enum QuotaProviderFilter: Hashable, Identifiable {
    case all
    case provider(QuotaProviderKind)
    case attention

    var id: String {
        switch self {
        case .all:
            return "all"
        case let .provider(kind):
            return "provider:\(kind.rawValue)"
        case .attention:
            return "attention"
        }
    }

    var title: String {
        switch self {
        case .all:
            return "全部"
        case let .provider(kind):
            return kind.title
        case .attention:
            return "需处理"
        }
    }
}

struct QuotaServiceGroup: Identifiable {
    let provider: QuotaProviderKind
    let accounts: [QuotaAccountSummary]

    var id: String { provider.rawValue }
}

// MARK: - Focus

/// The persisted focus identity, detached from a live `QuotaTarget` so views
/// can keep rendering a stale selection without holding engine state.
struct QuotaFocusSelection: Equatable {
    let targetID: String
    let fingerprint: String
    let windowKey: String

    init(targetID: String, fingerprint: String, windowKey: String) {
        self.targetID = targetID
        self.fingerprint = fingerprint
        self.windowKey = windowKey
    }

    init(focus: QuotaFocus) {
        self.init(
            targetID: focus.targetID,
            fingerprint: focus.fingerprint,
            windowKey: focus.windowKey
        )
    }

    init?(meter: QuotaMeter) {
        guard meter.canFocus else { return nil }
        self.init(
            targetID: meter.targetID,
            fingerprint: meter.fingerprint,
            windowKey: meter.windowKey
        )
    }

    var quotaFocus: QuotaFocus {
        QuotaFocus(
            targetID: targetID,
            fingerprint: fingerprint,
            windowKey: windowKey
        )
    }

    func matches(_ focus: QuotaFocus?) -> Bool {
        guard let focus else { return false }
        return targetID == focus.targetID
            && fingerprint == focus.fingerprint
            && windowKey == focus.windowKey
    }

    func matches(_ other: QuotaFocusSelection?) -> Bool {
        guard let other else { return false }
        return targetID == other.targetID
            && fingerprint == other.fingerprint
            && windowKey == other.windowKey
    }

    func matches(_ meter: QuotaMeter) -> Bool {
        targetID == meter.targetID
            && fingerprint == meter.fingerprint
            && windowKey == meter.windowKey
    }
}

struct QuotaFocusReading {
    enum Kind {
        case pinned
        case candidate
        case unavailable
        case empty
    }

    let kind: Kind
    /// The stored selection for pinned/unavailable, or the proposed candidate
    /// for candidate. It is never written to settings by the mapping.
    let selection: QuotaFocusSelection?
    let account: QuotaAccountSummary?
    let meter: QuotaMeter?
    let reason: String?
    let attemptedAccountName: String?
    let attemptedWindowKey: String?
    /// A safe one-click replacement. Present only when a stale stored focus
    /// exists and a real candidate was found.
    let replacement: QuotaFocusSelection?

    var isPinned: Bool { kind == .pinned }
    var isCandidate: Bool { kind == .candidate }
    var isUnavailable: Bool { kind == .unavailable }

    var isLow: Bool {
        guard let percent = meter?.percent else { return false }
        return percent < 20
    }

    var badgeText: String {
        switch kind {
        case .pinned:
            return "已固定"
        case .candidate:
            return isLow ? "低额度候选" : "最低余量"
        case .unavailable:
            return "需要处理"
        case .empty:
            return "暂无读数"
        }
    }

    var selectionIsStored: Bool { kind == .pinned || kind == .unavailable }
}

// MARK: - Snapshot

struct QuotaPanelSnapshot {
    let groups: [QuotaServiceGroup]
    let generatedAt: Date
    let isRefreshing: Bool
    let focus: QuotaFocusReading
    /// The persisted focus, including an invalid one. Detail pinning compares
    /// against this rather than against an automatic candidate.
    let storedFocus: QuotaFocusSelection?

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
    var attentionCount: Int {
        allAccounts.filter(\.requiresAttention).count
    }
    var snapshotCount: Int {
        allAccounts.filter(\.isOfflineSnapshot).count
    }
    var hasAnyReading: Bool {
        allAccounts.contains { $0.headlineMeter != nil }
    }

    var availableFilters: [QuotaProviderFilter] {
        var filters: [QuotaProviderFilter] = [.all]
        for group in groups where !group.accounts.isEmpty {
            filters.append(.provider(group.provider))
        }
        if attentionCount > 0 {
            filters.append(.attention)
        }
        return filters
    }

    func count(for filter: QuotaProviderFilter) -> Int {
        switch filter {
        case .all:
            return accountCount
        case let .provider(provider):
            return providerCount(for: provider)
        case .attention:
            return attentionCount
        }
    }

    func providerCount(for provider: QuotaProviderKind) -> Int {
        groups.first(where: { $0.provider == provider })?.accounts.count ?? 0
    }

    func filteredGroups(for filter: QuotaProviderFilter) -> [QuotaServiceGroup] {
        switch filter {
        case .all:
            return groups.filter { !$0.accounts.isEmpty }
        case let .provider(provider):
            return groups.filter { $0.provider == provider && !$0.accounts.isEmpty }
        case .attention:
            return groups.compactMap { group in
                let matching = group.accounts.filter(\.requiresAttention)
                return matching.isEmpty ? nil : QuotaServiceGroup(provider: group.provider, accounts: matching)
            }
        }
    }

    static func orderedAccounts(in group: QuotaServiceGroup) -> [QuotaAccountSummary] {
        group.accounts.sorted { lhs, rhs in
            let leftRank = attentionRank(lhs)
            let rightRank = attentionRank(rhs)
            if leftRank != rightRank { return leftRank < rightRank }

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
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private static func attentionRank(_ account: QuotaAccountSummary) -> Int {
        switch account.phase {
        case .failed:
            return 0
        case .unconfigured:
            return 1
        default:
            return 2
        }
    }

    func account(id: String) -> QuotaAccountSummary? {
        allAccounts.first { $0.id == id }
    }

    func meter(targetID: String, windowKey: String) -> QuotaMeter? {
        allAccounts
            .first { $0.id == targetID }?
            .meter(windowKey: windowKey)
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

    /// Human duration used by the chart's reset axis. Never guesses a unit for
    /// a missing or non-positive value.
    static func duration(minutes: Int?) -> String? {
        guard let minutes, minutes > 0 else { return nil }
        if minutes % 1_440 == 0 {
            return "\(minutes / 1_440) 天"
        }
        if minutes % 60 == 0 {
            return "\(minutes / 60) 小时"
        }
        if minutes < 60 {
            return "\(minutes) 分钟"
        }
        let hours = minutes / 60
        let remainder = minutes % 60
        return "\(hours) 小时 \(remainder) 分"
    }
}
