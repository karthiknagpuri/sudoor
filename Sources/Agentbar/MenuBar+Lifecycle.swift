import AppKit
import Carbon.HIToolbox
import Darwin
import AgentbarCore

extension MenuBarDelegate {
    // MARK: - Atomic config (shared with the hook)
    func readConfigUnlocked() -> [String: Any] {
        guard let d = FileManager.default.contents(atPath: configFile),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return [:] }
        return o
    }

    func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        try? FileManager.default.createDirectory(atPath: islandDir, withIntermediateDirectories: true)
        let fd = open(lockFile, O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        return try body()
    }

    func readConfig() -> [String: Any] {
        withStateLock { readConfigUnlocked() }
    }

    func writeAtomicData(at path: String, data: Data) {
        let tmp = path + ".tmp"
        if (try? data.write(to: URL(fileURLWithPath: tmp))) != nil {
            if FileManager.default.fileExists(atPath: path) {
                _ = try? FileManager.default.replaceItemAt(URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: tmp))
            } else {
                try? FileManager.default.moveItem(atPath: tmp, toPath: path)
            }
        }
    }

    func writeAtomicJSON(at path: String, object: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        withStateLock { writeAtomicData(at: path, data: data) }
    }

    func updateConfig(_ mutate: (inout [String: Any]) -> Void) {
        try? FileManager.default.createDirectory(atPath: islandDir, withIntermediateDirectories: true)
        let fd = open(lockFile, O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        var cfg = readConfigUnlocked()
        mutate(&cfg)
        if let d = try? JSONSerialization.data(withJSONObject: cfg, options: [.sortedKeys]) {
            writeAtomicData(at: configFile, data: d)
        }
    }

    var showTerminals: Bool {
        get { (readConfig()["showTerminal"] as? Bool) ?? true }
        set { updateConfig { $0["showTerminal"] = newValue } }
    }
    var usageTipsEnabled: Bool {
        get { (readConfig()["usageTips"] as? Bool) ?? true }
        set { updateConfig { $0["usageTips"] = newValue } }
    }
    var deliveredSubscriptionKeys: Set<String> {
        get { Set((readConfig()["subscriptionNotificationKeys"] as? [String]) ?? []) }
        set {
            updateConfig {
                $0["subscriptionNotificationKeys"] = Array(newValue).sorted()
            }
        }
    }

    func loadSubscriptions() throws -> [Subscription] {
        try subscriptionStore.load().subscriptions
    }

    func saveSubscriptions(_ items: [Subscription]) throws {
        try subscriptionStore.save(SubscriptionRegistry(subscriptions: items))
        checkSubscriptionReminders()
        rebuildMenu()
    }

    func checkSubscriptionReminders() {
        if Thread.isMainThread {
            requestSubscriptionReminderCheck()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.requestSubscriptionReminderCheck()
            }
        }
    }

    func requestSubscriptionReminderCheck() {
        dispatchPrecondition(condition: .onQueue(.main))
        if subscriptionReminderCheckInFlight {
            subscriptionReminderCheckPending = true
            return
        }
        subscriptionReminderCheckInFlight = true
        runSubscriptionReminderCheck()
    }

    func runSubscriptionReminderCheck() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard Bundle.main.bundleIdentifier != nil else {   // unbundled dev run
            completeSubscriptionReminderCheck(updatedKeys: nil)
            return
        }
        let items: [Subscription]
        do {
            items = try loadSubscriptions()
        } catch {
            completeSubscriptionReminderCheck(updatedKeys: nil)
            return
        }
        let delivered = deliveredSubscriptionKeys
        subscriptionNotifier.check(
            subscriptions: items,
            deliveredKeys: delivered
        ) { [weak self] updated in
            guard let self else { return }
            self.completeSubscriptionReminderCheck(updatedKeys: updated)
        }
    }

    func completeSubscriptionReminderCheck(updatedKeys: Set<String>?) {
        if Thread.isMainThread {
            finishSubscriptionReminderCheck(updatedKeys: updatedKeys)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.finishSubscriptionReminderCheck(updatedKeys: updatedKeys)
            }
        }
    }

    func finishSubscriptionReminderCheck(updatedKeys: Set<String>?) {
        dispatchPrecondition(condition: .onQueue(.main))
        if let updatedKeys, updatedKeys != deliveredSubscriptionKeys {
            deliveredSubscriptionKeys = updatedKeys
        }
        subscriptionReminderCheckInFlight = false
        if subscriptionReminderCheckPending {
            subscriptionReminderCheckPending = false
            requestSubscriptionReminderCheck()
        }
    }

    func readCount() -> Int { (readConfig()["count"] as? NSNumber)?.intValue ?? 0 }

    static let twitterBearerAccount = "twitterBearer"

    func twitterBearerToken() -> String? {
        KeychainStore.load(account: Self.twitterBearerAccount)
    }

    /// Move legacy plaintext bearer tokens from config.json into the Keychain.
    func migrateTwitterBearerFromConfig() {
        updateConfig { cfg in
            guard let legacy = cfg["twitterBearer"] as? String, !legacy.isEmpty else { return }
            // Drop the plaintext copy only once the Keychain holds it.
            if KeychainStore.save(legacy, account: Self.twitterBearerAccount) {
                cfg.removeValue(forKey: "twitterBearer")
            }
        }
    }

    // MARK: - Lifecycle
    /// Menu-bar app has no Dock window, so re-opening it (Finder, Spotlight,
    /// `open Agentbar.app`) would otherwise look like nothing happened.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        studio.show(projectPath: nil)
        return false
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // AX calls run on the main thread; the default ~6s messaging timeout
        // lets one hung editor freeze the menu, pill and bar.sock. Setting it
        // on the system-wide element makes 1s the global default.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
        // Dynamic Island buttons answer Codex's already-open terminal prompt
        // by posting its native approval keys. Ask for the required macOS
        // Accessibility grant up front instead of letting the first click
        // silently fall back to the terminal.
        if !AXIsProcessTrusted() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                _ = AXIsProcessTrustedWithOptions(
                    [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                        as CFDictionary
                )
            }
        }
        try? FileManager.default.createDirectory(atPath: islandDir, withIntermediateDirectories: true)
        // Default the toggle on first run.
        if readConfig()["showTerminal"] == nil { updateConfig { $0["showTerminal"] = true } }
        migrateTwitterBearerFromConfig()

        // Scan results land while the menu may already be open, so update the
        // existing item in place — NSMenu re-renders live; a full rebuild is
        // deferred until close and would leave "Scanning…" stuck on screen.
        localServers.onChange = { [weak self] in
            self?.studio.serversChanged()
            guard let self, let item = self.localServersItemRef else { return }
            item.title = self.localServersTitle()
            if let sub = item.submenu { self.populateLocalServersMenu(sub) }
        }
        localServers.scan()

        // Same in-place patch pattern as local servers: discovery and status
        // fetches land while the menu is open, so update the item live.
        tinytosh.onChange = { [weak self] in
            guard let self, let item = self.tinytoshItemRef else { return }
            item.title = self.tinytoshTitle()
            if let sub = item.submenu { self.populateTinytoshMenu(sub) }
        }
        tinytosh.scan()

        waterReminder.store = { [weak self] mutate in self?.updateConfig(mutate) }
        waterReminder.onChange = { [weak self] in self?.rebuildMenu() }
        waterReminder.isBusy = { [weak self] in !(self?.pendingRequests().isEmpty ?? true) }
        waterReminder.load(from: readConfig())

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // The whole status item is one capsule image (see StatusPill).
            button.imagePosition = .imageOnly
            button.image = StatusPill.render(StatusPill.Content(), mark: Self.rocketTemplate())
            button.toolTip = "Agentbar — Stop babysitting the terminal."
        }
        menu.delegate = self
        monitor.start(self)
        statusItem.menu = menu
        rebuildMenu()
        // Event-driven updates: kqueue watches fire the instant the hook writes a
        // pending request or updates state — no fast polling. The hook creates
        // ~/.island/pending lazily, so make sure it exists before attaching.
        try? FileManager.default.createDirectory(atPath: pendingDir, withIntermediateDirectories: true)
        pendingWatcher = DirWatcher(path: pendingDir) { [weak self] in self?.updateStatus() }
        stateWatcher = DirWatcher(path: islandDir) { [weak self] in
            self?.updateStatus()
            self?.rebuildMenu()
        }
        // Slow safety-net tick: catches missed events, re-attaches watchers if the
        // dirs were recreated, and expires stale pending files (>300s). The wide
        // tolerance lets macOS coalesce the wakeup with others (App Nap friendly).
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.pendingWatcher?.refresh()
            self?.stateWatcher?.refresh()
            self?.updateStatus()
        }
        timer?.tolerance = 5
        // Local control bridge (unix socket, owner-only). The hook nudges it
        // after writing state; local tools/agents can ping or query pending
        // requests. Files stay the source of truth — losing the socket only
        // loses immediacy, never data.
        bridge = LocalBridge(path: islandDir + "/bar.sock") { [weak self] line, peer in
            self?.handleBridgeRequest(line, peer: peer) ?? #"{"ok":false,"error":"shutting down"}"#
        }
        updateStatus()
        // Companion browser: restore remembered dock side / width / page, and
        // register the ⌥⌘B toggle (Carbon hotkey — no extra permissions).
        let cfg = readConfig()
        browserPanel.side = DockSide(rawValue: cfg["browserSide"] as? String ?? "") ?? .right
        browserPanel.panelWidth = (cfg["browserWidth"] as? NSNumber).map { CGFloat(truncating: $0) } ?? 420
        browserPanel.lastURL = cfg["browserURL"] as? String ?? ""
        browserPanel.persist = { [weak self] in
            guard let self else { return }
            let p = self.browserPanel
            self.updateConfig {
                $0["browserSide"] = p.side.rawValue
                $0["browserWidth"] = Double(p.panelWidth)
                $0["browserURL"] = p.lastURL
            }
        }
        subscriptionPanel.load = { [weak self] in
            try self?.loadSubscriptions() ?? []
        }
        subscriptionPanel.save = { [weak self] items in
            try self?.saveSubscriptions(items)
        }
        subscriptionPanel.openBillingURL = { [weak self] url in
            guard url.scheme?.lowercased() == "https" else { return }
            self?.browserPanel.open(url: url)
        }
        checkSubscriptionReminders()
        subscriptionCheckTimer = Timer.scheduledTimer(
            withTimeInterval: 24 * 60 * 60, repeats: true
        ) { [weak self] _ in
            self?.checkSubscriptionReminders()
        }
        subscriptionCheckTimer?.tolerance = 60 * 60
        // A 24h timer alone can skip a renewal day (asleep, or drift); once
        // the date passes, normalization rolls to the next period and that
        // reminder is gone. Also check on wake and whenever the day changes.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.checkSubscriptionReminders() }
        NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged, object: nil, queue: .main
        ) { [weak self] _ in self?.checkSubscriptionReminders() }
        browserHotKey = GlobalHotKey(id: 1, keyCode: UInt32(kVK_ANSI_B),
                                     modifiers: UInt32(cmdKey | optionKey)) { [weak self] in
            self?.browserPanel.toggle()
        }
        // Terminal tabs: strip above the frontmost terminal, one tab per window.
        terminalTabs.workspaceProvider = { [weak self] in
            (self?.workspaceRegistry() ?? []).map { (name: $0.name, path: $0.path) }
        }
        terminalTabs.openWorkspace = { [weak self] path in
            guard let self else { return }
            self.runTerminal(command: "cd \(self.quotedForShell(path)); clear")
        }
        terminalTabs.openNewTerminal = { [weak self] in
            self?.runTerminal(command: "clear")
        }
        terminalTabs.persist = { [weak self] in
            guard let self else { return }
            let on = self.terminalTabs.enabled
            self.updateConfig { $0["terminalTabs"] = on }
        }
        tabsHotKey = GlobalHotKey(id: 2, keyCode: UInt32(kVK_ANSI_T),
                                  modifiers: UInt32(cmdKey | optionKey)) { [weak self] in
            self?.terminalTabs.toggle()
        }
        if (cfg["terminalTabs"] as? Bool) == true { terminalTabs.enable() }
        // Studio: Blueberry-style project window (editor, terminals, preview).
        studio.projectsProvider = { [weak self] in
            (self?.workspaceRegistry() ?? []).sorted { $0.lastSeen > $1.lastSeen }.map { (name: $0.name, path: $0.path) }
        }
        studio.serversProvider = { [weak self] in
            (self?.localServers.servers ?? []).flatMap { s in s.ports.map { StudioServer(port: $0, command: s.command, pid: s.pid, cwd: s.cwd) } }
        }
        studio.stopServer = { [weak self] pid in self?.localServers.stop(pid: pid) }
        studio.refreshServers = { [weak self] in self?.localServers.scan() }
        studio.addProject = { [weak self] in self?.addWorkspace() }
        studio.registerProject = { [weak self] path in self?.upsertWorkspace(path: path); self?.rebuildMenu() }
        studio.bootstrap()
        studioHotKey = GlobalHotKey(id: 3, keyCode: UInt32(kVK_ANSI_J),
                                    modifiers: UInt32(cmdKey | optionKey)) { [weak self] in
            self?.studio.toggle()
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.studio.shutdown() }
        // Bookmark strip beside the Agentbar icon — logos scroll when they
        // outgrow the cap. Unlike the dropdown strip (companion browser),
        // menu bar clicks go to the default browser.
        bookmarkStrip.open = { url in NSWorkspace.shared.open(url) }
        bookmarkStrip.remove = { [weak self] name, url in
            self?.confirmRemoveBookmark(name: name, url: url)
        }
        bookmarkStrip.icon = { [weak self] url, size in self?.bookmarkIcon(for: url, size: size) }
        bookmarkStrip.hasIcon = { [weak self] url in
            guard let self, let host = URL(string: url)?.host else { return false }
            return FileManager.default.fileExists(
                atPath: (self.bookmarkIconsDir as NSString).appendingPathComponent("\(host).png"))
        }
        bookmarkStrip.persist = { [weak self] in
            guard let self else { return }
            let on = self.bookmarkStrip.enabled
            self.updateConfig { $0["bookmarkStrip"] = on }
        }
        if (cfg["bookmarkStrip"] as? Bool) ?? true { bookmarkStrip.setEnabled(true) }
        bookmarkStrip.refresh(bookmarkRegistry())
        // Network speedometer beside the handled counter (2s sampling while on).
        // Speed ticks only change the speed text: patch the cached pill and
        // redraw, without re-reading pending/handled state from disk every 2s.
        netSpeed.onUpdate = { [weak self] in
            guard let self else { return }
            self.pillContent.speed = self.netSpeed.text
            self.redrawPill()
        }
        if (cfg["networkSpeed"] as? Bool) ?? true { netSpeed.setEnabled(true) }
        refreshResearchTips()   // refresh arXiv spinner tips if keywords are set (6h throttle)
        syncSpinnerTips()       // push current per-project usage into Claude Code's spinner tips
    }

    // The menu is rebuilt just before it opens; while it stays open, later
    // data refreshes are deferred (menuIsOpen) so rows never shift mid-track.
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        rebuildMenu()
        menuIsOpen = true
        // Fresh server list per open — results patch the item in place.
        localServers.scan()
        tinytosh.scan()
    }
    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        menuIsOpen = false
        if menuNeedsRebuild { menuNeedsRebuild = false; DispatchQueue.main.async { self.rebuildMenu() } }
    }
}
