import AppKit
import Combine
import SwiftUI

/// Pure cadence rules for the background quota loop. The loop itself only
/// sleeps, invokes the engine's non-manual path, and re-enters here; keeping
/// the arithmetic separate makes the period testable without a real clock.
struct QuotaRefreshSchedule {
    enum Trigger {
        /// Cold launch. Cache is already on screen; wait for login/window setup.
        case launch
        /// The machine just woke. Give the network a moment, then coalesce.
        case wake
        /// The user changed `refreshIntervalMinutes`.
        case intervalChange
        /// A check (or a run that followed it) just completed.
        case afterCheck
    }

    /// Short enough to feel automatic, long enough that launch stays cache-first.
    static let launchDelay: TimeInterval = 2
    /// One settle window after wake; never a burst of per-target retries.
    static let wakeSettleDelay: TimeInterval = 2
    /// Collapses rapid settings edits into one rescheduled check.
    static let coalesceDelay: TimeInterval = 0.25

    /// Next time the loop may call `QuotaEngine.panelDidOpen()`.
    ///
    /// Both anchors matter: a check that found everything in backoff must not
    /// spin, and a run that took longer than the interval must not be followed
    /// immediately by another check. Taking the later of the two enforces
    /// "one interval after the check" and "one interval after the finish".
    static func nextDeadline(
        trigger: Trigger,
        now: Date,
        interval: TimeInterval,
        lastCheckAt: Date?,
        lastFinishedAt: Date?
    ) -> Date {
        let interval = max(1, interval)
        let anchor = [lastCheckAt, lastFinishedAt]
            .compactMap { $0?.addingTimeInterval(interval) }
            .max()

        switch trigger {
        case .launch:
            return now.addingTimeInterval(launchDelay)
        case .wake:
            guard let anchor, anchor > now else {
                return now.addingTimeInterval(wakeSettleDelay)
            }
            return anchor
        case .intervalChange:
            guard let anchor else { return now.addingTimeInterval(launchDelay) }
            return max(anchor, now.addingTimeInterval(coalesceDelay))
        case .afterCheck:
            guard let anchor else { return now.addingTimeInterval(interval) }
            return max(anchor, now.addingTimeInterval(coalesceDelay))
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var settingsWindow: NSWindow?
    private var escapeMonitor: Any?
    private var subscriptions = Set<AnyCancellable>()
    private var glyphSignature = ""
    private var statusExpiryTask: Task<Void, Never>?
    private var statusExpiryAt: Date?
    /// The single background refresh loop. It starts at launch, after a short
    /// settle delay, without opening an interactive surface.
    private var quotaRefreshTask: Task<Void, Never>?
    /// Invalidates a cancelled loop's late `defer` before it can clear a newer
    /// loop handle.
    private var quotaRefreshLoopToken = 0
    /// When the loop last attempted the non-manual path, even if the engine
    /// found no target due. This is the anti-spin anchor.
    private var lastQuotaRefreshCheckAt: Date?
    /// When the last quota run actually finished. The background loop uses it
    /// so a slow batch cannot make itself miss the strict freshness window.
    private var lastQuotaRefreshFinishedAt: Date?
    /// Absolute deadline for the next check. Wake and interval changes replace
    /// it and interrupt the current sleep.
    private var nextQuotaRefreshAt: Date?
    private var scheduledRefreshInterval: TimeInterval?
    private var isSystemSleeping = false
    private var wasQuotaRefreshing = false
    private let visibility = BrandPanelVisibility()
    private let model = AppModel()
    private let updates = AppUpdateChecker()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        applyApplicationIcon()
        configureStatusItem()
        configureActions()
        observeQuota()
        observeSystemWake()
        // Cache-only first paint: `AppModel`/`QuotaEngine` already restored
        // persisted numbers, so the menu bar is populated before any request.
        refreshStatusItem(force: true)
        startBackgroundQuotaRefreshIfNeeded()
        let environment = ProcessInfo.processInfo.environment
        if environment["AICOPILOT_VERIFY"] != "1", environment["AICOPILOT_DEMO"] != "1" {
            updates.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusExpiryTask?.cancel()
        quotaRefreshLoopToken &+= 1
        quotaRefreshTask?.cancel()
        quotaRefreshTask = nil
        nextQuotaRefreshAt = nil
        subscriptions.removeAll()
        updates.stop()
        model.quota.stop()
        model.usage.stop()
        model.settingsStore.save()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: Popover delegate

    func popoverDidShow(_ notification: Notification) {
        visibility.isVisible = true
        // Staleness is time based. Re-evaluate the glyph and the menu summary
        // as soon as the panel appears. The background loop is already running
        // from launch and does not depend on this event.
        refreshStatusItem(force: true)

        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if event.keyCode == 53 {
                self?.closePanel()
                return nil
            }
            guard modifiers == .command else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r":
                if !event.isARepeat { self?.refreshPanel() }
            case ",":
                if !event.isARepeat { self?.showSettings() }
            default: return event
            }
            return nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        visibility.isVisible = false
        refreshStatusItem(force: true)
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
        // The launch loop keeps the menu-bar number current; the next open
        // still refreshes immediately through the panel path.
    }

    // MARK: Status item

    private func configureStatusItem() {
        // Variable length is required for icon + percentage. The title is a
        // live percentage (or "—"); the template glyph keeps its
        // system tint in both light and dark menu bars.
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = BrandMenuBarGlyph.image(.normal)
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.font = BrandMenuBarPercent.font
            button.title = BrandMenuBarPercent.unknown
            button.toolTip = "QuotaHelm · 本机额度与用量"
            button.setAccessibilityLabel("QuotaHelm 额度状态")
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
    }

    /// Recomputes the status item from real engine state. Publisher driven:
    /// the percentage is refreshed the moment a quota read lands. The only
    /// cadence is the launch-time background loop, and it produces the same
    /// publisher events.
    private func refreshStatusItem(force: Bool = false) {
        let now = Date()
        let settings = model.settingsStore.settings
        let digest = BrandQuotaDigest.make(quota: model.quota, settings: settings, now: now)
        let focus = QuotaFocusMenuBarReading.make(quota: model.quota, settings: settings, now: now)
        let state = focus?.state ?? digest.menuBarState
        let text = focus?.text ?? digest.menuBarPercentText
        let toolTip = focus?.toolTip ?? digest.menuBarToolTip
        let signature = focus.map { "\($0.state)|\($0.text)|\($0.toolTip)" } ?? digest.menuBarSignature
        scheduleStatusExpiry(focus?.expiresAt)
        guard force || signature != glyphSignature else { return }
        glyphSignature = signature

        guard let item = statusItem, let button = item.button else { return }
        button.image = BrandMenuBarGlyph.image(state)
        button.font = BrandMenuBarPercent.font
        button.title = text
        button.toolTip = toolTip
        button.setAccessibilityLabel(focus?.toolTip ?? digest.menuBarAccessibilityText)
        button.setAccessibilityHelp(toolTip)
        // Reassert variable length after a digit change so the item adopts the
        // new title width immediately and never clips the last character.
        item.length = NSStatusItem.variableLength
    }

    /// A focused reading expires even if its next eligible request is delayed.
    /// The one-shot wakeup updates presentation only.
    private func scheduleStatusExpiry(_ deadline: Date?) {
        guard statusExpiryAt != deadline else { return }
        statusExpiryAt = deadline
        statusExpiryTask?.cancel()
        statusExpiryTask = nil
        guard let deadline else { return }
        statusExpiryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.statusExpiryAt = nil
            self.statusExpiryTask = nil
            self.refreshStatusItem()
        }
    }

    private func observeQuota() {
        model.quota.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.refreshStatusItem() }
            .store(in: &subscriptions)

        // Refresh interval changes can make a reading stale without any quota
        // event, so the settings store is observed too. The cadence is
        // rescheduled only when the effective interval actually changed.
        model.settingsStore.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                self.refreshStatusItem()
                // objectWillChange fires just before the property is written.
                DispatchQueue.main.async { [weak self] in
                    self?.refreshIntervalDidChange()
                }
            }
            .store(in: &subscriptions)

