import AppKit
import Darwin
import ServiceManagement
import AgentbarCore

extension MenuBarDelegate {
    // MARK: - Menu item icons

    /// The GitHub octocat mark, rendered once from vector path data as a template
    /// image (tints to the menu's label color). Bundles no asset.
    static let githubMark: NSImage = {
        let d = """
            M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15\
            -.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 \
            0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 \
            1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 \
            1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.001 8.001 0 0 0 16 8c0-4.42-3.58-8-8-8z
            """
        let bp = SVGPathParser(d).build()
        let px: CGFloat = 14
        let img = NSImage(size: NSSize(width: px, height: px))
        img.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.translateBy(x: 0, y: px); ctx.scaleBy(x: px / 16, y: -px / 16)   // SVG is y-down
            NSColor.black.setFill(); bp.fill()
        }
        img.unlockFocus()
        img.isTemplate = true
        return img
    }()

    /// A menu-sized SF Symbol image, or nil on macOS < 11 (item shows no icon).
    /// `label` feeds VoiceOver — icon-only buttons are unusable non-visually
    /// without it. Falls back to a humanized symbol name.
    func symbolIcon(_ name: String, label: String? = nil) -> NSImage? {
        guard #available(macOS 11.0, *) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let desc = label ?? name.replacingOccurrences(of: ".", with: " ")
        return NSImage(systemSymbolName: name, accessibilityDescription: desc)?.withSymbolConfiguration(cfg)
    }

    func customItem(_ view: NSView) -> NSMenuItem {
        let item = NSMenuItem()
        item.view = view
        return item
    }

    func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    func clipped(_ label: String, limit: Int) -> String {
        label.count > limit ? String(label.prefix(limit - 1)) + "…" : label
    }

    func colorForRisk(_ risk: String) -> NSColor {
        switch risk {
        case "critical", "high": return .systemRed
        case "medium": return .systemOrange
        default: return .tertiaryLabelColor
        }
    }

    func outcomeMark(_ outcome: String) -> String {
        if outcome.contains("approved") || outcome.contains("allowed") { return "OK" }
        if outcome.contains("denied") { return "DENY" }
        if outcome == "deferred" { return "WAIT" }
        return "ASK"
    }

    func loginEnabled() -> Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }

    static func rocketTemplate() -> NSImage {
        // Bundled alien mark, rendered as a template (tints to the menu bar).
        if let url = Bundle.main.url(forResource: "menubar", withExtension: "png"),
           let img = NSImage(contentsOf: url), img.size.height > 0 {
            let h: CGFloat = 27
            img.size = NSSize(width: (h * img.size.width / img.size.height).rounded(), height: h)
            img.isTemplate = true
            return img
        }
        // Fallback: 🚀 emoji silhouette.
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size)
        img.lockFocus()
        let glyph = "🚀" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14)]
        let g = glyph.size(withAttributes: attrs)
        glyph.draw(at: NSPoint(x: (size.width - g.width) / 2, y: (size.height - g.height) / 2), withAttributes: attrs)
        img.unlockFocus()
        img.isTemplate = true
        return img
    }

    /// The dino mark, loaded and sized once, tinted by StatusPill per frame.
    func dinoBaseImage() -> NSImage {
        if let d = dinoBase { return d }
        let img = Self.rocketTemplate()
        dinoBase = img
        return img
    }

    /// Re-renders the capsule from `pillContent` without touching disk —
    /// updateStatus() decides what to show; this only draws it.
    func redrawPill() {
        statusItem?.button?.image = StatusPill.render(pillContent, mark: dinoBaseImage())
    }

    /// Gentle vertical "bob" — the dino floats up and down inside the pill
    /// while a request is waiting (the timer is stopped when idle, see
    /// `setAttentionTimers`). Redraws only the capsule image ~12×/sec; the
    /// pending/handled counts come from the cached `pillContent`, so animating
    /// never re-reads the state files.
    @objc func animateIcon() {
        animPhase += 0.18
        pillContent.bob = sin(animPhase) * 1.5
        redrawPill()
    }

    // MARK: - Actions
    @objc func toggleBrowser() { browserPanel.toggle() }
    @objc func toggleStudio() { studio.toggle() }
    @objc func openWorkspaceStudio(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        studio.show(projectPath: path)
    }

    @objc func toggleTabs() { terminalTabs.toggle(); rebuildMenu() }

    // MARK: - Local servers menu

    func localServersTitle() -> String {
        let n = localServers.servers.count
        if !localServers.hasScanned { return "Local Servers" }
        return n == 0 ? "Local Servers — none"
            : "Local Servers — \(n) running"
    }

    func populateLocalServersMenu(_ m: NSMenu) {
        m.removeAllItems()
        let servers = localServers.servers
        if servers.isEmpty {
            m.addItem(disabledItem(localServers.hasScanned ? "No local servers running" : "Scanning…"))
            return
        }
        for s in servers {
            let ports = s.ports.map { ":\($0)" }.joined(separator: " ")
            let item = NSMenuItem(title: "\(s.command) \(ports)", action: nil, keyEquivalent: "")
            item.toolTip = "\(s.command) (pid \(s.pid)) listening on \(ports)"
            if let img = symbolIcon("server.rack") { item.image = img }
            let sub = NSMenu()
            for port in s.ports {
                let open = NSMenuItem(title: "Open localhost:\(port)",
                                      action: #selector(openLocalServer(_:)), keyEquivalent: "")
                open.target = self
                open.representedObject = NSNumber(value: port)
                if let img = symbolIcon("safari") { open.image = img }
                sub.addItem(open)
            }
            let companion = NSMenuItem(title: "Open in Companion Browser",
                                       action: #selector(openLocalServerInCompanion(_:)), keyEquivalent: "")
            companion.target = self
            companion.representedObject = NSNumber(value: s.ports.first ?? 80)
            if let img = symbolIcon("sidebar.right") { companion.image = img }
            sub.addItem(companion)
            sub.addItem(.separator())
            let stop = NSMenuItem(title: "Stop", action: #selector(stopLocalServer(_:)), keyEquivalent: "")
            stop.target = self
            stop.representedObject = NSNumber(value: s.pid)
            stop.toolTip = "Stop \(s.command) (pid \(s.pid)) — SIGTERM, same as ⌃C."
            if let img = symbolIcon("stop.circle") { stop.image = img }
            sub.addItem(stop)
            item.submenu = sub
            m.addItem(item)
        }
        if servers.count > 1 {
            m.addItem(.separator())
            let all = NSMenuItem(title: "Stop All", action: #selector(stopAllLocalServers), keyEquivalent: "")
            all.target = self
            m.addItem(all)
        }
    }

    @objc func stopLocalServer(_ sender: NSMenuItem) {
        guard let pid = (sender.representedObject as? NSNumber)?.int32Value else { return }
        localServers.stop(pid: pid)
    }

    @objc func openLocalServer(_ sender: NSMenuItem) {
        guard let port = (sender.representedObject as? NSNumber)?.intValue,
              let url = URL(string: "http://localhost:\(port)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func openLocalServerInCompanion(_ sender: NSMenuItem) {
        guard let port = (sender.representedObject as? NSNumber)?.intValue else { return }
        browserPanel.open(url: URL(string: "http://localhost:\(port)"))
    }

    @objc func stopAllLocalServers() {
        let names = localServers.servers.map { s in
            "\(s.command) " + s.ports.map { ":\($0)" }.joined(separator: " ")
        }
        let alert = NSAlert()
        alert.messageText = "Stop \(names.count) local servers?"
        alert.informativeText = names.joined(separator: "\n")
        alert.addButton(withTitle: "Stop All")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        localServers.stopAll()
    }
}
