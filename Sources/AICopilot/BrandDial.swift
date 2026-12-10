import AppKit
import QuotaCore
import SwiftUI

// MARK: - Motion override
//
// Motion follows the system Reduce Motion setting by default. The override
// exists so previews and the offscreen QA harness can render the still frame
// of a motion-heavy state without changing the user's OS preferences.

private struct BrandReduceMotionKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    var brandReduceMotion: Bool? {
        get { self[BrandReduceMotionKey.self] }
        set { self[BrandReduceMotionKey.self] = newValue }
    }
}

extension View {
    func brandReduceMotion(_ value: Bool) -> some View {
        environment(\.brandReduceMotion, value)
    }
}

// MARK: - Panel metrics

enum BrandPanelMetrics {
    static let width: CGFloat = 476
    static let height: CGFloat = 664
}

/// Popover visibility, driven by `NSPopoverDelegate`. Motion that is only
/// meaningful while the panel is on screen reads this instead of leaving a
/// timeline running in the background.
@MainActor
final class BrandPanelVisibility: ObservableObject {
    @Published var isVisible = false
}

// MARK: - Providers

enum BrandProvider: String, CaseIterable, Identifiable {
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

    var tint: Color {
        switch self {
        case .codex:
            return BrandColor.codex
        case .antigravity:
            return BrandColor.antigravity
        case .openCode:
            return BrandColor.openCode
        }
    }
}

// MARK: - Adaptive colour

enum BrandColor {
    /// Resolves per appearance so the palette keeps its contrast in both the
    /// light and the dark popover material.
    static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return isDark ? dark : light
        })
    }

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    static let codex = adaptive(light: rgb(0.16, 0.42, 0.92), dark: rgb(0.36, 0.60, 0.99))
    static let antigravity = adaptive(light: rgb(0.03, 0.55, 0.49), dark: rgb(0.16, 0.78, 0.70))
    static let openCode = adaptive(light: rgb(0.42, 0.31, 0.86), dark: rgb(0.60, 0.52, 0.99))

    static let amber = adaptive(light: rgb(0.70, 0.38, 0.00), dark: rgb(1.00, 0.72, 0.24))
    static let coral = adaptive(light: rgb(0.78, 0.20, 0.12), dark: rgb(1.00, 0.49, 0.38))
    static let accent = adaptive(light: rgb(0.11, 0.40, 0.90), dark: rgb(0.40, 0.66, 1.00))
}

enum BrandThreshold {
    /// Below this the row is "low" and gains an amber shape marker.
    static let low: Double = 20
    /// Below this the row is "critical" and turns coral.
    static let critical: Double = 8
}

// MARK: - Digest
//
// One aggregation used by both the popover dial and the menu-bar glyph, so the
// "minimum remaining" the user sees is the same number in both places.
//
// Live numbers only: expired cache entries and (once the account layer lands)
// snapshot targets never contribute to `minimum`. That keeps a local snapshot
// from impersonating a live reading.

struct BrandQuotaDigest {
    struct Entry: Identifiable {
        enum State: Equatable {
            case live
            case loading
            case stale
            /// Only offline snapshots exist for this provider.
            case snapshot
            case empty
            case unconfigured
        }

        let provider: BrandProvider
        let state: State
        /// Worst window across this provider's *fresh* accounts, 0…100.
        let percent: Double?
        /// Worst window across any cached accounts, fresh or not.
        let cachedPercent: Double?
        let updatedAt: Date?
        let accountCount: Int
        let liveAccountCount: Int
        let snapshotCount: Int
        /// Capture time of the newest offline snapshot, if any.
        let snapshotAt: Date?

        var id: String { provider.id }
        var displayPercent: Double? { percent ?? cachedPercent }
        var isLow: Bool { (displayPercent ?? 100) < BrandThreshold.low }
        var isCritical: Bool { (displayPercent ?? 100) < BrandThreshold.critical }

        /// Other providers stay neutral so the dial never reads as a heat map.
        var arcTint: Color {
            guard let percent = displayPercent else { return BrandColor.adaptive(light: .secondaryLabelColor, dark: .tertiaryLabelColor) }
            if percent < BrandThreshold.critical { return BrandColor.coral }
            if percent < BrandThreshold.low { return BrandColor.amber }
            return provider.tint
        }
    }

