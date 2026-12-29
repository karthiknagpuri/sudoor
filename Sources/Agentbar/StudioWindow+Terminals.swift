import AppKit
import SwiftTerm
import AgentbarCore

extension StudioWindowController {
    // MARK: Terminal tile

    @discardableResult
    func addTerminal(_ s: ProjectSession, title: String, command: String?, agent: String?, focus: Bool = true,
                             cwd: String? = nil, configure: ((StudioTerminal) -> Void)? = nil) -> StudioTerminal {
        let t = StudioTerminal(cwd: cwd ?? s.path, title: title, command: command, agent: agent, fontSize: cfg.terminalFontSize)
        configure?(t)
        t.onChange = { [weak self] in self?.refreshTerminalTabsOnly(); self?.refreshChrome() }
        s.terminals.append(t)
        s.activeTerminal = s.terminals.count - 1
        if current === s {
            refreshTerminalTile()
            refreshChrome()
            if focus { self.focus(.terminal) }
        }
        return t
    }

    func refreshTerminalTabsOnly() {
        guard let s = current else { tiles[.terminal]?.setTabs([], active: 0); return }
        tiles[.terminal]?.setTabs(s.terminals.enumerated().map { i, t in
            StudioTabSpec(title: t.displayName, symbol: t.symbol, dimmed: t.exited, dot: statusDot(t, active: i == s.activeTerminal))
        }, active: s.activeTerminal)
        updateAgentControls()
    }

    func refreshTerminalTile() {
        termHost.subviews.forEach { $0.removeFromSuperview() }
        refreshTerminalTabsOnly()
        guard let s = current, s.activeTerminal < s.terminals.count else { return }
        let v = s.terminals[s.activeTerminal].view
        v.translatesAutoresizingMaskIntoConstraints = false
        termHost.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: termHost.leadingAnchor, constant: 8),
            v.trailingAnchor.constraint(equalTo: termHost.trailingAnchor, constant: -2),
            v.topAnchor.constraint(equalTo: termHost.topAnchor, constant: 6),
            v.bottomAnchor.constraint(equalTo: termHost.bottomAnchor, constant: -4),
        ])
    }

    func selectTerminal(_ i: Int, focus f: Bool) {
        guard let s = current, i < s.terminals.count else { return }
        s.activeTerminal = i
        refreshTerminalTile()
        if f { focus(.terminal) }
    }

    func closeTerminal(at i: Int) {
        guard let s = current, i < s.terminals.count else { return }
        s.terminals[i].terminate()
        s.terminals.remove(at: i)
        s.activeTerminal = max(0, min(s.activeTerminal >= i ? s.activeTerminal - 1 : s.activeTerminal, s.terminals.count - 1))
        refreshTerminalTile()
        refreshChrome()
        if !s.terminals.isEmpty { focus(.terminal) }
    }

    @objc func newTerminal() {
        guard let s = current else { return }
        ensureTile(.terminal)
        addTerminal(s, title: "zsh", command: nil, agent: nil)
    }

    func runInTerminal(_ name: String, command: String, agent: String?) {
        guard let s = current else { NSSound.beep(); return }
        ensureTile(.terminal)
        addTerminal(s, title: name, command: command, agent: agent)
    }

    func npmScripts(_ s: ProjectSession) -> [String] {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: s.path + "/package.json")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let scripts = j["scripts"] as? [String: Any] else { return [] }
        return scripts.keys.sorted()
    }

    func menuItem(_ title: String, _ sym: String?, _ fn: @escaping () -> Void) -> NSMenuItem {
        let box = ClosureMenuItem(fn)
        let i = NSMenuItem(title: title, action: #selector(ClosureMenuItem.fire(_:)), keyEquivalent: "")
        i.target = box
        i.representedObject = box     // keeps the box alive with the item
        i.image = sym.flatMap { StudioStyle.symbol($0, 12) }
        return i
    }

    func terminalPlusMenu(_ anchor: NSView) {
        guard let s = current else { return }
        let m = NSMenu()
        m.addItem(menuItem("New Shell", "apple.terminal") { [weak self] in self?.newTerminal() })
        m.addItem(menuItem("Claude Code", "sparkle") { [weak self] in self?.runInTerminal("claude", command: "claude", agent: "claude") })
        m.addItem(menuItem("Codex", "chevron.left.forwardslash.chevron.right") { [weak self] in self?.runInTerminal("codex", command: "codex", agent: "codex") })
        let scripts = npmScripts(s)
        if !scripts.isEmpty {
            m.addItem(.separator())
            for name in scripts {
                m.addItem(menuItem("npm run \(name)", "play.fill") { [weak self] in self?.runInTerminal(name, command: "npm run \(name)", agent: name) })
            }
        }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.maxY + 4), in: anchor)
    }
}
