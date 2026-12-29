import AppKit
import AgentbarCore

extension StudioWindowController {
    // MARK: Layout

    @objc func layoutTapped(_ sender: NSButton) {
        let m = NSMenu()
        for l in StudioLayout.allCases {
            let i = NSMenuItem(title: l.title, action: #selector(layoutPicked(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = l.rawValue
            i.image = layoutIcon(l)
            i.state = current?.layout == l ? .on : .off
            m.addItem(i)
        }
        m.addItem(.separator())
        for (n, k) in StudioTileKind.allCases.enumerated() {
            let i = NSMenuItem(title: k.title, action: #selector(tileMenuPicked(_:)), keyEquivalent: "\(n + 1)")
            i.keyEquivalentModifierMask = .control
            i.target = self
            i.tag = n
            i.state = current?.tiles.contains(k) == true ? .on : .off
            m.addItem(i)
        }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 6), in: sender)
    }

    /// Layout thumbnails for the picker (first tile highlighted).
    func layoutIcon(_ l: StudioLayout) -> NSImage {
        NSImage(size: NSSize(width: 34, height: 24), flipped: true) { r in
            let g: CGFloat = 2, w = r.width, h = r.height
            let cells: [NSRect]
            switch l {
            case .classic:
                cells = [NSRect(x: 0, y: 0, width: w / 2 - g / 2, height: h * 0.62),
                         NSRect(x: w / 2 + g / 2, y: 0, width: w / 2 - g / 2, height: h * 0.62),
                         NSRect(x: 0, y: h * 0.62 + g, width: w, height: h * 0.38 - g)]
            case .fibonacci:
                cells = [NSRect(x: 0, y: 0, width: w / 2 - g / 2, height: h),
                         NSRect(x: w / 2 + g / 2, y: 0, width: w / 2 - g / 2, height: h / 2 - g / 2),
                         NSRect(x: w / 2 + g / 2, y: h / 2 + g / 2, width: w / 2 - g / 2, height: h / 2 - g / 2)]
            case .grid:
                cells = (0..<4).map { i in NSRect(x: CGFloat(i % 2) * (w / 2 + g / 2), y: CGFloat(i / 2) * (h / 2 + g / 2),
                                                  width: w / 2 - g / 2, height: h / 2 - g / 2) }
            case .columns:
                cells = (0..<3).map { i in NSRect(x: CGFloat(i) * (w + g) / 3, y: 0, width: (w - 2 * g) / 3, height: h) }
            case .rows:
                cells = (0..<3).map { i in NSRect(x: 0, y: CGFloat(i) * (h + g) / 3, width: w, height: (h - 2 * g) / 3) }
            }
            for (i, c) in cells.enumerated() {
                NSColor.white.withAlphaComponent(i == 0 ? 0.85 : 0.35).setFill()
                NSBezierPath(roundedRect: c, xRadius: 2, yRadius: 2).fill()
            }
            return true
        }
    }

    @objc func layoutPicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let l = StudioLayout(rawValue: raw) else { return }
        setLayout(l)
    }

    func setLayout(_ l: StudioLayout) {
        current?.layout = l
        rebuildLayout()
        persistState()
    }

    @objc func tileMenuPicked(_ sender: NSMenuItem) { toggleTile(StudioTileKind.allCases[sender.tag]) }
    @objc func emptyTileTapped(_ sender: NSButton) { toggleTile(StudioTileKind.allCases[sender.tag]) }

    func toggleTile(_ k: StudioTileKind) {
        guard let s = current else { NSSound.beep(); return }
        if s.tiles.contains(k) { s.tiles.removeAll { $0 == k } } else { ensureTile(k, rebuild: false) }
        rebuildLayout()
        if s.tiles.contains(k) { focus(k) }
        persistState()
    }

    func ensureTile(_ k: StudioTileKind, rebuild: Bool = true) {
        guard let s = current, !s.tiles.contains(k) else { return }
        let order = StudioTileKind.allCases
        s.tiles.append(k)
        s.tiles.sort { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! }
        if k == .terminal && s.terminals.isEmpty { addTerminal(s, title: "zsh", command: nil, agent: nil, focus: false) }
        if rebuild { rebuildLayout() }
    }

    @objc func closeAllTiles() {
        current?.tiles = []
        if focusMode { toggleFocusMode() }
        rebuildLayout()
        persistState()
    }

    func rebuildLayout() {
        tileHost.subviews.forEach { $0.removeFromSuperview() }
        for t in tiles.values { t.removeFromSuperview() }
        refreshChrome()
        guard let s = current, !s.tiles.isEmpty else {
            emptyState.translatesAutoresizingMaskIntoConstraints = false
            tileHost.addSubview(emptyState)
            NSLayoutConstraint.activate([
                emptyState.centerXAnchor.constraint(equalTo: tileHost.centerXAnchor),
                emptyState.centerYAnchor.constraint(equalTo: tileHost.centerYAnchor),
            ])
            return
        }
        if s.tiles.contains(.canvas) { loadCanvasIfNeeded() }
        let views: [NSView] = s.tiles.map { tiles[$0]! }
        func split(_ vertical: Bool, _ vs: [NSView]) -> NSView {
            if vs.count == 1 { return vs[0] }
            let sv = GaplessSplit()
            sv.isVertical = vertical
            sv.dividerStyle = .thin
            vs.forEach { sv.addArrangedSubview($0) }
            for i in vs.indices { sv.setHoldingPriority(.init(260), forSubviewAt: i) }
            return sv
        }
        let root: NSView
        switch (s.layout, views.count) {
        case (_, 1): root = views[0]
        case (.classic, _):
            // Editor, preview and canvas side by side, terminal along the bottom.
            let top = s.tiles.filter { $0 != .terminal }.map { tiles[$0]! as NSView }
            if s.tiles.contains(.terminal) {
                let sv = split(false, [split(true, top), tiles[.terminal]!])
                sv.layoutSubtreeIfNeeded()
                pin(sv, in: tileHost)
                tileHost.layoutSubtreeIfNeeded()
                if let ts = sv as? NSSplitView {
                    ts.arrangedSubviews.first.map(equalize)
                    ts.setPosition(ts.bounds.height * 0.64, ofDividerAt: 0)
                }
                applyFocusVeils()
                return
            }
            root = split(true, top)
        case (.columns, _): root = split(true, views)
        case (.rows, _): root = split(false, views)
        case (.fibonacci, _):
            // First tile takes half; the rest spiral, alternating direction.
            func fib(_ vs: [NSView], vertical: Bool) -> NSView {
                vs.count == 1 ? vs[0] : split(vertical, [vs[0], fib(Array(vs.dropFirst()), vertical: !vertical)])
            }
            root = fib(views, vertical: true)
        case (.grid, 2): root = split(true, views)
        case (.grid, _):
            root = split(false, [split(true, Array(views.prefix(2))), split(true, Array(views.dropFirst(2)))])
        }
        pin(root, in: tileHost)
        tileHost.layoutSubtreeIfNeeded()
        equalize(root)
        applyFocusVeils()
    }

    func equalize(_ v: NSView) {
        guard let sv = v as? NSSplitView else { return }
        let n = sv.arrangedSubviews.count
        let total = sv.isVertical ? sv.bounds.width : sv.bounds.height
        for i in 0..<max(0, n - 1) { sv.setPosition(total * CGFloat(i + 1) / CGFloat(n), ofDividerAt: i) }
        sv.layoutSubtreeIfNeeded()
        sv.arrangedSubviews.forEach(equalize)
    }
}
