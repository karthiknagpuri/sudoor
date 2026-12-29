import AppKit
import AgentbarCore

extension StudioWindowController {
    // MARK: Lifecycle

    /// Called once at app launch: background services that outlive the window.
    func bootstrap() {
        StudioNotify.onOpen = { [weak self] path, term in
            guard let self else { return }
            self.show(projectPath: path)
            if let s = self.sessions[path], term < s.terminals.count {
                s.activeTerminal = term
                self.ensureTile(.terminal)
                self.refreshTerminalTile()
                self.focus(.terminal)
            }
        }
        remote.snapshot = { [weak self] in self?.snapshot() ?? StudioSnapshot(updated: 0, activeProject: nil, projects: []) }
        applyServices()
        StudioAgentEnv.detect()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    func toggle() { isVisible ? window?.performClose(nil) : show(projectPath: nil) }

    func show(projectPath: String?) {
        let w = ensureWindow()
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        installMainMenu()
        installMonitors()
        let projects = projectsProvider?() ?? []
        let target = projectPath ?? current?.path ?? cfg.lastProject ?? projects.first?.path
        if let target, FileManager.default.fileExists(atPath: target) {
            if current?.path != target {
                let name = projects.first(where: { $0.path == target })?.name ?? URL(fileURLWithPath: target).lastPathComponent
                switchProject(name: name, path: target)
            }
        } else {
            refreshChrome()
            rebuildLayout()
        }
        if current == nil { setSidebarMode(.projects) }
        if cfg.musicSpotify || cfg.musicAppleMusic { music.start() }
        if w.isMiniaturized { w.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        // macOS cooperative activation can refuse focus; still put the window on top.
        w.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
        }
    }

    func shutdown() {
        stashEditor()
        saveNotesNow()
        persistState()
        sessions.values.flatMap(\.terminals).forEach { $0.terminate() }
        if cfg.mcpEnabled { StudioSnapshot.remove() }
    }

    func serversChanged() { if isVisible { reloadSidebar() } }

    // MARK: Window construction

    func ensureWindow() -> NSWindow {
        if let window { return window }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1380, height: 860),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "Agentbar Studio"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 900, height: 560)
        w.delegate = self
        w.appearance = NSAppearance(named: .darkAqua)
        w.tabbingMode = .disallowed
        w.setFrameAutosaveName("AgentbarStudio")
        if !w.setFrameUsingName("AgentbarStudio") { w.center() }

        let root = GaplessSplit()
        root.isVertical = true
        root.dividerStyle = .thin
        root.translatesAutoresizingMaskIntoConstraints = false
        sideView = buildSidebar()
        let main = buildMain()
        root.addArrangedSubview(sideView)
        root.addArrangedSubview(main)
        sideView.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        sideView.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        root.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        rootSplit = root

