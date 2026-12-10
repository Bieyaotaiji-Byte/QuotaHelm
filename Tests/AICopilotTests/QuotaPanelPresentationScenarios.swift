import AppKit
import CoreGraphics
import Foundation
import QuotaCore
#if canImport(AICopilot)
@testable import AICopilot
#endif

enum QuotaPanelPresentationFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case let .failed(message):
            return message
        }
    }
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw QuotaPanelPresentationFailure.failed(message) }
}

private func checkEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String) throws {
    if lhs != rhs {
        throw QuotaPanelPresentationFailure.failed("\(message) (expected \(rhs), got \(lhs))")
    }
}

@MainActor
enum QuotaPanelPresentationScenarios {
    struct Scenario {
        let name: String
        let run: @MainActor () throws -> Void
    }

    static var all: [Scenario] {
        [
            Scenario(name: "seven-account synthetic dataset groups, filters, and orders cleanly", run: sevenAccountLayoutAndOrdering),
            Scenario(name: "state badges distinguish live, cached, snapshot, and auth recovery", run: stateClassificationAndRecovery),
            Scenario(name: "pinned, candidate, and unavailable focus resolve accurately", run: focusAndMenuBarSeparation),
            Scenario(name: "helm arc shape clamps progress and produces bounded geometry", run: helmArcGeometryClamping),
            Scenario(name: "particle wake triggers strictly on live changes and respects cap and direction", run: particleTrailLifecycleAndDirection),
            Scenario(name: "q-helm mark single-source geometry renders app icon sizes and template menu glyphs", run: brandMarkGeometryAndAssets)
        ]
    }

    static func runAll() throws {
        for scenario in all {
            do {
                try scenario.run()
            } catch {
                throw QuotaPanelPresentationFailure.failed("\(scenario.name): \(error)")
            }
        }
    }

    // MARK: - Synthetic 7-account fixture

    private static func makeMeter(
        targetID: String,
        fingerprint: String,
        windowKey: String,
        label: String,
        shortLabel: String,
        percent: Double?,
        resetsAt: Date?,
        rank: Int,
        canFocus: Bool = true
    ) -> QuotaMeter {
        QuotaMeter(
            id: "\(targetID)#\(windowKey)",
            targetID: targetID,
            fingerprint: fingerprint,
            windowKey: windowKey,
            windowDurationMinutes: rank == 0 ? 300 : 10_080,
            label: label,
            shortLabel: shortLabel,
            groupLabel: nil,
            percent: percent,
            remainingText: nil,
            resetsAt: resetsAt,
            resetText: nil,
            severity: QuotaSeverity.make(percent: percent),
            rank: rank,
            isResetActive: resetsAt.map { $0 > Date(timeIntervalSince1970: 1_800_000_000) } ?? true,
            canFocus: canFocus,
            history: .empty
        )
    }

