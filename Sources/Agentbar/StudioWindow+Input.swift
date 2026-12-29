import AppKit
import Carbon.HIToolbox
import SwiftTerm
import AgentbarCore

/// A key plus exactly the modifiers held with it.
private struct KeyChord: Hashable {
    let modifiers: UInt
    let key: Int

    init(_ flags: NSEvent.ModifierFlags, _ key: Int) {
        modifiers = flags.intersection([.command, .shift, .option, .control]).rawValue
        self.key = key
    }
}

/// Terminal line editing: macOS-style keys → readline sequences.
private let lineEditing: [KeyChord: String] = [
    KeyChord([.command], kVK_Delete): "\u{15}",
    KeyChord([.option], kVK_Delete): "\u{1b}\u{7f}",
    KeyChord([.command], kVK_ForwardDelete): "\u{0b}",
    KeyChord([.option], kVK_ForwardDelete): "\u{1b}d",
    KeyChord([.command], kVK_LeftArrow): "\u{01}",
    KeyChord([.command], kVK_RightArrow): "\u{05}",
    KeyChord([.option], kVK_LeftArrow): "\u{1b}b",
    KeyChord([.option], kVK_RightArrow): "\u{1b}f",
]

private let shortcuts: [KeyChord: (StudioWindowController) -> Void] = {
    var map: [KeyChord: (StudioWindowController) -> Void] = [
        KeyChord([.command], kVK_ANSI_K): { $0.showCommandBar() },
        KeyChord([.command], kVK_ANSI_B): { $0.toggleSidebar() },
        KeyChord([.command, .shift], kVK_ANSI_E): { $0.showFilesSidebar() },
        KeyChord([.command, .shift], kVK_ANSI_J): { $0.showProjectsSidebar() },
        KeyChord([.command], kVK_ANSI_P): { $0.showFileSearch() },
        KeyChord([.command, .shift], kVK_ANSI_F): { $0.showGlobalSearch() },
        KeyChord([.command], kVK_ANSI_W): { $0.closeFocusedTab() },
        KeyChord([.control], kVK_Escape): { $0.closeAllTiles() },
        KeyChord([.command], kVK_ANSI_Period): { $0.toggleFocusMode() },
        KeyChord([.command], kVK_ANSI_Comma): { $0.showSettings() },
        KeyChord([.command], kVK_ANSI_T): { $0.newTerminal() },
        KeyChord([.command], kVK_ANSI_N): { $0.newFile() },
        KeyChord([.command], kVK_ANSI_S): { $0.saveFile() },
        KeyChord([.command], kVK_ANSI_R): { $0.webReload() },
        KeyChord([.option, .command], kVK_ANSI_I): { $0.toggleDevTools() },
        KeyChord([.control, .command], kVK_LeftArrow): { $0.moveFocus(dx: -1, dy: 0) },
        KeyChord([.control, .command], kVK_RightArrow): { $0.moveFocus(dx: 1, dy: 0) },
        KeyChord([.control, .command], kVK_UpArrow): { $0.moveFocus(dx: 0, dy: 1) },
        KeyChord([.control, .command], kVK_DownArrow): { $0.moveFocus(dx: 0, dy: -1) },
        KeyChord([.option, .command], kVK_LeftArrow): { $0.cycleTab(-1) },
        KeyChord([.option, .command], kVK_RightArrow): { $0.cycleTab(1) },
        KeyChord([.control, .shift], kVK_ANSI_N): { $0.newWorktree() },
    ]
    // ⌃1 to ⌃5 toggle tiles, ⌃⇧1 to ⌃⇧3 switch worktrees.
    let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5]
    for (i, key) in digits.enumerated() {
        map[KeyChord([.control], key)] = { $0.toggleTile(StudioTileKind.allCases[i]) }
        if i < 3 { map[KeyChord([.control, .shift], key)] = { $0.switchWorktree(i) } }
    }
    return map
}()

extension StudioWindowController {
    // MARK: Main menu

