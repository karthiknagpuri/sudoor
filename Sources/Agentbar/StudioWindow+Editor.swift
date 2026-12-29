import AppKit
import Darwin
import AgentbarCore

extension StudioWindowController {
    // MARK: Editor tile

    func loadDoc(_ url: URL) -> EditorDoc? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if data.count > 2_000_000 || data.prefix(8000).contains(0) { return nil }
        return EditorDoc(url: url, text: String(decoding: data, as: UTF8.self))
    }

    /// Copy the text view back into the active doc before switching away.
    func stashEditor() {
        guard let s = current, let i = s.activeDoc, i < s.docs.count, textView != nil, textView.isEditable else { return }
        s.docs[i].text = textView.string
        s.docs[i].selection = textView.selectedRange()
    }

    func openEditor(_ url: URL, line: Int? = nil) {
        guard let s = current else { return }
        stashEditor()
        if let i = s.docs.firstIndex(where: { $0.url == url }) {
            s.activeDoc = i
        } else {
            guard let d = loadDoc(url) else { NSWorkspace.shared.open(url); return }   // binary or huge → default app
            s.docs.append(d)
            s.activeDoc = s.docs.count - 1
        }
        ensureTile(.editor)
        refreshEditorTile()
        if let line { goTo(line: line) }
        focus(.editor)
        persistState()
    }

    func goTo(line: Int) {
        let ns = textView.string as NSString
        var loc = 0, l = 1
        while l < line && loc < ns.length {
            loc = NSMaxRange(ns.lineRange(for: NSRange(location: loc, length: 0)))
            l += 1
        }
        let r = ns.lineRange(for: NSRange(location: min(loc, ns.length), length: 0))
        textView.setSelectedRange(r)
        textView.scrollRangeToVisible(r)
        textView.showFindIndicator(for: r)
    }

    func editorTabSpecs(_ s: ProjectSession) -> [StudioTabSpec] {
        s.docs.map { StudioTabSpec(title: $0.url.lastPathComponent, symbol: nil, dirty: $0.dirty) }
    }

    func refreshEditorTile() {
        guard let tile = tiles[.editor] else { return }
        guard let s = current else { tile.setTabs([], active: 0); return }
        tile.setTabs(editorTabSpecs(s), active: s.activeDoc ?? -1)
        loadingDoc = true
        defer { loadingDoc = false }
        if let i = s.activeDoc, i < s.docs.count {
            let d = s.docs[i]
            textView.isEditable = true
            textView.string = d.text
            textView.undoManager?.removeAllActions()
            if let st = textView.textStorage {
                Highlighter.apply(st, ext: d.url.pathExtension.lowercased(), font: NSFont.monospacedSystemFont(ofSize: cfg.editorFontSize, weight: .regular))
            }
            let sel = NSRange(location: min(d.selection.location, (d.text as NSString).length), length: 0)
            textView.setSelectedRange(sel)
            textView.scrollRangeToVisible(sel)
            editorEmpty.isHidden = true
        } else {
            textView.isEditable = false
            textView.string = ""
            editorEmpty.isHidden = false
        }
    }

    func selectDoc(_ i: Int) {
        guard let s = current, i < s.docs.count else { return }
        stashEditor()
        s.activeDoc = i
        refreshEditorTile()
        focus(.editor)
    }

    func closeDoc(at i: Int) {
        guard let s = current, i < s.docs.count else { return }
        stashEditor()
        if s.docs[i].dirty {
            let a = NSAlert()
            a.messageText = "Save changes to \(s.docs[i].url.lastPathComponent)?"
            a.addButton(withTitle: "Save")
            a.addButton(withTitle: "Don't Save")
            a.addButton(withTitle: "Cancel")
            switch a.runModal() {
            case .alertFirstButtonReturn: if !write(s.docs[i]) { return }
            case .alertSecondButtonReturn: break
            default: return
            }
        }
        s.docs.remove(at: i)
        if s.docs.isEmpty { s.activeDoc = nil }
        else if let a = s.activeDoc { s.activeDoc = max(0, min(a >= i ? a - 1 : a, s.docs.count - 1)) }
        refreshEditorTile()
        persistState()
    }

    func textDidChange(_ notification: Notification) {
        if let tv = notification.object as? NSTextView, tv === notesView { scheduleNotesSave(); return }
        guard !loadingDoc, let s = current, let i = s.activeDoc, i < s.docs.count else { return }
        if !s.docs[i].dirty {
            s.docs[i].dirty = true
            tiles[.editor]?.setTabs(editorTabSpecs(s), active: i)
        }
        highlightWork?.cancel()
        let ext = s.docs[i].url.pathExtension.lowercased()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let st = self.textView.textStorage else { return }
            Highlighter.apply(st, ext: ext, font: NSFont.monospacedSystemFont(ofSize: self.cfg.editorFontSize, weight: .regular))
        }
        highlightWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    func write(_ d: EditorDoc) -> Bool {
        do {
            try d.text.write(to: d.url, atomically: true, encoding: .utf8)
            d.dirty = false
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }

    @objc func saveFile() {
        guard let s = current, let i = s.activeDoc, i < s.docs.count else { return }
        stashEditor()
        if write(s.docs[i]) {
            tiles[.editor]?.setTabs(editorTabSpecs(s), active: i)
            refreshGit(s)
        }
    }

    @objc func newFile() {
        guard let s = current, let w = window else { return }
        var base = s.path
        if let node = fileTree.item(atRow: fileTree.selectedRow) as? StudioFileNode {
            base = node.isDir ? node.url.path : node.url.deletingLastPathComponent().path
        }
        let rel = base == s.path ? "" : String(base.dropFirst(s.path.count + 1)) + "/"
        prompt(title: "New file", info: "Path inside \(s.name). Folders are created as needed.", placeholder: rel + "untitled.ts", initial: rel, on: w) { [weak self] raw in
            let name = raw.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.hasSuffix("/"), !name.split(separator: "/").contains(".."), !name.hasPrefix("/") else { return }
            let url = URL(fileURLWithPath: s.path).appendingPathComponent(name)
            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard fm.createFile(atPath: url.path, contents: Data()) else { self?.alert("Could not create \(name)."); return }
            }
            s.root = StudioFileNode(url: URL(fileURLWithPath: s.path), isDir: true)
            self?.fileTree.reloadData()
            self?.openEditor(url)
        }
    }

    @objc func revealFile() {
        if let s = current, let i = s.activeDoc, i < s.docs.count { NSWorkspace.shared.activateFileViewerSelecting([s.docs[i].url]) }
        else { revealProject() }
    }

    @objc func toggleTree() {
        if sideView.isHidden || sidebarMode != .files { showFilesSidebar() } else { setSidebarVisible(false) }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = (item as? StudioFileNode) ?? current?.root else { return 0 }
        return node.isDir ? node.children.count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? StudioFileNode) ?? current!.root).children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? StudioFileNode)?.isDir ?? false }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? StudioFileNode else { return nil }
        let cell = (outlineView.makeView(withIdentifier: .init("file"), owner: nil) as? NSTableCellView) ?? {
            let c = NSTableCellView()
            c.identifier = .init("file")
            let iv = NSImageView(), tf = NSTextField(labelWithString: "")
            tf.font = .systemFont(ofSize: 12.5)
            tf.lineBreakMode = .byTruncatingTail
            for v in [iv, tf] { v.translatesAutoresizingMaskIntoConstraints = false; c.addSubview(v) }
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 15), iv.heightAnchor.constraint(equalToConstant: 15),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 5),
                tf.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            c.imageView = iv
            c.textField = tf
            return c
        }()
        cell.textField?.stringValue = node.name
        cell.imageView?.image = NSWorkspace.shared.icon(forFile: node.url.path)
        return cell
    }

    @objc func fileClicked() {
        guard let node = fileTree.item(atRow: fileTree.clickedRow) as? StudioFileNode else { return }
        if node.isDir { fileTree.isItemExpanded(node) ? fileTree.collapseItem(node) : fileTree.expandItem(node) }
        else { openEditor(node.url) }
    }

    func projectFiles(limit: Int = 5000) -> [URL] {
        guard let s = current,
              let e = FileManager.default.enumerator(at: URL(fileURLWithPath: s.path), includingPropertiesForKeys: [.isDirectoryKey],
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [URL] = []
        for case let u as URL in e {
            if StudioFileNode.skipped(u.lastPathComponent) { e.skipDescendants(); continue }
            if (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
            out.append(u)
            if out.count >= limit { break }
        }
        return out
    }
}
