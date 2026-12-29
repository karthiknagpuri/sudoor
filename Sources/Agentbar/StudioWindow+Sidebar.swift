import AppKit
import Darwin
import AgentbarCore

extension StudioWindowController {
    // MARK: Projects

    func session(name: String, path: String) -> ProjectSession {
        if let s = sessions[path] { return s }
        let st = cfg.projects[path] ?? StudioProjectState()
        let s = ProjectSession(name: name, path: path, state: st, defaultLayout: cfg.layout)
        sessions[path] = s
        for f in st.openFiles where FileManager.default.fileExists(atPath: f) {
            if let d = loadDoc(URL(fileURLWithPath: f)) { s.docs.append(d) }
        }
        s.activeDoc = s.docs.isEmpty ? nil : (s.docs.firstIndex { $0.url.path == st.activeFile } ?? 0)
        for u in st.previewTabs { s.webTabs.append(makeWebTab(u)) }
        s.activeWeb = min(st.activePreview, max(0, s.webTabs.count - 1))
        return s
    }

    func switchProject(name: String, path: String) {
        stashEditor()
        persistState()
        let s = session(name: name, path: path)
        current = s
        cfg.lastProject = path
        if s.terminals.isEmpty, let saved = cfg.projects[path]?.agents, !saved.isEmpty { restoreAgents(s, saved) }
        if s.terminals.isEmpty && s.tiles.contains(.terminal) { addTerminal(s, title: "zsh", command: nil, agent: nil, focus: false) }
        loadNotes(s)
        if s.webTabs.isEmpty { suggestPreview(s) }
        fileTree.reloadData()
        refreshGit(s)
        refreshTerminalTile()
        refreshEditorTile()
        refreshPreviewTile()
        rebuildLayout()
        focusedKind = s.tiles.first ?? .terminal
        DispatchQueue.main.async { [weak self] in self?.focus(self?.focusedKind ?? .terminal) }
        cfg.save()
    }

    func refreshGit(_ s: ProjectSession) {
        StudioShell.async({ (StudioShell.branch(s.path), StudioShell.changes(s.path), StudioShell.worktrees(s.path)) }) { [weak self] result in
            s.branch = result.0
            s.changes = result.1
            s.worktrees = result.2
            if self?.current === s { self?.refreshChrome() }
        }
    }

    func refreshChrome() {
        let s = current
        titleButton.attributedTitle = NSAttributedString(string: (s?.name ?? "Open a project") + "  ⌄", attributes: [
            .foregroundColor: s == nil ? NSColor.secondaryLabelColor : NSColor.labelColor,
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
        ])
        titleButton.toolTip = s.map { "\($0.path)\nClick for projects and worktrees" } ?? "Choose a project"
        window?.title = s.map { "\($0.name) · Agentbar Studio" } ?? "Agentbar Studio"
        for (k, b) in paneButtons {
            let on = s?.tiles.contains(k) ?? false
            b.contentTintColor = on ? .labelColor : .tertiaryLabelColor
            b.layer?.backgroundColor = on ? NSColor.white.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor
        }
        branchStatus.title = s?.branch ?? ""
        branchStatus.isHidden = s?.branch == nil
        let n = s?.runningTerminals ?? 0
        termStatus.title = n == 1 ? "1 session" : "\(n) sessions"
        termStatus.contentTintColor = n > 0 ? StudioStyle.accent : .secondaryLabelColor
        termStatus.isHidden = n == 0
        let servers = serversProvider?().count ?? 0
        serverStatus.title = servers == 1 ? "1 server" : "\(servers) servers"
        serverStatus.contentTintColor = servers > 0 ? .systemGreen : .secondaryLabelColor
        serverStatus.isHidden = servers == 0
        layoutStatus.title = s?.layout.title ?? ""
        layoutStatus.isHidden = s == nil
        refreshUsageStatus()
        if sidebarMode == .projects { reloadSidebar() }
    }

    @objc func launchClaude() { runInTerminal("claude", command: "claude", agent: "claude") }
    @objc func launchCodex() { runInTerminal("codex", command: "codex", agent: "codex") }