        // Remember when a real run ended, not when it was requested. The
        // background loop measures the next interval from this point so the
        // engine's strict `age >= interval` check cannot skip a target whose
        // fetch simply finished a little late.
        model.quota.$isRefreshing
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRefreshing in
                guard let self else { return }
                // `finishRun` can hand the queue straight to a new batch, so
                // the property may already be true again by delivery time.
                if self.wasQuotaRefreshing, !isRefreshing, !self.model.quota.isRefreshing {
                    self.lastQuotaRefreshFinishedAt = Date()
                    if !self.isSystemSleeping {
                        self.rescheduleQuotaRefresh(trigger: .afterCheck)
                    }
                }
                self.wasQuotaRefreshing = isRefreshing
            }
            .store(in: &subscriptions)
    }

    /// Sleep/wake is observed so a long suspend cannot leave a stale timer that
    /// fires immediately, and a wake cannot fan out per-target retries. Both
    /// paths coalesce into one recomputed deadline.
    private func observeSystemWake() {
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.suspendQuotaRefreshForSleep() }
            .store(in: &subscriptions)
        center.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.resumeQuotaRefreshAfterWake() }
            .store(in: &subscriptions)
    }

    /// Starts the single background refresh loop at launch. The first check is
    /// deliberately delayed so the window server, login session, and credential
    /// helpers can settle while the menu bar and panel already show persisted
    /// cache. The background path checks bound credentials silently, including
    /// cold launches with only OpenCode Go configured. It never scans usage or
    /// discovers accounts.
    ///
    /// The engine keeps ownership of the safety rules: per-target TTL,
    /// single-flight coalescing, exponential backoff, and 429 Retry-After all
    /// still apply. Unconfigured, disabled, and snapshot-only setups never enter
    /// the queue, and stopping the app cancels the loop.
    private func startBackgroundQuotaRefreshIfNeeded() {
        guard !isSystemSleeping else { return }
        let interval = model.settingsStore.settings.refreshInterval
        scheduledRefreshInterval = interval
        if nextQuotaRefreshAt == nil {
            nextQuotaRefreshAt = QuotaRefreshSchedule.nextDeadline(
                trigger: .launch,
                now: Date(),
                interval: interval,
                lastCheckAt: lastQuotaRefreshCheckAt,
                lastFinishedAt: lastQuotaRefreshFinishedAt
            )
        }
        launchQuotaRefreshLoopIfNeeded()
    }

    private func launchQuotaRefreshLoopIfNeeded() {
        guard quotaRefreshTask == nil else { return }
        quotaRefreshLoopToken &+= 1
        let token = quotaRefreshLoopToken
        quotaRefreshTask = Task { [weak self] in
            await self?.runBackgroundQuotaRefresh(token: token)
        }
    }

    private func runBackgroundQuotaRefresh(token: Int) async {
        defer {
            // A cancelled loop must not clear the handle of the loop that
            // replaced it.
            if quotaRefreshLoopToken == token {
                quotaRefreshTask = nil
            }
        }

        while !Task.isCancelled, quotaRefreshLoopToken == token {
            guard let deadline = nextQuotaRefreshAt else { return }
            let delay = deadline.timeIntervalSinceNow
            if delay > 0, !(await backgroundSleep(delay)) { return }
            guard !Task.isCancelled, quotaRefreshLoopToken == token else { return }

            nextQuotaRefreshAt = nil
            let now = Date()
            // Advance the anti-spin anchor even when nothing is due. A target
            // in 429/backoff must not turn a no-op check into a busy loop.
            lastQuotaRefreshCheckAt = now
            model.refreshQuotaInBackground()

            let interval = model.settingsStore.settings.refreshInterval
            scheduledRefreshInterval = interval
            nextQuotaRefreshAt = QuotaRefreshSchedule.nextDeadline(
                trigger: .afterCheck,
                now: now,
                interval: interval,
                lastCheckAt: lastQuotaRefreshCheckAt,
                lastFinishedAt: lastQuotaRefreshFinishedAt
            )
        }
    }

    /// Replaces the pending deadline and interrupts any active sleep. Used by a
    /// finished run, a refresh-interval edit, and wake.
    private func rescheduleQuotaRefresh(trigger: QuotaRefreshSchedule.Trigger) {
        guard !isSystemSleeping else {
            nextQuotaRefreshAt = nil
            return
        }
        let interval = model.settingsStore.settings.refreshInterval
        scheduledRefreshInterval = interval
        nextQuotaRefreshAt = QuotaRefreshSchedule.nextDeadline(
            trigger: trigger,
            now: Date(),
            interval: interval,
            lastCheckAt: lastQuotaRefreshCheckAt,
            lastFinishedAt: lastQuotaRefreshFinishedAt
        )
        quotaRefreshTask?.cancel()
        quotaRefreshTask = nil
        launchQuotaRefreshLoopIfNeeded()
    }

    private func refreshIntervalDidChange() {
        let interval = model.settingsStore.settings.refreshInterval
        guard interval != scheduledRefreshInterval else { return }
        scheduledRefreshInterval = interval
        rescheduleQuotaRefresh(trigger: .intervalChange)
    }

    private func suspendQuotaRefreshForSleep() {
        isSystemSleeping = true
        quotaRefreshTask?.cancel()
        quotaRefreshTask = nil
        nextQuotaRefreshAt = nil
    }

    private func resumeQuotaRefreshAfterWake() {
        isSystemSleeping = false
        rescheduleQuotaRefresh(trigger: .wake)
    }

    /// Cooperative sleep. Returns false when the task was cancelled.
    private func backgroundSleep(_ interval: TimeInterval) async -> Bool {
        do {
            try await Task.sleep(nanoseconds: UInt64(max(0, interval) * 1_000_000_000))
            return true
        } catch {
            return false
        }
    }

    private func applyApplicationIcon() {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = image
        } else {
            NSApp.applicationIconImage = BrandAppIcon.image(size: 512)
        }
    }

    private func configureActions() {
        model.closePanel = { [weak self] in
            self?.closePanel()
        }
        model.openSettings = { [weak self] in
            self?.showSettings()
        }
        model.quit = {
            NSApp.terminate(nil)
        }
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
        } else {
            refreshStatusItem()
            togglePanel()
        }
    }

    private func togglePanel() {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = statusItem?.button else { return }
        let panel = panelIfNeeded()
        panel.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // The panel path keeps its existing local key-status probe and its
        // immediate non-manual refresh. The launch loop is already running;
        // this only recovers a loop that was not started (for example, if the
        // panel opened before launch setup finished).
        model.panelDidOpen()
        startBackgroundQuotaRefreshIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closePanel() {
        popover?.performClose(nil)
    }

    private func refreshPanel() {
        switch model.selectedTab {
        case .quota: model.quota.manualRefresh()
        case .usage: model.usage.scan(manual: true)
        }
    }

    private func panelIfNeeded() -> NSPopover {
        if let popover {
            return popover
        }
        let root = PopoverRootView(updates: updates)
            .environmentObject(model)
            .environmentObject(model.settingsStore)
            .environmentObject(model.quota)
            .environmentObject(model.usage)
            .environmentObject(visibility)
        let controller = NSHostingController(rootView: root)
        let created = NSPopover()
        created.behavior = .transient
        created.contentSize = NSSize(
            width: BrandPanelMetrics.width,
            height: BrandPanelMetrics.height
        )
        created.contentViewController = controller
        created.delegate = self
        popover = created
        return created
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "打开面板", action: #selector(menuOpenPanel), keyEquivalent: "")
        if model.settingsStore.settings.quotaFocus != nil {
            menu.addItem(withTitle: "显示最低剩余额度", action: #selector(menuClearQuotaFocus), keyEquivalent: "")
        }
        menu.addItem(withTitle: "设置…", action: #selector(menuOpenSettings), keyEquivalent: "")
        menu.addItem(withTitle: "检查更新…", action: #selector(menuCheckForUpdates), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 QuotaHelm", action: #selector(menuQuit), keyEquivalent: "")
        for item in menu.items {
            item.target = self
        }
        guard let button = statusItem?.button else { return }
        menu.popUp(
            positioning: nil,
            at: NSPoint(x: 0, y: button.bounds.height + 6),
            in: button
        )
    }

    @objc private func menuOpenPanel() {
        if let popover, popover.isShown { return }
        togglePanel()
    }

    @objc private func menuOpenSettings() {
        showSettings()
    }

    @objc private func menuCheckForUpdates() {
        showSettings()
        updates.checkNow()
    }

    @objc private func menuClearQuotaFocus() {
        model.settingsStore.settings.quotaFocus = nil
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    private func showSettings() {
        closePanel()
        model.settingsWillOpen()
        if settingsWindow == nil {
            let root = SettingsView(updates: updates)
                .environmentObject(model)
                .environmentObject(model.settingsStore)
                .environmentObject(model.quota)
                .environmentObject(model.usage)
            let controller = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: controller)
            window.title = "QuotaHelm 设置"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 640, height: 680))
            window.minSize = NSSize(width: 560, height: 480)
            window.isReleasedWhenClosed = false
            window.center()
            window.delegate = self
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
