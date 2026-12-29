// BookmarkStrip.swift — bookmark quick-launch logos in the menu bar itself.
//
// A second status item that sits beside the Agentbar icon: one favicon per
// saved bookmark, one click to open in the default browser. The strip caps
// its width at a few icons; when there are more bookmarks it scrolls
// horizontally (trackpad swipe or mouse wheel) instead of eating the menu bar.
//
// Click handling caveat: macOS delivers status-item mouse events with
// locationInWindow pinned to the item's CENTER, not the real click point —
// so per-icon buttons inside the item all resolve to the middle icon. The
// strip instead resolves the clicked slot from NSEvent.mouseLocation (the
// physical cursor, which IS the click point for real clicks) converted into
// the scrolled document view's coordinates.

import AppKit

final class BookmarkStripController {
    /// main.swift wires these: open in the default browser, confirm+remove,
    /// and the favicon tile renderer (shared with the dropdown's strip).
    var open: (URL) -> Void = { _ in }
    var remove: (String, String) -> Void = { _, _ in }
    var icon: (String, CGFloat) -> NSImage? = { _, _ in nil }
    /// Whether a real favicon is cached for a URL. Drives the change
    /// signature (icon() always returns at least the globe placeholder, so it
    /// can't tell a downloaded favicon apart, and calling it also kicked off
    /// fetches just to build the signature).
    var hasIcon: (String) -> Bool = { _ in false }
    var persist: (() -> Void)?

    private(set) var enabled = false
    private var statusItem: NSStatusItem?
    private var bookmarks: [Bookmark] = []
    /// Rebuild only when something visible changed — rebuildMenu() runs on
    /// every state-watcher event and would otherwise churn these subviews.
    private var lastSignature = ""

    private let iconSize: CGFloat = 18
    private let slotWidth: CGFloat = 26     // icon + breathing room
    private let maxVisibleSlots = 6         // wider lists scroll, not grow

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        persist?()
        if on {
            rebuild(force: true)
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            lastSignature = ""
        }
    }

    func refresh(_ bookmarks: [Bookmark]) {
        self.bookmarks = bookmarks
        guard enabled else { return }
        rebuild(force: false)
    }

    private func rebuild(force: Bool) {
        // Signature includes icon availability so the strip re-renders when a
        // favicon download replaces the globe placeholder.
        let signature = bookmarks
            .map { "\($0.name)|\($0.url)|\(hasIcon($0.url) ? 1 : 0)" }
            .joined(separator: "◆")
        if !force, signature == lastSignature, statusItem != nil { return }
        lastSignature = signature

        guard !bookmarks.isEmpty else {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
            return
        }

        let visibleSlots = min(bookmarks.count, maxVisibleSlots)
        let stripWidth = CGFloat(visibleSlots) * slotWidth + 6
        let item = statusItem ?? {
            let created = NSStatusBar.system.statusItem(withLength: stripWidth)
            created.autosaveName = "sudoor-bookmark-strip"
            statusItem = created
            return created
        }()
        item.length = stripWidth

        guard let button = item.button else { return }
        // The status-bar button is only a container — the strip view inside
        // handles clicks (from the cursor position, see header comment).
        button.title = ""
        button.image = nil
        button.subviews.forEach { $0.removeFromSuperview() }

        let barHeight = NSStatusBar.system.thickness
        let sv = WheelToHorizontalScrollView(
            frame: NSRect(x: 3, y: 0, width: stripWidth - 6, height: barHeight))
        sv.drawsBackground = false
        sv.hasHorizontalScroller = false
        sv.hasVerticalScroller = false
        sv.horizontalScrollElasticity = .allowed
        sv.verticalScrollElasticity = .none
        sv.automaticallyAdjustsContentInsets = false

        let contentWidth = max(stripWidth - 6, CGFloat(bookmarks.count) * slotWidth)
        let doc = BookmarkStripDocView(
            frame: NSRect(x: 0, y: 0, width: contentWidth, height: barHeight))
        doc.slotWidth = slotWidth
        doc.bookmarks = bookmarks
        doc.onOpen = { [weak self] bookmark in
            if let u = URL(string: bookmark.url) { self?.open(u) }
        }
        doc.onRemove = { [weak self] bookmark in
            self?.remove(bookmark.name, bookmark.url)
        }
        for (i, bookmark) in bookmarks.enumerated() {
            let slotRect = NSRect(x: CGFloat(i) * slotWidth, y: 0,
                                  width: slotWidth, height: barHeight)
            let iv = NSImageView(
                frame: NSRect(x: slotRect.minX + (slotWidth - iconSize) / 2,
                              y: (barHeight - iconSize) / 2,
                              width: iconSize, height: iconSize))
            iv.imageScaling = .scaleProportionallyDown
            iv.image = icon(bookmark.url, iconSize)
            iv.unregisterDraggedTypes()   // image views must not eat strip clicks
            iv.setAccessibilityLabel(bookmark.name)
            doc.addSubview(iv)
            // Tooltip rects live in doc coordinates, so they stay correct
            // when the strip scrolls. A string owner IS the tooltip text.
            doc.addToolTip(slotRect,
                           owner: "\(bookmark.name) — opens in your default browser. Right-click to remove." as NSString,
                           userData: nil)
        }
        sv.documentView = doc
        button.addSubview(sv)
    }
}