    @objc func projectMenuTapped(_ sender: NSButton) {
        let m = NSMenu()
        let projects = projectsProvider?() ?? []
        for p in projects.prefix(25) {
            let i = NSMenuItem(title: p.name, action: #selector(projectMenuPicked(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = p.path
            i.state = p.path == current?.path ? .on : .off
            if #available(macOS 14.0, *), let s = sessions[p.path], s.runningTerminals > 0 { i.badge = NSMenuItemBadge(count: s.runningTerminals) }
            m.addItem(i)
        }
        if let s = current {
            let wts = StudioShell.worktrees(s.path)
            if wts.count > 1 {
                m.addItem(.separator())
                m.addItem(studioSectionHeader( "Worktrees"))
                for (i, wt) in wts.enumerated() {
                    let item = NSMenuItem(title: "\(wt.branch)  ·  \(URL(fileURLWithPath: wt.path).lastPathComponent)",
                                          action: #selector(projectMenuPicked(_:)), keyEquivalent: i < 3 ? "\(i + 1)" : "")
                    item.keyEquivalentModifierMask = [.control, .shift]
                    item.target = self
                    item.representedObject = wt.path
                    item.state = wt.path == s.path ? .on : .off
                    m.addItem(item)
                }
            }
        }
        m.addItem(.separator())
        let nw = NSMenuItem(title: "New Worktree…", action: #selector(newWorktree), keyEquivalent: "n")
        nw.keyEquivalentModifierMask = [.control, .shift]
        nw.target = self
        m.addItem(nw)
        let add = NSMenuItem(title: "Add Project…", action: #selector(addProjectTapped), keyEquivalent: "")
        add.target = self
        m.addItem(add)
        if current != nil {
            let rev = NSMenuItem(title: "Reveal in Finder", action: #selector(revealProject), keyEquivalent: "")
            rev.target = self
            m.addItem(rev)
        }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc func projectMenuPicked(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        openProject(path)
    }

    func openProject(_ path: String) {
        let projects = projectsProvider?() ?? []
        if !projects.contains(where: { $0.path == path }) { registerProject?(path) }
        let name = projects.first { $0.path == path }?.name ?? URL(fileURLWithPath: path).lastPathComponent
        switchProject(name: name, path: path)
    }

    @objc func addProjectTapped() { addProject?() }
    @objc func revealProject() { if let p = current?.path { NSWorkspace.shared.open(URL(fileURLWithPath: p)) } }

    // MARK: Sidebar

    func reloadSidebar() {
        guard window != nil else { return }
        var items: [SidebarItem] = [.header("Projects")]
        let projects = projectsProvider?() ?? []
        if projects.isEmpty { items.append(.empty("Add a folder with ＋")) }
        // Most recent ten (plus the open one); the rest are a ⌘K away.
        var shown = Array(projects.prefix(10))
        if let p = current, !shown.contains(where: { $0.path == p.path }) { shown.insert((name: p.name, path: p.path), at: 0) }
        items += shown.map { .project(name: $0.name, path: $0.path) }
        if projects.count > shown.count { items.append(.empty("\(projects.count - shown.count) more in ⌘K")) }
        if let s = current {
            let wts = s.worktrees
            if wts.count > 1 {
                items.append(.header("Worktrees"))
                items += wts.enumerated().map { .worktree(branch: $0.element.branch, path: $0.element.path, index: $0.offset) }
            }
        }
        let agents = allAgents()
        if !agents.isEmpty {
            items.append(.header("Agents"))
            items += agents.map { .agent(id: $0.1.id) }
        }
        if let s = current, !s.changes.isEmpty, let root = StudioShell.repoRoot(s.path) {
            items.append(.header("Changes"))
            items += s.changes.prefix(40).map { .change(file: $0, root: root) }
            if s.changes.count > 40 { items.append(.empty("\(s.changes.count - 40) more changed files")) }
        }
        items.append(.header("Pinned"))
        items += cfg.pins.map { .pin($0) }
        items.append(.header("Servers"))
        let servers = serversProvider?() ?? []
        if servers.isEmpty { items.append(.empty("No localhost servers")) }
        items += servers.map { .server(port: $0.port, command: $0.command, pid: $0.pid, project: projectName(forCwd: $0.cwd, projects: projects), cwd: $0.cwd) }
        sidebarItems = items
        sidebar.reloadData()
        if let p = current, let idx = sidebarItems.firstIndex(where: { if case .project(_, let path) = $0 { return path == p.path }; return false }) {
            sidebar.selectRowIndexes([idx], byExtendingSelection: false)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { sidebarItems.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = sidebarItems[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { sidebarItems[row].selectable }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header = sidebarItems[row] { return row == 0 ? 22 : 30 }
        return 26
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = sidebarItems[row]
        if case .header(let t) = item {
            let l = StudioStyle.sectionLabel(t)
            let v = NSView()
            l.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(l)
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 6),
                l.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -4),
            ])
            return v
        }
        let cell = (tableView.makeView(withIdentifier: .init("side"), owner: nil) as? SidebarCell) ?? {
            let c = SidebarCell(); c.identifier = .init("side"); return c
        }()
        cell.detail.stringValue = ""
        cell.title.textColor = .labelColor
        cell.icon.contentTintColor = .secondaryLabelColor
        cell.toolTip = nil
        cell.onStop = nil
        switch item {
        case .project(let name, let path):
            cell.title.stringValue = name
            cell.toolTip = path
            let n = sessions[path]?.runningTerminals ?? 0
            cell.icon.image = StudioStyle.symbol(n > 0 ? "folder.fill" : "folder")
            cell.icon.contentTintColor = n > 0 ? StudioStyle.accent : .secondaryLabelColor
            cell.detail.stringValue = n > 0 ? "\(n)" : ""
        case .worktree(let branch, let path, let index):
            cell.title.stringValue = branch
            cell.toolTip = path
            cell.icon.image = StudioStyle.symbol("arrow.triangle.branch", 12)
            if path == current?.path { cell.icon.contentTintColor = StudioStyle.accent }
            cell.detail.stringValue = index < 3 ? "⌃⇧\(index + 1)" : ""
        case .pin(let p):
            cell.title.stringValue = p.name
            cell.toolTip = p.url
            if let logo = StudioSiteIcons.icon(for: p.url, done: { [weak self] in self?.reloadSidebar() }) {
                cell.icon.image = logo
                cell.icon.contentTintColor = nil
            } else {
                cell.icon.image = StudioStyle.symbol(pinSymbol(p))
            }
        case .server(let port, let command, let pid, let project, let cwd):
            cell.title.stringValue = project ?? command
            cell.detail.stringValue = project == nil ? ":\(port)" : "\(command) :\(port)"
            cell.toolTip = "http://localhost:\(port)\n\(command) (pid \(pid))" + (cwd.map { "\n\($0)" } ?? "")
            cell.onStop = { [weak self] in self?.confirmStopServer(port: port, command: command, pid: pid, project: project) }
            cell.icon.image = StudioStyle.symbol("circle.fill", 7)
            cell.icon.contentTintColor = .systemGreen
        case .agent(let id):
            if let (_, t) = findAgent(id) {
                cell.title.stringValue = t.displayName
                cell.icon.image = StudioStyle.symbol(t.symbol, 12)
                cell.icon.contentTintColor = agentTint(t)
                cell.detail.stringValue = agentDetail(t)
                cell.toolTip = [t.task, t.worktree].compactMap { $0 }.joined(separator: "\n")
            }
        case .change(let file, _):
            cell.title.stringValue = file
            cell.toolTip = file
            cell.icon.image = StudioStyle.symbol("plusminus", 11)
            cell.icon.contentTintColor = .systemOrange
        case .empty(let t):
            cell.title.stringValue = t
            cell.title.textColor = .tertiaryLabelColor
            cell.icon.image = nil
        case .header: break
        }
        return cell
    }

    /// Which project a server runs from: the deepest known project containing
    /// its working directory, else the folder name (nil for apps run from /).
    func projectName(forCwd cwd: String?, projects: [(name: String, path: String)]) -> String? {
        guard let cwd, cwd != "/" else { return nil }
        let known = projects.filter { cwd == $0.path || cwd.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
        if let k = known { return k.name }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard cwd != home, cwd.hasPrefix(home + "/") else { return nil }
        return URL(fileURLWithPath: cwd).lastPathComponent
    }

    /// Dev servers stop straight away; anything not tied to a project (an app
    /// like Zed or CleanMyMac) asks first, since stopping it quits the app.
    func confirmStopServer(port: Int, command: String, pid: pid_t, project: String?) {
        if project == nil {
            let a = NSAlert()
            a.messageText = "Stop \(command) on port \(port)?"
            a.informativeText = "This isn't running from a project folder, so it's probably an app. Stopping it quits that app."
            a.addButton(withTitle: "Stop")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        stopServer?(pid)
    }

    func pinSymbol(_ p: StudioPin) -> String {
        let host = URL(string: p.url)?.host ?? ""
        if host.contains("github") { return "chevron.left.forwardslash.chevron.right" }
        if host.contains("figma") { return "paintbrush.pointed" }
        if host.contains("linear") { return "checklist" }
        if host.contains("vercel") { return "triangle" }
        if host.contains("supabase") { return "cylinder.split.1x2" }
        return "globe"
    }

    @objc func sidebarClicked() {
        let row = sidebar.clickedRow >= 0 ? sidebar.clickedRow : sidebar.selectedRow
        guard row >= 0, row < sidebarItems.count else { return }
        switch sidebarItems[row] {
        case .project(_, let path): if path != current?.path { openProject(path) }
        case .worktree(_, let path, _): if path != current?.path { openProject(path) }
        case .pin(let p): ensureTile(.preview); openWebTab(p.url)
        case .server(let port, _, _, _, _): ensureTile(.preview); openWebTab("http://localhost:\(port)")
        case .agent(let id): focusAgent(id)
        case .change(let file, let root): openDiff(title: (file as NSString).lastPathComponent, root: root, args: ["diff", "HEAD", "--", file], untracked: file)
        default: break
        }
        // Keep the project highlighted; the other rows act like buttons.
        reloadSidebar()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === sidebar.menu else { return }
        menu.removeAllItems()
        let row = sidebar.clickedRow
        guard row >= 0, row < sidebarItems.count else { return }
        switch sidebarItems[row] {
        case .pin(let p):
            menu.addItem(menuItem("Unpin \(p.name)", "pin.slash") { [weak self] in
                self?.cfg.pins.removeAll { $0.url == p.url }
                self?.cfg.save()
                self?.reloadSidebar()
            })
        case .project(_, let path), .worktree(_, let path, _):
            menu.addItem(menuItem("Open", "folder") { [weak self] in self?.openProject(path) })
            menu.addItem(menuItem("Reveal in Finder", "magnifyingglass") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) })
            if path == current?.path {
                menu.addItem(.separator())
                menu.addItem(menuItem("New Worktree…", "arrow.triangle.branch") { [weak self] in self?.newWorktree() })
            }
        case .agent(let id):
            guard let (_, t) = findAgent(id) else { return }
            menu.addItem(menuItem("Show Pane", "rectangle.inset.filled") { [weak self] in self?.focusAgent(id) })
            if t.running {
                menu.addItem(menuItem(t.paused ? "Resume" : "Pause", t.paused ? "play.fill" : "pause.fill") { [weak self] in
                    t.paused ? t.resume() : t.pause(); self?.reloadSidebar()
                })
                menu.addItem(menuItem("Stop", "stop.fill") { [weak self] in t.terminate(); self?.reloadSidebar() })
            }
            menu.addItem(menuItem("Replay Session", "clock.arrow.circlepath") { [weak self] in self?.showReplay(t) })
            menu.addItem(.separator())
            if let wt = t.worktree {
                menu.addItem(menuItem("Review Changes", "plusminus") { [weak self] in self?.openDiff(title: t.displayName, root: wt, args: t.baseCommit.map { ["diff", $0] } ?? ["diff", "HEAD"], untracked: nil) })
                menu.addItem(menuItem("Open Worktree as Project", "folder") { [weak self] in self?.openProject(wt) })
                menu.addItem(menuItem("Reveal in Finder", "magnifyingglass") { NSWorkspace.shared.open(URL(fileURLWithPath: wt)) })
            }
        case .change(let file, let root):
            menu.addItem(menuItem("Open File", "doc") { [weak self] in self?.openEditor(URL(fileURLWithPath: root + "/" + file)) })
            menu.addItem(menuItem("Reveal in Finder", "magnifyingglass") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root + "/" + file)]) })
        case .server(let port, let command, let pid, let project, let cwd):
            let head = NSMenuItem(title: "\(project ?? command) · \(command) :\(port)", action: nil, keyEquivalent: "")
            head.isEnabled = false
            menu.addItem(head)
            menu.addItem(.separator())
            menu.addItem(menuItem("Open in Preview", "globe") { [weak self] in self?.ensureTile(.preview); self?.openWebTab("http://localhost:\(port)") })
            menu.addItem(menuItem("Open in Default Browser", "arrow.up.right.square") {
                if let u = URL(string: "http://localhost:\(port)") { NSWorkspace.shared.open(u) }
            })
            if let cwd {
                menu.addItem(menuItem("Reveal Folder", "folder") { NSWorkspace.shared.open(URL(fileURLWithPath: cwd)) })
            }
            menu.addItem(.separator())
            menu.addItem(menuItem("Stop Server", "trash") { [weak self] in
                self?.confirmStopServer(port: port, command: command, pid: pid, project: project)
            })
        default: break
        }
    }

    @objc func addPinTapped() {
        guard let w = window else { return }
        let alert = NSAlert()
        alert.messageText = "Pin a web app"
        alert.informativeText = "It opens as a tab in the preview pane."
        let name = NSTextField(frame: NSRect(x: 0, y: 30, width: 300, height: 24))
        name.placeholderString = "Name (e.g. Notion)"
        let url = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        url.placeholderString = "https://…"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 54))
        box.addSubview(name); box.addSubview(url)
        alert.accessoryView = box
        alert.addButton(withTitle: "Pin")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = name
        alert.beginSheetModal(for: w) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self else { return }
            guard let u = Self.normalizeURL(url.stringValue), let parsed = URL(string: u) else { return }
            let n = name.stringValue.trimmingCharacters(in: .whitespaces)
            self.cfg.pins.append(StudioPin(name: n.isEmpty ? (parsed.host ?? u) : n, url: u))
            self.cfg.save()
            self.reloadSidebar()
        }
    }

    // MARK: Worktrees

    func switchWorktree(_ i: Int) {
        guard let s = current else { return }
        let wts = StudioShell.worktrees(s.path)
        guard i < wts.count else { NSSound.beep(); return }
        openProject(wts[i].path)
    }

    @objc func newWorktree() {
        guard let s = current, let w = window else { return }
        guard let root = StudioShell.repoRoot(s.path) else { alert("\(s.name) is not a git repository."); return }
        prompt(title: "New worktree", info: "Creates a branch and checks it out in a folder beside \(URL(fileURLWithPath: root).lastPathComponent).",
               placeholder: "branch-name", on: w) { [weak self] raw in
            let branch = raw.trimmingCharacters(in: .whitespaces)
            guard !branch.isEmpty else { return }
            guard StudioShell.git(root, ["check-ref-format", "--branch", branch]).status == 0, !branch.hasPrefix("-") else {
                self?.alert("“\(branch)” is not a valid branch name.")
                return
            }
            let safe = branch.replacingOccurrences(of: "/", with: "-")
            let dest = (root as NSString).deletingLastPathComponent + "/" + URL(fileURLWithPath: root).lastPathComponent + "-" + safe
            StudioShell.async({ StudioShell.git(root, ["worktree", "add", "-b", branch, dest]) }) { r in
                if r.status == 0 { self?.openProject(dest) } else { self?.alert("git worktree add failed:\n\(r.out)") }
            }
        }
    }
}
