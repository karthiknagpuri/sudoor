// StudioSettings.swift — the Studio's Settings sheet (gear button / ⌘,):
// About, General, MCP, Music, Network, Notifications, Shortcuts.

import AppKit

protocol StudioSettingsHost: AnyObject {
    var config: StudioConfig { get }
    func updateConfig(_ change: (inout StudioConfig) -> Void)
    var currentProjectPath: String? { get }
    func remoteURLs() -> [String]
    func regenerateRemoteToken()
    func installMCPInClaude(_ done: @escaping (Bool, String) -> Void)
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// Small target/action shim so closures can drive AppKit controls.
private final class ActionBox: NSObject {
    let fn: () -> Void
    init(_ fn: @escaping () -> Void) { self.fn = fn }
    @objc func fire(_ sender: NSControl) { fn() }
}

final class StudioSettingsController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private enum Section: String, CaseIterable {
        case about = "About", general = "General", mcp = "MCP", music = "Music"
        case network = "Network", notifications = "Notifications", shortcuts = "Shortcuts"

        var symbol: String {
            switch self {
            case .about: return "info.circle"
            case .general: return "gearshape"
            case .mcp: return "powerplug"
            case .music: return "music.note"
            case .network: return "globe"
            case .notifications: return "bell"
            case .shortcuts: return "keyboard"
            }
        }

        var subtitle: String {
            switch self {
            case .about: return "Version info and updates"
            case .general: return "Layout, fonts and tiles"
            case .mcp: return "Let Claude Code and Codex see your Studio"
            case .music: return "Control Spotify or Apple Music from Studio"
            case .network: return "Control how other devices can access Studio"
            case .notifications: return "Get notified when Claude Code needs your attention"
            case .shortcuts: return "Keyboard shortcuts in Studio"
            }
        }
    }

    weak var host: StudioSettingsHost?
    private var sheet: NSWindow?
    private let nav = NSTableView()
    private let content = FlippedView()
    private let scroll = NSScrollView()
    private var section: Section = .about
    private var actions: [ActionBox] = []

    func present(on parent: NSWindow, host: StudioSettingsHost) {
        self.host = host
        let w = sheet ?? build()
        sheet = w
        show(section)
        parent.beginSheet(w)
    }

    @objc private func close() {
        guard let s = sheet else { return }
        s.sheetParent?.endSheet(s)
    }

    private func build() -> NSWindow {
        let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 520),
                        styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.appearance = NSAppearance(named: .darkAqua)
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(white: 0.075, alpha: 1).cgColor
        w.contentView = root

        let title = NSTextField(labelWithString: "Settings")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let x = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")!, target: self, action: #selector(close))
        x.isBordered = false
        x.contentTintColor = .secondaryLabelColor
        x.keyEquivalent = "\u{1b}"
        let sep = NSBox(); sep.boxType = .custom; sep.borderWidth = 0; sep.fillColor = NSColor.white.withAlphaComponent(0.08)
        let vsep = NSBox(); vsep.boxType = .custom; vsep.borderWidth = 0; vsep.fillColor = NSColor.white.withAlphaComponent(0.08)

        nav.addTableColumn(NSTableColumn(identifier: .init("n")))
        nav.headerView = nil
        nav.backgroundColor = .clear
        nav.style = .plain
        nav.rowHeight = 34
        nav.intercellSpacing = NSSize(width: 0, height: 2)
        nav.dataSource = self
        nav.delegate = self
        let navScroll = NSScrollView()
        navScroll.documentView = nav
        navScroll.drawsBackground = false