        let titleBar = buildTitleBar()
        let statusBar = buildStatusBar()
        let topLine = StudioStyle.hairline(), bottomLine = StudioStyle.hairline()
        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = StudioStyle.chromeBG.cgColor
        for v in [titleBar, topLine, root, bottomLine, statusBar] { content.addSubview(v) }
        NSLayoutConstraint.activate([
            titleBar.topAnchor.constraint(equalTo: content.topAnchor),
            titleBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            titleBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            titleBar.heightAnchor.constraint(equalToConstant: 40),
            topLine.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            topLine.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            topLine.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            topLine.heightAnchor.constraint(equalToConstant: 1),
            root.topAnchor.constraint(equalTo: topLine.bottomAnchor),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: bottomLine.topAnchor),
            bottomLine.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottomLine.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomLine.heightAnchor.constraint(equalToConstant: 1),
            bottomLine.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 24),
        ])
        w.contentView = content
        root.setPosition(240, ofDividerAt: 0)
        sideView.isHidden = !cfg.showFileTree
        buildEmptyState()
        for k in StudioTileKind.allCases { tiles[k] = buildTile(k) }
        setSidebarMode(.files)
        window = w
        return w
    }

    /// Pane area (tiles). The window chrome lives in the title and status bars.
    func buildMain() -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = StudioStyle.tileBG.cgColor
        music.onChange = { [weak self] np in self?.updateMusic(np) }
        pin(tileHost, in: container)
        return container
    }

    /// One unified bar: project switcher left, command center in the middle,
    /// agent launcher + pane toggles + settings on the right.
    func buildTitleBar() -> NSView {
        let bar = StudioDragBar()
        bar.translatesAutoresizingMaskIntoConstraints = false

        let sidebarToggle = StudioStyle.iconButton("sidebar.left", tip: "Toggle Sidebar (⌘B)", size: 13, target: self, action: #selector(toggleSidebar))
        titleButton.isBordered = false
        titleButton.font = .systemFont(ofSize: 13, weight: .semibold)
        titleButton.lineBreakMode = .byTruncatingMiddle
        titleButton.target = self
        titleButton.action = #selector(projectMenuTapped(_:))
        titleButton.toolTip = "Switch project or worktree"
        titleButton.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let left = NSStackView(views: [sidebarToggle, titleButton])
        left.spacing = 6

        // Command center: the one search entry point (⌘K / ⌘P / ⇧⌘F).
        let search = NSButton(title: "", target: self, action: #selector(showCommandBar))
        search.isBordered = false
        search.wantsLayer = true
        search.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        search.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        search.layer?.borderWidth = 1
        search.layer?.cornerRadius = 6
        search.image = StudioStyle.symbol("magnifyingglass", 11)
        search.imagePosition = .imageLeading
        search.imageHugsTitle = true
        search.contentTintColor = .tertiaryLabelColor
        search.attributedTitle = NSAttributedString(string: "  Search files and commands   ⌘K", attributes: [
            .foregroundColor: NSColor.tertiaryLabelColor, .font: NSFont.systemFont(ofSize: 12),
        ])
        search.toolTip = "Command bar (⌘K) · Files (⌘P) · Search in project (⇧⌘F)"
        search.translatesAutoresizingMaskIntoConstraints = false

        // New agent: Claude by default, others from the chevron menu.
        let agent = NSButton(title: " Claude", image: StudioStyle.symbol("sparkles", 11) ?? NSImage(), target: self, action: #selector(launchClaude))
        agent.isBordered = false
        agent.wantsLayer = true
        agent.layer?.backgroundColor = StudioStyle.accent.withAlphaComponent(0.16).cgColor
        agent.layer?.cornerRadius = 6
        agent.imagePosition = .imageLeading
        agent.font = .systemFont(ofSize: 12, weight: .medium)
        agent.contentTintColor = StudioStyle.accent
        agent.attributedTitle = NSAttributedString(string: " Claude", attributes: [
            .foregroundColor: StudioStyle.accent, .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        ])
        agent.toolTip = "Start Claude Code in a new terminal"
        agent.translatesAutoresizingMaskIntoConstraints = false
        let agentMore = StudioStyle.iconButton("chevron.down", tip: "Start another agent", size: 9, target: self, action: #selector(agentMenuTapped(_:)))
        NSLayoutConstraint.activate([
            agent.heightAnchor.constraint(equalToConstant: 24),
            agent.widthAnchor.constraint(greaterThanOrEqualToConstant: 76),
            agentMore.widthAnchor.constraint(equalToConstant: 18),
        ])

        var paneViews: [NSView] = []
        for (i, k) in StudioTileKind.allCases.enumerated() {
            let b = StudioStyle.iconButton(k.symbol, tip: "\(k.title) (⌃\(i + 1))", size: 13, target: self, action: #selector(paneButtonTapped(_:)))
            b.tag = i
            b.wantsLayer = true
            b.layer?.cornerRadius = 5
            paneButtons[k] = b
            paneViews.append(b)
        }
        let gear = StudioStyle.iconButton("gearshape", tip: "Settings (⌘,)", size: 13, target: self, action: #selector(showSettings))
        let divider = StudioStyle.hairline()
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        divider.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let right = NSStackView(views: [agent, agentMore] + [divider] + paneViews + [gear])
        right.spacing = 2
        right.setCustomSpacing(10, after: agentMore)
        right.setCustomSpacing(8, after: divider)

        for v in [left, search, right] { v.translatesAutoresizingMaskIntoConstraints = false; bar.addSubview(v) }
        let centered = search.centerXAnchor.constraint(equalTo: bar.centerXAnchor)
        centered.priority = .defaultHigh
        let wide = search.widthAnchor.constraint(equalToConstant: 420)
        wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 80),   // clear the traffic lights
            left.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            right.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            search.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            search.heightAnchor.constraint(equalToConstant: 26),
            centered, wide,
            search.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
            search.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 16),
            search.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -16),
        ])
        return bar
    }

    /// Bottom status bar: branch, sessions, servers on the left; music,
    /// layout and focus mode on the right.
    func buildStatusBar() -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        branchStatus = StudioStyle.statusButton("arrow.triangle.branch", title: "", target: self, action: #selector(branchStatusTapped(_:)))
        branchStatus.toolTip = "Worktrees and branches"
        termStatus = StudioStyle.statusButton("terminal", title: "", target: self, action: #selector(termStatusTapped))
        termStatus.toolTip = "Running terminal sessions"
        serverStatus = StudioStyle.statusButton("dot.radiowaves.left.and.right", title: "", target: self, action: #selector(serverStatusTapped))
        serverStatus.toolTip = "Localhost servers"
        musicButton = StudioStyle.statusButton("music.note", title: "", target: self, action: #selector(musicTapped(_:)))
        musicButton.isHidden = true
        musicButton.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
        layoutStatus = StudioStyle.statusButton("square.grid.2x2", title: "", target: self, action: #selector(layoutTapped(_:)))
        layoutStatus.toolTip = "Layout"
        focusButton = StudioStyle.statusButton("viewfinder", target: self, action: #selector(toggleFocusMode))
        focusButton.toolTip = "Focus mode (⌘.)"
        let left = NSStackView(views: [branchStatus, termStatus, serverStatus])
        left.spacing = 14
        usageStatus = StudioStyle.statusButton("gauge.with.needle", title: "", target: self, action: #selector(usageStatusTapped))
        usageStatus.isHidden = true
        let right = NSStackView(views: [usageStatus, musicButton, layoutStatus, focusButton])
        right.spacing = 14
        for v in [left, right] { v.translatesAutoresizingMaskIntoConstraints = false; bar.addSubview(v) }
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            left.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            right.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 20),
        ])
        return bar
    }

    /// Sidebar with two views, like an editor's activity bar: the project's
    /// files (Explorer) and the project list with pinned apps and servers.
    func buildSidebar() -> NSView {
        let side = NSView()
        side.wantsLayer = true
        side.layer?.backgroundColor = StudioStyle.chromeBG.cgColor

        sidebarTitle.font = .systemFont(ofSize: 11, weight: .semibold)
        sidebarTitle.textColor = .secondaryLabelColor
        filesTab = StudioStyle.iconButton("doc.on.doc", tip: "Explorer (⇧⌘E)", size: 12, target: self, action: #selector(showFilesSidebar))
        projectsTab = StudioStyle.iconButton("square.stack.3d.up", tip: "Projects (⇧⌘J)", size: 12, target: self, action: #selector(showProjectsSidebar))
        let add = StudioStyle.iconButton("plus", tip: "Add Project…", size: 12, target: self, action: #selector(addProjectTapped))
        let pinB = StudioStyle.iconButton("pin", tip: "Pin a Web App…", size: 12, target: self, action: #selector(addPinTapped))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [sidebarTitle, spacer, filesTab, projectsTab, add, pinB])
        header.spacing = 0
        header.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 6)
        header.translatesAutoresizingMaskIntoConstraints = false

        // Explorer
        let fcol = NSTableColumn(identifier: .init("f"))
        fileTree.addTableColumn(fcol)
        fileTree.outlineTableColumn = fcol
        fileTree.headerView = nil
        fileTree.rowHeight = 22
        fileTree.indentationPerLevel = 12
        fileTree.style = .sourceList
        fileTree.backgroundColor = .clear
        fileTree.dataSource = self
        fileTree.delegate = self
        fileTree.target = self
        fileTree.action = #selector(fileClicked)
        filesScroll = NSScrollView()
        filesScroll.documentView = fileTree
        filesScroll.hasVerticalScroller = true
        filesScroll.autohidesScrollers = true
        filesScroll.drawsBackground = false

        // Projects
        let col = NSTableColumn(identifier: .init("s"))
        sidebar.addTableColumn(col)
        sidebar.headerView = nil
        sidebar.style = .sourceList
        sidebar.backgroundColor = .clear
        sidebar.rowHeight = 26
        sidebar.intercellSpacing = NSSize(width: 0, height: 2)
        sidebar.dataSource = self
        sidebar.delegate = self
        sidebar.target = self
        sidebar.action = #selector(sidebarClicked)
        let menu = NSMenu()
        menu.delegate = self
        sidebar.menu = menu
        projectsScroll = NSScrollView()
        projectsScroll.documentView = sidebar
        projectsScroll.drawsBackground = false
        projectsScroll.hasVerticalScroller = true
        projectsScroll.autohidesScrollers = true

        side.addSubview(header)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: side.topAnchor),
            header.leadingAnchor.constraint(equalTo: side.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: side.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
        ])
        for sc in [filesScroll!, projectsScroll!] {
            sc.translatesAutoresizingMaskIntoConstraints = false
            side.addSubview(sc)
            NSLayoutConstraint.activate([
                sc.topAnchor.constraint(equalTo: header.bottomAnchor),
                sc.leadingAnchor.constraint(equalTo: side.leadingAnchor),
                sc.trailingAnchor.constraint(equalTo: side.trailingAnchor),
                sc.bottomAnchor.constraint(equalTo: side.bottomAnchor),
            ])
        }
        return side
    }

    func setSidebarMode(_ m: SidebarMode) {
        sidebarMode = m
        filesScroll.isHidden = m != .files
        projectsScroll.isHidden = m != .projects
        sidebarTitle.stringValue = m == .files ? "EXPLORER" : "PROJECTS"
        filesTab.contentTintColor = m == .files ? .labelColor : .tertiaryLabelColor
        projectsTab.contentTintColor = m == .projects ? .labelColor : .tertiaryLabelColor
        if m == .projects { reloadSidebar() }
    }

    func setSidebarVisible(_ on: Bool) {
        guard sideView.isHidden == on else { return }
        sideView.isHidden = !on
        rootSplit.adjustSubviews()
        if on { rootSplit.setPosition(240, ofDividerAt: 0) }
        cfg.showFileTree = on
        cfg.save()
    }

    @objc func toggleSidebar() { setSidebarVisible(sideView.isHidden) }
    @objc func showFilesSidebar() { setSidebarVisible(true); setSidebarMode(.files) }
    @objc func showProjectsSidebar() { setSidebarVisible(true); setSidebarMode(.projects) }

    @objc func paneButtonTapped(_ sender: NSButton) {
        guard current != nil else { NSSound.beep(); return }
        toggleTile(StudioTileKind.allCases[sender.tag])
    }

    @objc func agentMenuTapped(_ sender: NSButton) {
        let m = NSMenu()
        m.addItem(menuItem("Coordinator", "point.3.connected.trianglepath.dotted") { [weak self] in self?.startCoordinator() })
        m.addItem(.separator())
        for h in AgentHarness.all {
            let item = menuItem(h.name, h.symbol) { [weak self] in self?.runInTerminal(h.id, command: h.binary, agent: h.id) }
            if StudioAgentEnv.available[h.id] == false { item.isEnabled = false; item.toolTip = "\(h.binary) is not installed" }
            m.addItem(item)
        }
        m.autoenablesItems = false
        m.addItem(.separator())
        m.addItem(menuItem("Shell", "terminal") { [weak self] in self?.newTerminal() })
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 6), in: sender)
    }

    @objc func branchStatusTapped(_ sender: NSButton) { projectMenuTapped(sender) }
    @objc func termStatusTapped() {
        guard let s = current else { return }
        if !s.tiles.contains(.terminal) { toggleTile(.terminal) }
        focus(.terminal)
    }
    @objc func serverStatusTapped() { showProjectsSidebar() }

    func buildEmptyState() {
        let icon = NSImageView(image: StudioStyle.symbol("rectangle.3.group", 40, weight: .ultraLight) ?? NSImage())
        icon.contentTintColor = .tertiaryLabelColor
        let t = NSTextField(labelWithString: "Nothing open")
        t.font = .systemFont(ofSize: 16, weight: .medium)
        let sub = NSTextField(labelWithString: "Open a pane, start an agent, or press ⌘K")
        sub.textColor = .secondaryLabelColor
        let buttons = NSStackView(views: [StudioTileKind.terminal, .editor, .preview].map { k in
            let b = NSButton(title: k.title, image: StudioStyle.symbol(k.symbol, 12) ?? NSImage(), target: self, action: #selector(emptyTileTapped(_:)))
            b.imagePosition = .imageLeading
            b.bezelStyle = .rounded
            b.tag = StudioTileKind.allCases.firstIndex(of: k)!
            return b
        })
        buttons.spacing = 8
        for v in [icon, t, sub, buttons] { emptyState.addArrangedSubview(v) }
        emptyState.orientation = .vertical
        emptyState.spacing = 10
        emptyState.setCustomSpacing(18, after: sub)
    }

    func buildTile(_ kind: StudioTileKind) -> StudioTileView {
        let tile = StudioTileView(kind: kind)
        tile.onVeilClick = { [weak self] in self?.focus(kind) }
        // Minimum sizes keep split views from collapsing a tile to zero
        // when something inside it (a veil, a web view) triggers relayout.
        let minW = tile.widthAnchor.constraint(greaterThanOrEqualToConstant: 240)
        let minH = tile.heightAnchor.constraint(greaterThanOrEqualToConstant: 150)
        minW.priority = .init(990); minH.priority = .init(990)
        NSLayoutConstraint.activate([minW, minH])
        switch kind {
        case .terminal:
            termHost.wantsLayer = true
            termHost.layer?.backgroundColor = StudioStyle.termBG.cgColor
            pin(termHost, in: tile.body)
            tile.layer?.backgroundColor = StudioStyle.termBG.cgColor
            tile.plusTip = "New terminal (⌘T)"
            tile.onSelect = { [weak self] i in self?.selectTerminal(i, focus: true) }
            tile.onClose = { [weak self] i in self?.closeTerminal(at: i) }
            tile.onPlus = { [weak self] v in self?.terminalPlusMenu(v) }
            termPause = StudioStyle.iconButton("pause.fill", tip: "Pause agent", size: 11, target: self, action: #selector(pauseActiveAgent))
            termStop = StudioStyle.iconButton("stop.fill", tip: "Stop agent", size: 11, target: self, action: #selector(stopActiveAgent))
            termReplay = StudioStyle.iconButton("clock.arrow.circlepath", tip: "Replay this session", size: 12, target: self, action: #selector(replayActiveAgent))
            for b in [termPause!, termStop!, termReplay!] { b.isHidden = true; tile.accessories.addArrangedSubview(b) }
        case .editor:
            buildEditor(in: tile)
            tile.plusTip = "New file (⌘N)"
            tile.onSelect = { [weak self] i in self?.selectDoc(i) }
            tile.onClose = { [weak self] i in self?.closeDoc(at: i) }
            tile.onPlus = { [weak self] _ in self?.newFile() }
            tile.accessories.addArrangedSubview(StudioStyle.iconButton("folder", tip: "Reveal in Finder", size: 12, target: self, action: #selector(revealFile)))
            tile.accessories.addArrangedSubview(StudioStyle.iconButton("square.and.arrow.down", tip: "Save (⌘S)", size: 12, target: self, action: #selector(saveFile)))
        case .preview:
            buildPreview(in: tile)
            tile.plusTip = "New tab"
            tile.onSelect = { [weak self] i in self?.selectWebTab(i) }
            tile.onClose = { [weak self] i in self?.closeWebTab(at: i) }
            tile.onPlus = { [weak self] v in self?.previewPlusMenu(v) }
        case .canvas:
            tile.showsPlus = false
            tile.setTabs([StudioTabSpec(title: "Canvas", symbol: kind.symbol, closable: false)], active: 0)
            tile.accessories.addArrangedSubview(StudioStyle.iconButton("arrow.clockwise", tip: "Reload canvas", size: 12, target: self, action: #selector(reloadCanvas)))
            tile.accessories.addArrangedSubview(StudioStyle.iconButton("xmark", tip: "Close canvas", size: 11, target: self, action: #selector(closeCanvas)))
        case .notes:
            tile.showsPlus = false
            tile.setTabs([StudioTabSpec(title: "Notes", symbol: kind.symbol, closable: false)], active: 0)
            let scroll = NSTextView.scrollableTextView()
            scroll.drawsBackground = false
            notesView = (scroll.documentView as! NSTextView)
            notesView.drawsBackground = false
            notesView.font = .systemFont(ofSize: 13.5)
            notesView.textColor = NSColor(white: 0.88, alpha: 1)
            notesView.insertionPointColor = StudioStyle.accent
            notesView.textContainerInset = NSSize(width: 16, height: 14)
            notesView.isRichText = false
            notesView.allowsUndo = true
            notesView.isAutomaticQuoteSubstitutionEnabled = false
            notesView.isAutomaticDashSubstitutionEnabled = false
            notesView.delegate = self
            pin(scroll, in: tile.body)
            tile.accessories.addArrangedSubview(StudioStyle.iconButton("xmark", tip: "Close notes", size: 11, target: self, action: #selector(closeNotes)))
        }
        return tile
    }

    func pin(_ v: NSView, in parent: NSView, top: NSView? = nil, inset: CGFloat = 0) {
        v.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            v.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
            v.topAnchor.constraint(equalTo: top?.bottomAnchor ?? parent.topAnchor, constant: inset),
            v.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset),
        ])
    }

    func buildEditor(in tile: StudioTileView) {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        textView = (scroll.documentView as! NSTextView)
        textView.drawsBackground = false
        textView.font = NSFont.monospacedSystemFont(ofSize: cfg.editorFontSize, weight: .regular)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.insertionPointColor = StudioStyle.accent
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = self
        textView.isEditable = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true

        let edBox = NSView()
        pin(scroll, in: edBox)
        editorEmpty.textColor = .tertiaryLabelColor
        editorEmpty.translatesAutoresizingMaskIntoConstraints = false
        edBox.addSubview(editorEmpty)
        NSLayoutConstraint.activate([
            editorEmpty.centerXAnchor.constraint(equalTo: edBox.centerXAnchor),
            editorEmpty.centerYAnchor.constraint(equalTo: edBox.centerYAnchor),
        ])

        pin(edBox, in: tile.body)
    }

    func buildPreview(in tile: StudioTileView) {
        let back = StudioStyle.iconButton("chevron.left", tip: "Back", size: 12, target: self, action: #selector(webBack))
        let fwd = StudioStyle.iconButton("chevron.right", tip: "Forward", size: 12, target: self, action: #selector(webForward))
        let reload = StudioStyle.iconButton("arrow.clockwise", tip: "Reload (⌘R)", size: 12, target: self, action: #selector(webReload))
        let dev = StudioStyle.iconButton("hammer", tip: "DevTools (⌥⌘I)", size: 12, target: self, action: #selector(toggleDevTools))
        let ext = StudioStyle.iconButton("arrow.up.right.square", tip: "Open in default browser", size: 12, target: self, action: #selector(webExternal))
        urlField.placeholderString = "localhost:3000 or any URL"
        urlField.font = .systemFont(ofSize: 12)
        urlField.bezelStyle = .roundedBezel
        urlField.focusRingType = .none
        urlField.target = self
        urlField.action = #selector(urlEntered)
        urlField.setContentHuggingPriority(.init(1), for: .horizontal)
        let nav = NSStackView(views: [back, fwd, reload, urlField, dev, ext])
        nav.spacing = 2
        nav.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        nav.translatesAutoresizingMaskIntoConstraints = false
        tile.body.addSubview(nav)
        NSLayoutConstraint.activate([
            nav.topAnchor.constraint(equalTo: tile.body.topAnchor),
            nav.leadingAnchor.constraint(equalTo: tile.body.leadingAnchor),
            nav.trailingAnchor.constraint(equalTo: tile.body.trailingAnchor),
            nav.heightAnchor.constraint(equalToConstant: 34),
        ])
        webHost.wantsLayer = true
        webHost.layer?.backgroundColor = NSColor.white.cgColor
        pin(webHost, in: tile.body, top: nav)
    }
}