    let entries: [Entry]
    let minimum: Double?
    let cachedMinimum: Double?
    let isRefreshing: Bool
    let hasTargets: Bool

    var liveCount: Int { entries.filter { $0.state == .live }.count }
    var staleCount: Int { entries.filter { $0.state == .stale }.count }
    var snapshotCount: Int { entries.filter { $0.state == .snapshot }.count }

    /// Static menu-bar state. No timer and no animation: low beats refreshing
    /// beats stale, so the glyph always tells the most actionable truth.
    var menuBarState: BrandMenuBarState {
        if let minimum, minimum < BrandThreshold.low { return .low }
        if isRefreshing { return .refreshing }
        if liveCount == 0, staleCount > 0 || snapshotCount > 0 { return .stale }
        return .normal
    }

    var menuBarSummary: String {
        if let minimum {
            return "最低剩余 \(Int(minimum.rounded()))%"
        }
        if staleCount > 0 || snapshotCount > 0 { return "非实时数据" }
        return "尚无额度数据"
    }

    static func isFresh(
        _ state: QuotaTargetState,
        settings: AppSettings,
        now: Date
    ) -> Bool {
        guard let fetchedAt = state.fetchedAt else { return false }
        guard !state.windows.isEmpty else { return false }
        let age = now.timeIntervalSince(fetchedAt)
        return age >= 0 && age < settings.refreshInterval
    }

    /// Offline snapshots are fixed local records: they are shown, but they are
    /// never counted as the live minimum and never offered a refresh.
    static func isSnapshot(_ target: QuotaTarget) -> Bool {
        target.isSnapshot
    }

    static func provider(for kind: QuotaTarget.Kind) -> BrandProvider {
        switch kind {
        case .codex:
            return .codex
        case .antigravity:
            return .antigravity
        case .openCodeGo:
            return .openCode
        }
    }

    @MainActor
    static func make(
        quota: QuotaEngine,
        settings: AppSettings,
        now: Date = Date()
    ) -> BrandQuotaDigest {
        var entries: [Entry] = []
        var minimum: Double?
        var cachedMinimum: Double?

        for provider in BrandProvider.allCases {
            let targets = quota.targets.filter { self.provider(for: $0.kind) == provider }
            let configured = targets.filter(\.isConfigured)
            var live: Double?
            var cached: Double?
            var updatedAt: Date?
            var loading = false
            var liveAccounts = 0
            var snapshots = 0
            var snapshotAt: Date?

            for target in configured {
                let state = quota.state(for: target)
                if state.phase == .loading { loading = true }
                if isSnapshot(target) {
                    snapshots += 1
                    if let fetchedAt = state.fetchedAt,
                       snapshotAt.map({ fetchedAt > $0 }) ?? true {
                        snapshotAt = fetchedAt
                    }
                }

                let percents = state.windows.compactMap(\.remainingPercent).filter {
                    $0.isFinite && (0...100).contains($0)
                }
                if let worst = percents.min(), let fetchedAt = state.fetchedAt {
                    if updatedAt.map({ fetchedAt > $0 }) ?? true { updatedAt = fetchedAt }
                    cached = min(cached ?? worst, worst)
                    if !isSnapshot(target), isFresh(state, settings: settings, now: now),
                       let liveWorst = state.windows.filter({ $0.resetsAt.map { $0 > now } ?? true })
                        .compactMap(\.remainingPercent).filter({ $0.isFinite && (0...100).contains($0) }).min() {
                        live = min(live ?? liveWorst, liveWorst)
                        liveAccounts += 1
                    }
                }
            }

            let state: Entry.State
            if live != nil {
                state = .live
            } else if loading {
                state = .loading
            } else if snapshots == configured.count, snapshots > 0, cached != nil {
                state = .snapshot
            } else if cached != nil {
                state = .stale
            } else if !configured.isEmpty {
                state = .empty
            } else {
                state = .unconfigured
            }

            if let live { minimum = min(minimum ?? live, live) }
            if let cached { cachedMinimum = min(cachedMinimum ?? cached, cached) }

            entries.append(
                Entry(
                    provider: provider,
                    state: state,
                    percent: live,
                    cachedPercent: cached,
                    updatedAt: updatedAt,
                    accountCount: configured.count,
                    liveAccountCount: liveAccounts,
                    snapshotCount: snapshots,
                    snapshotAt: snapshotAt
                )
            )
        }

        return BrandQuotaDigest(
            entries: entries,
            minimum: minimum,
            cachedMinimum: cachedMinimum,
            isRefreshing: quota.isRefreshing,
            hasTargets: quota.targets.contains(where: \.isConfigured)
        )
    }
}

