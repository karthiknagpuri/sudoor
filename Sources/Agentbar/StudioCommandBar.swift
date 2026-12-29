// StudioCommandBar.swift — the ⌘K / ⌘P / ⇧⌘F palette: sectioned rows
// (Tiles, Actions, Files…), drill-down groups ("Terminal ›" lists sessions),
// fuzzy filtering, and an async grep mode for global search.

import AppKit

struct StudioCommand {
    var title: String
    var detail: String = ""
    var symbol: String
    var section: String = "Actions"
    var children: (() -> [StudioCommand])? = nil
    var run: (() -> Void)? = nil
}

enum StudioCommandMode { case all, files, grep }

private final class CommandCell: NSTableCellView {
    let box = NSView()
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let chevron = NSImageView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        box.wantsLayer = true
        box.layer?.cornerRadius = 5
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        icon.contentTintColor = .secondaryLabelColor
        title.font = .systemFont(ofSize: 13.5)
        title.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 11.5)
        detail.textColor = .tertiaryLabelColor
        detail.lineBreakMode = .byTruncatingHead
        detail.alignment = .right
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        chevron.contentTintColor = .tertiaryLabelColor
        for v in [box, icon, title, detail, chevron] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        title.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            box.centerYAnchor.constraint(equalTo: centerYAnchor),
            box.widthAnchor.constraint(equalToConstant: 24),
            box.heightAnchor.constraint(equalToConstant: 24),
            icon.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: box.trailingAnchor, constant: 10),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 12),
            detail.trailingAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -8),
            detail.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 10),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

private final class RoundedRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 8, yRadius: 8).fill()
    }
    override var isEmphasized: Bool { get { false } set {} }
}

