// TerminalTabs.swift — browser-style tabs for terminals.
//
// A slim strip attached to the top edge of the frontmost terminal window:
// one tab per open terminal window (labeled by project), then dimmed tabs for
// recent workspaces with no open window (click → open in Terminal).
//
// Design: docs/superpowers/specs/2026-07-03-terminal-tabs-design.md
// Event-driven throughout: NSWorkspace activation notifications + AX app/window
// observers keep the strip fresh — no timers, no polling.

import AppKit
import ApplicationServices
import AgentbarCore

final class TerminalTabsController: NSObject {
    private(set) var enabled = false
    /// main.swift wires these: recent workspaces (name, path), "open a
    /// terminal at path", and "open a fresh terminal" (the + button).
    var workspaceProvider: () -> [(name: String, path: String)] = { [] }
    var openWorkspace: (String) -> Void = { _ in }
    var openNewTerminal: () -> Void = {}
    var persist: (() -> Void)?

    private var panel: NSPanel?
    private var follower: AXWindowFollower?
    private var trackedWindow: AXUIElement?
    private var appObservers: [pid_t: AXAppObserver] = [:]
    private var workspaceNoteTokens: [NSObjectProtocol] = []
    private var windows: [TermWindow] = []

    /// The shared frame all tabs live in — browser-tab semantics: ONE fixed
    /// slot on screen. Any terminal window that comes forward is pulled into
    /// it (new windows, tab clicks, direct window clicks alike); the previous
    /// window stays alive exactly behind. The slot itself moves only when the
    /// user drags/resizes the top window (tracked by the follower).
    private var slotFrame: CGRect? {
        didSet { if slotFrame != oldValue { moveAttempts = [:] } }
    }
    /// Moves issued per window toward the current slot. Terminal/iTerm snap
    /// to their character grid and apps enforce minimum sizes, so some
    /// windows can never land within approxEqual of the slot; without a cap
    /// the settle pass re-ran every 0.6s forever (AX + CGWindowList churn).
    private var moveAttempts: [CGWindowID: Int] = [:]
    private let maxMoveAttempts = 3

    /// Move `ax` toward the slot unless it already gave up converging.
    /// Returns true when a move was issued.
    private func moveIntoSlot(_ ax: AXUIElement, id: CGWindowID, slot: CGRect) -> Bool {
        let n = moveAttempts[id, default: 0]
        guard n < maxMoveAttempts else { return false }
        moveAttempts[id] = n + 1
        AXWindows.setFrame(ax, to: slot)
        return true
    }

    private let stripHeight: CGFloat = 36    // the title-bar band the strip overlays
    private let trafficLightInset: CGFloat = 78

    /// For the bridge `diag` op — what the controller believes the slot is.
    var slotDescription: String { slotFrame.map { "\($0)" } ?? "nil" }