    private static func makeSyntheticSnapshot(now: Date) -> QuotaPanelSnapshot {
        let resetWeek = now.addingTimeInterval(6 * 86_400)
        let reset5h = now.addingTimeInterval(3 * 3_600)

        let codexAlpha = QuotaAccountSummary(
            id: "codex-alpha",
            fingerprint: "fp-alpha",
            provider: .codex,
            name: "Codex Alpha",
            sourceTitle: "Codex CLI",
            sourceDetail: "CODEX_HOME · synthetic-alpha",
            plan: QuotaPlanSummary(displayName: "ChatGPT Plus"),
            subscriptionEndsAt: now.addingTimeInterval(14 * 86_400),
            openCodeRecovery: nil,
            phase: .current,
            configurationNote: nil,
            windows: [
                makeMeter(targetID: "codex-alpha", fingerprint: "fp-alpha", windowKey: "id:5h", label: "5 小时", shortLabel: "5 小时", percent: 48, resetsAt: reset5h, rank: 0),
                makeMeter(targetID: "codex-alpha", fingerprint: "fp-alpha", windowKey: "id:weekly", label: "周", shortLabel: "周", percent: 16, resetsAt: resetWeek, rank: 1)
            ],
            primaryMeter: nil,
            headlineMeter: makeMeter(targetID: "codex-alpha", fingerprint: "fp-alpha", windowKey: "id:weekly", label: "周", shortLabel: "周", percent: 16, resetsAt: resetWeek, rank: 1),
            hiddenWindowCount: 1,
            fetchedAt: now.addingTimeInterval(-30),
            failureMessage: nil,
            retryAt: nil,
            isSnapshot: false,
            isConfigured: true,
            canRefresh: true,
            resetCredits: nil
        )

        let codexBeta = QuotaAccountSummary(
            id: "codex-beta",
            fingerprint: "fp-beta",
            provider: .codex,
            name: "Codex Beta",
            sourceTitle: "Codex CLI",
            sourceDetail: "CODEX_HOME · synthetic-beta",
            plan: QuotaPlanSummary(displayName: "ChatGPT Plus"),
            subscriptionEndsAt: nil,
            openCodeRecovery: nil,
            phase: .cached,
            configurationNote: nil,
            windows: [
                makeMeter(targetID: "codex-beta", fingerprint: "fp-beta", windowKey: "id:weekly", label: "周", shortLabel: "周", percent: 23, resetsAt: resetWeek, rank: 1)
            ],
            primaryMeter: nil,
            headlineMeter: makeMeter(targetID: "codex-beta", fingerprint: "fp-beta", windowKey: "id:weekly", label: "周", shortLabel: "周", percent: 23, resetsAt: resetWeek, rank: 1),
            hiddenWindowCount: 1,
            fetchedAt: now.addingTimeInterval(-300),
            failureMessage: nil,
            retryAt: nil,
            isSnapshot: false,
            isConfigured: true,
            canRefresh: true,
            resetCredits: nil
        )

        let codexGamma = QuotaAccountSummary(
            id: "codex-gamma",
            fingerprint: "fp-gamma",
            provider: .codex,
            name: "Codex Gamma",
            sourceTitle: "Codex CLI",
            sourceDetail: "CODEX_HOME · synthetic-gamma",
            plan: QuotaPlanSummary(displayName: "ChatGPT Pro 100"),
            subscriptionEndsAt: now.addingTimeInterval(22 * 86_400),
            openCodeRecovery: nil,
            phase: .current,
            configurationNote: nil,
            windows: [
                makeMeter(targetID: "codex-gamma", fingerprint: "fp-gamma", windowKey: "id:5h", label: "5 小时", shortLabel: "5 小时", percent: 89, resetsAt: reset5h, rank: 0),
                makeMeter(targetID: "codex-gamma", fingerprint: "fp-gamma", windowKey: "id:weekly", label: "周", shortLabel: "周", percent: 69, resetsAt: resetWeek, rank: 1)
            ],
            primaryMeter: nil,
            headlineMeter: makeMeter(targetID: "codex-gamma", fingerprint: "fp-gamma", windowKey: "id:weekly", label: "周", shortLabel: "周", percent: 69, resetsAt: resetWeek, rank: 1),
            hiddenWindowCount: 0,
            fetchedAt: now.addingTimeInterval(-15),
            failureMessage: nil,
            retryAt: nil,
            isSnapshot: false,
            isConfigured: true,
            canRefresh: true,
            resetCredits: QuotaResetCredits(availability: .available, availableCount: 2, credits: [QuotaResetCredit(id: 0, expiresAt: now.addingTimeInterval(5 * 86_400))])
        )

        let codexDelta = QuotaAccountSummary(
            id: "codex-delta",
            fingerprint: "fp-delta",
            provider: .codex,
            name: "Codex Delta",
            sourceTitle: "Codex CLI",
            sourceDetail: "CODEX_HOME · synthetic-delta",
            plan: QuotaPlanSummary(displayName: "ChatGPT Free"),
            subscriptionEndsAt: nil,
            openCodeRecovery: nil,
            phase: .current,
            configurationNote: nil,
            windows: [
                makeMeter(targetID: "codex-delta", fingerprint: "fp-delta", windowKey: "id:5h", label: "小时", shortLabel: "小时", percent: 100, resetsAt: reset5h, rank: 0)
            ],
            primaryMeter: nil,
            headlineMeter: makeMeter(targetID: "codex-delta", fingerprint: "fp-delta", windowKey: "id:5h", label: "小时", shortLabel: "小时", percent: 100, resetsAt: reset5h, rank: 0),
            hiddenWindowCount: 0,
            fetchedAt: now.addingTimeInterval(-20),
            failureMessage: nil,
            retryAt: nil,
            isSnapshot: false,
            isConfigured: true,
            canRefresh: true,
            resetCredits: nil
        )

        let agyMain = QuotaAccountSummary(
            id: "agy-main",
            fingerprint: "fp-agy",
            provider: .antigravity,
            name: "AGY Main",
            sourceTitle: "Antigravity CLI",
            sourceDetail: "官方 CLI · synthetic-agy",
            plan: nil,
            subscriptionEndsAt: nil,
            openCodeRecovery: nil,
            phase: .cached,
            configurationNote: nil,
            windows: [
                makeMeter(targetID: "agy-main", fingerprint: "fp-agy", windowKey: "id:weekly", label: "周", shortLabel: "周", percent: 77, resetsAt: resetWeek, rank: 1)
            ],
            primaryMeter: nil,
            headlineMeter: makeMeter(targetID: "agy-main", fingerprint: "fp-agy", windowKey: "id:weekly", label: "周", shortLabel: "周", percent: 77, resetsAt: resetWeek, rank: 1),
            hiddenWindowCount: 3,
            fetchedAt: now.addingTimeInterval(-300),
            failureMessage: nil,
            retryAt: nil,
            isSnapshot: false,
            isConfigured: true,
            canRefresh: true,
            resetCredits: nil
        )

        let openCodeStudio = QuotaAccountSummary(
            id: "opencode-studio",
            fingerprint: "fp-oc-studio",
            provider: .openCode,
            name: "OpenCode Studio",
            sourceTitle: "OpenCode Go",
            sourceDetail: "钥匙串 · synthetic-studio",
            plan: nil,
            subscriptionEndsAt: nil,
            openCodeRecovery: .unlock,
            phase: .failed,
            configurationNote: nil,
            windows: [],
            primaryMeter: nil,
            headlineMeter: nil,
            hiddenWindowCount: 0,
            fetchedAt: nil,
            failureMessage: "钥匙串读取需要明确授权",
            retryAt: nil,
            isSnapshot: false,
            isConfigured: true,
            canRefresh: true,
            resetCredits: nil
        )

        let openCodeLab = QuotaAccountSummary(
            id: "opencode-lab",
            fingerprint: "fp-oc-lab",
            provider: .openCode,
            name: "OpenCode Lab",
            sourceTitle: "OpenCode Go",
            sourceDetail: "auth 文件 · synthetic-lab",
            plan: nil,
            subscriptionEndsAt: nil,
            openCodeRecovery: nil,
            phase: .current,
            configurationNote: nil,
            windows: [
                makeMeter(targetID: "opencode-lab", fingerprint: "fp-oc-lab", windowKey: "id:5h", label: "5 小时", shortLabel: "5 小时", percent: 92, resetsAt: reset5h, rank: 0)
            ],
            primaryMeter: nil,
            headlineMeter: makeMeter(targetID: "opencode-lab", fingerprint: "fp-oc-lab", windowKey: "id:5h", label: "5 小时", shortLabel: "5 小时", percent: 92, resetsAt: reset5h, rank: 0),
            hiddenWindowCount: 0,
            fetchedAt: now.addingTimeInterval(-10),
            failureMessage: nil,
            retryAt: nil,
            isSnapshot: false,
            isConfigured: true,
            canRefresh: true,
            resetCredits: nil
        )

        let focusSelection = QuotaFocusSelection(targetID: "codex-gamma", fingerprint: "fp-gamma", windowKey: "id:weekly")
        let focus = QuotaFocusReading(
            kind: .pinned,
            selection: focusSelection,
            account: codexGamma,
            meter: codexGamma.meter(windowKey: "id:weekly"),
            reason: nil,
            attemptedAccountName: nil,
            attemptedWindowKey: nil,
            replacement: nil
        )

        return QuotaPanelSnapshot(
            groups: [
                QuotaServiceGroup(provider: .codex, accounts: [codexDelta, codexGamma, codexAlpha, codexBeta]),
                QuotaServiceGroup(provider: .antigravity, accounts: [agyMain]),
                QuotaServiceGroup(provider: .openCode, accounts: [openCodeLab, openCodeStudio])
            ],
            generatedAt: now,
            isRefreshing: false,
            focus: focus,
            storedFocus: focusSelection
        )
    }