final class StudioCommandBar: NSPanel, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private enum Row { case header(String), item(StudioCommand) }

    var rootProvider: (() -> [StudioCommand])?
    var filesProvider: (() -> [StudioCommand])?
    var grepProvider: ((String, @escaping ([StudioCommand]) -> Void) -> Void)?

    private let field = NSTextField()
    private let crumb = NSTextField(labelWithString: "")
    private let table = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private var stack: [(title: String, items: [StudioCommand])] = []
    private var files: [StudioCommand] = []
    private var rows: [Row] = []
    private var mode: StudioCommandMode = .all
    private var grepSeq = 0
    private var grepWork: DispatchWorkItem?

    private static let sectionOrder = ["Tiles", "Results", "Projects", "Layout", "Actions", "Files"]

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 580, height: 380),
                   styleMask: [.borderless, .fullSizeContentView], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = true
        appearance = NSAppearance(named: .darkAqua)

        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 14
        fx.layer?.masksToBounds = true
        fx.layer?.borderWidth = 1
        fx.layer?.borderColor = NSColor.white.withAlphaComponent(0.1).cgColor
        contentView = fx
        fx.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            fx.widthAnchor.constraint(equalToConstant: 580),
            fx.heightAnchor.constraint(equalToConstant: 380),
        ])

        let glass = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))!)
        glass.contentTintColor = .secondaryLabelColor
        crumb.font = .systemFont(ofSize: 14, weight: .medium)
        crumb.textColor = .controlAccentColor
        field.font = .systemFont(ofSize: 15)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self

        let sep = NSBox(); sep.boxType = .custom; sep.borderWidth = 0
        sep.fillColor = NSColor.white.withAlphaComponent(0.08)

        let col = NSTableColumn(identifier: .init("c"))
        table.addTableColumn(col)
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center

        for v in [glass, crumb, field, sep, scroll, emptyLabel] { v.translatesAutoresizingMaskIntoConstraints = false; fx.addSubview(v) }
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: fx.leadingAnchor, constant: 18),
            glass.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            crumb.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: 10),
            crumb.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: crumb.trailingAnchor, constant: 4),
            field.trailingAnchor.constraint(equalTo: fx.trailingAnchor, constant: -18),
            field.topAnchor.constraint(equalTo: fx.topAnchor, constant: 16),
            sep.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 14),
            sep.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
            sep.heightAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: fx.bottomAnchor, constant: -6),
            emptyLabel.centerXAnchor.constraint(equalTo: fx.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
    }

    override var canBecomeKey: Bool { true }

    func present(over parent: NSWindow, mode: StudioCommandMode) {
        self.mode = mode
        field.stringValue = ""
        field.placeholderString = [StudioCommandMode.all: "Search files, tiles, and commands…",
                                   .files: "Search files by name…",
                                   .grep: "Search text in this project…"][mode]
        stack = mode == .all ? [("", rootProvider?() ?? [])] : []
        files = mode == .grep ? [] : (filesProvider?() ?? [])
        crumb.stringValue = ""
        refresh()
        let pf = parent.frame
        setFrameOrigin(NSPoint(x: pf.midX - frame.width / 2, y: pf.maxY - frame.height - pf.height * 0.18))
        parent.addChildWindow(self, ordered: .above)
        orderFront(nil)
        // Become key after the triggering key event finishes dispatching.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.makeKeyAndOrderFront(nil)
            self.makeFirstResponder(self.field)
        }
    }

    func dismiss() {
        grepWork?.cancel()
        parent?.removeChildWindow(self)
        orderOut(nil)
    }

    override func resignKey() { super.resignKey(); if isVisible { dismiss() } }

    /// Subsequence fuzzy match: contiguous runs and word starts score higher.
    static func score(_ query: String, _ text: String) -> Int? {
        let q = Array(query.lowercased()), t = Array(text.lowercased())
        if q.isEmpty { return 0 }
        var qi = 0, score = 0, run = 0, prev: Character = " "
        for c in t {
            if qi < q.count && c == q[qi] {
                run += 1
                score += 1 + run * 2 + (" /-_.".contains(prev) ? 4 : 0)
                qi += 1
            } else { run = 0 }
            prev = c
        }
        return qi == q.count ? score - t.count / 10 : nil
    }

    private func grouped(_ items: [StudioCommand]) -> [Row] {
        var bySection: [String: [StudioCommand]] = [:]
        var order: [String] = []
        for i in items {
            if bySection[i.section] == nil { order.append(i.section) }
            bySection[i.section, default: []].append(i)
        }
        order.sort { (Self.sectionOrder.firstIndex(of: $0) ?? 99) < (Self.sectionOrder.firstIndex(of: $1) ?? 99) }
        return order.flatMap { s in [Row.header(s)] + bySection[s]!.map { Row.item($0) } }
    }

    private func refresh() {
        let q = field.stringValue.trimmingCharacters(in: .whitespaces)
        switch mode {
        case .grep:
            runGrep(q)
            return
        case .files:
            let hits = q.isEmpty ? Array(files.prefix(80))
                : files.compactMap { f in Self.score(q, f.detail).map { (f, $0) } }.sorted { $0.1 > $1.1 }.prefix(80).map(\.0)
            rows = hits.map { .item($0) }
        case .all:
            let level = stack.last?.items ?? []
            if q.isEmpty {
                rows = stack.count > 1 ? level.map { .item($0) } : grouped(level)
            } else {
                let pool = stack.count > 1 ? level : level + files
                let hits = pool.compactMap { c in Self.score(q, c.title + " " + c.detail).map { (c, $0) } }
                    .sorted { $0.1 > $1.1 }.prefix(80).map(\.0)
                rows = stack.count > 1 ? hits.map { .item($0) } : grouped(hits)
            }
        }
        reloadRows(empty: "No matches")
    }

    private func runGrep(_ q: String) {
        grepWork?.cancel()
        guard q.count >= 2 else { rows = []; reloadRows(empty: "Type at least 2 characters"); return }
        grepSeq += 1
        let seq = grepSeq
        let work = DispatchWorkItem { [weak self] in
            self?.grepProvider?(q) { results in
                guard let self, seq == self.grepSeq else { return }
                self.rows = results.map { .item($0) }
                self.reloadRows(empty: "No results for “\(q)”")
            }
        }
        grepWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    private func reloadRows(empty: String) {
        table.reloadData()
        emptyLabel.stringValue = rows.isEmpty ? empty : ""
        if let first = rows.firstIndex(where: { if case .item = $0 { return true }; return false }) {
            table.selectRowIndexes([first], byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
    }

    func controlTextDidChange(_ obj: Notification) { refresh() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)): activate(); return true
        case #selector(NSResponder.moveRight(_:)) where field.currentEditor()?.selectedRange.location == field.stringValue.count:
            if case .item(let c)? = selected(), c.children != nil { activate(); return true }
            return false
        case #selector(NSResponder.deleteBackward(_:)) where field.stringValue.isEmpty && stack.count > 1:
            pop(); return true
        case #selector(NSResponder.cancelOperation(_:)):
            if stack.count > 1 { pop() } else { dismiss() }
            return true
        default: return false
        }
    }

    private func selected() -> Row? {
        let r = table.selectedRow
        return r >= 0 && r < rows.count ? rows[r] : nil
    }

    private func move(_ d: Int) {
        guard !rows.isEmpty else { return }
        var r = table.selectedRow
        repeat { r += d } while r >= 0 && r < rows.count && { if case .header = rows[r] { return true }; return false }()
        guard r >= 0, r < rows.count else { return }
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
    }

    private func pop() {
        stack.removeLast()
        crumb.stringValue = stack.count > 1 ? stack.last!.title + " ›" : ""
        field.stringValue = ""
        refresh()
    }

    @objc private func clicked() {
        guard table.clickedRow >= 0 else { return }
        table.selectRowIndexes([table.clickedRow], byExtendingSelection: false)
        activate()
    }

    private func activate() {
        guard case .item(let c)? = selected() else { return }
        if let kids = c.children {
            stack.append((c.title, kids()))
            crumb.stringValue = c.title + " ›"
            field.stringValue = ""
            refresh()
            return
        }
        dismiss()
        if let run = c.run { DispatchQueue.main.async { run() } }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header = rows[row] { return 28 }
        return 42
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .header = rows[row] { return false }
        return true
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { RoundedRowView() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let t):
            let l = NSTextField(labelWithString: t)
            l.font = .systemFont(ofSize: 12, weight: .medium)
            l.textColor = .tertiaryLabelColor
            let v = NSView()
            l.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(l)
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 16),
                l.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -4),
            ])
            return v
        case .item(let c):
            let cell = (tableView.makeView(withIdentifier: .init("cmd"), owner: nil) as? CommandCell) ?? {
                let x = CommandCell(); x.identifier = .init("cmd"); return x
            }()
            cell.title.stringValue = c.title
            cell.detail.stringValue = c.detail
            cell.icon.image = NSImage(systemSymbolName: c.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11.5, weight: .regular))
            cell.chevron.isHidden = c.children == nil
            return cell
        }
    }
}