/// The scrolled content view: draws nothing itself (image views render the
/// icons) but owns ALL click handling, resolving the target slot from the
/// physical cursor position instead of the center-pinned event location.
final class BookmarkStripDocView: NSView {
    var slotWidth: CGFloat = 26
    var bookmarks: [Bookmark] = []
    var onOpen: (Bookmark) -> Void = { _ in }
    var onRemove: (Bookmark) -> Void = { _ in }

    /// The bookmark under the physical mouse cursor, mapped through the
    /// window into this (possibly scrolled) view's coordinates.
    private func bookmarkUnderCursor() -> Bookmark? {
        guard let window else { return nil }
        let inWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let local = convert(inWindow, from: nil)
        let index = Int(floor(local.x / slotWidth))
        guard index >= 0, index < bookmarks.count else { return nil }
        return bookmarks[index]
    }

    // NSImageView ignores clicks, so unhandled mouse events bubble here.
    override func mouseDown(with event: NSEvent) {
        guard let bookmark = bookmarkUnderCursor() else { return }
        onOpen(bookmark)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let bookmark = bookmarkUnderCursor() else { return nil }
        let m = NSMenu()
        let open = NSMenuItem(title: "Open \(bookmark.name)", action: #selector(openTapped(_:)), keyEquivalent: "")
        open.target = self
        open.representedObject = bookmark.url
        m.addItem(open)
        let rm = NSMenuItem(title: "Remove Bookmark", action: #selector(removeTapped(_:)), keyEquivalent: "")
        rm.target = self
        rm.representedObject = bookmark.url
        m.addItem(rm)
        return m
    }

    @objc private func openTapped(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? String,
              let bookmark = bookmarks.first(where: { $0.url == url }) else { return }
        onOpen(bookmark)
    }

    @objc private func removeTapped(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? String,
              let bookmark = bookmarks.first(where: { $0.url == url }) else { return }
        onRemove(bookmark)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

/// Horizontal-only scroll view that also honors vertical wheel input — a
/// plain mouse wheel produces deltaY, which would otherwise do nothing in a
/// strip that only scrolls sideways.
final class WheelToHorizontalScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else {
            super.scrollWheel(with: event)
            return
        }
        let clip = contentView
        guard let doc = documentView, doc.frame.width > clip.bounds.width else { return }
        let maxX = doc.frame.width - clip.bounds.width
        let newX = min(maxX, max(0, clip.bounds.origin.x - event.scrollingDeltaY))
        clip.scroll(to: NSPoint(x: newX, y: clip.bounds.origin.y))
        reflectScrolledClipView(clip)
    }
}
