import AppKit
import AgentbarCore

extension StudioWindowController {
    // MARK: Tabs (⌘W, ⌥⌘←/→)

    @objc func closeFocusedTab() {
        guard let s = current else { return }
        switch focusedKind {
        case .terminal: if !s.terminals.isEmpty { closeTerminal(at: s.activeTerminal) }
        case .editor: if let i = s.activeDoc { closeDoc(at: i) }
        case .preview: if !s.webTabs.isEmpty { closeWebTab(at: s.activeWeb) }
        case .canvas: closeCanvas()
        case .notes: closeNotes()
        }
    }

    func cycleTab(_ d: Int) {
        guard let s = current else { return }
        func wrap(_ i: Int, _ n: Int) -> Int { ((i + d) % n + n) % n }
        switch focusedKind {
        case .terminal where !s.terminals.isEmpty: selectTerminal(wrap(s.activeTerminal, s.terminals.count), focus: true)
        case .editor where !s.docs.isEmpty: selectDoc(wrap(s.activeDoc ?? 0, s.docs.count))
        case .preview where !s.webTabs.isEmpty: selectWebTab(wrap(s.activeWeb, s.webTabs.count))
        default: NSSound.beep()
        }
    }

    // MARK: Command bar

    @objc func showCommandBar() { presentBar(.all) }
    @objc func showFileSearch() { presentBar(.files) }
    @objc func showGlobalSearch() { presentBar(.grep) }

    func presentBar(_ mode: StudioCommandMode) {
        guard let w = window, w.attachedSheet == nil else { return }
        stashEditor()
        commandBar.rootProvider = { [weak self] in self?.rootCommands() ?? [] }
        commandBar.filesProvider = { [weak self] in
            guard let self, let s = self.current else { return [] }
            return self.projectFiles().map { f in
                StudioCommand(title: f.lastPathComponent, detail: String(f.path.dropFirst(s.path.count + 1)), symbol: "doc", section: "Files") { [weak self] in
                    self?.openEditor(f)
                }
            }
        }
        commandBar.grepProvider = { [weak self] q, done in self?.grep(q, done) }
        commandBar.present(over: w, mode: mode)
    }

    func rootCommands() -> [StudioCommand] {
        guard let s = current else {
            return (projectsProvider?() ?? []).map { p in
                StudioCommand(title: p.name, detail: "open project", symbol: "folder", section: "Projects") { [weak self] in self?.openProject(p.path) }
            }
        }
        var c: [StudioCommand] = []
        let n = s.terminals.count
        c.append(StudioCommand(title: "Terminal", detail: n == 1 ? "1 session" : "\(n) sessions", symbol: StudioTileKind.terminal.symbol, section: "Tiles",
                               children: { [weak self] in self?.terminalCommands() ?? [] }))
        c.append(StudioCommand(title: "Editor", detail: s.changes.isEmpty ? "" : "\(s.changes.count) changes", symbol: StudioTileKind.editor.symbol, section: "Tiles",
                               children: { [weak self] in self?.editorCommands() ?? [] }))
        c.append(StudioCommand(title: "Preview", detail: s.webTabs.isEmpty ? "" : (s.webTabs.count == 1 ? "1 tab" : "\(s.webTabs.count) tabs"),
                               symbol: StudioTileKind.preview.symbol, section: "Tiles",
                               children: { [weak self] in self?.previewCommands() ?? [] }))
        c.append(StudioCommand(title: "Canvas", symbol: StudioTileKind.canvas.symbol, section: "Tiles") { [weak self] in
            self?.ensureTile(.canvas); self?.focus(.canvas)
        })
        for l in StudioLayout.allCases {
            c.append(StudioCommand(title: "Layout: \(l.title)", detail: s.layout == l ? "current" : "", symbol: "square.grid.2x2", section: "Layout") { [weak self] in
                self?.setLayout(l)
            })
        }
        for p in (projectsProvider?() ?? []) where p.path != s.path {
            c.append(StudioCommand(title: p.name, detail: "switch project", symbol: "folder", section: "Projects") { [weak self] in self?.openProject(p.path) })
        }
        let actions = [
            StudioCommand(title: "New Terminal", detail: "⌘T", symbol: "plus.rectangle", run: { [weak self] in self?.newTerminal() }),
            StudioCommand(title: "Start Claude Code", detail: "agent", symbol: "sparkle", run: { [weak self] in self?.runInTerminal("claude", command: "claude", agent: "claude") }),
            StudioCommand(title: "Start Codex", detail: "agent", symbol: "chevron.left.forwardslash.chevron.right", run: { [weak self] in self?.runInTerminal("codex", command: "codex", agent: "codex") }),
            StudioCommand(title: "New File", detail: "⌘N", symbol: "doc.badge.plus", run: { [weak self] in self?.newFile() }),
            StudioCommand(title: "New Worktree", detail: "⌃⇧N", symbol: "arrow.triangle.branch", run: { [weak self] in self?.newWorktree() }),
            StudioCommand(title: focusMode ? "Exit Focus Mode" : "Focus Mode", detail: "⌘.", symbol: "viewfinder", run: { [weak self] in self?.toggleFocusMode() }),
            StudioCommand(title: "Close All Tiles", detail: "⌃⎋", symbol: "rectangle.slash", run: { [weak self] in self?.closeAllTiles() }),
            StudioCommand(title: "Global Search", detail: "⇧⌘F", symbol: "text.magnifyingglass", run: { [weak self] in self?.showGlobalSearch() }),
            StudioCommand(title: "Settings", detail: "⌘,", symbol: "gearshape", run: { [weak self] in self?.showSettings() }),
            StudioCommand(title: "Reveal Project in Finder", detail: "", symbol: "folder", run: { [weak self] in self?.revealProject() }),
        ]
        return c + actions
    }