// MARK: - Menu-bar percentage
//
// The menu bar carries the same live minimum as the popover hub. Only a fresh
// live reading is allowed to become a number: an expired cache entry or an
// offline snapshot stays `—`, so an unknown reading can never look like 0%.

enum BrandMenuBarPercent {
    static let unknown = "—"

    /// The shortest honest representation: whole percent, no padding, no
    /// decimals. Menu-bar space is scarce and the glyph already carries state.
    static func text(_ value: Double?) -> String {
        guard let value, value.isFinite, (0...100).contains(value) else {
            return unknown
        }
        return "\(Int(value.rounded()))%"
    }

    /// System monospaced digits keep the item from twitching when a number
    /// changes width, and the system font keeps the tint correct in both
    /// appearances without a hard-coded colour.
    static let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
}

/// A user-selected menu-bar window keeps its account identity even when its
/// live reading disappears temporarily.
struct QuotaFocusMenuBarReading {
    let title: String
    let percent: Double?
    let expiresAt: Date?
    let isRefreshing: Bool

    var text: String { BrandMenuBarPercent.text(percent) }

    var state: BrandMenuBarState {
        if let percent, percent < BrandThreshold.low { return .low }
        if isRefreshing { return .refreshing }
        return percent == nil ? .stale : .normal
    }

    var toolTip: String {
        if percent != nil { return "QuotaHelm · 关注 \(title) · 剩余 \(text)" }
        if isRefreshing { return "QuotaHelm · 正在刷新关注窗口 · \(title)" }
        return "QuotaHelm · 关注 \(title) · 暂无实时额度"
    }

    @MainActor
    static func make(quota: QuotaEngine, settings: AppSettings, now: Date) -> Self? {
        guard let focus = settings.quotaFocus else { return nil }
        guard let target = quota.targets.first(where: {
            $0.id == focus.targetID && $0.fingerprint == focus.fingerprint && !$0.isSnapshot
        }) else {
            return Self(title: "窗口已不可用", percent: nil, expiresAt: nil, isRefreshing: false)
        }
        let account = target.profileName.trimmedWhitespace
        let accountTitle = account.isEmpty ? target.sourceTitle : account
        let state = quota.state(for: target)
        let windows = state.windows.filter(focus.matches)
        guard let window = windows.count == 1 ? windows.first : nil else {
            return Self(title: accountTitle, percent: nil, expiresAt: nil, isRefreshing: state.phase == .loading)
        }
        let title = "\(accountTitle) · \(QuotaLabel.parse(window.label).displayName)"
        if case .failed = state.phase {
            return Self(title: title, percent: nil, expiresAt: nil, isRefreshing: false)
        }
        guard target.isConfigured, BrandQuotaDigest.isFresh(state, settings: settings, now: now),
              let fetchedAt = state.fetchedAt, let percent = window.remainingPercent,
              percent.isFinite, (0...100).contains(percent) else {
            return Self(title: title, percent: nil, expiresAt: nil, isRefreshing: state.phase == .loading)
        }
        let freshnessDeadline = fetchedAt.addingTimeInterval(settings.refreshInterval)
        let deadline = min(freshnessDeadline, window.resetsAt ?? freshnessDeadline)
        return Self(
            title: title,
            percent: deadline > now ? percent : nil,
            expiresAt: deadline > now ? deadline : nil,
            isRefreshing: state.phase == .loading
        )
    }
}

extension BrandQuotaDigest {
    var menuBarPercentText: String {
        BrandMenuBarPercent.text(minimum)
    }

    /// Gates the status-item redraw. The displayed number is part of the
    /// signature: a refresh that only changes the percentage must repaint.
    var menuBarSignature: String {
        "\(String(describing: menuBarState))|\(menuBarPercentText)|\(menuBarSummary)"
    }

