import AppKit
import Combine
import SwiftUI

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
    /// One authorized refresh loop, started only after the first user-visible
    /// panel open has run the existing local permission probe.
    private var quotaRefreshTask: Task<Void, Never>?
    /// When the last quota run actually finished. The background loop uses it
    /// so a slow batch cannot make itself miss the strict freshness window.
    private var lastQuotaRefreshFinishedAt: Date?
    private var wasQuotaRefreshing = false
    private let visibility = BrandPanelVisibility()
    private let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        applyApplicationIcon()
        configureStatusItem()
        configureActions()
        observeQuota()
        refreshStatusItem(force: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusExpiryTask?.cancel()
        quotaRefreshTask?.cancel()
        quotaRefreshTask = nil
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
        // as soon as the panel appears; the authorized background loop is
        // started by `togglePanel` after the initial permission probe.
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
        // The authorized background loop (if any) keeps the menu-bar number
        // current; the next open still refreshes immediately.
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
    /// cadence is the user-authorized background refresh started after the
    /// first panel open, and it produces the same publisher events.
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
        // event, so the settings store is observed too.
        model.settingsStore.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.refreshStatusItem() }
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
                }
                self.wasQuotaRefreshing = isRefreshing
            }
            .store(in: &subscriptions)
    }

    /// Starts the single authorized background refresh loop. Authorization is
    /// the first user-open of the panel: that path has already run the existing
    /// local permission probe and its non-manual quota refresh. This loop only
    /// repeats `QuotaEngine.panelDidOpen()` without repeating account discovery
    /// or scanning local usage. Requests use the accounts already configured.
    ///
    /// The engine keeps ownership of the safety rules: per-target TTL,
    /// exponential backoff, and 429 Retry-After all still apply. Unconfigured,
    /// disabled, and snapshot-only setups never enter the queue, and stopping
    /// the app cancels the loop below.
    private func startBackgroundQuotaRefreshIfNeeded() {
        guard quotaRefreshTask == nil else { return }
        quotaRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = self.model.settingsStore.settings.refreshInterval
                guard await self.backgroundSleep(interval) else { return }

                // The last run may have finished after this loop's clock. Wait
                // out the remainder so every target is genuinely due instead
                // of being skipped by the strict freshness window.
                if let finished = self.lastQuotaRefreshFinishedAt {
                    let remaining = interval - Date().timeIntervalSince(finished)
                    if remaining > 0, !(await self.backgroundSleep(remaining)) { return }
                }
                guard !Task.isCancelled else { return }
                guard self.model.quota.hasConfiguredTargets else { continue }
                self.model.quota.panelDidOpen()
            }
        }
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
        // This is the existing local permission probe plus the non-manual
        // initial refresh. Only after it has run may the background loop start.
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
        let root = PopoverRootView()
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
            let root = SettingsView()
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