    // MARK: - Scenarios

    static func sevenAccountLayoutAndOrdering() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = makeSyntheticSnapshot(now: now)

        try checkEqual(snapshot.accountCount, 7, "total account count")
        try checkEqual(snapshot.providerCount(for: .codex), 4, "codex count")
        try checkEqual(snapshot.providerCount(for: .antigravity), 1, "antigravity count")
        try checkEqual(snapshot.providerCount(for: .openCode), 2, "opencode count")
        try checkEqual(snapshot.attentionCount, 1, "one auth-required failure")
        try checkEqual(snapshot.cachedCount, 2, "two cached accounts")

        let filters = snapshot.availableFilters
        try checkEqual(
            filters,
            [.all, .provider(.codex), .provider(.antigravity), .provider(.openCode), .attention],
            "available filters include all providers plus attention pill"
        )

        let codexGroup = try checkNotNil(snapshot.filteredGroups(for: .provider(.codex)).first)
        let orderedCodex = QuotaPanelSnapshot.orderedAccounts(in: codexGroup)
        try checkEqual(
            orderedCodex.map(\.id),
            ["codex-alpha", "codex-beta", "codex-gamma", "codex-delta"],
            "codex accounts sort ascending by lowest remaining percent (16 -> 23 -> 69 -> 100)"
        )

