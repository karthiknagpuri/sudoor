// Custom rows and cells used in the menu.

import AppKit
import AgentbarCore

// A single bookmark icon in the horizontal strip. Clicking opens it; hovering
// reveals a red minus badge (top-right) to remove it.
final class BookmarkCell: NSView {
    private let onOpen: () -> Void
    private let onRemove: () -> Void
    private let removable: Bool
    private let removeButton = NSButton()

    init(frame: NSRect, icon: NSImage?, name: String, removable: Bool = true,
         onOpen: @escaping () -> Void, onRemove: @escaping () -> Void = {}) {
        self.onOpen = onOpen
        self.onRemove = onRemove
        self.removable = removable
        super.init(frame: frame)

        let iconButton = NSButton(frame: bounds)
        iconButton.isBordered = false
        iconButton.bezelStyle = .shadowlessSquare
        iconButton.imageScaling = .scaleProportionallyDown
        iconButton.image = icon
        iconButton.toolTip = name
        iconButton.target = self
        iconButton.action = #selector(openTapped)
        iconButton.autoresizingMask = [.width, .height]
        iconButton.setAccessibilityLabel(name)   // icon-only: VoiceOver needs the name
        addSubview(iconButton)

        guard removable else { return }   // the "+" add cell has no remove badge
        let d: CGFloat = 15
        removeButton.frame = NSRect(x: bounds.maxX - d, y: bounds.maxY - d, width: d, height: d)
        removeButton.isBordered = false
        removeButton.bezelStyle = .shadowlessSquare
        removeButton.image = BookmarkCell.minusBadge(d)
        removeButton.toolTip = "Remove \(name)"
        removeButton.target = self
        removeButton.action = #selector(removeTapped)
        removeButton.isHidden = true
        removeButton.setAccessibilityLabel("Remove \(name)")
        addSubview(removeButton)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Hover is not the only path to remove: right-click offers it too, for
    // trackpad-averse and accessibility users.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard removable else { return nil }
        let m = NSMenu()
        let item = NSMenuItem(title: "Remove Bookmark", action: #selector(removeTapped), keyEquivalent: "")
        item.target = self
        m.addItem(item)
        return m
    }

    func setRemoveVisible(_ visible: Bool) {
        guard removable else { return }
        if removeButton.isHidden == visible { removeButton.isHidden = !visible }
    }

    @objc private func openTapped() { onOpen() }
    @objc private func removeTapped() { onRemove() }

    private static func minusBadge(_ d: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: d, height: d))
        img.lockFocus()
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: d, height: d)).fill()
        let bar = NSBezierPath()
        bar.lineWidth = 1.6
        bar.move(to: NSPoint(x: d * 0.28, y: d * 0.5))
        bar.line(to: NSPoint(x: d * 0.72, y: d * 0.5))
        NSColor.white.setStroke()
        bar.stroke()
        img.unlockFocus()
        img.isTemplate = false
        return img
    }
}

// Horizontal container for bookmark cells. Toggles each cell's remove badge on
// hover via an NSTrackingArea — no polling. Menu tracking runs as a mouse-drag
// session, so the area needs `.enabledDuringMouseDrag` (and `.activeAlways`,
// since the menu can be open while the app is inactive) for events to fire.
final class BookmarkBarView: NSView {
    var cells: [BookmarkCell] = []

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .enabledDuringMouseDrag],
            owner: self))
    }

    override func mouseEntered(with event: NSEvent) { updateHover(event) }
    override func mouseMoved(with event: NSEvent) { updateHover(event) }
    override func mouseExited(with event: NSEvent) {
        for cell in cells { cell.setRemoveVisible(false) }
    }

    private func updateHover(_ event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        for cell in cells { cell.setRemoveVisible(cell.frame.contains(local)) }
    }
}

/// The "Workspaces" menu row with inline quick-action buttons (＋ add, GitHub
/// clone, ▶ terminal) and a disclosure chevron beside the label. The native
/// submenu (the workspace list) still opens on hover. Mirrors the system's blue
/// selection via `menu(_:willHighlight:)` from the menu delegate — event-driven
/// (covers keyboard navigation too), no polling.
final class WorkspacesRowView: NSView {
    private let titleField = NSTextField(labelWithString: "Workspaces")
    private let folderView = NSImageView()
    private let chevron = NSImageView()
    private let addButton = NSButton()
    private let cloneButton = NSButton()
    private let terminalButton = NSButton()
    private let onAdd: () -> Void
    private let onClone: () -> Void
    private let onTerminal: () -> Void
    private var highlighted = false

    init(width: CGFloat, folder: NSImage?, add: NSImage?, github: NSImage, play: NSImage?, chevron chevronImg: NSImage?,
         onAdd: @escaping () -> Void, onClone: @escaping () -> Void, onTerminal: @escaping () -> Void) {
        self.onAdd = onAdd; self.onClone = onClone; self.onTerminal = onTerminal
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 26))

        folderView.image = folder
        folderView.imageScaling = .scaleProportionallyDown
        folderView.frame = NSRect(x: 14, y: 5, width: 16, height: 16)
        addSubview(folderView)

        titleField.font = .systemFont(ofSize: 14, weight: .regular)
        titleField.frame = NSRect(x: 36, y: 4, width: 150, height: 18)
        addSubview(titleField)

        chevron.image = chevronImg
        chevron.imageScaling = .scaleProportionallyDown
        chevron.frame = NSRect(x: width - 22, y: 6, width: 12, height: 14)
        addSubview(chevron)

        // 24pt-wide targets on a 30pt pitch — sub-24pt buttons in a hover row
        // are hard to hit before the submenu drops over them.
        configure(cloneButton, image: github, x: width - 24 - 30, action: #selector(cloneTapped), tip: "Clone Repository…")
        configure(terminalButton, image: play, x: width - 24 - 30 - 30, action: #selector(terminalTapped), tip: "Open Terminal")
        configure(addButton, image: add, x: width - 24 - 30 - 30 - 30, action: #selector(addTapped), tip: "Add Workspace…")
        applyColors()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configure(_ b: NSButton, image: NSImage?, x: CGFloat, action: Selector, tip: String) {
        b.image = image; b.isBordered = false; b.bezelStyle = .shadowlessSquare
        b.imagePosition = .imageOnly; b.imageScaling = .scaleProportionallyDown
        b.frame = NSRect(x: x, y: 2, width: 24, height: 22)
        b.target = self; b.action = action; b.toolTip = tip
        b.setAccessibilityLabel(tip)   // icon-only: VoiceOver needs the name
        addSubview(b)
    }

    @objc private func addTapped() { onAdd() }
    @objc private func cloneTapped() { onClone() }
    @objc private func terminalTapped() { onTerminal() }

    func setHighlighted(_ h: Bool) {
        if h != highlighted { highlighted = h; applyColors(); needsDisplay = true }
    }

    private func applyColors() {
        let fg: NSColor = highlighted ? .selectedMenuItemTextColor : .labelColor
        titleField.textColor = fg
        let dim: NSColor = highlighted ? .selectedMenuItemTextColor : .secondaryLabelColor
        if #available(macOS 10.14, *) {
            folderView.contentTintColor = fg
            chevron.contentTintColor = highlighted ? .selectedMenuItemTextColor : .tertiaryLabelColor
            addButton.contentTintColor = dim
            cloneButton.contentTintColor = dim
            terminalButton.contentTintColor = dim
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}