    var menuBarToolTip: String {
        if menuBarPercentText != BrandMenuBarPercent.unknown {
            return "QuotaHelm · 实时最低剩余 \(menuBarPercentText)（过期缓存与离线快照不计入）"
        }
        if isRefreshing {
            return "QuotaHelm · 正在刷新额度，暂无实时数字"
        }
        return "QuotaHelm · 暂无实时额度数字（不显示缓存或离线快照）"
    }

    var menuBarAccessibilityText: String {
        guard menuBarPercentText != BrandMenuBarPercent.unknown else {
            return "QuotaHelm 菜单栏，暂无实时额度数字"
        }
        let stateLabel = BrandMenuBarGlyph.label(menuBarState)
        return "\(stateLabel)，菜单栏实时最低剩余 \(menuBarPercentText)。过期缓存与离线快照不计入。"
    }
}

// MARK: - Dial layout

enum BrandDialLayout {
    struct Resolved {
        let lineWidth: CGFloat
        let radius: CGFloat
        let segments: [(start: CGFloat, span: CGFloat)]
    }

    static func resolve(size: CGFloat, strokeRatio: CGFloat) -> Resolved {
        let lineWidth = max(1, size * strokeRatio)
        let radius = max(1, (size - lineWidth) / 2)
        return Resolved(
            lineWidth: lineWidth,
            radius: radius,
            segments: BrandGeometry.segments(radius: radius, lineWidth: lineWidth)
        )
    }
}

struct BrandArcPath: Shape {
    let start: CGFloat
    let span: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let points = BrandGeometry.arcPoints(
            center: center,
            radius: radius,
            start: start,
            span: span,
            step: 1
        )
        guard let first = points.first else { return path }
        path.move(to: first)
        for point in points.dropFirst() {
            path.addLine(to: point)
        }
        return path
    }
}

// MARK: - Brand mark (header)

struct BrandMiniMark: View {
    var size: CGFloat = 24

    private var layout: BrandDialLayout.Resolved {
        BrandDialLayout.resolve(size: size, strokeRatio: 0.115)
    }

    var body: some View {
        let resolved = layout
        ZStack {
            ForEach(Array(resolved.segments.enumerated()), id: \.offset) { index, segment in
                BrandArcPath(start: segment.start, span: segment.span)
                    .stroke(
                        provider(at: index).tint,
                        style: StrokeStyle(lineWidth: resolved.lineWidth, lineCap: .round)
                    )
            }
            Circle()
                .fill(BrandColor.accent)
                .frame(width: resolved.lineWidth * 1.35, height: resolved.lineWidth * 1.35)
        }
        .padding(resolved.lineWidth / 2)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func provider(at index: Int) -> BrandProvider {
        let all = BrandProvider.allCases
        return all[index % all.count]
    }
}

// MARK: - Status mark (shape first, colour second)

struct BrandStatusMark: View {
    let entry: BrandQuotaDigest.Entry

    var body: some View {
        Group {
            if entry.state == .live, entry.isLow, entry.displayPercent != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(entry.isCritical ? BrandColor.coral : BrandColor.amber)
            } else {
                switch entry.state {
                case .live:
                    Circle()
                        .fill(entry.provider.tint)
                        .frame(width: 8, height: 8)
                case .loading:
                    Circle()
                        .strokeBorder(entry.provider.tint, lineWidth: 1.4)
                        .frame(width: 8.5, height: 8.5)
                case .stale:
                    Circle()
                        .strokeBorder(Color.secondary.opacity(0.7), lineWidth: 1.2)
                        .frame(width: 8.5, height: 8.5)
                case .snapshot:
                    RoundedRectangle(cornerRadius: 1.2, style: .continuous)
                        .fill(Color.secondary.opacity(0.55))
                        .frame(width: 7, height: 7)
                case .empty, .unconfigured:
                    Capsule()
                        .fill(Color.secondary.opacity(0.45))
                        .frame(width: 7, height: 2)
                }
            }
        }
        .frame(width: 10, height: 10)
        .accessibilityHidden(true)
    }
}

