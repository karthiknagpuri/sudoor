import AppKit
import Darwin
import AgentbarCore

extension MenuBarDelegate {
    // MARK: - Bookmarks

    /// Saved bookmarks, or a seeded default set written on first run.
    func bookmarkRegistry() -> [Bookmark] {
        guard FileManager.default.fileExists(atPath: bookmarksFile) else {
            let defaults = [
                Bookmark(name: "GitHub", url: "https://github.com"),
                Bookmark(name: "Vercel", url: "https://vercel.com/dashboard"),
                Bookmark(name: "Supabase", url: "https://supabase.com/dashboard"),
                Bookmark(name: "Slack", url: "https://app.slack.com")
            ]
            writeBookmarkRegistry { $0 = defaults }
            return defaults
        }
        guard let data = FileManager.default.contents(atPath: bookmarksFile),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = root["bookmarks"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let url = item["url"] as? String, !url.isEmpty else { return nil }
            let name = (item["name"] as? String) ?? (URL(string: url)?.host ?? url)
            return Bookmark(name: name, url: url)
        }
    }

    func writeBookmarkRegistry(_ mutate: (inout [Bookmark]) -> Void) {
        try? FileManager.default.createDirectory(atPath: islandDir, withIntermediateDirectories: true)
        var items = (FileManager.default.fileExists(atPath: bookmarksFile)) ? bookmarkRegistry() : []
        mutate(&items)
        var seen = Set<String>()
        let encoded = items.compactMap { b -> [String: Any]? in
            guard !b.url.isEmpty, !seen.contains(b.url) else { return nil }
            seen.insert(b.url)
            return ["name": b.name, "url": b.url]
        }
        let root: [String: Any] = ["bookmarks": Array(encoded.prefix(50))]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return }
        let tmp = bookmarksFile + ".tmp"
        do {
            try data.write(to: URL(fileURLWithPath: tmp))
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: bookmarksFile), withItemAt: URL(fileURLWithPath: tmp))
        } catch {
            try? data.write(to: URL(fileURLWithPath: bookmarksFile), options: .atomic)
        }
    }

    @objc func openBookmark(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let url = URL(string: raw) else { NSSound.beep(); return }
        NSWorkspace.shared.open(url)
    }

    @objc func removeBookmark(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? String else { return }
        writeBookmarkRegistry { $0.removeAll { $0.url == url } }
        rebuildMenu()
    }

    /// Ask before deleting a bookmark — the (−) badge is easy to hit by accident.
    func confirmRemoveBookmark(name: String, url: String) {
        menu.cancelTracking()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Remove “\(name)”?"
        alert.informativeText = "This bookmark will be removed from Agentbar."
        let remove = alert.addButton(withTitle: "Remove")
        remove.keyEquivalent = ""             // require a deliberate click
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"           // Return defaults to the safe choice
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        writeBookmarkRegistry { $0.removeAll { $0.url == url } }
        rebuildMenu()
    }

    @objc func addBookmark() {
        let alert = NSAlert()
        alert.messageText = "Add Bookmark"
        alert.informativeText = "Name and URL of the tool to bookmark."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")

        // Fixed-frame accessory: name on top, URL below (y grows upward).
        let acc = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 54))
        let nameField = NSTextField(frame: NSRect(x: 0, y: 30, width: 320, height: 24))
        nameField.placeholderString = "Name (e.g. GitHub)"
        let urlField = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        urlField.placeholderString = "https://github.com"
        if let pasted = NSPasteboard.general.string(forType: .string),
           pasted.hasPrefix("http://") || pasted.hasPrefix("https://") {
            urlField.stringValue = pasted
        }
        acc.addSubview(nameField)
        acc.addSubview(urlField)
        alert.accessoryView = acc
        NSApp.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var url = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !url.isEmpty, !url.contains("://") { url = "https://" + url }   // tolerate "github.com"
        guard let parsed = URL(string: url), let host = parsed.host, !host.isEmpty else { NSSound.beep(); return }
        var name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = host.replacingOccurrences(of: "www.", with: "") }

        writeBookmarkRegistry { items in
            items.removeAll { $0.url == url }
            items.append(Bookmark(name: name, url: url))
        }
        fetchIcon(forURL: url)   // prime the favicon cache, then refresh
        rebuildMenu()
    }

    /// Quick-launch grid of bookmark favicons followed by a "+" add cell.
    /// Wraps to new rows at a fixed 320pt width — a single strip would widen
    /// every menu row (50 bookmarks ≈ 2,000pt of menu). Each bookmark opens
    /// in the companion browser (tooltip says so) and reveals a remove (−)
    /// badge on hover; right-click offers Remove for non-hover users.
    func makeBookmarkBar(_ bookmarks: [Bookmark]) -> NSView {
        let cell: CGFloat = 30, gap: CGFloat = 10, padX: CGFloat = 14, rowH: CGFloat = 40
        let width: CGFloat = 320
        let perRow = max(1, Int((width - padX * 2 + gap) / (cell + gap)))
        let n = bookmarks.count + 1   // +1 for the trailing "+" add cell
        let rows = (n + perRow - 1) / perRow
        let h = CGFloat(rows) * rowH + 4
        let bar = BookmarkBarView(frame: NSRect(x: 0, y: 0, width: width, height: h))
        var cells: [BookmarkCell] = []
        func slot(_ index: Int) -> NSRect {
            let row = index / perRow, col = index % perRow
            let y = h - CGFloat(row + 1) * rowH + (rowH - cell) / 2   // top row first
            return NSRect(x: padX + CGFloat(col) * (cell + gap), y: y, width: cell, height: cell)
        }
        for (i, bookmark) in bookmarks.enumerated() {
            let url = bookmark.url
            let name = bookmark.name
            let c = BookmarkCell(
                frame: slot(i),
                icon: bookmarkIcon(for: url, size: 24),
                name: bookmark.name,
                onOpen: { [weak self] in
                    self?.menu.cancelTracking()
                    // Bookmarks open in the docked companion browser, beside
                    // the terminal — not in the default browser.
                    if let u = URL(string: url) {
                        DispatchQueue.main.async { self?.browserPanel.open(url: u) }
                    }
                },
                onRemove: { [weak self] in
                    self?.confirmRemoveBookmark(name: name, url: url)
                }
            )
            c.toolTip = "\(name) — opens in the companion browser. Right-click to remove."
            bar.addSubview(c)
            cells.append(c)
        }
        // Trailing "+" cell — opens the add-bookmark dialog. No remove badge.
        let plus = BookmarkCell(
            frame: slot(bookmarks.count),
            icon: plusTile(24),
            name: "Add bookmark",
            removable: false,
            onOpen: { [weak self] in self?.menu.cancelTracking(); self?.addBookmark() }
        )
        plus.toolTip = "Add bookmark…"
        bar.addSubview(plus)
        cells.append(plus)
        bar.cells = cells
        return bar
    }

    /// A subtle rounded "+" tile for the add cell, matching the favicon tiles.
    func plusTile(_ size: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size))
        img.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: size, height: size)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: size * 0.22, yRadius: size * 0.22).fill()
        let p = NSBezierPath()
        p.lineWidth = 1.8
        p.lineCapStyle = .round
        p.move(to: NSPoint(x: size * 0.5, y: size * 0.28)); p.line(to: NSPoint(x: size * 0.5, y: size * 0.72))
        p.move(to: NSPoint(x: size * 0.28, y: size * 0.5)); p.line(to: NSPoint(x: size * 0.72, y: size * 0.5))
        NSColor.secondaryLabelColor.setStroke()
        p.stroke()
        img.unlockFocus()
        img.isTemplate = false
        return img
    }
}
