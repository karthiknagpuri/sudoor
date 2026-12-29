import AppKit
import AgentbarCore

struct StudioTabSpec {
    var title: String
    var symbol: String?
    var dirty = false
    var closable = true
    var dimmed = false
    /// Small status dot on the tab icon (agent working / needs you).
    var dot: NSColor? = nil
}

final class TabChip: NSView {
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let close = NSButton()
    private let topLine = NSView()
    private let dotView = NSView()
    private var active = false
    private var hovering = false { didSet { refresh() } }
    private let closable: Bool

    init(spec: StudioTabSpec, active: Bool) {
        self.active = active
        closable = spec.closable
        super.init(frame: .zero)
        wantsLayer = true
        topLine.wantsLayer = true
        topLine.layer?.backgroundColor = StudioStyle.accent.cgColor
        topLine.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topLine)
        label.stringValue = (spec.dirty ? "● " : "") + spec.title
        label.font = .systemFont(ofSize: 12, weight: active ? .medium : .regular)
        label.lineBreakMode = .byTruncatingTail
        label.textColor = spec.dimmed ? .tertiaryLabelColor : (active ? .labelColor : .secondaryLabelColor)
        icon.image = spec.symbol.flatMap { StudioStyle.symbol($0, 11) }
        icon.contentTintColor = spec.symbol == "sparkle" ? NSColor.systemOrange : .secondaryLabelColor
        close.image = StudioStyle.symbol("xmark", 8.5, weight: .bold)
        close.isBordered = false
        close.contentTintColor = .secondaryLabelColor
        close.target = self
        close.action = #selector(closeTapped)
        close.toolTip = "Close tab (⌘W)"
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3.5
        dotView.layer?.backgroundColor = spec.dot?.cgColor
        dotView.layer?.borderWidth = 1.5
        dotView.layer?.borderColor = StudioStyle.chromeBG.cgColor
        dotView.isHidden = spec.dot == nil
        for v in [icon, label, close, dotView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        let hasIcon = icon.image != nil
        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 7), dotView.heightAnchor.constraint(equalToConstant: 7),
            dotView.centerXAnchor.constraint(equalTo: icon.trailingAnchor, constant: -1),
            dotView.centerYAnchor.constraint(equalTo: icon.topAnchor, constant: 1),
        ])
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            topLine.topAnchor.constraint(equalTo: topAnchor),
            topLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            topLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            topLine.heightAnchor.constraint(equalToConstant: 1.5),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: hasIcon ? 13 : 0),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: hasIcon ? 6 : 0),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 6),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: closable ? 14 : 0),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: closable ? -8 : -12),
            widthAnchor.constraint(lessThanOrEqualToConstant: 220),
        ])
        label.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        close.isHidden = !closable
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func refresh() {
        layer?.backgroundColor = active ? StudioStyle.tileBG.cgColor
            : (hovering ? StudioStyle.hoverBG.cgColor : NSColor.clear.cgColor)
        topLine.isHidden = !active
        close.alphaValue = closable && (active || hovering) ? 1 : 0
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onSelect?() }
    override func otherMouseDown(with event: NSEvent) { if closable { onClose?() } }   // middle-click closes
    @objc private func closeTapped() { onClose?() }
}

/// Blurs and dims whatever is underneath; a click focuses that tile.
/// Dark wash over the outside blur; a click leaves flow mode.
final class FlowBackdropView: NSView {
    var onClick: (() -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

final class FocusVeil: NSView {
    var onClick: (() -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame)
        let fx = NSVisualEffectView()
        fx.material = .fullScreenUI
        fx.blendingMode = .withinWindow
        fx.state = .active
        fx.alphaValue = 0.96
        let dim = NSView()
        dim.wantsLayer = true
        dim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.38).cgColor
        for v in [fx, dim] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: leadingAnchor), v.trailingAnchor.constraint(equalTo: trailingAnchor),
                v.topAnchor.constraint(equalTo: topAnchor), v.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
}

final class StudioTileView: NSView {
    let kind: StudioTileKind
    let body = NSView()
    let accessories = NSStackView()
    private let tabs = NSStackView()
    private let plus: NSButton
    private var section: NSTextField!
    private var veil: FocusVeil?
    var isFocusMode = false
    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onPlus: ((NSView) -> Void)?
    var onVeilClick: (() -> Void)?

