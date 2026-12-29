import AppKit
import AgentbarCore

extension MenuBarDelegate {
    // MARK: - Menu
    func rebuildMenu() {
        if menuIsOpen { menuNeedsRebuild = true; return }
        menu.removeAllItems()

        let reqs = pendingRequests()
        let recent = recentHistory(12)
        let workspaceItems = workspaces(reqs: reqs, history: recent)

        let appTitle = disabledItem("Agentbar")
        appTitle.attributedTitle = NSAttributedString(
            string: "Agentbar",
            attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ]
        )
        menu.addItem(appTitle)
        menu.addItem(.separator())

        // The permission queue is what Agentbar exists for — it leads the menu.
        // Each pending row is clickable and focuses the terminal that asked.
        if reqs.isEmpty {
            menu.addItem(disabledItem(monitor.waiting > 0 ? "Waiting for input · \(monitor.waiting)" : "No pending requests"))
        } else {
            for r in reqs.prefix(5) {
                let item = NSMenuItem(title: "", action: #selector(focusPendingTerminal(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = r.term
                item.attributedTitle = pendingTitle(r)
                item.toolTip = "\(r.term) — \(r.detail.isEmpty ? r.tool : r.detail)\n\nClick to focus the requesting terminal."
                menu.addItem(item)
            }
        }
        addMonitorItems()
        menu.addItem(lastEncountersItem(recent))
        menu.addItem(.separator())

        // Workspaces — right under the queue, above the usage meter.
        menu.addItem(workspacesMenuItem(workspaceItems: workspaceItems, recent: recent))

        // Local servers — how many localhost dev servers are up, stop from here.
        let serversItem = NSMenuItem(title: localServersTitle(), action: nil, keyEquivalent: "")
        if let img = symbolIcon("server.rack") { serversItem.image = img }
        let serversMenu = NSMenu()
        populateLocalServersMenu(serversMenu)
        serversItem.submenu = serversMenu
        localServersItemRef = serversItem
        menu.addItem(serversItem)

        // Tinytosh — the desk display, discovered over mDNS. Status at a
        // glance, web panel / companion browser / PC bridge one click away.
        let ttItem = NSMenuItem(title: tinytoshTitle(), action: nil, keyEquivalent: "")
        if let img = symbolIcon("display") { ttItem.image = img }
        let ttMenu = NSMenu()
        populateTinytoshMenu(ttMenu)
        ttItem.submenu = ttMenu
        tinytoshItemRef = ttItem
        menu.addItem(ttItem)

        // Studio — one window with editor, terminals and live preview.
        let studioItem = NSMenuItem(title: "Studio", action: #selector(toggleStudio), keyEquivalent: "")
        studioItem.target = self
        studioItem.state = studio.isVisible ? .on : .off
        studioItem.toolTip = "Editor, terminals and live preview per project (⌥⌘J)"
        if let img = symbolIcon("rectangle.split.3x1") { studioItem.image = img }
        menu.addItem(studioItem)

        // Companion browser — docks beside the terminal (Netflix while you code).
        // One stable label + checkmark state; the label never flips wording.
        let browser = NSMenuItem(title: "Companion Browser",
                                 action: #selector(toggleBrowser), keyEquivalent: "")
        browser.target = self
        browser.state = browserPanel.isVisible ? .on : .off
        browser.toolTip = "Dock a browser beside the frontmost terminal (⌥⌘B)"
        if let img = symbolIcon("sidebar.right") { browser.image = img }
        menu.addItem(browser)

        // Terminal tabs — browser-style project tabs across terminal windows.
        let tabs = NSMenuItem(title: "Terminal Tabs", action: #selector(toggleTabs), keyEquivalent: "")
        tabs.target = self
        tabs.state = terminalTabs.enabled ? .on : .off
        if let img = symbolIcon("rectangle.topthird.inset.filled") { tabs.image = img }
        menu.addItem(tabs)

        // Bookmark strip — favicon quick-launch logos beside the Agentbar icon.
        let strip = NSMenuItem(title: "Bookmarks in Menu Bar", action: #selector(toggleBookmarkStrip), keyEquivalent: "")
        strip.target = self
        strip.state = bookmarkStrip.enabled ? .on : .off
        strip.toolTip = "Show bookmark logos beside the Agentbar icon. Scrolls when there are more than fit."
        if let img = symbolIcon("bookmark.fill") { strip.image = img }
        menu.addItem(strip)

        // Network speedometer — live ↓/↑ throughput beside the handled counter.
        // A real switch, not a checkmark, and flipping it keeps the menu open.
        menu.addItem(customItem(networkSpeedToggleRow()))
        if netSpeed.enabled, let totals = NetworkSpeedMonitor.totalsSinceBoot() {
            let row = disabledItem("    ↓ \(NetSpeed.totalCompact(totals.rx)) · ↑ \(NetSpeed.totalCompact(totals.tx)) since boot")
            row.toolTip = "Total data received / sent across all interfaces since the last restart."
            menu.addItem(row)
        }
        menu.addItem(waterReminderMenuItem())
        menu.addItem(.separator())

        // Session usage — context meter plus session / 5h / 7d spend, computed
        // from this session's Claude Code transcript. A placeholder row keeps
        // the section discoverable while the first computation runs.
        addUsageItems()
        // One entry point: Add lives inside the Subscriptions submenu.
        menu.addItem(subscriptionMenuItem())
        menu.addItem(.separator())

        // GitHub contributions — a compact heatmap. When the fetch fails
        // (no gh, offline, bad login) say so instead of vanishing silently.
        if let contrib = contributionsBar() {
            menu.addItem(customItem(contrib))
            menu.addItem(.separator())
        } else if contributionsFetchFailed {
            let hint = disabledItem("GitHub graph unavailable — check `gh auth status`")
            menu.addItem(hint)
            menu.addItem(.separator())
        }

        // X (Twitter) followers — a small stat. Click to set/change the handle.
        let twItem = NSMenuItem(title: twitterDisplay() ?? "Set X (Twitter) Handle…",
                                action: #selector(setTwitterHandle), keyEquivalent: "")
        twItem.target = self
        menu.addItem(twItem)
        menu.addItem(.separator())

        // Research Papers — manage keywords; recent arXiv papers feed Claude Code's
        // spinner tips (replacing the default news headlines).
        menu.addItem(researchMenuItem())
        menu.addItem(.separator())

        // Bookmarks — a horizontal quick-launch strip of dev-tool favicons, right
        // below the Agentbar header. Hover an icon to reveal a minus badge to remove it.
        let bookmarks = bookmarkRegistry()
        menu.addItem(customItem(makeBookmarkBar(bookmarks)))
        menu.addItem(.separator())
        // Keep the menu bar strip in sync — favicon fetches and bookmark
        // edits both funnel through rebuildMenu.
        bookmarkStrip.refresh(bookmarks)

        // Demo/debug affordance — lives with the utilities, not above the queue.
        let test = NSMenuItem(title: "Test Agentbar Prompt", action: #selector(testIsland), keyEquivalent: "")
        test.target = self
        menu.addItem(test)
        menu.addItem(.separator())

        let toggle = NSMenuItem(title: "Show Requesting Terminal", action: #selector(toggleShow), keyEquivalent: "")
        toggle.target = self
        toggle.state = showTerminals ? .on : .off
        toggle.toolTip = "Raise and minimize the requesting terminal window. The permission queue and blink dot always stay visible."
        menu.addItem(toggle)

        let usageTip = NSMenuItem(title: "Show Usage in Terminal", action: #selector(toggleUsageTips), keyEquivalent: "")
        usageTip.target = self
        usageTip.state = usageTipsEnabled ? .on : .off
        usageTip.toolTip = "Show per-project token usage as a Claude Code spinner tip, like the Research Papers tips."
        menu.addItem(usageTip)

        let login = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = loginEnabled() ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())

        // No key equivalents: menu-item shortcuts only fire while the menu is
        // open, so showing ⌘E/⌘P implies global hotkeys that don't exist.
        let export = NSMenuItem(title: "Export Audit Log…", action: #selector(exportAudit), keyEquivalent: "")
        export.target = self
        menu.addItem(export)

        let policy = NSMenuItem(title: "Open Policy File", action: #selector(openPolicy), keyEquivalent: "")
        policy.target = self
        menu.addItem(policy)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Agentbar", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    func addUsageItems() {
        if let u = cachedUsage() {
            menu.addItem(customItem(contextMeter(pct: u.pct, ctx: u.ctx, win: u.win, runningSec: u.runningSec)))
            let cost = disabledItem(u.costLine)
            cost.toolTip = "Session · last 5 hours · last 7 days — as of \(ago(u.computedAt))"
            menu.addItem(cost)

            // Per-project breakdown — context %, tokens, cost, and time per project.
            let projects = cachedProjects()
            if !projects.isEmpty {
                let projItem = NSMenuItem(title: "Per-Project Usage", action: nil, keyEquivalent: "")
                let projMenu = NSMenu()
                for p in projects {
                    let head = clipped("\(p.name) — \(p.pct)% · \(shortTokens(p.ctx))/\(shortTokens(p.win)) tokens", limit: 56)
                    projMenu.addItem(disabledItem(head))
                    projMenu.addItem(disabledItem("    session \(money(p.sessCost)) · 7d \(money(p.cost7d)) · \(fmtDuration(p.runningSec))"))
                }
                projItem.submenu = projMenu
                menu.addItem(projItem)
            }

            if Date().timeIntervalSince1970 - u.computedAt > 60 { computeUsage() }
        } else {
            menu.addItem(disabledItem("Calculating usage…"))
            computeUsage()
        }
    }

    func researchMenuItem() -> NSMenuItem {
        let researchItem = NSMenuItem(title: "Research Papers", action: nil, keyEquivalent: "")
        let researchMenu = NSMenu()
        let addKw = NSMenuItem(title: "Add Keyword…", action: #selector(addResearchKeyword), keyEquivalent: "")
        addKw.target = self
        researchMenu.addItem(addKw)
        let kws = researchKeywords()
        let refreshKw = NSMenuItem(title: "Refresh Now", action: #selector(refreshResearchNow), keyEquivalent: "")
        refreshKw.target = self
        refreshKw.isEnabled = !kws.isEmpty
        researchMenu.addItem(refreshKw)
        researchMenu.addItem(.separator())
        if kws.isEmpty {
            researchMenu.addItem(disabledItem("No keywords yet"))
        } else {
            researchMenu.addItem(disabledItem("Keywords (recent arXiv → tips)"))
            // Direct "Remove 'x'" rows — no single-item submenu three levels deep.
            for kw in kws {
                let rm = NSMenuItem(title: clipped("Remove “\(kw)”", limit: 48),
                                    action: #selector(removeResearchKeyword(_:)), keyEquivalent: "")
                rm.target = self
                rm.representedObject = kw
                researchMenu.addItem(rm)
            }
        }
        researchItem.submenu = researchMenu
        return researchItem
    }

    func waterReminderMenuItem() -> NSMenuItem {
        let w = waterReminder
        // The top-level title carries the answer to "when is the next one?"
        let title = w.enabled
            ? "Water · \(w.todayCount)/\(w.dailyGoal)" + (w.nextDueText.map { " · next \($0)" } ?? "")
            : "Water Reminder · Off"
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let img = symbolIcon(w.enabled ? "drop.fill" : "drop") { item.image = img }
        let submenu = NSMenu()

        let toggle = NSMenuItem(title: w.enabled ? "Reminders On" : "Turn On Reminders",
                                action: #selector(toggleWaterReminder), keyEquivalent: "")
        toggle.target = self
        toggle.state = w.enabled ? .on : .off
        submenu.addItem(toggle)
        if w.enabled, let next = w.nextDueText {
            submenu.addItem(disabledItem("Next reminder \(next)"))
        }
        submenu.addItem(disabledItem("Today: \(w.todayCount) of \(w.dailyGoal) glasses"))
        submenu.addItem(.separator())

        let every = NSMenuItem(title: "Remind Every", action: nil, keyEquivalent: "")
        let everyMenu = NSMenu()
        for minutes in [15, 20, 30, 45, 60, 90, 120] {
            let label = minutes < 60 ? "\(minutes) minutes"
                : (minutes == 60 ? "1 hour" : (minutes % 60 == 0 ? "\(minutes / 60) hours" : "1.5 hours"))
            let choice = NSMenuItem(title: label, action: #selector(setWaterReminderInterval(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = minutes
            choice.state = w.schedule.intervalMinutes == minutes ? .on : .off
            everyMenu.addItem(choice)
        }
        every.submenu = everyMenu
        submenu.addItem(every)

        let hours = NSMenuItem(title: "Active Hours", action: nil, keyEquivalent: "")
        let hoursMenu = NSMenu()
        let windows: [(String, ActiveHours?)] = [
            ("All Day", nil),
            ("8 AM – 8 PM", ActiveHours(start: 8 * 60, end: 20 * 60)),
            ("9 AM – 6 PM", ActiveHours(start: 9 * 60, end: 18 * 60)),
            ("9 AM – 9 PM", ActiveHours(start: 9 * 60, end: 21 * 60)),
            ("10 AM – 10 PM", ActiveHours(start: 10 * 60, end: 22 * 60)),
        ]
        for (label, window) in windows {
            let choice = NSMenuItem(title: label, action: #selector(setWaterActiveHours(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = window.map { [$0.start, $0.end] } ?? []
            choice.state = w.schedule.activeHours == window ? .on : .off
            hoursMenu.addItem(choice)
        }
        hours.submenu = hoursMenu
        submenu.addItem(hours)

        let goal = NSMenuItem(title: "Daily Goal", action: nil, keyEquivalent: "")
        let goalMenu = NSMenu()
        for glasses in [6, 8, 10, 12] {
            let choice = NSMenuItem(title: "\(glasses) glasses", action: #selector(setWaterGoal(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = glasses
            choice.state = w.dailyGoal == glasses ? .on : .off
            goalMenu.addItem(choice)
        }
        goal.submenu = goalMenu
        submenu.addItem(goal)

        submenu.addItem(.separator())
        let logOne = NSMenuItem(title: "Log a Glass", action: #selector(logWaterGlass), keyEquivalent: "")
        logOne.target = self
        submenu.addItem(logOne)
        let test = NSMenuItem(title: "Remind Me Now", action: #selector(showWaterReminderNow), keyEquivalent: "")
        test.target = self
        submenu.addItem(test)
        if w.todayCount > 0 {
            let reset = NSMenuItem(title: "Reset Today", action: #selector(resetWaterToday), keyEquivalent: "")
            reset.target = self
            submenu.addItem(reset)
        }
        item.submenu = submenu
        return item
    }

    @objc func toggleWaterReminder() { waterReminder.setEnabled(!waterReminder.enabled) }

    @objc func setWaterReminderInterval(_ sender: NSMenuItem) {
        guard let minutes = sender.representedObject as? Int else { return }
        waterReminder.setInterval(minutes)
    }

    @objc func setWaterActiveHours(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Int] else { return }
        waterReminder.setActiveHours(pair.count == 2 ? ActiveHours(start: pair[0], end: pair[1]) : nil)
    }

    @objc func setWaterGoal(_ sender: NSMenuItem) {
        guard let goal = sender.representedObject as? Int else { return }
        waterReminder.setGoal(goal)
    }

    @objc func logWaterGlass() { waterReminder.logGlass() }
    @objc func resetWaterToday() { waterReminder.resetToday() }

    @objc func showWaterReminderNow() { waterReminder.showNow() }

    // Risk-colored pending row: colored badge + project/tool, full detail in
    // the tooltip (a 58-char clip is unreadable for exactly the commands that
    // need reading).
    func pendingTitle(_ r: Req) -> NSAttributedString {
        let s = NSMutableAttributedString()
        s.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: colorForRisk(r.risk)]))
        s.append(NSAttributedString(string: clipped("\(r.project) — \(r.tool)", limit: 44),
                                    attributes: [.foregroundColor: NSColor.labelColor]))
        let detail = r.detail.isEmpty ? r.term : r.detail
        s.append(NSAttributedString(string: "\n    " + clipped(detail, limit: 72),
                                    attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                                                 .font: NSFont.menuFont(ofSize: 11)]))
        return s
    }

    func lastEncountersItem(_ recent: [Hist]) -> NSMenuItem {
        let recentItem = NSMenuItem(title: "Last Encounters", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu()
        let visibleRecent = Array(recent.prefix(4))
        if visibleRecent.isEmpty {
            recentMenu.addItem(disabledItem("Nothing handled yet"))
        } else {
            for h in visibleRecent {
                let rule = h.ruleId.isEmpty ? "" : " · \(h.ruleId)"
                let title = clipped("\(outcomeMark(h.outcome))  \(h.project) - \(h.tool)", limit: 54)
                let detail = clipped("    \(h.agent)\(rule) - \(ago(h.time))", limit: 58)
                recentMenu.addItem(disabledItem(title))
                recentMenu.addItem(disabledItem(detail))
            }
        }
        recentItem.submenu = recentMenu
        return recentItem
    }

    // Clicking a pending request focuses the terminal app that is asking —
    // the queue is actionable, not a grayed-out list.
    @objc func focusPendingTerminal(_ sender: Any) {
        guard let term = (sender as? NSMenuItem)?.representedObject as? String else { return }
        let app = NSWorkspace.shared.runningApplications.first {
            ($0.localizedName ?? "") == term || ($0.localizedName ?? "").hasPrefix(term)
        }
        app?.activate(options: [.activateIgnoringOtherApps])
    }

    func subscriptionMenuItem() -> NSMenuItem {
        let root = NSMenuItem(title: "Subscriptions", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        do {
            let items = try loadSubscriptions()
            let monthly = SubscriptionMath.monthlyEquivalentCents(items)
            let annual = SubscriptionMath.annualizedCents(items)
            submenu.addItem(disabledItem("Recurring \(usdCents(monthly)) / month"))
            submenu.addItem(disabledItem("Annualized recurring \(usdCents(Decimal(annual))) / year"))
            let claude = cachedCalendarMonthCost().map(money) ?? "—"
            submenu.addItem(disabledItem("Claude this month \(claude)"))
            submenu.addItem(.separator())
            let upcoming = SubscriptionMath.upcoming(items, limit: 3)
            if upcoming.isEmpty {
                submenu.addItem(disabledItem("No upcoming renewals"))
            } else {
                for item in upcoming {
                    submenu.addItem(disabledItem(
                        "\(item.name) · \(usdIntegerCents(item.amountCents)) · \(relativeRenewal(item.nextRenewal))"
                    ))
                }
            }
        } catch {
            submenu.addItem(disabledItem("Could not read subscriptions"))
            let reveal = NSMenuItem(title: "Reveal Data File", action: #selector(revealSubscriptionsFile), keyEquivalent: "")
            reveal.target = self
            submenu.addItem(reveal)
        }
        submenu.addItem(.separator())
        // Add lives here too — one Subscriptions entry point in the top menu.
        let add = NSMenuItem(title: "Add Subscription…", action: #selector(addSubscription), keyEquivalent: "")
        add.target = self
        submenu.addItem(add)
        let manage = NSMenuItem(title: "Manage Subscriptions…", action: #selector(showSubscriptions), keyEquivalent: "")
        manage.target = self
        submenu.addItem(manage)
        root.submenu = submenu
        return root
    }

    /// The "Workspaces" row: inline ＋ (add) and GitHub (clone) buttons plus a
    /// chevron; its submenu is the recent-workspace list.
    func workspacesMenuItem(workspaceItems: [Workspace], recent: [Hist]) -> NSMenuItem {
        let workspacesItem = NSMenuItem(title: "Workspaces", action: nil, keyEquivalent: "")
        workspacesItem.view = WorkspacesRowView(
            width: 320,
            folder: symbolIcon("folder"),
            add: symbolIcon("plus"),
            github: MenuBarDelegate.githubMark,
            play: symbolIcon("play.fill"),
            chevron: symbolIcon("chevron.right"),
            onAdd: { [weak self] in self?.menu.cancelTracking(); DispatchQueue.main.async { self?.addWorkspace() } },
            onClone: { [weak self] in self?.menu.cancelTracking(); DispatchQueue.main.async { self?.cloneRepository() } },
            onTerminal: { [weak self] in self?.menu.cancelTracking(); DispatchQueue.main.async { self?.openTerminalPanel() } }
        )
        let workspacesMenu = NSMenu()

        let addExisting = NSMenuItem(title: "Add Existing Folder…",
                                     action: #selector(addWorkspace), keyEquivalent: "")
        addExisting.target = self
        addExisting.image = symbolIcon("folder.badge.plus")
        workspacesMenu.addItem(addExisting)

        let clone = NSMenuItem(title: "Clone Repository…",
                               action: #selector(cloneRepository), keyEquivalent: "")
        clone.target = self
        clone.image = MenuBarDelegate.githubMark
        workspacesMenu.addItem(clone)
        workspacesMenu.addItem(.separator())

        if workspaceItems.isEmpty {
            workspacesMenu.addItem(disabledItem("No recent workspaces"))
        } else {
            for workspace in workspaceItems.prefix(8) {
                let item = NSMenuItem(title: clipped(workspace.name, limit: 44), action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                let openStudio = NSMenuItem(title: "Open in Studio", action: #selector(openWorkspaceStudio(_:)), keyEquivalent: "")
                openStudio.target = self
                openStudio.representedObject = workspace.path
                submenu.addItem(openStudio)
                let openTerminal = NSMenuItem(title: "Open in Terminal", action: #selector(openWorkspaceTerminal(_:)), keyEquivalent: "")
                openTerminal.target = self
                openTerminal.representedObject = workspace.path
                submenu.addItem(openTerminal)

                let runProject = NSMenuItem(title: "Run Project", action: #selector(runWorkspaceProject(_:)), keyEquivalent: "")
                runProject.target = self
                runProject.representedObject = workspace.path
                submenu.addItem(runProject)

                let openFolder = NSMenuItem(title: "Reveal in Finder", action: #selector(openWorkspaceFolder(_:)), keyEquivalent: "")
                openFolder.target = self
                openFolder.representedObject = workspace.path
                submenu.addItem(openFolder)

                if let encounter = recent.first(where: { $0.cwd == workspace.path && !$0.gitBase.isEmpty }) {
                    let review = NSMenuItem(title: "Review Changes", action: #selector(reviewChanges(_:)), keyEquivalent: "")
                    review.target = self
                    review.representedObject = [
                        "path": workspace.path,
                        "base": encounter.gitBase,
                        "project": workspace.name,
                        "request": encounter.detail.isEmpty ? encounter.tool : encounter.detail
                    ]
                    submenu.addItem(review)
                }

                submenu.addItem(.separator())

                let copyPath = NSMenuItem(title: "Copy Path", action: #selector(copyWorkspacePath(_:)), keyEquivalent: "")
                copyPath.target = self
                copyPath.representedObject = workspace.path
                submenu.addItem(copyPath)

                let remove = NSMenuItem(title: "Remove from Workspaces", action: #selector(removeWorkspace(_:)), keyEquivalent: "")
                remove.target = self
                remove.representedObject = workspace.path
                submenu.addItem(remove)

                item.submenu = submenu
                workspacesMenu.addItem(item)
            }
        }
        workspacesItem.submenu = workspacesMenu
        return workspacesItem
    }

    func updateStatus() {
        guard let button = statusItem.button else { return }
        let n = max(monitor.waiting, pendingRequests().count)
        let handled = readCount()
        setAttentionTimers(active: n > 0)
        var content = StatusPill.Content(bob: pillContent.bob)
        if n > 0 { content.pendingDot = blinkOn }
        if handled > 0 { content.count = String(handled) }
        if netSpeed.enabled, let speed = netSpeed.text { content.speed = speed }
        pillContent = content
        redrawPill()
        button.toolTip = n > 0
            ? "Agentbar — \(n) requesting · \(handled) handled"
            : "Agentbar — \(handled) handled"
    }

    /// The blink and dino-bob timers exist only while a request is waiting, so an
    /// idle Agentbar schedules zero timer wakeups beyond the 15s safety net.
    func setAttentionTimers(active: Bool) {
        if active {
            if blinkTimer == nil {
                let t = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    self?.blinkOn.toggle()
                    self?.updateStatus()
                }
                t.tolerance = 0.1
                blinkTimer = t
            }
            if animTimer == nil {
                let t = Timer.scheduledTimer(withTimeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
                    self?.animateIcon()
                }
                t.tolerance = 0.02
                animTimer = t
            }
        } else {
            blinkOn = false
            blinkTimer?.invalidate(); blinkTimer = nil
            if animTimer != nil {
                animTimer?.invalidate(); animTimer = nil
                animPhase = 0
                pillContent.bob = 0   // rest the dino
            }
        }
    }
}