    func installMainMenu() {
        if savedMainMenu == nil { savedMainMenu = NSApp.mainMenu ?? NSMenu() }
        let bar = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) {
            let host = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu(title: title)
            items.forEach { m.addItem($0) }
            host.submenu = m
            bar.addItem(host)
        }
        func item(_ t: String, _ a: Selector, _ k: String = "", _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            i.target = target
            return i
        }
        sub("Agentbar", [
            item("Settings…", #selector(showSettings), ",", target: self),
            .separator(),
            item("Close Studio", #selector(NSWindow.performClose(_:)), "w", [.command, .shift]),
        ])
        sub("File", [
            item("New Terminal", #selector(newTerminal), "t", target: self),
            item("New File…", #selector(newFile), "n", target: self),
            item("New Worktree…", #selector(newWorktree), "n", [.control, .shift], target: self),
            .separator(),
            item("Save", #selector(saveFile), "s", target: self),
            item("Close Tab", #selector(closeFocusedTab), "w", target: self),
        ])
        sub("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            { let f = item("Find…", #selector(NSTextView.performFindPanelAction(_:)), "f"); f.tag = Int(NSFindPanelAction.showFindPanel.rawValue); return f }(),
        ])
        sub("View", [
            item("Command Bar", #selector(showCommandBar), "k", target: self),
            item("File Search", #selector(showFileSearch), "p", target: self),
            item("Global Search", #selector(showGlobalSearch), "f", [.command, .shift], target: self),
            .separator(),
            item("Toggle Sidebar", #selector(toggleSidebar), "b", target: self),
            item("Explorer", #selector(showFilesSidebar), "e", [.command, .shift], target: self),
            item("Projects", #selector(showProjectsSidebar), "j", [.command, .shift], target: self),
            .separator(),
            item("Focus Mode", #selector(toggleFocusMode), ".", target: self),
            item("Close All Panels", #selector(closeAllTiles), "\u{1b}", [.control], target: self),
            .separator(),
            item("Reload Preview", #selector(webReload), "r", target: self),
            item("Toggle DevTools", #selector(toggleDevTools), "i", [.command, .option], target: self),
        ])
        NSApp.mainMenu = bar
    }

    // MARK: Keyboard + mouse

    func installMonitors() {
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, e.window === self.window, self.window?.attachedSheet == nil else { return e }
                return self.handleKey(e) ? nil : e
            }
        }
        if mouseMonitor == nil {
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
                guard let self, e.window === self.window else { return e }
                if let k = self.tileKind(at: e.locationInWindow) { self.focusedKind = k }
                return e
            }
        }
    }

    func removeMonitors() {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
    }

    func handleKey(_ e: NSEvent) -> Bool {
        let chord = KeyChord(e.modifierFlags, Int(e.keyCode))
        if let term = window?.firstResponder as? StudioTermView, let seq = lineEditing[chord] {
            term.send(txt: seq)
            return true
        }
        guard let action = shortcuts[chord] else { return false }
        action(self)
        return true
    }

    func tileKind(at p: NSPoint) -> StudioTileKind? {
        for (k, t) in tiles where t.window != nil && !t.isHidden {
            if t.convert(t.bounds, to: nil).contains(p) { return k }
        }
        return nil
    }

    /// Focus a tile: make its main view first responder (and move the blur).
    func focus(_ k: StudioTileKind) {
        guard let s = current, s.tiles.contains(k) else { return }
        focusedKind = k
        switch k {
        case .terminal:
            if s.activeTerminal < s.terminals.count { window?.makeFirstResponder(s.terminals[s.activeTerminal].view) }
        case .editor: window?.makeFirstResponder(textView)
        case .preview:
            if s.activeWeb < s.webTabs.count { window?.makeFirstResponder(s.webTabs[s.activeWeb].webView) }
        case .canvas: if let c = canvasView { window?.makeFirstResponder(c) }
        case .notes: window?.makeFirstResponder(notesView)
        }
        applyFocusVeils()
    }

    func moveFocus(dx: CGFloat, dy: CGFloat) {
        guard let from = tiles[focusedKind], from.window != nil else { if let k = current?.tiles.first { focus(k) }; return }
        let fr = from.convert(from.bounds, to: nil)
        var best: (StudioTileKind, CGFloat)?
        for (k, t) in tiles where k != focusedKind && t.window != nil {
            let r = t.convert(t.bounds, to: nil)
            let vx = r.midX - fr.midX, vy = r.midY - fr.midY
            let along = vx * dx + vy * dy
            guard along > 1 else { continue }
            let cost = along + abs(dx != 0 ? vy : vx) * 2
            if best == nil || cost < best!.1 { best = (k, cost) }
        }
        if let b = best { focus(b.0) }
    }

    // MARK: Focus mode

    @objc func toggleFocusMode() {
        focusMode.toggle()
        focusButton.contentTintColor = focusMode ? StudioStyle.accent : .secondaryLabelColor
        if focusMode, !(current?.tiles.contains(focusedKind) ?? false), let k = current?.tiles.first { focusedKind = k }
        applyFocusVeils()
    }

    func applyFocusVeils() {
        // Flow mode blurs everything OUTSIDE the window; tiles stay sharp and
        // only the focused tile gets an accent outline.
        for (k, t) in tiles {
            t.isFocusMode = focusMode
            t.setFocused(k == focusedKind, veiled: false)
        }
        focusMode ? showFlowBackdrop() : hideFlowBackdrop()
    }

    /// One borderless blurred window per screen, ordered just below Studio.
    func showFlowBackdrop() {
        guard let window, window.isVisible else { return }
        if flowBackdrops.isEmpty {
            for screen in NSScreen.screens {
                let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
                w.isReleasedWhenClosed = false
                w.isOpaque = false
                w.backgroundColor = .clear
                w.hasShadow = false
                w.level = window.level
                w.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
                let fx = NSVisualEffectView()
                fx.material = .fullScreenUI
                fx.blendingMode = .behindWindow
                fx.state = .active
                let dim = FlowBackdropView()
                dim.onClick = { [weak self] in self?.toggleFocusMode() }
                dim.toolTip = "Click to leave flow mode (⌘.)"
                fx.addSubview(dim)
                dim.frame = fx.bounds
                dim.autoresizingMask = [.width, .height]
                w.contentView = fx
                w.setFrame(screen.frame, display: false)
                w.alphaValue = 0
                flowBackdrops.append(w)
            }
        }
        for w in flowBackdrops { w.order(.below, relativeTo: window.windowNumber) }
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.25
            flowBackdrops.forEach { $0.animator().alphaValue = 1 }
        }
    }

    func hideFlowBackdrop() {
        guard !flowBackdrops.isEmpty else { return }
        let ws = flowBackdrops
        flowBackdrops = []
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.2
            ws.forEach { $0.animator().alphaValue = 0 }
        }, completionHandler: { ws.forEach { $0.orderOut(nil) } })
    }
}