        scroll.documentView = content
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        for v in [title, x, sep, navScroll, vsep, scroll] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            x.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            x.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            sep.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 16),
            sep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sep.heightAnchor.constraint(equalToConstant: 1),
            navScroll.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 8),
            navScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            navScroll.widthAnchor.constraint(equalToConstant: 184),
            navScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            vsep.topAnchor.constraint(equalTo: sep.bottomAnchor),
            vsep.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            vsep.leadingAnchor.constraint(equalTo: navScroll.trailingAnchor, constant: 8),
            vsep.widthAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: sep.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: vsep.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        nav.reloadData()
        nav.selectRowIndexes([0], byExtendingSelection: false)
        return w
    }

    // MARK: Nav

    func numberOfRows(in tableView: NSTableView) -> Int { Section.allCases.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let s = Section.allCases[row]
        let v = NSTableCellView()
        let icon = NSImageView(image: NSImage(systemSymbolName: s.symbol, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))!)
        icon.contentTintColor = .secondaryLabelColor
        let l = NSTextField(labelWithString: s.rawValue)
        l.font = .systemFont(ofSize: 13.5)
        l.textColor = .secondaryLabelColor
        for x in [icon, l] { x.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(x) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            l.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            l.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        return v
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        final class R: NSTableRowView {
            override func drawSelection(in dirtyRect: NSRect) {
                NSColor.white.withAlphaComponent(0.08).setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 7, yRadius: 7).fill()
            }
        }
        return R()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let r = nav.selectedRow
        guard r >= 0 else { return }
        show(Section.allCases[r])
    }

    // MARK: Building blocks

    private func label(_ s: String, size: CGFloat = 13.5, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        return l
    }

    private func act<C: NSControl>(_ c: C, _ fn: @escaping (C) -> Void) {
        let a = ActionBox { [weak c] in if let c { fn(c) } }
        actions.append(a)
        c.target = a
        c.action = #selector(ActionBox.fire(_:))
    }

    private func toggle(_ on: Bool, _ fn: @escaping (Bool) -> Void) -> NSSwitch {
        let s = NSSwitch()
        s.state = on ? .on : .off
        act(s) { fn($0.state == .on) }
        return s
    }

    private func row(_ title: String, _ subtitle: String? = nil, _ control: NSView?) -> NSView {
        let t = label(title)
        let texts = NSStackView(views: [t])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        if let subtitle { texts.addArrangedSubview(label(subtitle, size: 11.5, color: .secondaryLabelColor)) }
        let h = NSStackView(views: [texts])
        h.orientation = .horizontal
        h.alignment = .centerY
        h.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        if let control {
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            h.addArrangedSubview(spacer)
            h.addArrangedSubview(control)
        }
        texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return h
    }

    private func card(_ rows: [NSView]) -> NSView {
        let v = NSStackView()
        v.orientation = .vertical
        v.alignment = .leading
        v.spacing = 0
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.045).cgColor
        v.layer?.cornerRadius = 10
        for (i, r) in rows.enumerated() {
            if i > 0 {
                let s = NSBox(); s.boxType = .custom; s.borderWidth = 0; s.fillColor = NSColor.white.withAlphaComponent(0.06)
                s.translatesAutoresizingMaskIntoConstraints = false
                s.heightAnchor.constraint(equalToConstant: 1).isActive = true
                v.addArrangedSubview(s)
                s.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true
            }
            v.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true
        }
        return v
    }

    private func button(_ title: String, _ fn: @escaping () -> Void) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.bezelStyle = .rounded
        act(b) { _ in fn() }
        return b
    }

    private func keycaps(_ keys: [String]) -> NSView {
        let s = NSStackView(views: keys.map { k in
            let l = NSTextField(labelWithString: k)
            l.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            l.alignment = .center
            l.wantsLayer = true
            l.layer?.cornerRadius = 4
            l.layer?.borderWidth = 1
            l.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
            l.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            l.translatesAutoresizingMaskIntoConstraints = false
            l.widthAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
            l.heightAnchor.constraint(equalToConstant: 22).isActive = true
            return l
        })
        s.spacing = 4
        return s
    }

    // MARK: Sections

    private func show(_ s: Section) {
        section = s
        actions.removeAll()
        content.subviews.forEach { $0.removeFromSuperview() }
        guard let host else { return }
        let blocks: [NSView]
        switch s {
        case .about: blocks = aboutPage()
        case .general: blocks = generalPage(host)
        case .mcp: blocks = mcpPage(host)
        case .music: blocks = musicPage(host)
        case .network: blocks = networkPage(host)
        case .notifications: blocks = notificationsPage(host)
        case .shortcuts: blocks = shortcutsPage()
        }

        let header = NSStackView(views: [label(s.rawValue, size: 17, weight: .medium), label(s.subtitle, size: 12.5, color: .secondaryLabelColor)])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 3
        let col = NSStackView(views: [header] + blocks)
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 14
        col.setCustomSpacing(20, after: header)
        col.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(col)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            col.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            col.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            col.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            col.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
        ])
        for b in blocks where !(b is NSTextField) {
            b.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        }
        for b in blocks { if let t = b as? NSTextField { t.preferredMaxLayoutWidth = 520 } }
        scroll.contentView.scroll(to: .zero)
    }

    private func aboutPage() -> [NSView] {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 36).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 36).isActive = true
        let texts = NSStackView(views: [label("Agentbar v\(version)", weight: .medium),
                                        label("Studio · editor, terminals and live preview", size: 11.5, color: .secondaryLabelColor)])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let check = button("Check for Updates") {
            NSWorkspace.shared.open(URL(string: "https://github.com/karthiknagpuri/sudoor/releases")!)
        }
        let h = NSStackView(views: [icon, texts, spacer, check])
        h.alignment = .centerY
        h.spacing = 12
        h.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        return [card([h]), label("Check for Updates opens the releases page.", size: 11.5, color: .tertiaryLabelColor)]
    }

    private func generalPage(_ host: StudioSettingsHost) -> [NSView] {
        let cfg = host.config
        let layout = NSPopUpButton()
        layout.addItems(withTitles: StudioLayout.allCases.map(\.title))
        layout.selectItem(at: StudioLayout.allCases.firstIndex(of: cfg.layout) ?? 0)
        act(layout) { [weak host] c in
            let i = c.indexOfSelectedItem
            host?.updateConfig { $0.layout = StudioLayout.allCases[i] }
        }
        func sizeStepper(_ value: Double, _ set: @escaping (Double) -> Void) -> NSView {
            let l = NSTextField(labelWithString: String(format: "%.1f pt", value))
            l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            let st = NSStepper()
            st.minValue = 9; st.maxValue = 24; st.increment = 0.5; st.doubleValue = value
            act(st) { c in
                let v = c.doubleValue
                l.stringValue = String(format: "%.1f pt", v)
                set(v)
            }
            return NSStackView(views: [l, st])
        }
        let canvas = NSTextField(string: cfg.canvasURL)
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.widthAnchor.constraint(equalToConstant: 220).isActive = true
        act(canvas) { [weak host] c in
            let v = c.stringValue.trimmingCharacters(in: .whitespaces)
            if let u = URL(string: v), u.scheme == "https" { host?.updateConfig { $0.canvasURL = v } }
        }
        return [
            card([
                row("Default layout", "New projects open with this tile layout", layout),
                row("Terminal font size", nil, sizeStepper(cfg.terminalFontSize) { [weak host] v in host?.updateConfig { $0.terminalFontSize = v } }),
                row("Editor font size", nil, sizeStepper(cfg.editorFontSize) { [weak host] v in host?.updateConfig { $0.editorFontSize = v } }),
                row("Show file tree", "File list beside the editor", toggle(cfg.showFileTree) { [weak host] on in host?.updateConfig { $0.showFileTree = on } }),
                row("Canvas URL", "Whiteboard loaded in the Canvas tile (https)", canvas),
            ]),
        ]
    }

    private func mcpPage(_ host: StudioSettingsHost) -> [NSView] {
        let cfg = host.config
        let exe = Bundle.main.executablePath ?? "~/Applications/Agentbar.app/Contents/MacOS/agentbar"
        let cmd = "claude mcp add --scope user agentbar -- \"\(exe)\" --mcp"
        let cmdField = NSTextField(wrappingLabelWithString: cmd)
        cmdField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        cmdField.isSelectable = true
        cmdField.textColor = .secondaryLabelColor
        let status = label("", size: 11.5, color: .secondaryLabelColor)
        let install = button("Add to Claude Code") { [weak host] in
            status.stringValue = "Running…"
            host?.installMCPInClaude { ok, msg in status.stringValue = (ok ? "Added. " : "Failed: ") + msg }
        }
        let copy = button("Copy") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cmd, forType: .string)
            status.stringValue = "Copied."
        }
        let cmdRow = NSStackView(views: [cmdField, NSView(), copy, install])
        cmdRow.alignment = .centerY
        cmdRow.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        cmdField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let statusRow = NSStackView(views: [status])
        statusRow.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 10, right: 16)
        let servers = StudioMCPConfig.servers(project: host.currentProjectPath)
        let serverRows: [NSView] = servers.isEmpty
            ? [row("No MCP servers configured", "Claude Code reads ~/.claude.json and the project's .mcp.json", nil)]
            : servers.map { row($0.name, "\($0.kind) · \($0.scope)", nil) }
        return [
            card([
                row("Share Studio context", "Agents can read open files, unsaved edits, terminal output and the preview URL (tools: studio_state, terminal_output, preview_url)",
                    toggle(cfg.mcpEnabled) { [weak host] on in host?.updateConfig { $0.mcpEnabled = on } }),
                row("Agent control", "The Coordinator can start, message and stop agent panes, each in its own git worktree. Starting a Coordinator turns this on.",
                    toggle(cfg.agentControl) { [weak host] on in host?.updateConfig { $0.agentControl = on } }),
                cmdRow, statusRow,
            ]),
            label("Configured for Claude Code", size: 12, weight: .medium, color: .tertiaryLabelColor),
            card(serverRows),
            label("While sharing is on, Studio keeps a snapshot in ~/.island/studio-state.json (only you can read it). Turning it off deletes the file.",
                  size: 11.5, color: .tertiaryLabelColor),
        ]
    }

    private func musicPage(_ host: StudioSettingsHost) -> [NSView] {
        let cfg = host.config
        return [
            card([
                row("Spotify", nil, toggle(cfg.musicSpotify) { [weak host] on in host?.updateConfig { $0.musicSpotify = on } }),
                row("Apple Music", nil, toggle(cfg.musicAppleMusic) { [weak host] on in host?.updateConfig { $0.musicAppleMusic = on } }),
            ]),
            label("When enabled, a music indicator appears in the header while music is playing. Click it to play, pause or skip. macOS asks for permission to control these apps on first use.",
                  size: 11.5, color: .tertiaryLabelColor),
        ]
    }

    private func networkPage(_ host: StudioSettingsHost) -> [NSView] {
        let cfg = host.config
        var rows: [NSView] = [
            row("Allow remote access", "A read-only page with your projects and live terminal output, for your phone or another Mac on the same Wi-Fi",
                toggle(cfg.remoteEnabled) { [weak self, weak host] on in
                    host?.updateConfig { $0.remoteEnabled = on }
                    self?.show(.network)
                }),
        ]
        if cfg.remoteEnabled {
            let urls = host.remoteURLs()
            for u in urls {
                let f = NSTextField(wrappingLabelWithString: u)
                f.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
                f.isSelectable = true
                let copy = button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(u, forType: .string)
                }
                let h = NSStackView(views: [f, NSView(), copy])
                h.alignment = .centerY
                h.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
                rows.append(h)
            }
            if urls.isEmpty { rows.append(row("No network connection", "Join a Wi-Fi network to get a link", nil)) }
            rows.append(row("New link", "Invalidates the old link on every device",
                            button("Regenerate") { [weak self, weak host] in host?.regenerateRemoteToken(); self?.show(.network) }))
        }
        return [
            card(rows),
            label("Anyone on your network who has the link can read terminal output, so treat it like a password. It cannot type into terminals or change files. Traffic is plain HTTP on your local network.",
                  size: 11.5, color: .tertiaryLabelColor),
        ]
    }

    private func notificationsPage(_ host: StudioSettingsHost) -> [NSView] {
        let cfg = host.config
        let value = NSTextField(string: String(Int(cfg.notificationDelay)))
        value.alignment = .center
        value.translatesAutoresizingMaskIntoConstraints = false
        value.widthAnchor.constraint(equalToConstant: 56).isActive = true
        let slider = NSSlider(value: cfg.notificationDelay, minValue: 0, maxValue: 60, target: nil, action: nil)
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.widthAnchor.constraint(equalToConstant: 300).isActive = true
        act(slider) { [weak host] c in
            let v = c.doubleValue.rounded()
            value.stringValue = String(Int(v))
            host?.updateConfig { $0.notificationDelay = v }
        }
        act(value) { [weak host] c in
            let v = min(60, max(0, Double(c.stringValue) ?? 10))
            slider.doubleValue = v
            host?.updateConfig { $0.notificationDelay = v }
        }
        let delayRow = NSStackView(views: [slider, value, label("sec", color: .secondaryLabelColor)])
        delayRow.alignment = .centerY
        delayRow.spacing = 12
        let delayBox = NSStackView(views: [label("Notification Delay"), delayRow,
                                           label("How long an agent must sit idle before you are notified (lets you answer locally first)",
                                                 size: 11.5, color: .tertiaryLabelColor)])
        delayBox.orientation = .vertical
        delayBox.alignment = .leading
        delayBox.spacing = 10
        delayBox.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        return [
            card([row("Enable notifications", "Native macOS notifications when a Claude or Codex tab goes quiet while you are elsewhere",
                      toggle(cfg.notificationsEnabled) { [weak host] on in host?.updateConfig { $0.notificationsEnabled = on } })]),
            card([delayBox]),
        ]
    }

    private func shortcutsPage() -> [NSView] {
        var blocks: [NSView] = []
        for (name, items) in StudioShortcuts.sections {
            blocks.append(label(name, size: 12, weight: .medium, color: .tertiaryLabelColor))
            blocks.append(card(items.map { row($0.title, nil, keycaps($0.keys)) }))
        }
        return blocks
    }
}