    func terminalCommands() -> [StudioCommand] {
        guard let s = current else { return [] }
        var c = s.terminals.enumerated().map { i, t in
            StudioCommand(title: t.displayName, detail: t.exited ? "exited" : "running", symbol: t.symbol, section: "Sessions") { [weak self] in
                self?.ensureTile(.terminal); self?.selectTerminal(i, focus: true)
            }
        }
        c.append(StudioCommand(title: "New Shell", detail: "⌘T", symbol: "plus", section: "Sessions") { [weak self] in self?.newTerminal() })
        c.append(StudioCommand(title: "Claude Code", detail: "new tab", symbol: "sparkle", section: "Sessions") { [weak self] in
            self?.runInTerminal("claude", command: "claude", agent: "claude")
        })
        c.append(StudioCommand(title: "Codex", detail: "new tab", symbol: "chevron.left.forwardslash.chevron.right", section: "Sessions") { [weak self] in
            self?.runInTerminal("codex", command: "codex", agent: "codex")
        })
        for name in npmScripts(s) {
            c.append(StudioCommand(title: "npm run \(name)", detail: "script", symbol: "play.fill", section: "Sessions") { [weak self] in
                self?.runInTerminal(name, command: "npm run \(name)", agent: name)
            })
        }
        return c
    }

    func editorCommands() -> [StudioCommand] {
        guard let s = current else { return [] }
        var c = s.docs.enumerated().map { i, d in
            StudioCommand(title: d.url.lastPathComponent, detail: (d.dirty ? "unsaved · " : "") + "open", symbol: "doc.text", section: "Open") { [weak self] in
                self?.ensureTile(.editor); self?.selectDoc(i)
            }
        }
        let root = StudioShell.repoRoot(s.path) ?? s.path
        for rel in s.changes.prefix(300) {
            let url = URL(fileURLWithPath: root).appendingPathComponent(rel)
            c.append(StudioCommand(title: url.lastPathComponent, detail: rel, symbol: "pencil", section: "Changes") { [weak self] in self?.openEditor(url) })
        }
        return c
    }

    func previewCommands() -> [StudioCommand] {
        guard let s = current else { return [] }
        var c = s.webTabs.enumerated().map { i, t in
            StudioCommand(title: t.title, detail: t.url, symbol: "globe", section: "Tabs") { [weak self] in self?.ensureTile(.preview); self?.selectWebTab(i) }
        }
        if !s.webTabs.isEmpty {
            c.append(StudioCommand(title: "Close Current Tab", detail: "⌘W", symbol: "xmark", section: "Tabs") { [weak self] in
                guard let self, let s = self.current else { return }
                self.closeWebTab(at: s.activeWeb)
            })
        }
        for sv in serversProvider?() ?? [] {
            c.append(StudioCommand(title: "localhost:\(sv.port)", detail: sv.command, symbol: "server.rack", section: "Servers") { [weak self] in
                self?.openWebTab("http://localhost:\(sv.port)")
            })
        }
        for p in cfg.pins {
            c.append(StudioCommand(title: p.name, detail: p.url, symbol: "pin", section: "Pinned") { [weak self] in self?.openWebTab(p.url) })
        }
        return c
    }

