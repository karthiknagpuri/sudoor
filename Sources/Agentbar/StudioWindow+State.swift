import AppKit
import AgentbarCore

extension StudioWindowController {
    // MARK: Music

    func updateMusic(_ np: StudioMusic.NowPlaying?) {
        guard let np else { musicButton.isHidden = true; return }
        musicButton.isHidden = false
        musicButton.image = StudioStyle.symbol(np.playing ? "music.note" : "pause.fill", 10.5)
        musicButton.title = " \(np.track) — \(np.artist)"
        musicButton.toolTip = "\(np.app): \(np.track) — \(np.artist)"
        musicButton.contentTintColor = np.playing ? (np.app == "Spotify" ? NSColor.systemGreen : NSColor.systemPink) : .secondaryLabelColor
    }

    @objc func musicTapped(_ sender: NSButton) {
        guard let np = music.now else { return }
        let m = NSMenu()
        m.addItem(menuItem(np.playing ? "Pause" : "Play", np.playing ? "pause.fill" : "play.fill") { [weak self] in self?.music.command("playpause") })
        m.addItem(menuItem("Next Track", "forward.fill") { [weak self] in self?.music.command("next track") })
        m.addItem(menuItem("Previous Track", "backward.fill") { [weak self] in self?.music.command("previous track") })
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    // MARK: Background tick (notifications + MCP snapshot)
    func tick() {
        tickCount += 1
        tickAgents()
        if cfg.notificationsEnabled { checkIdleAgents() }
        if cfg.mcpEnabled && tickCount % 3 == 0 && !sessions.isEmpty { snapshot().write() }
        // Skip chrome refresh while the window is covered or on another Space.
        if tickCount % 5 == 0, isVisible, window?.occlusionState.contains(.visible) == true { refreshChrome() }
    }

    /// An agent tab that streamed output and then went quiet for the delay is
    /// waiting on you; notify unless you are already looking at it.
    func checkIdleAgents() {
        let now = Date()
        for s in sessions.values {
            for (i, t) in s.terminals.enumerated() where t.isAgent {
                guard t.running, t.bytesSinceNotice > 25, now.timeIntervalSince(t.lastOutput) >= cfg.notificationDelay else { continue }
                t.bytesSinceNotice = 0
                let looking = (window?.isKeyWindow ?? false) && NSApp.isActive && current === s && s.activeTerminal == i && s.tiles.contains(.terminal)
                if looking { continue }
                StudioNotify.post(title: "\(t.displayName) needs your attention", body: "\(s.name) is waiting for input", project: s.path, terminal: i)
            }
        }
    }

    func snapshot() -> StudioSnapshot {
        stashEditor()
        let projects = sessions.values.sorted { $0.name < $1.name }.map { s in
            StudioSnapshot.Proj(
                name: s.name, path: s.path, branch: s.branch,
                openFiles: s.docs.map(\.url.path), dirtyFiles: s.docs.filter(\.dirty).map(\.url.path),
                activeFile: s.activeDoc.flatMap { $0 < s.docs.count ? s.docs[$0].url.path : nil },
                previewURL: s.activeWeb < s.webTabs.count ? s.webTabs[s.activeWeb].url : nil,
                previewTabs: s.webTabs.map(\.url),
                terminals: s.terminals.enumerated().map { i, t in
                    let out = t.view.plainOutput.split(separator: "\n", omittingEmptySubsequences: false).suffix(2000).joined(separator: "\n")
                    return StudioSnapshot.Term(index: i, title: t.displayName, running: t.running, output: out)
                })
        }
        return StudioSnapshot(updated: Date().timeIntervalSince1970, activeProject: current?.path, projects: projects)
    }

    // MARK: Persistence

    func persistState() {
        for s in sessions.values {
            var st = cfg.projects[s.path] ?? StudioProjectState()
            st.tiles = s.tiles
            st.layout = s.layout
            st.openFiles = s.docs.map(\.url.path)
            st.activeFile = s.activeDoc.flatMap { $0 < s.docs.count ? s.docs[$0].url.path : nil }
            st.previewTabs = s.webTabs.map(\.url).filter { !$0.isEmpty }
            st.activePreview = s.activeWeb
            st.agents = s.terminals.filter { $0.isAgent && $0.running }.map {
                StudioSavedAgent(name: $0.displayName, role: $0.role, harness: $0.harness?.id ?? "claude", cwd: $0.cwd,
                                 worktree: $0.worktree, branch: $0.branch, baseCommit: $0.baseCommit, task: $0.task)
            }
            cfg.projects[s.path] = st
        }
        cfg.save()
    }

    // MARK: Window lifecycle

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        stashEditor()
        let dirty = sessions.values.flatMap(\.docs).filter(\.dirty)
        guard !dirty.isEmpty else { return true }
        let a = NSAlert()
        a.messageText = dirty.count == 1 ? "Save changes to \(dirty[0].url.lastPathComponent)?" : "Save changes to \(dirty.count) files?"
        a.informativeText = "Unsaved edits stay in memory while Agentbar runs, but are lost when it quits."
        a.addButton(withTitle: "Save All")
        a.addButton(withTitle: "Keep Unsaved")
        a.addButton(withTitle: "Cancel")
        switch a.runModal() {
        case .alertFirstButtonReturn: return dirty.allSatisfy { write($0) }
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    func windowWillClose(_ notification: Notification) {
        if focusMode { toggleFocusMode() }
        persistState()
        removeMonitors()
        music.stop()
        if let saved = savedMainMenu { NSApp.mainMenu = saved; savedMainMenu = nil }
        // Terminals keep running; back to menu-bar-only mode.
        DispatchQueue.main.async { NSApp.setActivationPolicy(.accessory) }
    }

    func windowWillMiniaturize(_ notification: Notification) { hideFlowBackdrop() }
    func windowDidDeminiaturize(_ notification: Notification) { if focusMode { showFlowBackdrop() } }

    func windowDidBecomeKey(_ notification: Notification) {
        installMainMenu()
        // Coming back from another app: put the blur back right under Studio.
        if focusMode, let window { flowBackdrops.forEach { $0.order(.below, relativeTo: window.windowNumber) } }
        refreshServers?()
        if let s = current { refreshGit(s) }
    }

    // MARK: Small helpers

    func alert(_ text: String) {
        let a = NSAlert()
        a.messageText = text
        if let w = window, w.attachedSheet == nil { a.beginSheetModal(for: w) } else { a.runModal() }
    }

    func prompt(title: String, info: String, placeholder: String, initial: String = "", on w: NSWindow, _ done: @escaping (String) -> Void) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        f.placeholderString = placeholder
        f.stringValue = initial
        a.accessoryView = f
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: w) { r in if r == .alertFirstButtonReturn { done(f.stringValue) } }
    }
}
