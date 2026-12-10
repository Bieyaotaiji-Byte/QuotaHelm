import AppKit
import SwiftUI

// MARK: - Quota panel content
//
// Asymmetric Sculpted Instrument & Editorial Ledger:
//   Zone A: Asymmetric Orbital Focus Composition — wide-open-mouth chronometer
//           arc anchored in an off-center tonal field (pure SwiftUI Shape /
//           Path, zero bitmaps), with identity, frameless window switcher,
//           reset schedule, freshness, and projection unfolding naturally in the
//           negative space beside the arc.
//   Zone B: Light Triage & Provider Filter Tabs — gliding borderless capsule on
//           the active filter plus an attention triage toggle.
//   Zone C: Frameless Grouped Ledger Rows — grouped by provider with short
//           inset hairlines instead of enclosing boxes; percentages, progress
//           rails, and chevrons stay strictly vertically aligned across all
//           accounts while live / low / cached / snapshot / auth-recovery states
//           stay distinguishable at a glance.

struct QuotaPanelContent: View {
    let snapshot: QuotaPanelSnapshot
    @Binding var selectedAccountID: String?
    var isVisible: Bool = true
    let onSetFocus: (QuotaFocusSelection) -> Void
    let onClearFocus: () -> Void
    let onRefreshAll: () -> Void
    let onRefreshAccount: (String) -> Void
    let onRetryAccount: (String) -> Void
    let onOpenSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride

    @State private var selectedFilter: QuotaProviderFilter = .all
    @State private var heroWindowOverrideByAccount: [String: String] = [:]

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
                    isVisible: isVisible,
                    onBack: { select(nil) },
                    onRefresh: { onRefreshAccount(account.id) },
                    onRetry: { onRetryAccount(account.id) },
                    onOpenSettings: onOpenSettings,
                    onSetFocus: onSetFocus,
                    onClearFocus: onClearFocus
                )
                .id(account.id)
                .transition(PanelMotion.detailTransition(reduceMotion: reduceMotion))
            } else {
                accountList
                    .transition(PanelMotion.listTransition(reduceMotion: reduceMotion))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(reduceMotion ? nil : PanelMotion.transition, value: selectedAccountID)
        .onChange(of: snapshot.allAccounts.map(\.id)) { ids in
            if let selectedAccountID, !ids.contains(selectedAccountID) {
                self.selectedAccountID = nil
            }
        }
        .onChange(of: snapshot.attentionCount) { count in
            if count == 0, selectedFilter == .attention {
                selectedFilter = .all
            }
        }
        .onChange(of: snapshot.focus.selection) { _ in
            heroWindowOverrideByAccount.removeAll()
        }
    }

    private func select(_ id: String?) {
        if reduceMotion {
            selectedAccountID = id
        } else {
            withAnimation(PanelMotion.transition) {
                selectedAccountID = id
            }
        }
    }

    private func initialWindowKey(for account: QuotaAccountSummary) -> String? {
        if let overrideKey = heroWindowOverrideByAccount[account.id],
           account.meter(windowKey: overrideKey) != nil {
            return overrideKey
        }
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

    private var accountList: some View {
        ScrollView(.vertical, showsIndicators: false) {
            QuotaAccountListBody(
                snapshot: snapshot,
                isVisible: isVisible,
                selectedFilter: $selectedFilter,
                heroWindowOverrideByAccount: $heroWindowOverrideByAccount,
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

struct QuotaAccountListBody: View {
    let snapshot: QuotaPanelSnapshot
    var isVisible: Bool = true
    @Binding var selectedFilter: QuotaProviderFilter
    @Binding var heroWindowOverrideByAccount: [String: String]
    let onSetFocus: (QuotaFocusSelection) -> Void
    let onClearFocus: () -> Void
    let onRefreshAll: () -> Void
    let onRefreshAccount: (String) -> Void
    let onRetryAccount: (String) -> Void
    let onOpenSettings: () -> Void
    let onOpenDetail: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride
    @Namespace private var filterNamespace

    init(
        snapshot: QuotaPanelSnapshot,
        isVisible: Bool = true,
        selectedFilter: Binding<QuotaProviderFilter> = .constant(.all),
        heroWindowOverrideByAccount: Binding<[String: String]> = .constant([:]),
        onSetFocus: @escaping (QuotaFocusSelection) -> Void,
        onClearFocus: @escaping () -> Void,
        onRefreshAll: @escaping () -> Void,
        onRefreshAccount: @escaping (String) -> Void,
        onRetryAccount: @escaping (String) -> Void,
        onOpenSettings: @escaping () -> Void,
        onOpenDetail: @escaping (String) -> Void
    ) {
        self.snapshot = snapshot
        self.isVisible = isVisible
        _selectedFilter = selectedFilter
        _heroWindowOverrideByAccount = heroWindowOverrideByAccount
        self.onSetFocus = onSetFocus
        self.onClearFocus = onClearFocus
        self.onRefreshAll = onRefreshAll
        self.onRefreshAccount = onRefreshAccount
        self.onRetryAccount = onRetryAccount
        self.onOpenSettings = onOpenSettings
        self.onOpenDetail = onOpenDetail
    }

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    private var activeFilter: QuotaProviderFilter {
        if snapshot.availableFilters.contains(selectedFilter) {
            return selectedFilter
        }
        return .all
    }

    private var visibleGroups: [QuotaServiceGroup] {
        snapshot.filteredGroups(for: activeFilter)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if snapshot.accountCount == 0 {
                setupStage
            } else {
                QuotaFocusHero(
                    reading: snapshot.focus,
                    storedFocus: snapshot.storedFocus,
                    now: snapshot.generatedAt,
                    isRefreshing: snapshot.isRefreshing,
                    isVisible: isVisible,
                    configuredCount: snapshot.configuredCount,
                    failureCount: snapshot.failureCount,
                    windowOverrideByAccount: $heroWindowOverrideByAccount,
                    onSetFocus: onSetFocus,
                    onClearFocus: onClearFocus,
                    onRefreshAll: onRefreshAll,
                    onRefreshAccount: onRefreshAccount,
                    onRetryAccount: onRetryAccount,
                    onOpenSettings: onOpenSettings,
                    onOpenDetail: onOpenDetail
                )

                QuotaFilterRibbon(
                    snapshot: snapshot,
                    activeFilter: activeFilter,
                    namespace: filterNamespace,
                    onSelect: { filter in
                        if reduceMotion {
                            selectedFilter = filter
                        } else {
                            withAnimation(PanelMotion.snap) {
                                selectedFilter = filter
                            }
                        }
                    }
                )
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 7)

                accountLedger
                    .padding(.horizontal, 12)

                if snapshot.configuredCount == 0 {
                    setupHint
                        .padding(.horizontal, 15)
                        .padding(.top, 6)
                }
            }
        }
        .padding(.bottom, 10)
    }

    // MARK: Frameless Grouped Ledger

    private var accountLedger: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(visibleGroups) { group in
                QuotaAccountGroupSection(
                    group: group,
                    now: snapshot.generatedAt,
                    focusedAccountID: snapshot.focus.isUnavailable ? nil : snapshot.focus.account?.id,
                    preferredWindowKeyForAccount: { accountID in
                        snapshot.storedFocus?.targetID == accountID
                            ? snapshot.storedFocus?.windowKey
                            : nil
                    },
                    onFocus: onSetFocus,
                    onRetry: onRetryAccount,
                    onOpenDetail: onOpenDetail
                )
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Setup

    private var setupStage: some View {
        ZStack(alignment: .topLeading) {
            QuotaOrbitalFieldBackdrop(tint: PanelPalette.accent, focalPoint: UnitPoint(x: 0.16, y: 0.40))

            HStack(alignment: .top, spacing: 14) {
                ZStack {
                    Circle()
                        .strokeBorder(PanelPalette.accent.opacity(0.24), lineWidth: 1)
                        .frame(width: 44, height: 44)
                    Circle()
                        .fill(PanelPalette.accent.opacity(0.09))
                        .frame(width: 36, height: 36)
                    Image(systemName: "speedometer")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(PanelPalette.accent)
                }

                VStack(alignment: .leading, spacing: 7) {
                    Text("尚未配置额度来源")
                        .font(.system(size: 14, weight: .semibold))
                    Text("添加 Codex 配置档、Antigravity CLI 或 OpenCode Go 账号后，这里会集中展示余量仪表与各账号状态；最低余量会自动成为主读数。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineSpacing(1.8)
                        .fixedSize(horizontal: false, vertical: true)
                    HeroActionPill(
                        title: "打开设置配置账号",
                        symbol: "slider.horizontal.3",
                        tint: PanelPalette.accent,
                        emphasised: true,
                        action: onOpenSettings
                    )
                    .padding(.top, 2)
                    .accessibilityLabel("打开设置配置额度来源")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 16)
        }
    }

    private var setupHint: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            Text("以上账号尚未完成配置。补齐路径或凭据后即可查询；应用不会读取或复制登录凭据文件。")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .lineSpacing(1.4)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("设置", action: onOpenSettings)
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(PanelPalette.accent)
                .accessibilityLabel("打开设置")
        }
    }
}

// MARK: - Asymmetric Off-Center Orbital Backdrop (Pure Shape / Path)

private struct QuotaOrbitalFieldBackdrop: View {
    let tint: Color
    var focalPoint: UnitPoint = UnitPoint(x: 0.21, y: 0.46)
    var height: CGFloat? = nil
    var showsGrain = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.panelReduceTransparency) private var transparencyOverride

    private var reduceTransparency: Bool {
        transparencyOverride ?? systemReduceTransparency
    }

    var body: some View {
        let horizon = OrbitalHorizonFieldShape(leftRiseRatio: 0.94, rightRiseRatio: 0.72)

        ZStack {
            if reduceTransparency {
                horizon.fill(tint.opacity(colorScheme == .dark ? 0.095 : 0.045))
            } else {
                horizon.fill(
                    RadialGradient(
                        colors: [
                            tint.opacity(colorScheme == .dark ? 0.15 : 0.092),
                            tint.opacity(colorScheme == .dark ? 0.045 : 0.024),
                            Color.clear
                        ],
                        center: focalPoint,
                        startRadius: 10,
                        endRadius: 260
                    )
                )
                if showsGrain {
                    QuotaDialGrain()
                        .fill(colorScheme == .dark ? .white.opacity(0.17) : .black.opacity(0.12))
                        .frame(width: 168, height: 132)
                        .padding(.leading, 6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .clipShape(horizon)
                }
            }

            // Whisper-thin curved horizon rule tracing the asymmetric boundary
            OrbitalHorizonCurveLine(leftRiseRatio: 0.94, rightRiseRatio: 0.72)
                .stroke(
                    PanelPalette.hairlineSoft.opacity(0.75),
                    lineWidth: 0.6
                )
        }
        .frame(height: height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct QuotaDialGrain: Shape {
    // Deterministic stippling in a small ellipse. Reuse its path on redraw.
    private static let stipple: Path = {
        let columns = 58
        let rows = 48
        var path = Path()
        for row in 0..<rows {
            for column in 0..<columns {
                let x = (Double(column) + 0.5) / Double(columns)
                let y = (Double(row) + 0.5) / Double(rows)
                let distance = pow((x - 0.48) / 0.50, 2) + pow((y - 0.45) / 0.51, 2)
                let index = UInt32(row * columns + column)
                let mixed = (index &* 2_654_435_761) ^ ((index &* 2_246_822_519) >> 13)
                let threshold = Int(max(0, 1 - distance) * 68)
                if Int(mixed & 255) < threshold {
                    path.addRect(CGRect(x: x, y: y, width: 0.005, height: 0.006))
                }
            }
        }
        return path
    }()

    func path(in rect: CGRect) -> Path {
        Self.stipple.applying(CGAffineTransform(a: rect.width, b: 0, c: 0, d: rect.height,
                                                tx: rect.minX, ty: rect.minY))
    }
}

private struct OrbitalHorizonCurveLine: Shape {
    var leftRiseRatio: CGFloat = 0.94
    var rightRiseRatio: CGFloat = 0.72

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let leftY = rect.minY + rect.height * leftRiseRatio
        let rightY = rect.minY + rect.height * rightRiseRatio
        path.move(to: CGPoint(x: rect.minX, y: leftY))
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rightY),
            control1: CGPoint(x: rect.minX + rect.width * 0.28, y: leftY + rect.height * 0.08),
            control2: CGPoint(x: rect.minX + rect.width * 0.66, y: rect.maxY * 1.03)
        )
        return path
    }
}

// MARK: - Sculpted Open-Arc Radial Helm Dial

struct HelmRadialGauge: View {
    let percent: Double?
    let tint: Color
    let severity: QuotaSeverity
    let phase: QuotaAccountPhase
    let isRefreshing: Bool
    let isVisible: Bool
    let token: String
    var size: CGFloat = 102
    var strokeWidth: CGFloat = 7.5
    var numberSize: CGFloat = 25
    var startDegrees: Double = 142
    var sweepDegrees: Double = 246
    var enablesParticleTrail: Bool = false
    var trailAccountID: String = ""
    var trailWindowKey: String = ""

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride
    @Environment(\.colorScheme) private var colorScheme

    @State private var lastSnapshot: ArcParticleSnapshot?
    @State private var activeBurst: ArcParticleBurst?
    @State private var burstStartedAt: Date?
    @State private var burstRangeStart: Double = 0
    @State private var burstRangeEnd: Double = 0
    @State private var trailDriver: Double = 0

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    private var fraction: Double {
        guard let percent, percent.isFinite else { return 0 }
        return min(1, max(0, percent / 100))
    }

    private var isNonLive: Bool {
        phase == .cached || phase == .failed || phase == .snapshot
    }

    private var currentSnapshot: ArcParticleSnapshot {
        ArcParticleSnapshot(
            accountID: trailAccountID,
            windowKey: trailWindowKey,
            percent: percent,
            isLive: phase == .current && percent != nil
        )
    }

    private var arcStrokeStyle: StrokeStyle {
        if isNonLive {
            return StrokeStyle(lineWidth: strokeWidth, lineCap: .round, dash: [4.5, 4])
        }
        return StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
    }

    var body: some View {
        ZStack {
            // Base open-arc track
            HelmArcShape(startDegrees: startDegrees, sweepDegrees: sweepDegrees, progress: 1)
                .stroke(
                    PanelPalette.track,
                    style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
                )
                .frame(width: size, height: size)

            // Single calibrated 20% threshold mark on the track
            thresholdNotch
                .frame(width: size + strokeWidth + 6, height: size + strokeWidth + 6)
                .accessibilityHidden(true)

            // Active quota arc
            if percent != nil {
                HelmArcShape(startDegrees: startDegrees, sweepDegrees: sweepDegrees, progress: fraction)
                    .stroke(
                        isNonLive ? tint.opacity(0.55) : tint,
                        style: arcStrokeStyle
                    )
                    .frame(width: size, height: size)
                    .animation(reduceMotion ? nil : PanelMotion.gauge, value: fraction)

                // Directional micro-wake particles trailing the luminous bead
                if enablesParticleTrail && !reduceMotion && isVisible && !isNonLive {
                    let trailSize = size + 2 * ArcParticleTrailOverlay.drawingInset
                    ArcParticleTrailOverlay(
                        burst: activeBurst,
                        rangeStart: burstRangeStart,
                        rangeEnd: burstRangeEnd,
                        animProgress: trailDriver,
                        startDegrees: startDegrees,
                        sweepDegrees: sweepDegrees,
                        tint: tint
                    )
                    .frame(width: trailSize, height: trailSize)
                }

                // Single luminous orbital endpoint point along the arc trajectory
                if fraction > 0.015 && !isNonLive {
                    let beadRadius = max(2.2, strokeWidth * 0.34)
                    HelmOrbitalTipShape(
                        startDegrees: startDegrees,
                        sweepDegrees: sweepDegrees,
                        progress: fraction,
                        beadRadius: beadRadius
                    )
                    .fill(colorScheme == .dark ? Color.white : PanelPalette.opaqueSurfaceElevated)
                    .overlay(
                        HelmOrbitalTipShape(
                            startDegrees: startDegrees,
                            sweepDegrees: sweepDegrees,
                            progress: fraction,
                            beadRadius: beadRadius
                        )
                        .stroke(tint, lineWidth: 1.5)
                    )
                    .frame(width: size, height: size)
                    .animation(reduceMotion ? nil : PanelMotion.gauge, value: fraction)
                    .accessibilityHidden(true)
                }
            }

            // Commanding editorial percentage reading in the arc negative space
            VStack(spacing: 1.5) {
                if let percent, percent.isFinite {
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text("\(Int(percent.rounded()))")
                            .font(.system(size: numberSize, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .tracking(-0.8)
                            .contentTransition(.numericText(countsDown: true))
                            .animation(reduceMotion ? nil : PanelMotion.numeric, value: token)
                        Text("%")
                            .font(.system(size: max(10, numberSize * 0.42), weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(isNonLive ? Color.secondary : readingColor)
                } else {
                    Text("—")
                        .font(.system(size: numberSize * 0.85, weight: .bold, design: .rounded))
                        .foregroundStyle(.secondary)
                }

                Text(centerCaption)
                    .font(.system(size: numberSize >= 30 ? 9.5 : 8.5, weight: .semibold))
                    .foregroundStyle(captionColor)
                    .lineLimit(1)
            }
            .offset(y: 1)
        }
        .frame(width: size + strokeWidth + 8, height: size + 4)
        .onAppear {
            lastSnapshot = currentSnapshot
        }
        .onChange(of: currentSnapshot) { next in
            guard enablesParticleTrail else {
                lastSnapshot = next
                return
            }
            if let burst = ArcParticleTrigger.evaluate(
                previous: lastSnapshot,
                next: next,
                isVisible: isVisible,
                reduceMotion: reduceMotion
            ) {
                startParticleBurst(burst)
            } else if !next.isLive || !isVisible || reduceMotion {
                haltParticleTrail()
            }
            lastSnapshot = next
        }
        .onChange(of: isVisible) { visible in
            if !visible {
                haltParticleTrail()
            }
            lastSnapshot = currentSnapshot
        }
        .onChange(of: reduceMotion) { reduced in
            if reduced {
                haltParticleTrail()
            }
        }
        .onDisappear {
            haltParticleTrail()
        }
        .accessibilityHidden(true)
    }

    private var thresholdNotch: some View {
        GeometryReader { proxy in
            let rect = CGRect(origin: .zero, size: proxy.size).insetBy(dx: 2, dy: 2)
            let outer = HelmArcShape.point(
                in: rect,
                inset: 0,
                startDegrees: startDegrees,
                sweepDegrees: sweepDegrees,
                fraction: BrandThreshold.low / 100
            )
            let inner = HelmArcShape.point(
                in: rect,
                inset: strokeWidth * 0.9,
                startDegrees: startDegrees,
                sweepDegrees: sweepDegrees,
                fraction: BrandThreshold.low / 100
            )
            Path { path in
                path.move(to: outer)
                path.addLine(to: inner)
            }
            .stroke(
                PanelPalette.warning.opacity(0.82),
                style: StrokeStyle(lineWidth: 1.35, lineCap: .round)
            )
        }
    }

    private func startParticleBurst(_ triggerBurst: ArcParticleBurst) {
        let now = Date()
        let fromFraction: Double
        let baseDriver: Double

        if let existing = activeBurst,
           let startedAt = burstStartedAt,
           burstRangeEnd > burstRangeStart {
            let elapsed = max(0, now.timeIntervalSince(startedAt))
            let rawPhase = min(1, elapsed / ArcParticleSystem.duration)
            if rawPhase < 0.99 {
                let eased = ArcParticleSystem.bezierEase(rawPhase)
                fromFraction = existing.from + (existing.to - existing.from) * eased
                baseDriver = burstRangeStart + (burstRangeEnd - burstRangeStart) * rawPhase
            } else {
                fromFraction = triggerBurst.from
                baseDriver = trailDriver
            }
        } else {
            fromFraction = triggerBurst.from
            baseDriver = trailDriver
        }

        let nextBurst = ArcParticleBurst(from: fromFraction, to: triggerBurst.to)
        guard abs(nextBurst.to - nextBurst.from) >= ArcParticleTrigger.minimumDelta else {
            haltParticleTrail()
            return
        }

        let targetEnd = baseDriver + 1.0
        burstRangeStart = baseDriver
        burstRangeEnd = targetEnd
        activeBurst = nextBurst
        burstStartedAt = now

        withAnimation(.linear(duration: ArcParticleSystem.duration)) {
            trailDriver = targetEnd
        }
    }

    private func haltParticleTrail() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            activeBurst = nil
            burstStartedAt = nil
            let settled = ceil(trailDriver) + 0.01
            burstRangeStart = settled
            burstRangeEnd = settled
            trailDriver = settled
        }
    }

    private var readingColor: Color {
        switch severity {
        case .normal:
            return .primary
        case .low:
            return PanelPalette.warning
        case .critical:
            return PanelPalette.danger
        case .unknown:
            return .secondary
        }
    }

    private var centerCaption: String {
        switch phase {
        case .loading:
            return "刷新中"
        case .cached:
            return "缓存读数"
        case .failed:
            return "上次读数"
        case .snapshot:
            return "快照记录"
        case .current:
            return severity == .normal ? "剩余充足" : "剩余\(severity.title)"
        case .empty, .unconfigured:
            return "无读数"
        }
    }

    private var captionColor: Color {
        switch phase {
        case .cached:
            return PanelPalette.warning
        case .failed:
            return PanelPalette.danger
        case .snapshot:
            return PanelPalette.snapshotTint
        case .current:
            return severity == .normal ? .secondary : severity.tint
        default:
            return .secondary
        }
    }
}

// MARK: - Zone A: Asymmetric Orbital Focus Composition

private struct QuotaFocusHero: View {
    let reading: QuotaFocusReading
    let storedFocus: QuotaFocusSelection?
    let now: Date
    let isRefreshing: Bool
    let isVisible: Bool
    let configuredCount: Int
    let failureCount: Int
    @Binding var windowOverrideByAccount: [String: String]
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
            if let account = reading.account, let baseMeter = reading.meter {
                let activeMeter = resolvedMeter(account: account, fallback: baseMeter)
                QuotaReadingHero(
                    reading: reading,
                    account: account,
                    meter: activeMeter,
                    storedFocus: storedFocus,
                    now: now,
                    isRefreshing: isRefreshing,
                    isVisible: isVisible,
                    onSelectWindow: { meter in
                        windowOverrideByAccount[account.id] = meter.windowKey
                        if reading.isPinned, let selection = QuotaFocusSelection(meter: meter) {
                            onSetFocus(selection)
                        }
                    },
                    onTogglePin: {
                        if storedFocus?.matches(activeMeter) == true {
                            onClearFocus()
                        } else if let selection = QuotaFocusSelection(meter: activeMeter) {
                            onSetFocus(selection)
                        }
                    },
                    onRetry: { onRetryAccount(account.id) },
                    onOpenDetail: { onOpenDetail(account.id) }
                )
            } else {
                QuotaEmptyHero(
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
                isRefreshing: isRefreshing,
                configuredCount: configuredCount,
                failureCount: failureCount,
                onRefreshAll: onRefreshAll,
                onOpenSettings: onOpenSettings
            )
        }
    }

    private func resolvedMeter(account: QuotaAccountSummary, fallback: QuotaMeter) -> QuotaMeter {
        if let key = windowOverrideByAccount[account.id],
           let found = account.meter(windowKey: key) {
            return found
        }
        return fallback
    }
}

private struct QuotaReadingHero: View {
    let reading: QuotaFocusReading
    let account: QuotaAccountSummary
    let meter: QuotaMeter
    let storedFocus: QuotaFocusSelection?
    let now: Date
    let isRefreshing: Bool
    let isVisible: Bool
    let onSelectWindow: (QuotaMeter) -> Void
    let onTogglePin: () -> Void
    let onRetry: () -> Void
    let onOpenDetail: () -> Void

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride
    @Namespace private var windowBarNamespace

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    private var isDisplayedPinned: Bool {
        storedFocus?.matches(meter) == true
    }

    private var gaugeTint: Color {
        if account.phase == .failed { return PanelPalette.danger }
        if account.phase == .cached { return PanelPalette.warning }
        if meter.severity != .normal { return meter.severity.tint }
        return PanelPalette.tint(for: account.provider)
    }

    private var surfaceAuraTint: Color {
        if meter.severity == .critical || account.phase == .failed {
            return PanelPalette.danger
        }
        if meter.severity == .low || account.phase == .cached {
            return PanelPalette.warning
        }
        return PanelPalette.tint(for: account.provider)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            QuotaOrbitalFieldBackdrop(
                tint: surfaceAuraTint,
                focalPoint: UnitPoint(x: 0.21, y: 0.45),
                showsGrain: true
            )
            .animation(reduceMotion ? nil : PanelMotion.subtle, value: surfaceAuraTint)

            HStack(alignment: .center, spacing: 16) {
                HelmRadialGauge(
                    percent: meter.hasPercent ? meter.percent : nil,
                    tint: gaugeTint,
                    severity: meter.severity,
                    phase: account.phase,
                    isRefreshing: isRefreshing,
                    isVisible: isVisible,
                    token: "\(account.id)|\(meter.windowKey)|\(meter.history.sampleToken)",
                    size: 122,
                    strokeWidth: 7.5,
                    numberSize: 33,
                    startDegrees: 142,
                    sweepDegrees: 246,
                    enablesParticleTrail: true,
                    trailAccountID: account.id,
                    trailWindowKey: meter.windowKey
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(account.name) \(meter.displayTitle) 剩余 \(meter.valueText)")

                VStack(alignment: .leading, spacing: 9) {
                    identityHeader
                    windowRibbon
                    editorialTelemetry
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
            .padding(.horizontal, 14)
            .padding(.top, 9)
            .padding(.bottom, 14)
        }
    }

    private var identityHeader: some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(account.name)
                    .font(.system(size: 14.5, weight: .semibold))
                    .tracking(-0.25)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 4.5) {
                    if let plan = account.planDisplayName {
                        Text(plan)
                            .foregroundStyle(PanelPalette.tint(for: account.provider))
                            .fontWeight(.semibold)
                    } else {
                        Text(account.provider.title)
                            .foregroundStyle(.secondary)
                    }

                    if account.windows.count <= 1 {
                        Text("·").foregroundStyle(.tertiary)
                        Text(meter.displayTitle)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 9.5, weight: .medium))
                .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                pinToggle
                if account.phase == .failed {
                    PanelIconButton(
                        symbol: "arrow.clockwise",
                        help: "重试 \(account.name) 额度",
                        size: 22,
                        action: onRetry
                    )
                }
                detailLink
            }
        }
    }

    private var pinToggle: some View {
        Button(action: onTogglePin) {
            HStack(spacing: 3) {
                Image(systemName: isDisplayedPinned ? "pin.fill" : "pin")
                    .font(.system(size: 7.5, weight: .semibold))
                Text(isDisplayedPinned ? "已固定" : (reading.isLow ? "低余量" : "最低"))
                    .font(.system(size: 8.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isDisplayedPinned ? PanelPalette.accent : badgeTint)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill((isDisplayedPinned ? PanelPalette.accent : badgeTint).opacity(isDisplayedPinned ? 0.13 : 0.085))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!meter.canFocus)
        .help(isDisplayedPinned ? "取消固定此窗口" : "将此窗口固定为菜单栏主读数")
        .accessibilityLabel(isDisplayedPinned ? "取消固定菜单栏焦点" : "固定此窗口到菜单栏")
    }

    private var detailLink: some View {
        Button(action: onOpenDetail) {
            HStack(spacing: 2.5) {
                Text("详情")
                    .font(.system(size: 9.5, weight: .semibold))
                Image(systemName: "chevron.right")
                    .font(.system(size: 7.5, weight: .bold))
            }
            .foregroundStyle(PanelPalette.accent)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                Capsule(style: .continuous)
                    .fill(PanelPalette.selectedFill)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("查看 \(account.name) 的全部窗口与历史")
        .accessibilityLabel("查看 \(account.name) 详情")
    }

    private var badgeTint: Color {
        if account.phase == .cached { return PanelPalette.warning }
        return reading.isLow ? PanelPalette.warning : PanelPalette.tint(for: account.provider)
    }

    @ViewBuilder
    private var windowRibbon: some View {
        if account.windows.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(account.windows) { candidate in
                        let isSelected = candidate.id == meter.id
                        Button {
                            if reduceMotion {
                                onSelectWindow(candidate)
                            } else {
                                withAnimation(PanelMotion.snap) {
                                    onSelectWindow(candidate)
                                }
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 4) {
                                    if candidate.severity != .normal {
                                        Circle()
                                            .fill(candidate.severity.tint)
                                            .frame(width: 4.5, height: 4.5)
                                    }
                                    Text(candidate.shortLabel)
                                        .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                                    Text(candidate.valueText)
                                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                        .monospacedDigit()
                                        .foregroundStyle(
                                            isSelected
                                                ? (candidate.hasPercent ? candidate.severity.tint : Color.primary)
                                                : Color.secondary
                                        )
                                }

                                ZStack(alignment: .leading) {
                                    Color.clear.frame(height: 2)
                                    if isSelected {
                                        Capsule(style: .continuous)
                                            .fill(gaugeTint)
                                            .frame(height: 2)
                                            .matchedGeometryEffect(id: "hero-window-bar", in: windowBarNamespace)
                                    }
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(candidate.displayTitle)，剩余 \(candidate.valueText)")
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    }
                }
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(PanelPalette.hairlineSoft)
                    .frame(height: 0.5)
            }
        }
    }

    private var editorialTelemetry: some View {
        HStack(alignment: .top, spacing: 12) {
            // Reset cadence column — frameless open typography
            VStack(alignment: .leading, spacing: 2) {
                Text(resetCompact)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(resetTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
                Text(resetStampText)
                    .font(.system(size: 9))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            Rectangle()
                .fill(PanelPalette.hairlineSoft)
                .frame(width: 0.5, height: 26)
                .padding(.top, 2)
                .accessibilityHidden(true)

            // Freshness + forecast + inline sparkline column — frameless open typography
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(account.phase.tint)
                            .frame(width: 4.5, height: 4.5)
                            .accessibilityHidden(true)
                        Text(refreshCompact)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(account.phase.tint)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    Spacer(minLength: 2)
                    if meter.history.samples.count >= 2 {
                        QuotaSparkline(samples: meter.history.samples, tint: gaugeTint)
                            .frame(width: 30, height: 11)
                    }
                }
                Text(statusSubline)
                    .font(.system(size: 9))
                    .monospacedDigit()
                    .foregroundStyle(meter.history.projectedExhaustion != nil ? PanelPalette.projection : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(metaAccessibility)
    }

    private var resetCompact: String {
        if let resetsAt = meter.resetsAt {
            return meter.isResetActive ? Display.reset(resetsAt, now: now) : "已过重置时间"
        }
        if let text = meter.resetText, !text.isEmpty {
            return text
        }
        return "未提供时间"
    }

    private var resetTint: Color {
        if let resetsAt = meter.resetsAt {
            return resetsAt <= now ? PanelPalette.warning : .primary
        }
        return meter.resetText?.isEmpty == false ? .primary : .secondary
    }

    private var resetStampText: String {
        if let resetsAt = meter.resetsAt {
            return "重置 · \(Display.stamp(resetsAt, now: now))"
        }
        return "周期由来源提供"
    }

    private var refreshCompact: String {
        if account.phase == .loading { return "查询中…" }
        if let fetchedAt = account.fetchedAt {
            let age = Display.freshness(fetchedAt, now: now)
            return "\(account.phase.title) · \(age)"
        }
        return account.compactNote ?? account.phase.title
    }

    private var statusSubline: String {
        if let projection = meter.history.projectedExhaustion {
            return projectionText(projection)
        }
        if let fetchedAt = account.fetchedAt {
            return "\(Display.stamp(fetchedAt, now: now)) 读取"
        }
        return "等待读取"
    }

    private var metaAccessibility: String {
        var parts: [String] = []
        if let resetsAt = meter.resetsAt {
            parts.append("重置 \(Display.dateTime(resetsAt))，\(resetCompact)")
        } else if let text = meter.resetText, !text.isEmpty {
            parts.append("重置 \(text)")
        }
        if let fetchedAt = account.fetchedAt {
            parts.append("刷新 \(Display.dateTime(fetchedAt))，\(Display.freshness(fetchedAt, now: now))")
        }
        if let projection = meter.history.projectedExhaustion {
            parts.append(projectionText(projection))
        }
        return parts.joined(separator: "；")
    }

    private func projectionText(_ projection: Date) -> String {
        if meter.history.projectionFallsAfterReset {
            return "重置前预计不耗尽"
        }
        if meter.history.projectionFallsBefore(now) {
            return "预计已耗尽"
        }
        return "预计 \(Display.stamp(projection, now: now)) 耗尽"
    }
}

private struct QuotaUnavailableHero: View {
    let reading: QuotaFocusReading
    let onSetFocus: (QuotaFocusSelection) -> Void
    let onClearFocus: () -> Void
    let onOpenDetail: (String) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            QuotaOrbitalFieldBackdrop(tint: PanelPalette.warning, focalPoint: UnitPoint(x: 0.16, y: 0.38))

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        HelmArcShape(startDegrees: 140, sweepDegrees: 248, progress: 1)
                            .stroke(PanelPalette.warning.opacity(0.24), style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [4, 4]))
                            .frame(width: 68, height: 68)
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(PanelPalette.warning)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("关注窗口不可用")
                            .font(.system(size: 14, weight: .semibold))
                        Text(attemptedLine)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(reading.reason ?? "原来的关注窗口已不可用。")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 6) {
                    if let replacement = reading.replacement {
                        HeroActionPill(
                            title: "改选最低余量",
                            symbol: "arrow.down.right",
                            tint: PanelPalette.accent,
                            emphasised: true,
                            action: { onSetFocus(replacement) }
                        )
                    }

                    HeroActionPill(
                        title: "取消固定",
                        symbol: "pin.slash",
                        tint: .secondary,
                        action: onClearFocus
                    )

                    Spacer(minLength: 4)

                    if let account = reading.account {
                        HeroActionPill(
                            title: "查看账号",
                            tint: PanelPalette.accent,
                            trailingChevron: true,
                            action: { onOpenDetail(account.id) }
                        )
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
    }

    private var attemptedLine: String {
        let name = reading.attemptedAccountName ?? "已移除的账号"
        guard let window = reading.attemptedWindowKey, !window.isEmpty else {
            return name
        }
        let label: String
        if window.hasPrefix("label:") {
            label = String(window.dropFirst("label:".count))
        } else if window.hasPrefix("id:") {
            label = String(window.dropFirst("id:".count))
        } else {
            label = window
        }
        guard !label.isEmpty else { return name }
        return "\(name) · \(label)"
    }
}

private struct QuotaEmptyHero: View {
    let isRefreshing: Bool
    let configuredCount: Int
    let failureCount: Int
    let onRefreshAll: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            QuotaOrbitalFieldBackdrop(tint: PanelPalette.accent, focalPoint: UnitPoint(x: 0.16, y: 0.38))

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        HelmArcShape(startDegrees: 140, sweepDegrees: 248, progress: 1)
                            .stroke(PanelPalette.track, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                            .frame(width: 68, height: 68)
                        Text("—")
                            .font(.system(size: 20, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("暂无额度读数")
                            .font(.system(size: 14, weight: .semibold))
                        Text(detail)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 6) {
                    if isRefreshing {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.62)
                                .frame(width: 14, height: 14)
                            Text("正在刷新…")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        HeroActionPill(
                            title: "刷新全部",
                            symbol: "arrow.clockwise",
                            tint: PanelPalette.accent,
                            emphasised: true,
                            action: onRefreshAll
                        )
                    }

                    HeroActionPill(
                        title: "设置",
                        symbol: "gearshape",
                        tint: .secondary,
                        action: onOpenSettings
                    )

                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 16)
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

private struct HeroActionPill: View {
    let title: String
    var symbol: String?
    var tint: Color = PanelPalette.accent
    var emphasised: Bool = false
    var trailingChevron: Bool = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 8.5, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                if trailingChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 7.5, weight: .bold))
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(
                Capsule(style: .continuous)
                    .fill(tint.opacity(hovering ? 0.18 : (emphasised ? 0.12 : 0.065)))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(PanelMotion.hover, value: hovering)
        .accessibilityLabel(title)
    }
}

// MARK: - Zone B: Frameless Filter Tabs & Attention Toggle

private struct QuotaFilterRibbon: View {
    let snapshot: QuotaPanelSnapshot
    let activeFilter: QuotaProviderFilter
    let namespace: Namespace.ID
    let onSelect: (QuotaProviderFilter) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(snapshot.availableFilters.filter { $0 != .attention }) { filter in
                        filterButton(filter)
                    }
                }
            }

            Spacer(minLength: 4)

            if snapshot.attentionCount > 0 {
                attentionPill
            } else if snapshot.cachedCount > 0 {
                PanelTag(
                    text: "\(snapshot.cachedCount) 缓存",
                    tint: PanelPalette.warning,
                    dot: true
                )
            }
        }
    }

    private func filterButton(_ filter: QuotaProviderFilter) -> some View {
        let isSelected = filter == activeFilter
        let count = snapshot.count(for: filter)
        let dotColor: Color? = {
            if case let .provider(kind) = filter { return PanelPalette.tint(for: kind) }
            return nil
        }()

        return Button {
            onSelect(filter)
        } label: {
            HStack(spacing: 4) {
                if let dotColor {
                    Circle()
                        .fill(dotColor.opacity(isSelected ? 1 : 0.72))
                        .frame(width: 5, height: 5)
                }
                Text(filter.title)
                    .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 9, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? PanelPalette.accent : Color.secondary.opacity(0.8))
            }
            .foregroundStyle(isSelected ? PanelPalette.accent : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(PanelPalette.selectedFill)
                        .matchedGeometryEffect(id: "quota-filter-pill", in: namespace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(filter.title)，\(count) 个账号")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var attentionPill: some View {
        let isSelected = activeFilter == .attention
        return Button {
            onSelect(isSelected ? .all : .attention)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 8, weight: .semibold))
                Text("\(snapshot.attentionCount) 需处理")
                    .font(.system(size: 9.5, weight: .semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(PanelPalette.danger)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                Capsule(style: .continuous)
                    .fill(PanelPalette.danger.opacity(isSelected ? 0.22 : 0.10))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(isSelected ? "显示全部账号" : "只看刷新失败或需要授权的账号")
        .accessibilityLabel("\(snapshot.attentionCount) 个账号需处理")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

// MARK: - Zone C: Frameless Grouped Account Ledger

private struct QuotaAccountGroupSection: View {
    let group: QuotaServiceGroup
    let now: Date
    let focusedAccountID: String?
    let preferredWindowKeyForAccount: (String) -> String?
    let onFocus: (QuotaFocusSelection) -> Void
    let onRetry: (String) -> Void
    let onOpenDetail: (String) -> Void

    private var ordered: [QuotaAccountSummary] {
        QuotaPanelSnapshot.orderedAccounts(in: group)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            groupHeader

            VStack(spacing: 0) {
                ForEach(Array(ordered.enumerated()), id: \.element.id) { index, account in
                    if index > 0 && needsDivider(between: ordered[index - 1], and: account) {
                        PanelDivider(leadingInset: 10, trailingInset: 10, opacity: 0.72)
                            .padding(.vertical, 1)
                    }

                    QuotaAccountLedgerRow(
                        account: account,
                        now: now,
                        isFocused: focusedAccountID == account.id,
                        preferredWindowKey: preferredWindowKeyForAccount(account.id),
                        onFocus: onFocus,
                        onRetry: { onRetry(account.id) },
                        onOpenDetail: onOpenDetail
                    )
                }
            }
        }
    }

    private func needsDivider(between previous: QuotaAccountSummary, and current: QuotaAccountSummary) -> Bool {
        let prevHasWash = (focusedAccountID == previous.id) || previous.phase == .failed
        let currHasWash = (focusedAccountID == current.id) || current.phase == .failed
        return !prevHasWash && !currHasWash
    }

    private var groupHeader: some View {
        HStack(spacing: 5.5) {
            Image(systemName: group.provider.symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(PanelPalette.tint(for: group.provider))
                .accessibilityHidden(true)

            Text(group.provider.title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)

            Text("\(group.accounts.count)")
                .font(.system(size: 9, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.tertiary)

            PanelDivider(leadingInset: 4, opacity: 0.65)
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(group.provider.title)，\(group.accounts.count) 个账号")
        .accessibilityAddTraits(.isHeader)
    }
}

private struct QuotaAccountLedgerRow: View {
    let account: QuotaAccountSummary
    let now: Date
    let isFocused: Bool
    let preferredWindowKey: String?
    let onFocus: (QuotaFocusSelection) -> Void
    let onRetry: () -> Void
    let onOpenDetail: (String) -> Void

    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.panelReduceTransparency) private var transparencyOverride
    @State private var hovering = false

    private var reduceTransparency: Bool {
        transparencyOverride ?? systemReduceTransparency
    }

    private var reading: QuotaMeter? {
        account.displayedMeter(preferredWindowKey: preferredWindowKey)
    }

    private var focusSelection: QuotaFocusSelection? {
        reading.flatMap(QuotaFocusSelection.init(meter:))
    }

    private var isStaleReading: Bool {
        guard reading != nil else { return false }
        return account.phase == .failed || account.phase == .cached
    }

    private var needsAttention: Bool {
        account.requiresAttention || account.isOfflineSnapshot
    }

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: 11, style: .continuous)

        HStack(spacing: 10) {
            leftColumn
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if let reading {
                HStack(spacing: 10) {
                    percentageColumn(reading)
                        .frame(width: 56, alignment: .trailing)

                    trackColumn(reading)
                        .frame(width: 72, alignment: .center)
                }
            } else if let stepTitle = account.shortRecoveryTitle {
                recoveryButton(title: stepTitle)
                    .frame(width: 138, alignment: .trailing)
            } else {
                Spacer()
                    .frame(width: 138)
            }

            detailChevronButton
                .frame(width: 14, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minHeight: 38)
        .background(rowShape.fill(rowWashFill))
        .overlay {
            if reduceTransparency && (isFocused || account.phase == .failed) {
                rowShape.strokeBorder(
                    account.phase == .failed
                        ? PanelPalette.danger.opacity(0.32)
                        : PanelPalette.accent.opacity(0.36),
                    lineWidth: 0.75
                )
            }
        }
        .contentShape(rowShape)
        .onHover { hovering = $0 }
        .animation(PanelMotion.hover, value: hovering)
        .onTapGesture { primaryAction() }
        .help(rowHelp)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint(primaryHint)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { primaryAction() }
    }

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            HStack(spacing: 4.5) {
                Text(account.name)
                    .font(.system(size: 11.5, weight: isFocused ? .bold : .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if isFocused {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(PanelPalette.accent)
                }

                if account.isOfflineSnapshot {
                    stateTag("快照", tint: PanelPalette.snapshotTint)
                }
            }

            secondLine
        }
    }

    @ViewBuilder
    private var secondLine: some View {
        if account.phase == .failed, let hint = account.rowHint(now: now) {
            Text(hint.text)
                .font(.system(size: 9))
                .foregroundStyle(PanelPalette.danger)
                .lineLimit(1)
                .truncationMode(.tail)
        } else if let reading {
            HStack(spacing: 3.5) {
                if let plan = account.planDisplayName {
                    Text(plan)
                        .foregroundStyle(PanelPalette.tint(for: account.provider))
                        .lineLimit(1)
                    dot
                }
                Text(reading.shortLabel)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if account.hiddenWindowCount > 0 {
                    dot
                    Text("+\(account.hiddenWindowCount)")
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
                if account.phase == .cached {
                    dot
                    Text(cachedAgeText)
                        .foregroundStyle(PanelPalette.warning)
                        .lineLimit(1)
                } else if account.phase == .loading {
                    dot
                    Text("查询中")
                        .foregroundStyle(PanelPalette.accent)
                        .lineLimit(1)
                } else if account.isOfflineSnapshot {
                    dot
                    Text("离线记录")
                        .foregroundStyle(PanelPalette.snapshotTint)
                        .lineLimit(1)
                }
            }
            .font(.system(size: 8.8, weight: .medium))
            .lineLimit(1)
        } else if let hint = account.rowHint(now: now) {
            Text(hint.text)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func percentageColumn(_ reading: QuotaMeter) -> some View {
        HStack(spacing: 2.5) {
            if !isStaleReading && !account.isOfflineSnapshot && (reading.severity == .low || reading.severity == .critical) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(reading.severity.tint)
            }
            Text(reading.valueText)
                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(valueTint(reading))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }

    @ViewBuilder
    private func trackColumn(_ reading: QuotaMeter) -> some View {
        if reading.hasPercent, account.openCodeRecovery == nil && account.phase != .failed {
            PanelTrack(
                percent: reading.percent,
                tint: trackTint(for: reading),
                height: 4.5,
                showsThreshold: !account.isOfflineSnapshot,
                hatched: !isStaleReading && !account.isOfflineSnapshot && (reading.severity == .low || reading.severity == .critical),
                dashed: account.isOfflineSnapshot
            )
            .opacity(isStaleReading ? 0.56 : (account.isOfflineSnapshot ? 0.72 : 1))
        } else {
            PanelTrack(
                percent: nil,
                tint: PanelPalette.track,
                height: 4.5,
                showsThreshold: false
            )
        }
    }

    private func trackTint(for reading: QuotaMeter) -> Color {
        if account.isOfflineSnapshot { return PanelPalette.snapshotTint }
        if isStaleReading { return PanelPalette.warning.opacity(0.65) }
        return reading.severity.trackTint
    }

    private func recoveryButton(title: String) -> some View {
        Button(action: onRetry) {
            HStack(spacing: 3.5) {
                Image(systemName: recoveryIcon)
                    .font(.system(size: 8, weight: .semibold))
                Text(title)
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(recoveryTint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                Capsule(style: .continuous)
                    .fill(recoveryTint.opacity(0.14))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var detailChevronButton: some View {
        Button {
            onOpenDetail(account.id)
        } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(hovering ? Color.primary : Color.secondary.opacity(0.75))
                .frame(width: 14, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("查看 \(account.name) 详情")
    }

    private func stateTag(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1)
            .background(
                Capsule(style: .continuous)
                    .fill(tint.opacity(0.12))
            )
            .lineLimit(1)
    }

    private var dot: some View {
        Text("·").foregroundStyle(.tertiary)
    }

    private var cachedAgeText: String {
        guard let fetchedAt = account.fetchedAt else { return "缓存" }
        let age = Display.freshness(fetchedAt, now: now)
        return age == "刚刚" ? "缓存" : "缓存·\(age)"
    }

    private var recoveryIcon: String {
        if let recovery = account.openCodeRecovery {
            switch recovery {
            case .unlock: return "lock.open"
            case .settings: return "gearshape"
            }
        }
        return account.phase == .unconfigured ? "slider.horizontal.3" : "arrow.clockwise"
    }

    private var recoveryTint: Color {
        if case .settings = account.openCodeRecovery { return PanelPalette.accent }
        if account.phase == .unconfigured { return PanelPalette.accent }
        return PanelPalette.danger
    }

    private var rowWashFill: Color {
        if account.phase == .failed {
            return PanelPalette.failedWash.opacity(hovering ? 1.25 : 1)
        }
        if isFocused {
            return PanelPalette.selectedFill
        }
        if hovering {
            return PanelPalette.surfaceHover
        }
        return Color.clear
    }

    private func valueTint(_ meter: QuotaMeter) -> Color {
        if account.isOfflineSnapshot { return PanelPalette.snapshotTint }
        if isStaleReading { return .secondary }
        guard meter.hasPercent else { return .primary }
        return meter.severity == .normal ? .primary : meter.severity.tint
    }

    private var rowHelp: String {
        if let hint = account.rowHint(now: now), reading == nil {
            return hint.detail ?? hint.text
        }
        return account.sourceDetail ?? account.sourceIdentityLine
    }

    private var accessibilityText: String {
        var parts = [account.provider.title, account.name]
        if let plan = account.planDisplayName { parts.append("订阅 \(plan)") }
        if let reading { parts.append("\(reading.displayTitle) 剩余 \(reading.valueText)") }
        if account.phase != .current { parts.append(account.phase.title) }
        if isFocused { parts.append("菜单栏主读数") }
        return parts.joined(separator: "，")
    }

    private var primaryHint: String {
        if needsAttention || isFocused { return "打开详情" }
        return focusSelection != nil ? "切换为主读数" : "打开详情"
    }

    private func primaryAction() {
        if needsAttention || isFocused {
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

// MARK: - Detail Inspector

struct QuotaAccountDetailView: View {
    let account: QuotaAccountSummary
    let now: Date
    let storedFocus: QuotaFocusSelection?
    let initialWindowKey: String?
    var isVisible: Bool = true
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
        isVisible: Bool = true,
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
        self.isVisible = isVisible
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
                isVisible: isVisible,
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
    var isVisible: Bool = true
    let onBack: () -> Void
    let onRefresh: () -> Void
    let onRetry: () -> Void
    let onOpenSettings: () -> Void
    let onSetFocus: (QuotaFocusSelection) -> Void
    let onClearFocus: () -> Void

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.brandReduceMotion) private var motionOverride
    @Namespace private var detailWindowNamespace

    private var reduceMotion: Bool {
        motionOverride ?? systemReduceMotion
    }

    private var selectedMeter: QuotaMeter? {
        guard let selectedWindowKey else { return account.headlineMeter }
        return account.meter(windowKey: selectedWindowKey) ?? account.headlineMeter
    }

    private var heroTint: Color {
        if account.phase == .failed { return PanelPalette.danger }
        if account.phase == .cached { return PanelPalette.warning }
        if let meter = selectedMeter, meter.severity != .normal { return meter.severity.tint }
        return PanelPalette.tint(for: account.provider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                QuotaOrbitalFieldBackdrop(tint: heroTint, focalPoint: UnitPoint(x: 0.22, y: 0.56))

                VStack(alignment: .leading, spacing: 10) {
                    navigationRow
                    identityRow

                    if let failure = account.failureMessage {
                        failureNotice(failure)
                    } else if !account.windows.isEmpty {
                        if account.windows.count > 1 {
                            QuotaChipFlowLayout(spacing: 6, lineSpacing: 6) {
                                ForEach(account.windows) { meter in
                                    WindowRingCard(
                                        meter: meter,
                                        isSelected: selectedMeter?.id == meter.id,
                                        isPinned: storedFocus?.matches(meter) == true,
                                        namespace: detailWindowNamespace,
                                        action: {
                                            if reduceMotion {
                                                selectedWindowKey = meter.windowKey
                                            } else {
                                                withAnimation(PanelMotion.snap) {
                                                    selectedWindowKey = meter.windowKey
                                                }
                                            }
                                        }
                                    )
                                }
                            }
                        }

                        if let meter = selectedMeter {
                            analysisHeader(meter)
                        }
                    } else {
                        Text(emptyWindowText)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 9)
                .padding(.bottom, 16)
            }

            VStack(alignment: .leading, spacing: 12) {
                if let meter = selectedMeter, account.failureMessage == nil {
                    QuotaHistorySection(
                        series: meter.history,
                        severity: meter.severity,
                        phase: account.phase,
                        now: now,
                        isVisible: isVisible
                    )
                }

                if account.provider == .codex {
                    PanelDivider()
                    subscriptionSection
                }

                if account.provider == .codex, account.phase != .unconfigured {
                    PanelDivider()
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

                PanelDivider()
                provenanceSection
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
    }

    // MARK: Navigation and identity

    private var navigationRow: some View {
        HStack(spacing: 6) {
            Button(action: onBack) {
                HStack(spacing: 3.5) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 9.5, weight: .bold))
                    Text("额度")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(PanelPalette.surfaceQuiet)
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("返回额度列表")
            .accessibilityLabel("返回额度列表")

            Spacer(minLength: 4)

            if let meter = selectedMeter {
                let isPinned = storedFocus?.matches(meter) == true
                PanelFocusButton(
                    isPinned: isPinned,
                    isEnabled: meter.canFocus,
                    help: focusHelp(isPinned: isPinned)
                ) {
                    toggleFocus(meter, isPinned: isPinned)
                }
            }

            if !account.isSnapshot, account.canRefresh {
                PanelIconButton(
                    symbol: "arrow.clockwise",
                    help: retryHelp,
                    isEnabled: account.retryAt == nil,
                    size: 26,
                    action: onRefresh
                )
                .accessibilityLabel("刷新\(account.name)额度")
            }
        }
    }

    private var identityRow: some View {
        HStack(alignment: .center, spacing: 10) {
            PanelGlyph(provider: account.provider, size: 32)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(account.name)
                    .font(.system(size: 15.5, weight: .semibold))
                    .tracking(-0.2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(account.sourceIdentityLine)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if account.failureMessage == nil {
                PanelTag(
                    text: account.phase.title,
                    tint: account.phase.tint,
                    emphasised: account.phase == .current
                )
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func analysisHeader(_ meter: QuotaMeter) -> some View {
        let gaugeTint = meter.severity == .normal
            ? PanelPalette.tint(for: account.provider)
            : meter.severity.tint

        return HStack(alignment: .center, spacing: 14) {
            HelmRadialGauge(
                percent: meter.hasPercent ? meter.percent : nil,
                tint: gaugeTint,
                severity: meter.severity,
                phase: account.phase,
                isRefreshing: account.phase == .loading,
                isVisible: isVisible,
                token: "\(account.id)|\(meter.windowKey)|\(meter.history.sampleToken)",
                size: 80,
                strokeWidth: 6.5,
                numberSize: 22,
                startDegrees: 142,
                sweepDegrees: 246
            )

            VStack(alignment: .leading, spacing: 4.5) {
                HStack(spacing: 6) {
                    Text(meter.displayTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    PanelTag(text: meter.severity.title, tint: meter.severity.tint, dot: false)
                }

                windowMeta(meter)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    private func windowMeta(_ meter: QuotaMeter) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4.5) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 8.5, weight: .medium))
                Text("重置 \(resetText(meter))")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(meter.isResetActive ? Color.secondary : PanelPalette.warning)

            HStack(spacing: 4.5) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 8.5, weight: .medium))
                Text("刷新 \(refreshText)")
                    .lineLimit(1)
                if let retryAt = account.retryAt {
                    Text("· 冷却至 \(Display.stamp(retryAt, now: now))")
                }
            }
            .foregroundStyle(.secondary)
        }
        .font(.system(size: 9.5))
        .accessibilityElement(children: .combine)
    }

    // MARK: Codex Subscription

    private var subscriptionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                QuotaSectionLabel(title: "Codex 订阅")
                Spacer(minLength: 8)
                Link(destination: CodexSubscriptionDate.officialBillingURL) {
                    Label("官方账单", systemImage: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            planLine
            HStack(spacing: 6) {
                Text("到期日")
                    .foregroundStyle(.secondary)
                if let date = account.subscriptionEndsAt {
                    Text(CodexSubscriptionDate.text(for: date))
                        .monospacedDigit()
                        .foregroundStyle(CodexSubscriptionDate.isPastDue(date, now: now) ? PanelPalette.warning : .primary)
                    Text("手动记录")
                        .foregroundStyle(.secondary)
                } else {
                    Text("未记录")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button(account.subscriptionEndsAt == nil ? "记录日期" : "编辑") {
                    onOpenSettings()
                }
                .buttonStyle(.link)
                .help("在设置里编辑此 Codex 账号的订阅到期日")
            }
            .font(.system(size: 11))
        }
    }

    private var planLine: some View {
        HStack(spacing: 5) {
            Text("档位")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            if let plan = account.planDisplayName {
                Text(planText(plan))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text(account.phase == .loading ? "查询中" : "未提供")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(account.planAccessibilityText)
    }

    private func planText(_ plan: String) -> String {
        guard let note = account.planProvenanceNote else { return plan }
        return "\(plan)（\(note)）"
    }

    // MARK: Failure & Provenance

    private func failureNotice(_ message: String) -> some View {
        PanelNotice(
            kind: .error,
            title: "刷新失败",
            detail: retryDetail(message),
            actionTitle: retryTitle,
            actionEnabled: account.openCodeRecovery != nil || (account.retryAt == nil && account.canRefresh),
            action: onRetry
        )
    }

    private var retryTitle: String {
        if case .unlock = account.openCodeRecovery { return "解锁钥匙串" }
        if case .settings = account.openCodeRecovery { return "检查账号绑定" }
        if account.retryAt != nil { return "冷却中" }
        if !account.canRefresh { return "刷新中" }
        return "重试"
    }

    private func retryDetail(_ message: String) -> String {
        if let retryAt = account.retryAt {
            return message + "\n服务端要求 \(Display.dateTime(retryAt)) 后再试。"
        }
        if case .unlock = account.openCodeRecovery {
            return "当前程序尚未获得钥匙串读取授权。解锁成功后会立即查询这个账号。"
        }
        if let step = account.failureStep(now: now) {
            return "\(step)\n原因：\(message)"
        }
        return message
    }

    private var retryHelp: String {
        if let retryAt = account.retryAt {
            return "服务端要求 \(Display.dateTime(retryAt)) 后重试"
        }
        return "刷新此账号额度"
    }

    private var provenanceSection: some View {
        VStack(alignment: .leading, spacing: 3.5) {
            QuotaSectionLabel(title: "数据来源")

            if account.isSnapshot {
                Text("本地快照 · 采集于 \(fetchedText)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text("快照是固定记录，不会刷新，也不代表当前实时余量。")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if account.fetchedAt != nil {
                HStack(spacing: 5) {
                    Text("获取于 \(fetchedText)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    if account.phase == .cached {
                        PanelTag(text: "缓存已过期", tint: PanelPalette.warning)
                    }
                }
            } else {
                Text("尚未获取额度")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            if let sourceDetail = account.sourceDetail, !sourceDetail.isEmpty {
                Text(sourceDetail)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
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
        if !(selectedMeter?.canFocus ?? false) {
            return "本地快照或未配置账号不能作为关注窗口"
        }
        return isPinned
            ? "取消固定；菜单栏不再显示此窗口"
            : "固定此窗口；菜单栏同步显示"
    }

    private func toggleFocus(_ meter: QuotaMeter, isPinned: Bool) {
        if isPinned {
            onClearFocus()
            return
        }
        guard let selection = QuotaFocusSelection(meter: meter) else { return }
        onSetFocus(selection)
    }

    private var fetchedText: String {
        guard let fetchedAt = account.fetchedAt else { return "时间未知" }
        return "\(Display.dateTime(fetchedAt)) · \(Display.freshness(fetchedAt, now: now))"
    }
}

// MARK: - Frameless Window Ring Tab

private struct WindowRingCard: View {
    let meter: QuotaMeter
    let isSelected: Bool
    let isPinned: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    @State private var hovering = false

    private var fraction: Double {
        guard let percent = meter.percent, percent.isFinite else { return 0 }
        return min(1, max(0, percent / 100))
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ZStack {
                    HelmArcShape(progress: 1)
                        .stroke(PanelPalette.track, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                    if meter.hasPercent {
                        HelmArcShape(progress: fraction)
                            .stroke(meter.severity.tint, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                    }
                }
                .frame(width: 18, height: 18)

                VStack(alignment: .leading, spacing: 0.5) {
                    HStack(spacing: 3) {
                        Text(meter.shortLabel)
                            .font(.system(size: 9.5, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                            .lineLimit(1)
                        if isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 6.5, weight: .bold))
                                .foregroundStyle(PanelPalette.accent)
                        }
                    }
                    Text(meter.valueText)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(meter.hasPercent ? meter.severity.tint : Color.secondary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(PanelPalette.selectedFill)
                        .matchedGeometryEffect(id: "detail-window-ring", in: namespace)
                } else if hovering {
                    Capsule(style: .continuous)
                        .fill(PanelPalette.surfaceHover)
                }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(PanelMotion.hover, value: hovering)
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
        if isPinned { parts.append("已固定") }
        return parts.joined(separator: " · ")
    }

    private var accessibilityText: String {
        var parts = [meter.displayTitle, "剩余 \(meter.valueText)"]
        if isPinned { parts.append("已固定") }
        if isSelected { parts.append("已选择") }
        return parts.joined(separator: "，")
    }
}

private struct QuotaChipFlowLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 5

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? 360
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

// MARK: - Shared pieces & helpers

private struct QuotaSectionLabel: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.2)
            if let trailing {
                Text(trailing)
                    .font(.system(size: 9, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityAddTraits(.isHeader)
    }
}

private extension QuotaAccountSummary {
    var sourceIdentityLine: String {
        let source = sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return provider.title }
        if source.lowercased().hasPrefix(provider.title.lowercased()) {
            return source
        }
        return "\(provider.title) · \(source)"
    }

    func displayedMeter(preferredWindowKey: String?) -> QuotaMeter? {
        guard let meter = switchMeter(preferredWindowKey: preferredWindowKey) else { return nil }
        guard meter.hasPercent || meter.remainingText?.isEmpty == false else { return nil }
        return meter
    }

    func failureStep(now: Date) -> String? {
        if let recovery = openCodeRecovery {
            switch recovery {
            case .unlock:
                return "钥匙串尚未授权，解锁后即可查询"
            case .settings:
                return failureMessage.flatMap { QuotaRowHint.recovery(for: $0) }
                    ?? "账号绑定需要检查，打开设置核对"
            }
        }
        if let retryAt {
            return "服务端要求 \(Display.stamp(retryAt, now: now)) 后再试"
        }
        guard let message = failureMessage, !message.isEmpty else { return nil }
        return QuotaRowHint.recovery(for: message)
    }

    func rowHint(now: Date) -> QuotaRowHint? {
        switch phase {
        case .failed:
            let step = failureStep(now: now) ?? "刷新没有返回读数，可重试"
            return QuotaRowHint(
                text: step,
                symbol: failureSymbol,
                detail: failureMessage
            )
        case .loading:
            return QuotaRowHint(text: "正在查询额度…", symbol: "clock.arrow.circlepath", detail: nil)
        case .unconfigured:
            let note = configurationNote?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = note.isEmpty ? "尚未完成配置" : note
            return QuotaRowHint(text: "\(title)，打开详情补齐", symbol: "link", detail: nil)
        case .empty:
            return QuotaRowHint(text: "来源本次没有返回额度窗口，可重试", symbol: "tray", detail: nil)
        case .snapshot:
            return QuotaRowHint(text: "本地快照，不会刷新", symbol: "archivebox", detail: nil)
        case .cached:
            return QuotaRowHint(text: "缓存已过期，没有可用读数", symbol: "clock", detail: nil)
        case .current:
            return QuotaRowHint(text: "本次刷新没有返回读数", symbol: "minus", detail: nil)
        }
    }

    private var failureSymbol: String {
        if let recovery = openCodeRecovery {
            switch recovery {
            case .unlock:
                return "lock"
            case .settings:
                return "key"
            }
        }
        if retryAt != nil { return "clock" }
        return "exclamationmark.triangle"
    }
}

private struct QuotaRowHint {
    let text: String
    let symbol: String
    let detail: String?

    static func recovery(for message: String) -> String? {
        if message.contains("钥匙串") {
            if message.contains("明确授权") || message.contains("访问被拒绝") || message.contains("已取消") {
                return "钥匙串尚未授权，到设置里点「解锁读取」"
            }
            return "钥匙串读取失败，到设置里点「解锁读取」"
        }
        if message.contains("未保存 API Key") {
            return "未保存 API Key，到设置里绑定"
        }
        if message.contains("记录") && (message.contains("已更新") || message.contains("已删除")) {
            return "绑定记录已失效，到设置里重新选择账号"
        }
        if message.contains("401") || message.contains("API Key 无效") {
            return "API Key 无效或已撤销，到设置里更新"
        }
        if message.contains("403") || message.contains("不支持额度查询") {
            return "当前套餐不支持额度查询"
        }
        if message.contains("限流") || message.contains("429") {
            return "请求被限流，稍后再试"
        }
        if message.contains("登录已失效") {
            return "登录已失效，重新登录后再刷新"
        }
        if message.contains("未登录") {
            return "会话未登录，先在终端完成登录"
        }
        if message.contains("网络") {
            return "网络不可用或超时，稍后重试"
        }
        if message.contains("目录") {
            return "登录目录不可用，检查配置档路径"
        }
        if message.contains("版本") {
            return "CLI 版本过旧，升级后再试"
        }
        if message.contains("无法识别") {
            return "返回数据无法识别，稍后重试"
        }
        if message == "已取消" {
            return "刷新已取消，可重试"
        }
        return nil
    }
}

// MARK: - Reset credits (Codex)

private struct ResetCreditsSection: View {
    let credits: QuotaResetCredits?
    let now: Date

    var body: some View {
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
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.2)
            Spacer(minLength: 4)
            Text("Codex")
                .font(.system(size: 8.5, weight: .medium))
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
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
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
                                PanelDivider(leadingInset: 24, opacity: 0.7)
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