    /// Global search: `git grep` in repos (respects .gitignore), grep otherwise.
    func grep(_ q: String, _ done: @escaping ([StudioCommand]) -> Void) {
        guard let s = current else { done([]); return }
        let path = s.path
        StudioShell.async({ () -> [(String, Int, String)] in
            var r = StudioShell.git(path, ["grep", "-n", "-I", "-i", "--no-color", "--untracked", "-F", "-e", q, "--", "."])
            if r.status > 1 {    // not a git repo
                r = StudioShell.run("/usr/bin/grep", ["-rnIiF", "--exclude-dir=node_modules", "--exclude-dir=.git", "--exclude-dir=.build", "-e", q, "."], cwd: path)
            }
            return r.out.split(separator: "\n").prefix(250).compactMap { line in
                let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3, let n = Int(parts[1]) else { return nil }
                var file = String(parts[0])
                if file.hasPrefix("./") { file = String(file.dropFirst(2)) }
                return (file, n, parts[2].trimmingCharacters(in: .whitespaces))
            }
        }) { hits in
            done(hits.map { hit in
                StudioCommand(title: String(hit.2.prefix(120)), detail: "\(hit.0):\(hit.1)", symbol: "text.magnifyingglass", section: "Results") { [weak self] in
                    self?.openEditor(URL(fileURLWithPath: path).appendingPathComponent(hit.0), line: hit.1)
                }
            })
        }
    }

    // MARK: Settings

    @objc func showSettings() {
        guard let w = window, w.attachedSheet == nil else { return }
        settings.present(on: w, host: self)
    }

    func updateConfig(_ change: (inout StudioConfig) -> Void) {
        let before = cfg
        change(&cfg)
        if !before.remoteEnabled && cfg.remoteEnabled && cfg.remoteToken.isEmpty { cfg.remoteToken = StudioRemoteServer.newToken() }
        cfg.save()
        if before.terminalFontSize != cfg.terminalFontSize {
            for t in sessions.values.flatMap(\.terminals) { t.view.font = NSFont.monospacedSystemFont(ofSize: cfg.terminalFontSize, weight: .regular) }
        }
        if before.editorFontSize != cfg.editorFontSize { stashEditor(); refreshEditorTile() }
        if before.showFileTree != cfg.showFileTree { setSidebarVisible(cfg.showFileTree) }
        if before.layout != cfg.layout, current != nil { current?.layout = cfg.layout; rebuildLayout() }
        if before.canvasURL != cfg.canvasURL, let u = URL(string: cfg.canvasURL) { canvasView?.load(URLRequest(url: u)) }
        if before.mcpEnabled && !cfg.mcpEnabled { StudioSnapshot.remove() }
        if !before.mcpEnabled && cfg.mcpEnabled && !sessions.isEmpty { snapshot().write() }
        applyServices()
    }

    func applyServices() {
        music.spotify = cfg.musicSpotify
        music.appleMusic = cfg.musicAppleMusic
        if !(cfg.musicSpotify || cfg.musicAppleMusic) { music.stop(); updateMusic(nil) }
        else if isVisible { music.start() }
        if cfg.remoteEnabled {
            if cfg.remoteToken.isEmpty { cfg.remoteToken = StudioRemoteServer.newToken(); cfg.save() }
            if !remote.isRunning || remote.token != cfg.remoteToken { remote.start(port: cfg.remotePort, token: cfg.remoteToken) }
        } else if remote.isRunning {
            remote.stop()
        }
        if cfg.notificationsEnabled { StudioNotify.requestAuth() }
    }

    func remoteURLs() -> [String] { remote.isRunning ? remote.urls() : [] }

    func regenerateRemoteToken() {
        cfg.remoteToken = StudioRemoteServer.newToken()
        cfg.save()
        applyServices()
    }

    func installMCPInClaude(_ done: @escaping (Bool, String) -> Void) {
        let exe = Bundle.main.executablePath ?? ""
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        // Login shell so `claude` resolves like it does in Terminal; the
        // executable path is passed as $1, never spliced into the script.
        StudioShell.async({
            StudioShell.run(shell, ["-lc", "claude mcp add --scope user agentbar -- \"$1\" --mcp", "agentbar-mcp", exe])
        }) { [weak self] r in
            if r.status == 0 { self?.updateConfig { $0.mcpEnabled = true } }
            let msg = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            done(r.status == 0, msg.isEmpty ? "exit \(r.status)" : String(msg.suffix(180)))
        }
    }
}