    /// Tolerant frame comparison — apps clamp sizes and report frames a few
    /// points off; exact equality made the slot logic fight itself.
    static func approxEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 3) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    /// slotFrame outlives displays: a monitor can unplug, or a window can
    /// open on another screen, after the slot was captured. Applying a stale
    /// slot would teleport windows across monitors or off-screen, so before
    /// every application check the slot still lies on SOME current screen
    /// AND on the same screen as the window it's about to move; otherwise
    /// re-teach the slot from that window's own frame (move the slot to the
    /// window, never yank the window to the slot).
    private func revalidateSlot(against windowBounds: CGRect) {
        guard let slot = slotFrame else { return }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let slotAppKit = DockGeometry.appKitRect(fromCG: slot, primaryScreenHeight: primaryH)
        let winAppKit = DockGeometry.appKitRect(fromCG: windowBounds, primaryScreenHeight: primaryH)
        let slotScreen = NSScreen.screens.first { $0.frame.intersects(slotAppKit) }
        let winScreen = NSScreen.screens.first { $0.frame.intersects(winAppKit) }
        if slotScreen == nil || (winScreen != nil && slotScreen !== winScreen) {
            slotFrame = windowBounds
        }
    }

    // MARK: - Public entry points

    func toggle() { enabled ? disable() : enable() }

    func enable() {
        guard !enabled else { return }
        enabled = true
        persist?()
        // Accessibility is the whole feature — without it the strip can't
        // see, move, or raise windows, and the toggle would look on while
        // being silently dead. Ask via the system prompt AND say so
        // ourselves, once per enable attempt (enable() runs once per
        // toggle-on, so refreshes never re-nag).
        if !AXIsProcessTrusted() {
            _ = AXIsProcessTrustedWithOptions(
                [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            warnAccessibilityMissing()
        } else if AXWindows.terminalWindows().isEmpty {
            // Permission is fine but there's nothing to attach to — tell the
            // user the toggle worked instead of showing nothing at all.
            notifyWaitingForTerminal()
        }
        installWorkspaceObservers()
        refreshAppObservers()
        attachToFrontmost()
    }

    /// One-time alert when tabs are enabled without the Accessibility grant.
    private func warnAccessibilityMissing() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Terminal Tabs needs Accessibility access"
        alert.informativeText = "Grant Agentbar access in System Settings → Privacy & Security "
            + "→ Accessibility, then toggle Terminal Tabs again. Without it the strip "
            + "cannot see or manage terminal windows."
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// One-time note when tabs are enabled with zero terminal windows open —
    /// the strip only ever appears above a terminal, so say when it will.
    private func notifyWaitingForTerminal() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Terminal Tabs is on"
        alert.informativeText = "No terminal windows are open right now — the tab strip "
            + "will appear above your terminal as soon as one opens."
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func disable() {
        guard enabled else { return }
        enabled = false
        persist?()
        stopFollowing()
        for token in workspaceNoteTokens { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        workspaceNoteTokens = []
        appObservers.values.forEach { $0.stop() }
        appObservers = [:]
        panel?.orderOut(nil)
    }

    // MARK: - Event wiring (no polling)

    private func installWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let onActivate = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                            object: nil, queue: .main) { [weak self] note in
            guard let self, self.enabled else { return }
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if TerminalApps.isTerminal(app) {
                self.attachToFrontmost()
            } else if app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                // Tabs belong to the terminal — hide when it isn't up front.
                self.panel?.orderOut(nil)
            }
        }
        let onLaunch = center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                          object: nil, queue: .main) { [weak self] _ in
            self?.refreshAppObservers()
        }
        let onQuit = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            guard let self, self.enabled else { return }
            self.refreshAppObservers()
            self.attachToFrontmost()
        }
        workspaceNoteTokens = [onActivate, onLaunch, onQuit]
    }

    /// One AX observer per running terminal app: window created / focus moved
    /// within the app both mean the tab list may be stale.
    private func refreshAppObservers() {
        guard enabled, AXIsProcessTrusted() else { return }
        let running = NSWorkspace.shared.runningApplications.filter(TerminalApps.isTerminal(_:))
        let pids = Set(running.map(\.processIdentifier))
        for (pid, obs) in appObservers where !pids.contains(pid) {
            obs.stop()
            appObservers[pid] = nil
        }
        for pid in pids where appObservers[pid] == nil {
            appObservers[pid] = AXAppObserver(pid: pid) { [weak self] note, element in
                guard let self, self.enabled else { return }
                // A brand-new window is a new tab: pull it into the slot right
                // now, using the element the event hands us — no window-list
                // ordering races. The window may be on a different display
                // than the slot (or the slot's display may be gone), so
                // revalidate before pulling it in.
                if note == kAXWindowCreatedNotification {
                    if let f = AXWindows.frame(element) { self.revalidateSlot(against: f) }
                    if let slot = self.slotFrame { AXWindows.setFrame(element, to: slot) }
                }
                self.attachToFrontmost()
                self.scheduleSettleCheck()
            }
        }
    }

    /// One-shot re-check shortly after window churn: AX moves apply lazily and
    /// CGWindowList ordering lags right after creation/raising, so a single
    /// delayed pass lets everything converge on the slot. Deduplicated —
    /// never a recurring timer.
    private var settleScheduled = false
    private func scheduleSettleCheck() {
        guard !settleScheduled else { return }
        settleScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.settleScheduled = false
            self?.attachToFrontmost()
        }
    }

    // MARK: - Attach + layout

    private func attachToFrontmost() {
        guard enabled else { return }
        guard var front = AXWindows.frontmost() else {
            windows = []
            panel?.orderOut(nil)
            stopFollowing()
            return
        }
        // Browser-tab rule: whatever terminal window comes forward joins the
        // slot. First window establishes it; every later window — spawned by
        // a workspace tab, the + button, or clicked directly — is pulled in.
        if slotFrame == nil { slotFrame = front.bounds }
        revalidateSlot(against: front.bounds)
        if let slot = slotFrame, !Self.approxEqual(front.bounds, slot), let ax = front.axWindow,
           moveIntoSlot(ax, id: front.windowID, slot: slot) {
            // Re-read post-move bounds — by identity, not position 0.
            if let updated = AXWindows.terminalWindows()
                .first(where: { $0.windowID == front.windowID }) { front = updated }
            // AX applies frames lazily — if the window hasn't landed yet, a
            // settle pass converges it. The slot itself NEVER re-teaches here;
            // only a move of the top window (tracked by the follower) or a
            // stale-display revalidation moves it.
            if !Self.approxEqual(front.bounds, slot) { scheduleSettleCheck() }
        }
        // Tabs mean ONE window's worth of screen: every open terminal joins
        // the slot, not just the ones that have been front. Without this,
        // windows opened before tabs were enabled (or never clicked since)
        // stay scattered and the strip reads as a label, not as tabs.
        adoptAllIntoSlot(exceptID: front.windowID)
        // Tabs keep a STABLE order like a browser: CG z-order reshuffles on
        // every raise, and rendering it made the clicked tab jump to the
        // front of the strip each switch. New windows append at the end;
        // closed ones drop out; existing ones never move.
        windows = stableOrder(AXWindows.terminalWindows())
        // The strip lives at the SLOT — never at a window that hasn't landed
        // yet, or it would visibly chase in-flight windows around the screen.
        place(aboveTerminalCG: slotFrame ?? front.bounds)
        rebuildTabs(active: front)
        stopFollowing()
        if let win = front.axWindow {
            trackedWindow = win
            follower = AXWindowFollower(
                pid: front.pid, window: win,
                onChange: { [weak self] in
                    guard let self, let win = self.trackedWindow,
                          let f = AXWindows.frame(win) else { return }
                    // ANY move of the top window — user drag, window-manager
                    // hotkey (Rectangle & co), the zoom button, AppleScript,
                    // macOS restore — moves the whole tab group: the slot
                    // follows the window. Snapping "programmatic" moves back
                    // fought the user's window management (moves without the
                    // mouse button held are usually still deliberate), and
                    // genuinely programmatic moves are rare and harmless to
                    // follow.
                    self.slotFrame = f
                    self.place(aboveTerminalCG: f)
                    // The windows stacked beneath follow the group to the new
                    // slot — via the deduplicated settle pass, not inline, so
                    // a live drag isn't issuing N AX moves per mouse event.
                    self.scheduleSettleCheck()
                },
                onDestroyed: { [weak self] in self?.attachToFrontmost() })
        }
    }

    /// Pull every open terminal window into the slot so the group occupies a
    /// single window's frame — the tab strip is then the only way to tell
    /// them apart, which is exactly the point. Skips windows already in
    /// place (approxEqual) and windows with no AX handle (nothing we can
    /// move). Windows on a DIFFERENT display than the slot are left alone:
    /// a second terminal deliberately parked on another monitor is a layout,
    /// not a stray, and yanking it across screens would fight the user.
    private func adoptAllIntoSlot(exceptID: CGWindowID) {
        guard let slot = slotFrame else { return }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let slotAppKit = DockGeometry.appKitRect(fromCG: slot, primaryScreenHeight: primaryH)
        let slotScreen = NSScreen.screens.first { $0.frame.intersects(slotAppKit) }
        var moved = false
        for w in AXWindows.terminalWindows() where w.windowID != exceptID {   // front handled by caller
            guard let ax = w.axWindow, !Self.approxEqual(w.bounds, slot) else { continue }
            let winAppKit = DockGeometry.appKitRect(fromCG: w.bounds, primaryScreenHeight: primaryH)
            let winScreen = NSScreen.screens.first { $0.frame.intersects(winAppKit) }
            if let slotScreen, let winScreen, slotScreen !== winScreen { continue }
            if moveIntoSlot(ax, id: w.windowID, slot: slot) { moved = true }
        }
        if moved { scheduleSettleCheck() }   // AX applies frames lazily
    }

    /// Persistent strip order by CGWindowID: append new windows at the end,
    /// drop closed ones, never reorder survivors.
    private var tabOrder: [CGWindowID] = []
    private func stableOrder(_ list: [TermWindow]) -> [TermWindow] {
        tabOrder.removeAll { id in !list.contains { $0.windowID == id } }
        for w in list where !tabOrder.contains(w.windowID) { tabOrder.append(w.windowID) }
        return tabOrder.compactMap { id in list.first { $0.windowID == id } }
    }

    /// Browser-tab switch: move the chosen window into the shared slot, then
    /// bring it forward. The previous window is left untouched directly
    /// beneath — still running, one tab-click away.
    private func swap(to window: TermWindow) {
        var target = window
        // Tab closures capture a snapshot; if its AX handle is missing,
        // re-resolve by CGWindowID against the live window list — the one
        // identity that survives slotting (bounds are shared by design, and
        // titles can collide across same-project windows). No match → the
        // window is gone: refresh the strip so the user sees reality
        // instead of a no-op click.
        if target.axWindow == nil {
            guard let match = AXWindows.terminalWindows().first(where: {
                $0.windowID == window.windowID && $0.axWindow != nil
            }) else {
                attachToFrontmost()
                return
            }
            target = match
        }
        revalidateSlot(against: target.bounds)
        if let slot = slotFrame, let ax = target.axWindow {
            if !Self.approxEqual(target.bounds, slot) { AXWindows.setFrame(ax, to: slot) }
            // Verify the move landed; some apps apply position/size lazily.
            if let f = AXWindows.frame(ax), !Self.approxEqual(f, slot) {
                AXWindows.setFrame(ax, to: slot)
            }
        }
        AXWindows.raise(target, activate: true)   // explicit user action — focus follows
        // AX focus/activation events re-attach the strip; this covers the
        // same-app case where no activation notification fires.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.attachToFrontmost()
        }
    }

    private func place(aboveTerminalCG termCG: CGRect) {
        let p = ensurePanel()
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let termAppKit = DockGeometry.appKitRect(fromCG: termCG, primaryScreenHeight: primaryH)
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(termAppKit) }) ?? NSScreen.main else { return }
        let visibleCG = DockGeometry.cgRect(fromAppKit: screen.visibleFrame, primaryScreenHeight: primaryH)
        guard let stripCG = DockGeometry.tabStripFrame(terminal: termCG, visibleScreen: visibleCG,
                                                       height: stripHeight, leftInset: trafficLightInset) else {
            // Native fullscreen (or a window flush with the screen top):
            // there is no band the strip can occupy without permanently
            // covering the terminal's first text rows — hide it entirely.
            // A hidden strip beats hidden shell output.
            p.orderOut(nil)
            return
        }
        p.setFrame(DockGeometry.appKitRect(fromCG: stripCG, primaryScreenHeight: primaryH), display: true)
        p.orderFrontRegardless()
    }

    private func ensurePanel() -> NSPanel {
        if let p = panel { return p }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: stripHeight),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = .floating
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]

        // A real background: vibrancy material keeps the tab labels readable
        // regardless of the terminal theme or system appearance (a clear panel
        // made dark-on-dark text invisible). Top corners rounded; the bottom
        // edge sits flush on the terminal so it reads as attached.
        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 600, height: stripHeight))
        effect.autoresizingMask = [.width, .height]
        effect.material = .menu
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 8
        effect.layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        effect.layer?.masksToBounds = true
        p.contentView = effect
        panel = p
        return p
    }

    // MARK: - Tabs

    /// Project label for a window, parsed from the terminal's title segments
    /// (Terminal.app: "cwd — user@host — path — shell — cols×rows"; other
    /// terminals are similar). Preference order: an explicit path segment's
    /// folder name (the strongest project signal), then the SECOND meaningful
    /// segment (session titles like "✳ Open agentbar project" live there — the
    /// first segment is the cwd folder name, which for windows launched from
    /// home is the user's home folder and labeled every tab identically),
    /// then whatever's left. Rendering the raw title never works: tabs
    /// truncate the tail, so every label collapsed to the shared prefix.
    static func tabLabel(title: String, appName: String) -> String {
        guard !title.isEmpty else { return appName }
        let procWords: Set<String> = ["zsh", "bash", "fish", "sh", "tcsh", "login", "ssh",
                                      "caffeinate", "node", "claude", "python", "python3"]
        func isNoise(_ s: String) -> Bool {
            if s.range(of: #"^\d+\s*[×x]\s*\d+$"#, options: .regularExpression) != nil { return true }
            if s.contains("@") { return true }   // user@host
            // Process chains like "-zsh" or "caffeinate ◂ claude".
            let words = s.split(whereSeparator: { $0 == " " || $0 == "◂" || $0 == "‹" })
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-")).lowercased() }
                .filter { !$0.isEmpty }
            return !words.isEmpty && words.allSatisfy { procWords.contains($0) }
        }
        let segs = title.components(separatedBy: " — ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !isNoise($0) }
        // A path segment names the project directly ("~/agentbar" → "agentbar";
        // a bare "~" stays "~" — an honest label for a home shell).
        if let path = segs.first(where: { $0.hasPrefix("~") || $0.hasPrefix("/") }) {
            let name = (path as NSString).lastPathComponent
            if !name.isEmpty { return name }
        }
        let pick = segs.count >= 2 ? segs[1] : (segs.first ?? appName)
        // Strip a leading status glyph ("✳ Open agentbar project").
        if let idx = pick.firstIndex(where: { $0.isLetter || $0.isNumber }) {
            return String(pick[idx...])
        }
        return pick
    }

    // Warp-style tabs living in the title bar: the active tab is a rounded
    // pill with a ✕, inactive tabs are plain text, then a + for a new tab and
    // dimmed recent workspaces.

    /// Snapshot of what the strip renders, for change detection: tearing
    /// down and rebuilding every subview on each activation/AX event/settle
    /// pass flickered visibly, so rebuildTabs compares against the last
    /// model (plus the strip width) and skips the rebuild when nothing the
    /// user can see has changed.
    private struct TabModel: Equatable {
        /// Part of equality so the strip rebuilds (and its click/✕ closures
        /// re-bind) when windows change behind unchanged titles. 0 for
        /// workspace tabs.
        var windowID: CGWindowID = 0
        let title: String
        let dimmed: Bool
        let isActive: Bool
    }
    private var lastModel: [TabModel] = []
    private var lastStripWidth: CGFloat = 0

    private func rebuildTabs(active: TermWindow) {
        guard let content = panel?.contentView else { return }
        let workspaces = workspaceProvider()

        // The active tab is the terminal app's AX-focused window, compared
        // by AX identity (CFEqual). Bounds can't distinguish slotted windows
        // — they all share slotFrame, so a bounds comparison marked every
        // same-app tab active and let its ✕ close the wrong window. Without
        // AX identity, fall back to CG identity against the frontmost window
        // (tab order is stable, so "index 0" is NOT the front).
        let focusedAX = AXWindows.focusedWindow(pid: active.pid)
        func isActiveWindow(_ w: TermWindow) -> Bool {
            if let focusedAX, let ax = w.axWindow {
                return w.pid == active.pid && CFEqual(ax, focusedAX)
            }
            return w.windowID == active.windowID
        }

        let windowModels: [TabModel] = windows.map { w in
            TabModel(windowID: w.windowID, title: Self.tabLabel(title: w.title, appName: w.appName),
                     dimmed: false, isActive: isActiveWindow(w))
        }
        // Closed-workspace tabs open a NEW terminal — say so with a "+"
        // prefix (and a tooltip below); one label-color step of dimming was
        // indistinguishable from an open-window tab on vibrancy. A workspace
        // counts as open when its name appears in any window TITLE (labels
        // are parsed fragments and no longer reliably contain it).
        let openTitles = windows.map { $0.title.lowercased() }
        let closedWorkspaces = Array(workspaces.filter { ws in
            let n = ws.name.lowercased()
            return !openTitles.contains { $0.contains(n) }
        }.prefix(4))
        let workspaceModels = closedWorkspaces.map { TabModel(title: "+ \($0.name)", dimmed: true, isActive: false) }

        let model = windowModels + workspaceModels
        if model == lastModel, abs(content.bounds.width - lastStripWidth) < 1 { return }
        lastModel = model
        lastStripWidth = content.bounds.width

        content.subviews.forEach { $0.removeFromSuperview() }

        var x: CGFloat = 4
        let maxTabWidth: CGFloat = 170
        let minTabWidth: CGFloat = 64    // below this, titles are unreadable anyway
        let closeButtonW: CGFloat = 20
        let tabGap: CGFloat = 6
        let tabH = stripHeight - 10
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)

        func addTab(model m: TabModel, width: CGFloat, toolTip: String? = nil,
                    onClick: @escaping () -> Void, onClose: (() -> Void)? = nil) {
            let textW = width - (onClose != nil ? closeButtonW : 0)

            let tab = NSView(frame: NSRect(x: x, y: (stripHeight - tabH) / 2, width: width, height: tabH))
            tab.wantsLayer = true
            if m.isActive {
                // Elevated pill, like the screenshot's active tab.
                tab.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
                tab.layer?.cornerRadius = 6
            }

            let b = TabButton(frame: NSRect(x: 0, y: 0, width: textW, height: tabH))
            b.title = m.title
            b.font = font
            b.isBordered = false
            b.bezelStyle = .shadowlessSquare
            b.lineBreakMode = .byTruncatingTail
            b.contentTintColor = m.dimmed ? .tertiaryLabelColor
                : (m.isActive ? .labelColor : .secondaryLabelColor)
            b.setAccessibilityLabel(m.title)
            if let toolTip { b.toolTip = toolTip }
            b.onClick = onClick
            tab.addSubview(b)

            if let onClose {
                // The ✕ gets its own 20pt slot BESIDE the label — the old
                // 18pt glyph overlapped the text and was a fiddly target.
                // TabButton supplies the hover highlight; the explicit
                // accessibility label gives VoiceOver a real name.
                let close = TabButton(frame: NSRect(x: textW, y: (tabH - 20) / 2, width: closeButtonW, height: 20))
                close.title = "✕"
                close.font = .systemFont(ofSize: 10, weight: .medium)
                close.isBordered = false
                close.bezelStyle = .shadowlessSquare
                close.contentTintColor = .secondaryLabelColor
                close.toolTip = "Close this terminal window"
                close.setAccessibilityLabel("Close tab")
                close.onClick = onClose
                tab.addSubview(close)
            }

            content.addSubview(tab)
            x += width + tabGap
        }

        // Window tabs shrink to fit, never silently drop: natural widths
        // first; on overflow scale everything down to a shared floor
        // (minTabWidth); if even minimum-width tabs can't fit, draw as many
        // as possible and end with a dim "+N" counter so the user knows how
        // many windows are hidden.
        let available = content.bounds.width - 40   // keep room for the + button
        var widths = windowModels.map { m -> CGFloat in
            let textW = min(maxTabWidth, (m.title as NSString)
                .size(withAttributes: [.font: font]).width + 24)
            return textW + (m.isActive ? closeButtonW : 0)
        }
        let gaps = tabGap * CGFloat(widths.count)
        if widths.reduce(0, +) + gaps > available - x {
            let scale = max(0, available - x - gaps) / max(1, widths.reduce(0, +))
            widths = widths.map { max(minTabWidth, $0 * scale) }
        }
        let overflowW: CGFloat = 44          // room reserved for the "+N" counter
        var visibleWindowTabs = widths.count
        if widths.reduce(0, +) + gaps > available - x {
            visibleWindowTabs = 0
            var used = x + overflowW
            for wdt in widths {
                guard used + wdt + tabGap <= available else { break }
                used += wdt + tabGap
                visibleWindowTabs += 1
            }
        }

        for i in 0..<visibleWindowTabs {
            let w = windows[i]
            let m = windowModels[i]
            addTab(model: m, width: widths[i],
                   onClick: { [weak self] in self?.swap(to: w) },
                   onClose: m.isActive ? { AXWindows.close(w) } : nil)
        }
        if visibleWindowTabs < windowModels.count {
            let hidden = windowModels.count - visibleWindowTabs
            let more = NSTextField(labelWithString: "+\(hidden)")
            more.font = font
            more.textColor = .tertiaryLabelColor
            more.frame = NSRect(x: x, y: (stripHeight - 16) / 2, width: overflowW - tabGap, height: 16)
            more.toolTip = "\(hidden) more terminal window\(hidden == 1 ? "" : "s")"
            content.addSubview(more)
            x += overflowW
        }

        // "+" — new terminal, adopted straight into the slot like a new tab.
        let plus = TabButton(frame: NSRect(x: x + 2, y: (stripHeight - 22) / 2, width: 24, height: 22))
        plus.title = "+"
        plus.font = .systemFont(ofSize: 14, weight: .regular)
        plus.isBordered = false
        plus.bezelStyle = .shadowlessSquare
        plus.contentTintColor = .secondaryLabelColor
        plus.toolTip = "New terminal here"
        plus.setAccessibilityLabel("New terminal")
        plus.onClick = { [weak self] in self?.openNewTerminal() }
        content.addSubview(plus)
        x += 32

        // Dimmed recent workspaces with no open window — one click opens a
        // NEW terminal there (the new window is adopted into the slot by the
        // browser-tab rule). Unlike window tabs these are suggestions, not
        // open windows, so they still drop when out of room.
        for (offset, ws) in closedWorkspaces.enumerated() {
            let m = workspaceModels[offset]
            let textW = min(maxTabWidth, (m.title as NSString)
                .size(withAttributes: [.font: font]).width + 24)
            guard x + textW <= content.bounds.width - 8 else { break }
            addTab(model: m, width: textW,
                   toolTip: "Open new terminal in \(ws.name)",
                   onClick: { [weak self] in self?.openWorkspace(ws.path) })
        }
    }

    /// Programmatic tab switch (bridge `tab` op) — index into the SAME
    /// window list the strip rendered (the cached `windows`), so index N
    /// always means the Nth visible tab. A fresh front-to-back fetch here
    /// re-ordered on every raise and made bridge indices drift from what's
    /// on screen.
    func selectTab(_ index: Int) {
        guard enabled else { return }
        guard index >= 0, index < windows.count else { return }
        swap(to: windows[index])
    }

    private func stopFollowing() {
        follower?.stop()
        follower = nil
        trackedWindow = nil
    }
}

/// NSButton whose action is a closure (the strip builds tabs dynamically).
/// Carries the strip's interaction affordances: a soft labelColor hover wash
/// (same family as the active pill, so it sits well on the vibrancy
/// material) and the pointing-hand cursor. Callers set an accessibility
/// label so VoiceOver reads each tab by name.
final class TabButton: NSButton {
    var onClick: () -> Void = {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        target = self
        action = #selector(fire)
        wantsLayer = true
    }

    @objc private func fire() { onClick() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.cornerRadius = 5
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = nil
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}