// MARK: - Quota track
//
// A normal row is a solid capsule. A low row switches to a hatched fill plus an
// amber remainder, so the warning survives greyscale, colour-blindness and
// VoiceOver (where the row label carries the words).

struct BrandStripes: Shape {
    var spacing: CGFloat = 4.5

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.height > 0 else { return path }
        var x = -rect.height
        while x < rect.width + rect.height {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += spacing
        }
        return path
    }
}

struct BrandQuotaTrack: View {
    let percent: Double
    let tint: Color
    let isLow: Bool
    var height: CGFloat = 6
    var showsThreshold: Bool = true

    private var fraction: Double {
        min(max(percent / 100, 0), 1)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let fillWidth = width * fraction
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.085))

                if isLow {
                    Capsule(style: .continuous)
                        .fill(tint.opacity(0.20))
                    BrandStripes()
                        .stroke(tint, lineWidth: 2.0)
                        .frame(width: fillWidth, height: proxy.size.height)
                        .mask(Capsule(style: .continuous).frame(width: fillWidth))
                } else {
                    Capsule(style: .continuous)
                        .fill(tint)
                        .frame(width: fillWidth)
                }

                if showsThreshold, width > 90 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.16))
                        .frame(width: 1, height: proxy.size.height + 2)
                        .offset(x: width * (BrandThreshold.low / 100) - 0.5)
                }
            }
        }
        .frame(height: height)
        .animation(.easeOut(duration: 0.55), value: fraction)
        .accessibilityHidden(true)
    }
}

// MARK: - Hero dial

struct BrandDial: View {
    let entries: [BrandQuotaDigest.Entry]
    let value: Double?
    let isLive: Bool
    let isLoading: Bool
    let canSettle: Bool
    let isVisible: Bool
    /// What the number in the hub is: live minimum, cache, or a snapshot.
    var caption: String = "最低剩余"
    var size: CGFloat = 118

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride
    @State private var sweepAngle: CGFloat = 0
    @State private var sweeping = false
    @State private var settle = true
    @State private var wasLoading = false

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    private var resolved: BrandDialLayout.Resolved {
        BrandDialLayout.resolve(size: size, strokeRatio: 0.070)
    }