    init(kind: StudioTileKind) {
        self.kind = kind
        plus = StudioStyle.iconButton("plus", tip: "New tab", size: 11, target: nil, action: nil)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = StudioStyle.tileBG.cgColor
        layer?.borderWidth = 0
        layer?.borderColor = StudioStyle.accent.withAlphaComponent(0.55).cgColor
        layer?.masksToBounds = true

        plus.target = self
        plus.action = #selector(plusTapped)
        tabs.orientation = .horizontal
        tabs.spacing = 0
        accessories.orientation = .horizontal
        accessories.spacing = 0
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        section = StudioStyle.sectionLabel(kind.title)
        let header = NSStackView(views: [section, tabs, plus, spacer, accessories])
        header.orientation = .horizontal
        header.spacing = 4
        header.setCustomSpacing(0, after: section)
        header.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 6)
        header.wantsLayer = true
        header.layer?.backgroundColor = StudioStyle.chromeBG.cgColor
        let sep = NSBox(); sep.boxType = .custom; sep.borderWidth = 0; sep.fillColor = StudioStyle.tileBorder

        for v in [header, sep, body] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            sep.topAnchor.constraint(equalTo: header.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: trailingAnchor),
            sep.heightAnchor.constraint(equalToConstant: 1),
            body.topAnchor.constraint(equalTo: sep.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: leadingAnchor),
            body.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    var showsPlus: Bool { get { !plus.isHidden } set { plus.isHidden = !newValue } }
    var plusTip: String { get { plus.toolTip ?? "" } set { plus.toolTip = newValue } }

    func setTabs(_ specs: [StudioTabSpec], active: Int) {
        tabs.arrangedSubviews.forEach { $0.removeFromSuperview() }
        // Tabs name the pane; the section label only shows when it is empty.
        section.stringValue = specs.isEmpty ? "   " + kind.title.uppercased() : ""
        section.isHidden = !specs.isEmpty
        for (i, s) in specs.enumerated() {
            let chip = TabChip(spec: s, active: i == active)
            chip.onSelect = { [weak self] in self?.onSelect?(i) }
            chip.onClose = { [weak self] in self?.onClose?(i) }
            tabs.addArrangedSubview(chip)
        }
    }

    func setFocused(_ focused: Bool, veiled: Bool) {
        layer?.borderWidth = focused && isFocusMode ? 1 : 0
        if veiled {
            guard veil == nil else { return }
            let v = FocusVeil()
            v.onClick = { [weak self] in self?.onVeilClick?() }
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v, positioned: .above, relativeTo: nil)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: leadingAnchor), v.trailingAnchor.constraint(equalTo: trailingAnchor),
                v.topAnchor.constraint(equalTo: topAnchor), v.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            veil = v
        } else {
            veil?.removeFromSuperview()
            veil = nil
        }
    }

    @objc private func plusTapped() { onPlus?(plus) }
}

final class GaplessSplit: NSSplitView {
    override var dividerColor: NSColor { StudioStyle.tileBorder }
}

/// Title bar background: drags the window, double-click zooms (system setting).
final class StudioDragBar: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseUp(with event: NSEvent) {
        if event.clickCount == 2 { window?.performZoom(nil) }
        super.mouseUp(with: event)
    }
}

enum SidebarItem {
    case header(String)
    case project(name: String, path: String)
    case worktree(branch: String, path: String, index: Int)
    case pin(StudioPin)
    case server(port: Int, command: String, pid: pid_t, project: String?, cwd: String?)
    case agent(id: String)
    case change(file: String, root: String)
    case empty(String)

    var selectable: Bool {
        switch self { case .header, .empty: return false; default: return true }
    }
}

final class SidebarCell: NSTableCellView {
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let stopButton = NSButton()
    /// Set for server rows: shows a delete button on hover.
    var onStop: (() -> Void)? { didSet { updateHover() } }
    private var hovering = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        for v in [icon, title, detail, stopButton] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        stopButton.isBordered = false
        stopButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Stop server")
        stopButton.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        stopButton.contentTintColor = .systemRed
        stopButton.toolTip = "Stop server"
        stopButton.target = self
        stopButton.action = #selector(stopTapped)
        stopButton.isHidden = true
        title.lineBreakMode = .byTruncatingTail
        title.font = .systemFont(ofSize: 13)
        detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detail.textColor = .tertiaryLabelColor
        detail.alignment = .right
        detail.setContentHuggingPriority(.required, for: .horizontal)
        detail.setContentCompressionResistancePriority(.required, for: .horizontal)
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 4),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            detail.centerYAnchor.constraint(equalTo: centerYAnchor),
            stopButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stopButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            stopButton.widthAnchor.constraint(equalToConstant: 20),
        ])
        textField = title
        imageView = icon
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func stopTapped() { onStop?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; updateHover() }
    override func mouseExited(with event: NSEvent) { hovering = false; updateHover() }
    private func updateHover() {
        let show = hovering && onStop != nil
        stopButton.isHidden = !show
        detail.isHidden = show
    }
}