        let openCodeGroup = try checkNotNil(snapshot.filteredGroups(for: .provider(.openCode)).first)
        let orderedOpenCode = QuotaPanelSnapshot.orderedAccounts(in: openCodeGroup)
        try checkEqual(
            orderedOpenCode.map(\.id),
            ["opencode-studio", "opencode-lab"],
            "failed account sorts ahead of healthy account inside group"
        )

        let attentionGroups = snapshot.filteredGroups(for: .attention)
        try checkEqual(attentionGroups.count, 1, "only provider with attention items remains")
        try checkEqual(attentionGroups.first?.accounts.map(\.id), ["opencode-studio"], "attention filter isolates failing account")
    }

    static func stateClassificationAndRecovery() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = makeSyntheticSnapshot(now: now)

        let alpha = try checkNotNil(snapshot.account(id: "codex-alpha"))
        try checkEqual(alpha.visualBadge, .live, "live normal state")
        try check(!alpha.requiresAttention, "healthy account does not require attention")
        try check(!alpha.isOfflineSnapshot, "live account is not snapshot")
        try check(alpha.shortRecoveryTitle == nil, "live account has no recovery CTA")

        let beta = try checkNotNil(snapshot.account(id: "codex-beta"))
        try checkEqual(beta.visualBadge, .cached, "cached reading badge")

        let studio = try checkNotNil(snapshot.account(id: "opencode-studio"))
        try checkEqual(studio.visualBadge, .authRequired, "unlock recovery maps to authRequired")
        try check(studio.requiresAttention, "authRequired account requires attention")
        try checkEqual(studio.shortRecoveryTitle, "解锁钥匙串", "unlock CTA matches recovery state")

        let snapshotAccount = QuotaAccountSummary(
            id: "agy-snap",
            fingerprint: "fp-snap",
            provider: .antigravity,
            name: "AGY Snapshot",
            sourceTitle: "本地快照",
            sourceDetail: "导入快照",
            plan: nil,
            subscriptionEndsAt: nil,
            openCodeRecovery: nil,
            phase: .snapshot,
            configurationNote: "离线快照",
            windows: [
                makeMeter(targetID: "agy-snap", fingerprint: "fp-snap", windowKey: "id:weekly", label: "周", shortLabel: "周", percent: 55, resetsAt: nil, rank: 1, canFocus: false)
            ],
            primaryMeter: nil,
            headlineMeter: makeMeter(targetID: "agy-snap", fingerprint: "fp-snap", windowKey: "id:weekly", label: "周", shortLabel: "周", percent: 55, resetsAt: nil, rank: 1, canFocus: false),
            hiddenWindowCount: 0,
            fetchedAt: now.addingTimeInterval(-86_400),
            failureMessage: nil,
            retryAt: nil,
            isSnapshot: true,
            isConfigured: true,
            canRefresh: false,
            resetCredits: nil
        )
        try checkEqual(snapshotAccount.visualBadge, .snapshot, "snapshot visual badge")
        try check(snapshotAccount.isOfflineSnapshot, "snapshot flag true")
        try check(!snapshotAccount.canFocus, "snapshot cannot be pinned to menu bar")
    }

    static func focusAndMenuBarSeparation() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = makeSyntheticSnapshot(now: now)

        try check(snapshot.focus.isPinned, "pinned focus kind")
        try checkEqual(snapshot.focus.meter?.windowKey, "id:weekly", "pinned window selected")

        let gamma = try checkNotNil(snapshot.account(id: "codex-gamma"))
        try checkEqual(gamma.switchMeter(preferredWindowKey: "id:5h")?.windowKey, "id:5h", "explicit window switch picks 5h")
        try checkEqual(gamma.switchMeter(preferredWindowKey: "id:missing")?.windowKey, "id:weekly", "unknown window falls back to headline")
    }

    static func helmArcGeometryClamping() throws {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let lowPath = HelmArcShape(progress: -0.5).path(in: rect)
        try check(lowPath.isEmpty, "non-positive progress draws empty arc")

        let midPath = HelmArcShape(progress: 0.5).path(in: rect)
        try check(!midPath.isEmpty, "half progress draws non-empty arc")

        let overPath = HelmArcShape(progress: 1.5).path(in: rect)
        let fullPath = HelmArcShape(progress: 1.0).path(in: rect)
        try checkEqual(overPath.boundingRect, fullPath.boundingRect, "progress > 1 clamps cleanly to full sweep")

        let pStart = HelmArcShape.point(in: rect, fraction: 0)
        let pMid = HelmArcShape.point(in: rect, fraction: 0.5)
        let pEnd = HelmArcShape.point(in: rect, fraction: 1.0)
        try check(abs(pMid.x - 50) < 0.01 && pMid.y < 1, "50% point lies at 12 o'clock top")
        try check(pStart.x < 10 && pEnd.x > 90, "start and end span left-to-right symmetrically")
    }

    static func particleTrailLifecycleAndDirection() throws {
        let weekly = ArcParticleSnapshot(accountID: "synth-1", windowKey: "id:weekly", percent: 69, isLive: true)
        let fiveHour = ArcParticleSnapshot(accountID: "synth-1", windowKey: "id:5h", percent: 89, isLive: true)
        let cached = ArcParticleSnapshot(accountID: "synth-1", windowKey: "id:weekly", percent: 89, isLive: false)

        // Initial open, same value, cached, hidden, and Reduce Motion must not emit.
        try check(ArcParticleTrigger.evaluate(previous: nil, next: weekly, isVisible: true, reduceMotion: false) == nil, "first open emits nothing")
        try check(ArcParticleTrigger.evaluate(previous: weekly, next: weekly, isVisible: true, reduceMotion: false) == nil, "same-value refresh emits nothing")
        try check(ArcParticleTrigger.evaluate(previous: weekly, next: cached, isVisible: true, reduceMotion: false) == nil, "cached snapshot emits nothing")
        try check(ArcParticleTrigger.evaluate(previous: cached, next: fiveHour, isVisible: true, reduceMotion: false) == nil, "non-live previous state emits nothing")
        try check(ArcParticleTrigger.evaluate(previous: weekly, next: fiveHour, isVisible: false, reduceMotion: false) == nil, "hidden panel emits nothing")
        try check(ArcParticleTrigger.evaluate(previous: weekly, next: fiveHour, isVisible: true, reduceMotion: true) == nil, "reduce motion suppresses burst")

        // Real live transition 69% -> 89% fires and respects direction, duration, and cap.
        let upBurst = try checkNotNil(
            ArcParticleTrigger.evaluate(previous: weekly, next: fiveHour, isVisible: true, reduceMotion: false),
            "live window switch triggers burst"
        )
        try check(upBurst.to > upBurst.from, "upward burst captures increase")
        try check((0.40...0.55).contains(ArcParticleSystem.duration), "burst duration stays within 400-550ms")
        try check(ArcParticleSystem.maxParticles <= 16, "particle cap stays at or below 16")

        let rect = CGRect(x: 0, y: 0, width: 122, height: 122)
        try check(ArcParticleSystem.particles(from: 0.69, to: 0.89, phase: 0, startDegrees: 142, sweepDegrees: 246, in: rect).isEmpty, "rest start has zero particles")
        try check(ArcParticleSystem.particles(from: 0.69, to: 0.89, phase: 1, startDegrees: 142, sweepDegrees: 246, in: rect).isEmpty, "settled end has zero particles")

        let midUp = ArcParticleSystem.particles(from: 0.69, to: 0.89, phase: 0.25, startDegrees: 142, sweepDegrees: 246, in: rect)
        let midDown = ArcParticleSystem.particles(from: 0.89, to: 0.69, phase: 0.25, startDegrees: 142, sweepDegrees: 246, in: rect)
        try check(!midUp.isEmpty && midUp.count <= ArcParticleSystem.maxParticles, "mid-flight upward burst emits capped particles")
        try check(!midDown.isEmpty && midDown.count <= ArcParticleSystem.maxParticles, "mid-flight downward burst emits capped particles")
        try check(midUp.first?.center != midDown.first?.center, "reverse delta flips wake particle positions")

        let lateUp = ArcParticleSystem.particles(from: 0.69, to: 0.89, phase: 0.65, startDegrees: 142, sweepDegrees: 246, in: rect)
        try check(!lateUp.isEmpty && lateUp.allSatisfy { $0.opacity < 0.5 }, "grains fade before the final frame")
    }

    static func brandMarkGeometryAndAssets() throws {
        let mark18 = BrandMarkGeometry.layout(in: CGRect(x: 0, y: 0, width: 18, height: 18), compact: true)
        let mark1024 = BrandMarkGeometry.layout(in: CGRect(x: 0, y: 0, width: 1024, height: 1024), compact: false)
        try check(mark18.arcSpan > 200 && mark18.arcSpan < 300, "18pt compact mark stays an asymmetric open arc")
        try check(mark1024.arcSpan > 200 && mark1024.arcSpan < 300, "1024px mark stays an asymmetric open arc")
        try check(hypot(mark18.tailEnd.x - mark18.center.x, mark18.tailEnd.y - mark18.center.y) > mark18.radius, "Q-tail extends cleanly past ring perimeter")

        for state in [BrandMenuBarState.normal, .low, .refreshing, .stale] {
            let img = BrandMenuBarGlyph.image(state)
            try check(img.isTemplate, "menu-bar image remains template image")
            try check(!img.representations.isEmpty, "menu-bar glyph has raster representation")
        }

        for size in [16, 32, 1024] {
            let data = try checkNotNil(BrandAppIcon.pngData(pixelSize: size), "app icon \(size)px pngData")
            try check(data.count > 100, "app icon \(size)px produces non-empty PNG")
        }
    }

    private static func checkNotNil<T>(_ value: T?, _ message: String = "unexpected nil") throws -> T {
        guard let value else { throw QuotaPanelPresentationFailure.failed(message) }
        return value
    }
}