    var body: some View {
        let layout = resolved
        ZStack {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                let segment = layout.segments[min(index, layout.segments.count - 1)]
                track(entry: entry, segment: segment, lineWidth: layout.lineWidth)
                fill(entry: entry, segment: segment, lineWidth: layout.lineWidth)
            }

            if isLoading, isVisible {
                sweep(lineWidth: layout.lineWidth)
            }

            // One-shot "settle" halo after a refresh that actually succeeded.
            // It is always in the tree at zero opacity, so flipping `settle`
            // back to false makes it visible before the animated fade-out.
            Circle()
                .inset(by: layout.lineWidth / 2)
                .stroke(BrandColor.accent, lineWidth: layout.lineWidth)
                .opacity(settle ? 0 : 0.32)
                .scaleEffect(settle ? 1.025 : 1.0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            center
        }
        .frame(width: size, height: size)
        .onChange(of: isLoading) { newValue in
            if newValue {
                startSweep()
            } else {
                stopSweep()
                if wasLoading, canSettle {
                    playSettle()
                }
            }
            wasLoading = newValue
        }
        .onChange(of: isVisible) { visible in
            if visible, isLoading {
                startSweep()
            } else if !visible {
                stopSweep()
            }
        }
        .onAppear {
            if isLoading, isVisible { startSweep() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    // MARK: Layers

    @ViewBuilder
    private func track(
        entry: BrandQuotaDigest.Entry,
        segment: (start: CGFloat, span: CGFloat),
        lineWidth: CGFloat
    ) -> some View {
        let groove: Color = entry.state == .unconfigured
            ? Color.primary.opacity(0.055)
            : entry.provider.tint.opacity(entry.state == .live ? 0.13 : 0.09)
        BrandArcPath(start: segment.start, span: segment.span)
            .stroke(
                groove,
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
            )
    }

    @ViewBuilder
    private func fill(
        entry: BrandQuotaDigest.Entry,
        segment: (start: CGFloat, span: CGFloat),
        lineWidth: CGFloat
    ) -> some View {
        let fraction = min(max((entry.displayPercent ?? 0) / 100, 0), 1)
        // Cached and snapshot arcs keep the provider hue but are visibly muted.
        let isMuted = entry.state == .stale || entry.state == .snapshot
        let tint = isMuted ? entry.provider.tint.opacity(0.45) : entry.arcTint
        if fraction > 0.001, entry.displayPercent != nil {
            BrandArcPath(start: segment.start, span: segment.span)
                .trim(from: 0, to: fraction)
                .stroke(
                    tint,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .animation(.easeOut(duration: 0.6), value: fraction)
        }
    }

    @ViewBuilder
    private func sweep(lineWidth: CGFloat) -> some View {
        BrandArcPath(start: BrandGeometry.notchCenter + 34, span: 46)
            .stroke(
                BrandColor.accent.opacity(reduceMotion ? 0.30 : 0.42),
                style: StrokeStyle(lineWidth: lineWidth * 0.78, lineCap: .round)
            )
            .rotationEffect(.degrees(reduceMotion ? 0 : sweepAngle - 40))
            .blur(radius: 0.2)
            .accessibilityHidden(true)
    }

    private var center: some View {
        VStack(spacing: 0) {
            Text(valueText)
                .font(.system(size: value == nil ? 20 : 26, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(isLive ? Color.primary : Color.secondary)
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.35), value: valueText)
            Text(displayCaption)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.secondary)
                .tracking(0.2)
                .padding(.top, 1)
        }
        .frame(width: size * 0.58)
    }

    private var valueText: String {
        guard let value else { return "—" }
        return "\(Int(value.rounded()))%"
    }

    private var displayCaption: String {
        if isLoading { return "刷新中" }
        guard value != nil else { return "暂无实时" }
        return caption
    }

    private var accessibilityText: String {
        let parts = entries.map { entry -> String in
            let percent = entry.displayPercent.map { "\(Int($0.rounded()))%" } ?? "无数据"
            return "\(entry.provider.title) \(percent)"
        }
        let headline: String
        if isLoading {
            headline = "正在刷新额度"
        } else if let value {
            headline = "最低剩余 \(Int(value.rounded()))%"
        } else {
            headline = "暂无实时额度"
        }
        return ([headline] + parts).joined(separator: "，")
    }

    // MARK: Motion (bounded, visible-only, Reduce Motion aware)

    private func startSweep() {
        guard !reduceMotion, isVisible, !sweeping else { return }
        sweeping = true
        sweepAngle = 0
        withAnimation(.easeInOut(duration: 1.1).repeatCount(6, autoreverses: false)) {
            sweepAngle = 360
        }
    }

    private func stopSweep() {
        sweeping = false
    }

    private func playSettle() {
        guard !reduceMotion else { return }
        settle = false
        // One runloop hop so SwiftUI renders the ring before fading it out.
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.6)) {
                settle = true
            }
        }
    }
}

// MARK: - Legend

struct BrandLegendRow: View {
    let entry: BrandQuotaDigest.Entry

    var body: some View {
        HStack(spacing: 7) {
            BrandStatusMark(entry: entry)
            VStack(alignment: .leading, spacing: 0) {
                Text(entry.provider.title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
            Text(percentText)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(percentTint)
        }
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        switch entry.state {
        case .live:
            if entry.accountCount > 1 {
                return entry.liveAccountCount == entry.accountCount
                    ? "\(entry.accountCount) 个账号"
                    : "\(entry.liveAccountCount)/\(entry.accountCount) 个账号在线"
            }
            return "实时"
        case .loading:
            return "刷新中"
        case .stale:
            return entry.updatedAt.map { "缓存 \(Display.stamp($0))" } ?? "缓存"
        case .snapshot:
            return entry.snapshotAt.map { "本地快照 \(Display.stamp($0))" } ?? "本地快照"
        case .empty:
            return "无数据"
        case .unconfigured:
            return "未配置"
        }
    }

    private var percentText: String {
        entry.displayPercent.map { "\(Int($0.rounded()))%" } ?? "—"
    }

    private var percentTint: Color {
        guard entry.displayPercent != nil else { return .secondary }
        if entry.state == .stale || entry.state == .snapshot { return .secondary }
        return entry.arcTint
    }
}
