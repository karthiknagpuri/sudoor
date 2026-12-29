// StudioWindow.swift — Agentbar Studio: a project window for agent work.
//
//  ┌──────────────┬ project ⎇ main ─ ⌕ Search ⌘K  Claude  Codex  ▤▤▤▤ ◎ ▦ ⚙ ┐
//  │ Agentbar     │ EDITOR  files │ code      │ PREVIEW  :5173 ✕  github ✕  │
//  │ PROJECTS     │               │           │                              │
//  │  • project 2 ├───────────────┴───────────┴──────────────────────────────┤
//  │ PINNED       │ TERMINAL  zsh ✕  Claude ✕  +                             │
//  │ SERVERS      │                                                          │
//  └──────────────┴──────────────────────────────────────────────────────────┘
//
//  - Sidebar: projects (running-terminal counts), worktrees, pinned web
//    apps and localhost servers.
//  - Panes (terminal, editor, preview, canvas) each have their own tab strip.
//    Classic layout (editor + preview over terminal) plus Fibonacci, Grid 2x2,
//    Columns and Rows from the layout button.
//  - Focus mode (⌘.) blurs everything except the pane you are working in.
//  - ⌘K / ⌘P / ⇧⌘F command bar, ⌘, settings (StudioSettings.swift).
//  - Terminals are SwiftTerm PTYs started in the project with
//    TERM_PROGRAM=Agentbar; agent tabs notify when they go quiet.
//  - Each project keeps its own terminals, open files (with unsaved edits),
//    preview tabs, visible panes and layout; saved in ~/.island/studio.json.

import AppKit
import WebKit
import SwiftTerm
import Carbon.HIToolbox
import AgentbarCore

// MARK: - Style

enum StudioStyle {
    // One neutral dark palette (VS Code / Zed style): chrome (title bar,
    // sidebar, status bar, tab strips) one step darker than content.
    static let accent = NSColor(srgbRed: 0.40, green: 0.58, blue: 1.0, alpha: 1)
    static let chromeBG = NSColor(srgbRed: 0.090, green: 0.094, blue: 0.106, alpha: 1)
    static let windowBG = chromeBG
    static let tileBG = NSColor(srgbRed: 0.118, green: 0.122, blue: 0.137, alpha: 1)
    static let tileBorder = NSColor.white.withAlphaComponent(0.07)
    static let termBG = tileBG
    static let termFG = NSColor(srgbRed: 0.86, green: 0.87, blue: 0.90, alpha: 1)
    static let hoverBG = NSColor.white.withAlphaComponent(0.05)

    /// Small borderless text+icon button used in the status bar.
    static func statusButton(_ symbolName: String?, title: String = "", target: AnyObject?, action: Selector?) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.isBordered = false
        b.image = symbolName.flatMap { symbol($0, 10.5) }
        // Leading even while the title is empty: titles are filled in later.
        b.imagePosition = symbolName == nil ? .noImage : .imageLeading
        b.imageHugsTitle = true
        b.font = .systemFont(ofSize: 11.5)
        b.contentTintColor = .secondaryLabelColor
        b.lineBreakMode = .byTruncatingTail
        return b
    }

    static func hairline() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = tileBorder.cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }

    static func symbol(_ name: String, _ size: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }

    static func iconButton(_ symbolName: String, tip: String, size: CGFloat = 13, target: AnyObject?, action: Selector?) -> NSButton {
        let b = NSButton(image: symbol(symbolName, size) ?? NSImage(), target: target, action: action)
        b.isBordered = false
        b.toolTip = tip
        b.contentTintColor = .secondaryLabelColor
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        b.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return b
    }

    static func sectionLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text.uppercased())
        l.font = .systemFont(ofSize: 10.5, weight: .semibold)
        l.textColor = .tertiaryLabelColor
        return l
    }

    static let avatarColors: [NSColor] = [
        NSColor(srgbRed: 0.05, green: 0.45, blue: 0.40, alpha: 1), NSColor(srgbRed: 0.33, green: 0.30, blue: 0.78, alpha: 1),
        NSColor(srgbRed: 0.70, green: 0.32, blue: 0.20, alpha: 1), NSColor(srgbRed: 0.16, green: 0.42, blue: 0.70, alpha: 1),
        NSColor(srgbRed: 0.62, green: 0.22, blue: 0.48, alpha: 1), NSColor(srgbRed: 0.42, green: 0.48, blue: 0.16, alpha: 1),
    ]

    static func initials(_ name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        if words.count >= 2 { return (String(words[0].prefix(1)) + String(words[1].prefix(1))).uppercased() }
        return String(name.filter { $0.isLetter || $0.isNumber }.prefix(2)).uppercased()
    }

    static func avatarColor(_ s: String) -> NSColor {
        avatarColors[Int(s.utf8.reduce(UInt32(5381)) { ($0 &* 33) &+ UInt32($1) } % UInt32(avatarColors.count))]
    }
}

// MARK: - File tree node

final class StudioFileNode: NSObject {
    let url: URL
    let isDir: Bool
    private var loaded: [StudioFileNode]?

    static let skip: Set<String> = [
        ".git", "node_modules", ".build", ".next", "dist", "build", "DerivedData", ".DS_Store", ".swiftpm",
        "Pods", ".venv", "venv", "__pycache__", ".turbo", ".vercel", ".cache", "coverage", ".idea", "ephemeral",
        "Intermediates.noindex", "xcuserdata", "target", ".dart_tool", ".gradle", "out",
    ]

    static func skipped(_ name: String) -> Bool {
        skip.contains(name) || name.hasPrefix("build-") || name.hasPrefix("build_")
    }

    init(url: URL, isDir: Bool) { self.url = url; self.isDir = isDir }
    var name: String { url.lastPathComponent }

    var children: [StudioFileNode] {
        if let loaded { return loaded }
        let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let nodes = items.compactMap { u -> StudioFileNode? in
            let n = u.lastPathComponent
            if Self.skipped(n) { return nil }
            if n.hasPrefix(".") && ![".env.example", ".gitignore", ".github", ".mcp.json"].contains(n) { return nil }
            return StudioFileNode(url: u, isDir: (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
        }.sorted {
            $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        loaded = nodes
        return nodes
    }
}

// MARK: - Highlighting

private enum Highlighter {
    static let keywords: Set<String> = [
        "func", "let", "var", "if", "else", "for", "while", "return", "import", "from", "export", "default",
        "class", "struct", "enum", "case", "switch", "break", "continue", "guard", "in", "of", "const",
        "function", "async", "await", "try", "catch", "throw", "throws", "new", "this", "self", "true",
        "false", "nil", "null", "undefined", "def", "elif", "pass", "lambda", "with", "as", "type",
        "interface", "extends", "implements", "public", "private", "static", "final", "override", "do",
        "protocol", "extension", "init", "fn", "mut", "pub", "use", "impl", "match", "yield", "not", "and", "or",
    ]
    static let word = try! NSRegularExpression(pattern: "\\b[A-Za-z_][A-Za-z0-9_]*\\b")
    static let number = try! NSRegularExpression(pattern: "\\b\\d+(\\.\\d+)?\\b")
    static let string = try! NSRegularExpression(pattern: "\"(\\\\.|[^\"\\\\\\n])*\"|'(\\\\.|[^'\\\\\\n])*'|`[^`]*`")
    static let comment = try! NSRegularExpression(pattern: "//[^\\n]*|#(?![!{\\[])[^\\n]*|/\\*[\\s\\S]*?\\*/")

    static func apply(_ storage: NSTextStorage, ext: String, font: NSFont) {
        let s = storage.string as NSString
        let full = NSRange(location: 0, length: s.length)
        storage.beginEditing()
        storage.addAttribute(.font, value: font, range: full)
        storage.addAttribute(.foregroundColor, value: NSColor(white: 0.86, alpha: 1), range: full)
        guard s.length < 300_000 else { storage.endEditing(); return }
        if ext == "diff" || ext == "patch" {
            s.enumerateSubstrings(in: full, options: [.byLines, .substringNotRequired]) { _, r, _, _ in
                let line = s.substring(with: r)
                let color: NSColor? = line.hasPrefix("+++") || line.hasPrefix("---") ? .secondaryLabelColor
                    : line.hasPrefix("+") ? .systemGreen : line.hasPrefix("-") ? .systemRed
                    : line.hasPrefix("@@") ? .systemBlue : line.hasPrefix("diff ") ? .labelColor : nil
                if let color { storage.addAttribute(.foregroundColor, value: color, range: r) }
            }
            storage.endEditing(); return
        }
        let hashComments = ["py", "sh", "zsh", "bash", "rb", "yml", "yaml", "toml", "env"].contains(ext)
        if !["md", "txt", "json", "csv"].contains(ext) {
            for m in word.matches(in: s as String, range: full) where keywords.contains(s.substring(with: m.range)) {
                storage.addAttribute(.foregroundColor, value: NSColor.systemPink, range: m.range)
            }
            for m in number.matches(in: s as String, range: full) {
                storage.addAttribute(.foregroundColor, value: NSColor.systemPurple, range: m.range)
            }
        }
        let strings = string.matches(in: s as String, range: full).map(\.range)
        for r in strings { storage.addAttribute(.foregroundColor, value: NSColor.systemOrange, range: r) }
        if ext != "md" && ext != "txt" {
            for m in comment.matches(in: s as String, range: full) {
                if strings.contains(where: { NSLocationInRange(m.range.location, $0) }) { continue }
                if s.substring(with: m.range).hasPrefix("#") && !hashComments { continue }
                storage.addAttribute(.foregroundColor, value: NSColor.systemGray, range: m.range)
            }
        }
        storage.endEditing()
    }
}

// MARK: - Terminal session

final class StudioTermView: LocalProcessTerminalView {
    /// SwiftTerm keeps its `Terminal` internal; reach it by reflection
    /// (read-only) to export the screen + scrollback as plain text.
    private lazy var engine: Terminal? = {
        var m: Mirror? = Mirror(reflecting: self)
        while let cur = m {
            if let t = cur.descendant("terminal") as? Terminal { return t }
            m = cur.superclassMirror
        }
        return nil
    }()

    var plainOutput: String {
        guard let t = engine else { return "" }
        let text = String(decoding: t.getBufferAsData(), as: UTF8.self)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }
}

final class StudioTerminal: NSObject, LocalProcessTerminalViewDelegate {
    let view: StudioTermView
    var title: String
    let agent: String?            // "claude" / "codex" / script name when not a plain shell
    var onChange: (() -> Void)?
    private(set) var exited = false
    var lastOutput = Date()
    var bytesSinceNotice = 0

    // Agent-grid metadata (set for panes started by spawn_agent / Coordinator).
    let id = String(UUID().uuidString.prefix(6)).lowercased()
    let cwd: String
    let startedAt = Date()
    var agentName: String?
    var role: String?               // "coordinator", "worker"
    var task: String?
    var worktree: String?
    var branch: String?
    var baseCommit: String?
    /// Task to type once the CLI settles (harnesses without a prompt argument).
    var pendingTypedTask: String?
    /// Last time the user looked at this pane; output after it is "unread".
    var lastSeen = Date()
    /// Answer Claude's folder-trust check once: set only for worktrees Studio
    /// made from a repo the user already trusts in Claude Code.
    var autoTrust = false

    var harness: AgentHarness? { agent.flatMap { AgentHarness.named($0) } }
    var isAgent: Bool { harness != nil }

    enum Status: String { case starting, working, idle, paused, exited }
    private(set) var paused = false
    private var stoppedPids: [pid_t] = []
    /// Screen snapshots for replay: (time, last lines). Agents only.
    private(set) var frames: [(at: Date, text: String)] = []
    private var frameWork: DispatchWorkItem?

    var status: Status {
        if exited { return .exited }
        if paused { return .paused }
        if Date().timeIntervalSince(startedAt) < 3 && lastOutput <= startedAt.addingTimeInterval(0.5) { return .starting }
        return Date().timeIntervalSince(lastOutput) < 2.5 ? .working : .idle
    }
    var unread: Bool { lastOutput > lastSeen.addingTimeInterval(0.5) }

    var symbol: String {
        if role == "coordinator" { return "point.3.connected.trianglepath.dotted" }
        if let h = harness { return h.symbol }
        return agent == nil ? "apple.terminal" : "play.fill"
    }

    var displayName: String {
        if let n = agentName { return n }
        switch agent {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case .some(let a): return harness?.name ?? a
        default: return title
        }
    }

    init(cwd: String, title: String, command: String?, agent: String?, fontSize: CGFloat) {
        self.title = title
        self.agent = agent
        self.cwd = cwd
        view = StudioTermView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        super.init()
        view.processDelegate = self
        view.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        view.nativeBackgroundColor = StudioStyle.termBG
        view.nativeForegroundColor = StudioStyle.termFG
        view.caretColor = StudioStyle.accent
        // A blinking caret is an infinite CA animation that keeps the window's
        // display cycle running (~10% CPU idle). Steady caret, no animation.
        view.feed(text: "\u{1b}[2 q")   // DECSCUSR 2 = steady block
        view.optionAsMetaKey = true
        // Fires per output batch on SwiftTerm's I/O thread.
        view.setProcessOutputHandler { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastOutput = Date()
                self.bytesSinceNotice += 1
                self.scheduleFrame()
            }
        }

        var env = Terminal.getEnvironmentVariables(termName: "xterm-256color").filter { !$0.hasPrefix("TERM_PROGRAM=") }
        env += ["TERM_PROGRAM=Agentbar", "COLORTERM=truecolor"]
        for key in ["PATH", "HOME", "USER", "LOGNAME", "SSH_AUTH_SOCK", "TMPDIR", "SHELL", "LANG"] {
            if let v = ProcessInfo.processInfo.environment[key], !env.contains(where: { $0.hasPrefix(key + "=") }) {
                env.append("\(key)=\(v)")
            }
        }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        // Login + interactive shell so PATH (nvm, brew) matches Terminal.app;
        // an agent command drops back into that shell when it exits.
        var args = ["-l", "-i"]
        if let command { args += ["-c", "\(command); exec \(shell) -l -i"] }
        view.startProcess(executable: shell, args: args, environment: env,
                          execName: "-" + (shell as NSString).lastPathComponent, currentDirectory: cwd)
    }

    var running: Bool { !exited }
    func terminate() { if !exited { view.terminate() } }

    /// Children of the shell (the agent and whatever it spawned), deepest last.
    private func descendants() -> [pid_t] {
        var out: [pid_t] = [], queue: [pid_t] = [view.process.shellPid]
        while let p = queue.popLast(), p > 0 {
            for l in StudioShell.run("/usr/bin/pgrep", ["-P", "\(p)"]).out.split(separator: "\n") {
                if let c = pid_t(l.trimmingCharacters(in: .whitespaces)) { out.append(c); queue.append(c) }
            }
        }
        return out
    }

    /// Freeze the agent's processes; the conversation and screen stay put.
    func pause() {
        guard running, !paused else { return }
        let pids = descendants()
        guard !pids.isEmpty else { return }
        for p in pids.reversed() { kill(p, SIGSTOP) }
        stoppedPids = pids
        paused = true
        onChange?()
    }

    func resume() {
        guard paused else { return }
        for p in stoppedPids { kill(p, SIGCONT) }
        stoppedPids = []
        paused = false
        lastOutput = Date()
        onChange?()
    }

    /// Debounced screen capture after output, for replay. Keeps ~400 frames.
    fileprivate func scheduleFrame() {
        guard isAgent else { return }
        frameWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let text = self.view.plainOutput.split(separator: "\n", omittingEmptySubsequences: false).suffix(120).joined(separator: "\n")
            if text != self.frames.last?.text {
                self.frames.append((Date(), text))
                if self.frames.count > 400 { self.frames.removeFirst(self.frames.count - 400) }
            }
        }
        frameWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: w)
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        guard agent == nil else { return }        // agents keep their name
        var t = title.trimmingCharacters(in: .whitespaces)
        if let colon = t.firstIndex(of: ":"), t[..<colon].contains("@") {
            t = (String(t[t.index(after: colon)...]).trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent
        }
        if !t.isEmpty { self.title = String(t.prefix(28)); onChange?() }
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        exited = true
        onChange?()
    }
}

// MARK: - Per-project session

final class EditorDoc {
    let url: URL
    var text: String
    var dirty = false
    var selection = NSRange(location: 0, length: 0)
    init(url: URL, text: String) { self.url = url; self.text = text }
}

final class WebTab {
    let webView: WKWebView
    var pendingURL: String?
    var fallbackTitle: String
    init(webView: WKWebView, url: String) {
        self.webView = webView
        pendingURL = url
        fallbackTitle = WebTab.label(for: url)
    }

    var url: String { webView.url.flatMap { StudioWindowController.isWeb($0) ? $0.absoluteString : nil } ?? pendingURL ?? "" }

    var title: String {
        if let u = webView.url, u.host == "localhost" || u.host == "127.0.0.1" { return "localhost:\(u.port ?? 80)" }
        if let t = webView.title, !t.isEmpty { return String(t.prefix(26)) }
        return fallbackTitle
    }

    static func label(for s: String) -> String {
        guard let u = URL(string: s) else { return s }
        if u.host == "localhost" || u.host == "127.0.0.1" { return "localhost:\(u.port ?? 80)" }
        return u.host?.replacingOccurrences(of: "www.", with: "") ?? s
    }
}

@MainActor final class ProjectSession {
    let path: String
    var name: String
    var terminals: [StudioTerminal] = []
    var activeTerminal = 0
    var docs: [EditorDoc] = []
    var activeDoc: Int?
    var webTabs: [WebTab] = []
    var activeWeb = 0
    var tiles: [StudioTileKind]
    var layout: StudioLayout
    var root: StudioFileNode
    var branch: String?
    var changes: [String] = []
    var worktrees: [(path: String, branch: String)] = []

    init(name: String, path: String, state: StudioProjectState, defaultLayout: StudioLayout) {
        self.name = name
        self.path = path
        tiles = state.tiles
        layout = state.layout ?? defaultLayout
        root = StudioFileNode(url: URL(fileURLWithPath: path), isDir: true)
    }

    var runningTerminals: Int { terminals.filter { $0.running }.count }
}

// MARK: - Tile view

struct StudioTabSpec {
    var title: String
    var symbol: String?
    var dirty = false
    var closable = true
    var dimmed = false
    /// Small status dot on the tab icon (agent working / needs you).
    var dot: NSColor? = nil
}

private final class TabChip: NSView {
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

private final class GaplessSplit: NSSplitView {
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

// MARK: - Sidebar

private enum SidebarItem {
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

private final class SidebarCell: NSTableCellView {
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

// MARK: - Studio window controller

final class StudioWindowController: NSObject, NSWindowDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate,
                                    NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate,
                                    NSTextViewDelegate, WKNavigationDelegate, WKUIDelegate, StudioSettingsHost {

    // Wired by main.swift
    var projectsProvider: (() -> [(name: String, path: String)])?
    var serversProvider: (() -> [(port: Int, command: String, pid: pid_t, cwd: String?)])?
    var stopServer: ((pid_t) -> Void)?
    var refreshServers: (() -> Void)?
    var addProject: (() -> Void)?
    var registerProject: ((String) -> Void)?

    private var cfg = StudioConfig.load()
    private var window: NSWindow?
    private var sessions: [String: ProjectSession] = [:]
    private var current: ProjectSession?
    private var focusedKind: StudioTileKind = .terminal
    private var focusMode = false

    // Chrome
    private let titleButton = NSButton(title: "", target: nil, action: nil)
    private var branchStatus: NSButton!
    private var termStatus: NSButton!
    private var serverStatus: NSButton!
    private var layoutStatus: NSButton!
    private var musicButton: NSButton!
    private var focusButton: NSButton!
    private var paneButtons: [StudioTileKind: NSButton] = [:]
    private var sideView: NSView!
    private var rootSplit: NSSplitView!
    private enum SidebarMode { case files, projects }
    private var sidebarMode: SidebarMode = .files
    private let sidebarTitle = NSTextField(labelWithString: "")
    private var filesScroll: NSScrollView!
    private var projectsScroll: NSScrollView!
    private var filesTab: NSButton!
    private var projectsTab: NSButton!
    private var flowBackdrops: [NSWindow] = []
    private let sidebar = NSTableView()
    private var sidebarItems: [SidebarItem] = []
    private let tileHost = NSView()
    private let emptyState = NSStackView()

    // Tiles
    private var tiles: [StudioTileKind: StudioTileView] = [:]

    // Terminal tile
    private let termHost = NSView()

    // Editor tile
    private let fileTree = NSOutlineView()
    private var textView: NSTextView!
    private let editorEmpty = NSTextField(labelWithString: "Open a file from the Explorer or press ⌘P")
    private var highlightWork: DispatchWorkItem?
    private var loadingDoc = false

    // Preview tile
    private let webHost = NSView()
    private let urlField = NSTextField()
    private let processPool = WKProcessPool()
    private var titleObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]

    // Canvas tile
    private var canvasView: WKWebView?

    // Notes tile
    private var notesView: NSTextView!
    private var notesSave: DispatchWorkItem?

    // Agent pane controls (terminal tile header) + status bar usage
    private var termPause: NSButton!
    private var termStop: NSButton!
    private var termReplay: NSButton!
    private var usageStatus: NSButton!

    // Services
    private lazy var commandBar = StudioCommandBar()
    private let settings = StudioSettingsController()
    private let music = StudioMusic()
    private let remote = StudioRemoteServer()
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private var tickTimer: Timer?
    fileprivate var lastAgentSignature = ""
    private var savedMainMenu: NSMenu?

    var isVisible: Bool { window?.isVisible ?? false }
    var config: StudioConfig { cfg }
    var currentProjectPath: String? { current?.path }

    // MARK: Lifecycle

    /// Called once at app launch: background services that outlive the window.
    func bootstrap() {
        StudioNotify.onOpen = { [weak self] path, term in
            guard let self else { return }
            self.show(projectPath: path)
            if let s = self.sessions[path], term < s.terminals.count {
                s.activeTerminal = term
                self.ensureTile(.terminal)
                self.refreshTerminalTile()
                self.focus(.terminal)
            }
        }
        remote.snapshot = { [weak self] in self?.snapshot() ?? StudioSnapshot(updated: 0, activeProject: nil, projects: []) }
        applyServices()
        StudioAgentEnv.detect()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    func toggle() { isVisible ? window?.performClose(nil) : show(projectPath: nil) }

    func show(projectPath: String?) {
        let w = ensureWindow()
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        installMainMenu()
        installMonitors()
        let projects = projectsProvider?() ?? []
        let target = projectPath ?? current?.path ?? cfg.lastProject ?? projects.first?.path
        if let target, FileManager.default.fileExists(atPath: target) {
            if current?.path != target {
                let name = projects.first(where: { $0.path == target })?.name ?? URL(fileURLWithPath: target).lastPathComponent
                switchProject(name: name, path: target)
            }
        } else {
            refreshChrome()
            rebuildLayout()
        }
        if current == nil { setSidebarMode(.projects) }
        if cfg.musicSpotify || cfg.musicAppleMusic { music.start() }
        if w.isMiniaturized { w.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        // macOS cooperative activation can refuse focus; still put the window on top.
        w.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
        }
    }

    func shutdown() {
        stashEditor()
        saveNotesNow()
        persistState()
        sessions.values.flatMap(\.terminals).forEach { $0.terminate() }
        if cfg.mcpEnabled { StudioSnapshot.remove() }
    }

    func serversChanged() { if isVisible { reloadSidebar() } }

    // MARK: Window construction

    private func ensureWindow() -> NSWindow {
        if let window { return window }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1380, height: 860),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "Agentbar Studio"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 900, height: 560)
        w.delegate = self
        w.appearance = NSAppearance(named: .darkAqua)
        w.tabbingMode = .disallowed
        w.setFrameAutosaveName("AgentbarStudio")
        if !w.setFrameUsingName("AgentbarStudio") { w.center() }

        let root = GaplessSplit()
        root.isVertical = true
        root.dividerStyle = .thin
        root.translatesAutoresizingMaskIntoConstraints = false
        sideView = buildSidebar()
        let main = buildMain()
        root.addArrangedSubview(sideView)
        root.addArrangedSubview(main)
        sideView.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        sideView.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        root.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        rootSplit = root

        let titleBar = buildTitleBar()
        let statusBar = buildStatusBar()
        let topLine = StudioStyle.hairline(), bottomLine = StudioStyle.hairline()
        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = StudioStyle.chromeBG.cgColor
        for v in [titleBar, topLine, root, bottomLine, statusBar] { content.addSubview(v) }
        NSLayoutConstraint.activate([
            titleBar.topAnchor.constraint(equalTo: content.topAnchor),
            titleBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            titleBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            titleBar.heightAnchor.constraint(equalToConstant: 40),
            topLine.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            topLine.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            topLine.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            topLine.heightAnchor.constraint(equalToConstant: 1),
            root.topAnchor.constraint(equalTo: topLine.bottomAnchor),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: bottomLine.topAnchor),
            bottomLine.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottomLine.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomLine.heightAnchor.constraint(equalToConstant: 1),
            bottomLine.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 24),
        ])
        w.contentView = content
        root.setPosition(240, ofDividerAt: 0)
        sideView.isHidden = !cfg.showFileTree
        buildEmptyState()
        for k in StudioTileKind.allCases { tiles[k] = buildTile(k) }
        setSidebarMode(.files)
        window = w
        return w
    }

    /// Pane area (tiles). The window chrome lives in the title and status bars.
    private func buildMain() -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = StudioStyle.tileBG.cgColor
        music.onChange = { [weak self] np in self?.updateMusic(np) }
        pin(tileHost, in: container)
        return container
    }

    /// One unified bar: project switcher left, command center in the middle,
    /// agent launcher + pane toggles + settings on the right.
    private func buildTitleBar() -> NSView {
        let bar = StudioDragBar()
        bar.translatesAutoresizingMaskIntoConstraints = false

        let sidebarToggle = StudioStyle.iconButton("sidebar.left", tip: "Toggle Sidebar (⌘B)", size: 13, target: self, action: #selector(toggleSidebar))
        titleButton.isBordered = false
        titleButton.font = .systemFont(ofSize: 13, weight: .semibold)
        titleButton.lineBreakMode = .byTruncatingMiddle
        titleButton.target = self
        titleButton.action = #selector(projectMenuTapped(_:))
        titleButton.toolTip = "Switch project or worktree"
        titleButton.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let left = NSStackView(views: [sidebarToggle, titleButton])
        left.spacing = 6

        // Command center: the one search entry point (⌘K / ⌘P / ⇧⌘F).
        let search = NSButton(title: "", target: self, action: #selector(showCommandBar))
        search.isBordered = false
        search.wantsLayer = true
        search.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        search.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        search.layer?.borderWidth = 1
        search.layer?.cornerRadius = 6
        search.image = StudioStyle.symbol("magnifyingglass", 11)
        search.imagePosition = .imageLeading
        search.imageHugsTitle = true
        search.contentTintColor = .tertiaryLabelColor
        search.attributedTitle = NSAttributedString(string: "  Search files and commands   ⌘K", attributes: [
            .foregroundColor: NSColor.tertiaryLabelColor, .font: NSFont.systemFont(ofSize: 12),
        ])
        search.toolTip = "Command bar (⌘K) · Files (⌘P) · Search in project (⇧⌘F)"
        search.translatesAutoresizingMaskIntoConstraints = false

        // New agent: Claude by default, others from the chevron menu.
        let agent = NSButton(title: " Claude", image: StudioStyle.symbol("sparkles", 11) ?? NSImage(), target: self, action: #selector(launchClaude))
        agent.isBordered = false
        agent.wantsLayer = true
        agent.layer?.backgroundColor = StudioStyle.accent.withAlphaComponent(0.16).cgColor
        agent.layer?.cornerRadius = 6
        agent.imagePosition = .imageLeading
        agent.font = .systemFont(ofSize: 12, weight: .medium)
        agent.contentTintColor = StudioStyle.accent
        agent.attributedTitle = NSAttributedString(string: " Claude", attributes: [
            .foregroundColor: StudioStyle.accent, .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        ])
        agent.toolTip = "Start Claude Code in a new terminal"
        agent.translatesAutoresizingMaskIntoConstraints = false
        let agentMore = StudioStyle.iconButton("chevron.down", tip: "Start another agent", size: 9, target: self, action: #selector(agentMenuTapped(_:)))
        NSLayoutConstraint.activate([
            agent.heightAnchor.constraint(equalToConstant: 24),
            agent.widthAnchor.constraint(greaterThanOrEqualToConstant: 76),
            agentMore.widthAnchor.constraint(equalToConstant: 18),
        ])

        var paneViews: [NSView] = []
        for (i, k) in StudioTileKind.allCases.enumerated() {
            let b = StudioStyle.iconButton(k.symbol, tip: "\(k.title) (⌃\(i + 1))", size: 13, target: self, action: #selector(paneButtonTapped(_:)))
            b.tag = i
            b.wantsLayer = true
            b.layer?.cornerRadius = 5
            paneButtons[k] = b
            paneViews.append(b)
        }
        let gear = StudioStyle.iconButton("gearshape", tip: "Settings (⌘,)", size: 13, target: self, action: #selector(showSettings))
        let divider = StudioStyle.hairline()
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        divider.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let right = NSStackView(views: [agent, agentMore] + [divider] + paneViews + [gear])
        right.spacing = 2
        right.setCustomSpacing(10, after: agentMore)
        right.setCustomSpacing(8, after: divider)

        for v in [left, search, right] { v.translatesAutoresizingMaskIntoConstraints = false; bar.addSubview(v) }
        let centered = search.centerXAnchor.constraint(equalTo: bar.centerXAnchor)
        centered.priority = .defaultHigh
        let wide = search.widthAnchor.constraint(equalToConstant: 420)
        wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 80),   // clear the traffic lights
            left.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            right.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            search.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            search.heightAnchor.constraint(equalToConstant: 26),
            centered, wide,
            search.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
            search.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 16),
            search.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -16),
        ])
        return bar
    }

    /// Bottom status bar: branch, sessions, servers on the left; music,
    /// layout and focus mode on the right.
    private func buildStatusBar() -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        branchStatus = StudioStyle.statusButton("arrow.triangle.branch", title: "", target: self, action: #selector(branchStatusTapped(_:)))
        branchStatus.toolTip = "Worktrees and branches"
        termStatus = StudioStyle.statusButton("terminal", title: "", target: self, action: #selector(termStatusTapped))
        termStatus.toolTip = "Running terminal sessions"
        serverStatus = StudioStyle.statusButton("dot.radiowaves.left.and.right", title: "", target: self, action: #selector(serverStatusTapped))
        serverStatus.toolTip = "Localhost servers"
        musicButton = StudioStyle.statusButton("music.note", title: "", target: self, action: #selector(musicTapped(_:)))
        musicButton.isHidden = true
        musicButton.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
        layoutStatus = StudioStyle.statusButton("square.grid.2x2", title: "", target: self, action: #selector(layoutTapped(_:)))
        layoutStatus.toolTip = "Layout"
        focusButton = StudioStyle.statusButton("viewfinder", target: self, action: #selector(toggleFocusMode))
        focusButton.toolTip = "Focus mode (⌘.)"
        let left = NSStackView(views: [branchStatus, termStatus, serverStatus])
        left.spacing = 14
        usageStatus = StudioStyle.statusButton("gauge.with.needle", title: "", target: self, action: #selector(usageStatusTapped))
        usageStatus.isHidden = true
        let right = NSStackView(views: [usageStatus, musicButton, layoutStatus, focusButton])
        right.spacing = 14
        for v in [left, right] { v.translatesAutoresizingMaskIntoConstraints = false; bar.addSubview(v) }
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            left.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            right.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 20),
        ])
        return bar
    }

    /// Sidebar with two views, like an editor's activity bar: the project's
    /// files (Explorer) and the project list with pinned apps and servers.
    private func buildSidebar() -> NSView {
        let side = NSView()
        side.wantsLayer = true
        side.layer?.backgroundColor = StudioStyle.chromeBG.cgColor

        sidebarTitle.font = .systemFont(ofSize: 11, weight: .semibold)
        sidebarTitle.textColor = .secondaryLabelColor
        filesTab = StudioStyle.iconButton("doc.on.doc", tip: "Explorer (⇧⌘E)", size: 12, target: self, action: #selector(showFilesSidebar))
        projectsTab = StudioStyle.iconButton("square.stack.3d.up", tip: "Projects (⇧⌘J)", size: 12, target: self, action: #selector(showProjectsSidebar))
        let add = StudioStyle.iconButton("plus", tip: "Add Project…", size: 12, target: self, action: #selector(addProjectTapped))
        let pinB = StudioStyle.iconButton("pin", tip: "Pin a Web App…", size: 12, target: self, action: #selector(addPinTapped))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [sidebarTitle, spacer, filesTab, projectsTab, add, pinB])
        header.spacing = 0
        header.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 6)
        header.translatesAutoresizingMaskIntoConstraints = false

        // Explorer
        let fcol = NSTableColumn(identifier: .init("f"))
        fileTree.addTableColumn(fcol)
        fileTree.outlineTableColumn = fcol
        fileTree.headerView = nil
        fileTree.rowHeight = 22
        fileTree.indentationPerLevel = 12
        fileTree.style = .sourceList
        fileTree.backgroundColor = .clear
        fileTree.dataSource = self
        fileTree.delegate = self
        fileTree.target = self
        fileTree.action = #selector(fileClicked)
        filesScroll = NSScrollView()
        filesScroll.documentView = fileTree
        filesScroll.hasVerticalScroller = true
        filesScroll.autohidesScrollers = true
        filesScroll.drawsBackground = false

        // Projects
        let col = NSTableColumn(identifier: .init("s"))
        sidebar.addTableColumn(col)
        sidebar.headerView = nil
        sidebar.style = .sourceList
        sidebar.backgroundColor = .clear
        sidebar.rowHeight = 26
        sidebar.intercellSpacing = NSSize(width: 0, height: 2)
        sidebar.dataSource = self
        sidebar.delegate = self
        sidebar.target = self
        sidebar.action = #selector(sidebarClicked)
        let menu = NSMenu()
        menu.delegate = self
        sidebar.menu = menu
        projectsScroll = NSScrollView()
        projectsScroll.documentView = sidebar
        projectsScroll.drawsBackground = false
        projectsScroll.hasVerticalScroller = true
        projectsScroll.autohidesScrollers = true

        side.addSubview(header)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: side.topAnchor),
            header.leadingAnchor.constraint(equalTo: side.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: side.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
        ])
        for sc in [filesScroll!, projectsScroll!] {
            sc.translatesAutoresizingMaskIntoConstraints = false
            side.addSubview(sc)
            NSLayoutConstraint.activate([
                sc.topAnchor.constraint(equalTo: header.bottomAnchor),
                sc.leadingAnchor.constraint(equalTo: side.leadingAnchor),
                sc.trailingAnchor.constraint(equalTo: side.trailingAnchor),
                sc.bottomAnchor.constraint(equalTo: side.bottomAnchor),
            ])
        }
        return side
    }

    private func setSidebarMode(_ m: SidebarMode) {
        sidebarMode = m
        filesScroll.isHidden = m != .files
        projectsScroll.isHidden = m != .projects
        sidebarTitle.stringValue = m == .files ? "EXPLORER" : "PROJECTS"
        filesTab.contentTintColor = m == .files ? .labelColor : .tertiaryLabelColor
        projectsTab.contentTintColor = m == .projects ? .labelColor : .tertiaryLabelColor
        if m == .projects { reloadSidebar() }
    }

    private func setSidebarVisible(_ on: Bool) {
        guard sideView.isHidden == on else { return }
        sideView.isHidden = !on
        rootSplit.adjustSubviews()
        if on { rootSplit.setPosition(240, ofDividerAt: 0) }
        cfg.showFileTree = on
        cfg.save()
    }

    @objc private func toggleSidebar() { setSidebarVisible(sideView.isHidden) }
    @objc private func showFilesSidebar() { setSidebarVisible(true); setSidebarMode(.files) }
    @objc private func showProjectsSidebar() { setSidebarVisible(true); setSidebarMode(.projects) }

    @objc private func paneButtonTapped(_ sender: NSButton) {
        guard current != nil else { NSSound.beep(); return }
        toggleTile(StudioTileKind.allCases[sender.tag])
    }

    @objc private func agentMenuTapped(_ sender: NSButton) {
        let m = NSMenu()
        m.addItem(menuItem("Coordinator", "point.3.connected.trianglepath.dotted") { [weak self] in self?.startCoordinator() })
        m.addItem(.separator())
        for h in AgentHarness.all {
            let item = menuItem(h.name, h.symbol) { [weak self] in self?.runInTerminal(h.id, command: h.binary, agent: h.id) }
            if StudioAgentEnv.available[h.id] == false { item.isEnabled = false; item.toolTip = "\(h.binary) is not installed" }
            m.addItem(item)
        }
        m.autoenablesItems = false
        m.addItem(.separator())
        m.addItem(menuItem("Shell", "terminal") { [weak self] in self?.newTerminal() })
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 6), in: sender)
    }

    @objc private func branchStatusTapped(_ sender: NSButton) { projectMenuTapped(sender) }
    @objc private func termStatusTapped() {
        guard let s = current else { return }
        if !s.tiles.contains(.terminal) { toggleTile(.terminal) }
        focus(.terminal)
    }
    @objc private func serverStatusTapped() { showProjectsSidebar() }

    private func buildEmptyState() {
        let icon = NSImageView(image: StudioStyle.symbol("rectangle.3.group", 40, weight: .ultraLight) ?? NSImage())
        icon.contentTintColor = .tertiaryLabelColor
        let t = NSTextField(labelWithString: "Nothing open")
        t.font = .systemFont(ofSize: 16, weight: .medium)
        let sub = NSTextField(labelWithString: "Open a pane, start an agent, or press ⌘K")
        sub.textColor = .secondaryLabelColor
        let buttons = NSStackView(views: [StudioTileKind.terminal, .editor, .preview].map { k in
            let b = NSButton(title: k.title, image: StudioStyle.symbol(k.symbol, 12) ?? NSImage(), target: self, action: #selector(emptyTileTapped(_:)))
            b.imagePosition = .imageLeading
            b.bezelStyle = .rounded
            b.tag = StudioTileKind.allCases.firstIndex(of: k)!
            return b
        })
        buttons.spacing = 8
        for v in [icon, t, sub, buttons] { emptyState.addArrangedSubview(v) }
        emptyState.orientation = .vertical
        emptyState.spacing = 10
        emptyState.setCustomSpacing(18, after: sub)
    }

    private func buildTile(_ kind: StudioTileKind) -> StudioTileView {
        let tile = StudioTileView(kind: kind)
        tile.onVeilClick = { [weak self] in self?.focus(kind) }
        // Minimum sizes keep split views from collapsing a tile to zero
        // when something inside it (a veil, a web view) triggers relayout.
        let minW = tile.widthAnchor.constraint(greaterThanOrEqualToConstant: 240)
        let minH = tile.heightAnchor.constraint(greaterThanOrEqualToConstant: 150)
        minW.priority = .init(990); minH.priority = .init(990)
        NSLayoutConstraint.activate([minW, minH])
        switch kind {
        case .terminal:
            termHost.wantsLayer = true
            termHost.layer?.backgroundColor = StudioStyle.termBG.cgColor
            pin(termHost, in: tile.body)
            tile.layer?.backgroundColor = StudioStyle.termBG.cgColor
            tile.plusTip = "New terminal (⌘T)"
            tile.onSelect = { [weak self] i in self?.selectTerminal(i, focus: true) }
            tile.onClose = { [weak self] i in self?.closeTerminal(at: i) }
            tile.onPlus = { [weak self] v in self?.terminalPlusMenu(v) }
            termPause = StudioStyle.iconButton("pause.fill", tip: "Pause agent", size: 11, target: self, action: #selector(pauseActiveAgent))
            termStop = StudioStyle.iconButton("stop.fill", tip: "Stop agent", size: 11, target: self, action: #selector(stopActiveAgent))
            termReplay = StudioStyle.iconButton("clock.arrow.circlepath", tip: "Replay this session", size: 12, target: self, action: #selector(replayActiveAgent))
            for b in [termPause!, termStop!, termReplay!] { b.isHidden = true; tile.accessories.addArrangedSubview(b) }
        case .editor:
            buildEditor(in: tile)
            tile.plusTip = "New file (⌘N)"
            tile.onSelect = { [weak self] i in self?.selectDoc(i) }
            tile.onClose = { [weak self] i in self?.closeDoc(at: i) }
            tile.onPlus = { [weak self] _ in self?.newFile() }
            tile.accessories.addArrangedSubview(StudioStyle.iconButton("folder", tip: "Reveal in Finder", size: 12, target: self, action: #selector(revealFile)))
            tile.accessories.addArrangedSubview(StudioStyle.iconButton("square.and.arrow.down", tip: "Save (⌘S)", size: 12, target: self, action: #selector(saveFile)))
        case .preview:
            buildPreview(in: tile)
            tile.plusTip = "New tab"
            tile.onSelect = { [weak self] i in self?.selectWebTab(i) }
            tile.onClose = { [weak self] i in self?.closeWebTab(at: i) }
            tile.onPlus = { [weak self] v in self?.previewPlusMenu(v) }
        case .canvas:
            tile.showsPlus = false
            tile.setTabs([StudioTabSpec(title: "Canvas", symbol: kind.symbol, closable: false)], active: 0)
            tile.accessories.addArrangedSubview(StudioStyle.iconButton("arrow.clockwise", tip: "Reload canvas", size: 12, target: self, action: #selector(reloadCanvas)))
            tile.accessories.addArrangedSubview(StudioStyle.iconButton("xmark", tip: "Close canvas", size: 11, target: self, action: #selector(closeCanvas)))
        case .notes:
            tile.showsPlus = false
            tile.setTabs([StudioTabSpec(title: "Notes", symbol: kind.symbol, closable: false)], active: 0)
            let scroll = NSTextView.scrollableTextView()
            scroll.drawsBackground = false
            notesView = (scroll.documentView as! NSTextView)
            notesView.drawsBackground = false
            notesView.font = .systemFont(ofSize: 13.5)
            notesView.textColor = NSColor(white: 0.88, alpha: 1)
            notesView.insertionPointColor = StudioStyle.accent
            notesView.textContainerInset = NSSize(width: 16, height: 14)
            notesView.isRichText = false
            notesView.allowsUndo = true
            notesView.isAutomaticQuoteSubstitutionEnabled = false
            notesView.isAutomaticDashSubstitutionEnabled = false
            notesView.delegate = self
            pin(scroll, in: tile.body)
            tile.accessories.addArrangedSubview(StudioStyle.iconButton("xmark", tip: "Close notes", size: 11, target: self, action: #selector(closeNotes)))
        }
        return tile
    }

    private func pin(_ v: NSView, in parent: NSView, top: NSView? = nil, inset: CGFloat = 0) {
        v.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            v.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
            v.topAnchor.constraint(equalTo: top?.bottomAnchor ?? parent.topAnchor, constant: inset),
            v.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset),
        ])
    }

    private func buildEditor(in tile: StudioTileView) {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        textView = (scroll.documentView as! NSTextView)
        textView.drawsBackground = false
        textView.font = NSFont.monospacedSystemFont(ofSize: cfg.editorFontSize, weight: .regular)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.insertionPointColor = StudioStyle.accent
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = self
        textView.isEditable = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true

        let edBox = NSView()
        pin(scroll, in: edBox)
        editorEmpty.textColor = .tertiaryLabelColor
        editorEmpty.translatesAutoresizingMaskIntoConstraints = false
        edBox.addSubview(editorEmpty)
        NSLayoutConstraint.activate([
            editorEmpty.centerXAnchor.constraint(equalTo: edBox.centerXAnchor),
            editorEmpty.centerYAnchor.constraint(equalTo: edBox.centerYAnchor),
        ])

        pin(edBox, in: tile.body)
    }

    private func buildPreview(in tile: StudioTileView) {
        let back = StudioStyle.iconButton("chevron.left", tip: "Back", size: 12, target: self, action: #selector(webBack))
        let fwd = StudioStyle.iconButton("chevron.right", tip: "Forward", size: 12, target: self, action: #selector(webForward))
        let reload = StudioStyle.iconButton("arrow.clockwise", tip: "Reload (⌘R)", size: 12, target: self, action: #selector(webReload))
        let dev = StudioStyle.iconButton("hammer", tip: "DevTools (⌥⌘I)", size: 12, target: self, action: #selector(toggleDevTools))
        let ext = StudioStyle.iconButton("arrow.up.right.square", tip: "Open in default browser", size: 12, target: self, action: #selector(webExternal))
        urlField.placeholderString = "localhost:3000 or any URL"
        urlField.font = .systemFont(ofSize: 12)
        urlField.bezelStyle = .roundedBezel
        urlField.focusRingType = .none
        urlField.target = self
        urlField.action = #selector(urlEntered)
        urlField.setContentHuggingPriority(.init(1), for: .horizontal)
        let nav = NSStackView(views: [back, fwd, reload, urlField, dev, ext])
        nav.spacing = 2
        nav.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        nav.translatesAutoresizingMaskIntoConstraints = false
        tile.body.addSubview(nav)
        NSLayoutConstraint.activate([
            nav.topAnchor.constraint(equalTo: tile.body.topAnchor),
            nav.leadingAnchor.constraint(equalTo: tile.body.leadingAnchor),
            nav.trailingAnchor.constraint(equalTo: tile.body.trailingAnchor),
            nav.heightAnchor.constraint(equalToConstant: 34),
        ])
        webHost.wantsLayer = true
        webHost.layer?.backgroundColor = NSColor.white.cgColor
        pin(webHost, in: tile.body, top: nav)
    }

    // MARK: Main menu

    private func installMainMenu() {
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

    private func installMonitors() {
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

    private func removeMonitors() {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        let f = e.modifierFlags.intersection([.command, .shift, .option, .control])
        let k = Int(e.keyCode)
        let cmd = f == .command, cmdShift = f == [.command, .shift], ctrl = f == .control
        let ctrlShift = f == [.control, .shift], ctrlCmd = f == [.control, .command], optCmd = f == [.option, .command]

        // Terminal line editing: macOS-style keys → readline sequences.
        if let term = window?.firstResponder as? StudioTermView {
            var seq: String?
            switch (f, k) {
            case (.command, kVK_Delete): seq = "\u{15}"
            case (.option, kVK_Delete): seq = "\u{1b}\u{7f}"
            case (.command, kVK_ForwardDelete): seq = "\u{0b}"
            case (.option, kVK_ForwardDelete): seq = "\u{1b}d"
            case (.command, kVK_LeftArrow): seq = "\u{01}"
            case (.command, kVK_RightArrow): seq = "\u{05}"
            case (.option, kVK_LeftArrow): seq = "\u{1b}b"
            case (.option, kVK_RightArrow): seq = "\u{1b}f"
            default: break
            }
            if let seq { term.send(txt: seq); return true }
        }

        let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5]
        switch true {
        case cmd && k == kVK_ANSI_K: showCommandBar()
        case cmd && k == kVK_ANSI_B: toggleSidebar()
        case cmdShift && k == kVK_ANSI_E: showFilesSidebar()
        case cmdShift && k == kVK_ANSI_J: showProjectsSidebar()
        case cmd && k == kVK_ANSI_P: showFileSearch()
        case cmdShift && k == kVK_ANSI_F: showGlobalSearch()
        case cmd && k == kVK_ANSI_W: closeFocusedTab()
        case ctrl && k == kVK_Escape: closeAllTiles()
        case cmd && k == kVK_ANSI_Period: toggleFocusMode()
        case cmd && k == kVK_ANSI_Comma: showSettings()
        case cmd && k == kVK_ANSI_T: newTerminal()
        case cmd && k == kVK_ANSI_N: newFile()
        case cmd && k == kVK_ANSI_S: saveFile()
        case cmd && k == kVK_ANSI_R: webReload()
        case optCmd && k == kVK_ANSI_I: toggleDevTools()
        case ctrlCmd && k == kVK_LeftArrow: moveFocus(dx: -1, dy: 0)
        case ctrlCmd && k == kVK_RightArrow: moveFocus(dx: 1, dy: 0)
        case ctrlCmd && k == kVK_UpArrow: moveFocus(dx: 0, dy: 1)
        case ctrlCmd && k == kVK_DownArrow: moveFocus(dx: 0, dy: -1)
        case optCmd && k == kVK_LeftArrow: cycleTab(-1)
        case optCmd && k == kVK_RightArrow: cycleTab(1)
        case ctrlShift && k == kVK_ANSI_N: newWorktree()
        case ctrlShift && digits.prefix(3).contains(k): switchWorktree(digits.firstIndex(of: k)!)
        case ctrl && digits.contains(k): toggleTile(StudioTileKind.allCases[digits.firstIndex(of: k)!])
        default: return false
        }
        return true
    }

    private func tileKind(at p: NSPoint) -> StudioTileKind? {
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

    private func moveFocus(dx: CGFloat, dy: CGFloat) {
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

    private func applyFocusVeils() {
        // Flow mode blurs everything OUTSIDE the window; tiles stay sharp and
        // only the focused tile gets an accent outline.
        for (k, t) in tiles {
            t.isFocusMode = focusMode
            t.setFocused(k == focusedKind, veiled: false)
        }
        focusMode ? showFlowBackdrop() : hideFlowBackdrop()
    }

    /// One borderless blurred window per screen, ordered just below Studio.
    private func showFlowBackdrop() {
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

    private func hideFlowBackdrop() {
        guard !flowBackdrops.isEmpty else { return }
        let ws = flowBackdrops
        flowBackdrops = []
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.2
            ws.forEach { $0.animator().alphaValue = 0 }
        }, completionHandler: { ws.forEach { $0.orderOut(nil) } })
    }

    // MARK: Projects

    private func session(name: String, path: String) -> ProjectSession {
        if let s = sessions[path] { return s }
        let st = cfg.projects[path] ?? StudioProjectState()
        let s = ProjectSession(name: name, path: path, state: st, defaultLayout: cfg.layout)
        sessions[path] = s
        for f in st.openFiles where FileManager.default.fileExists(atPath: f) {
            if let d = loadDoc(URL(fileURLWithPath: f)) { s.docs.append(d) }
        }
        s.activeDoc = s.docs.isEmpty ? nil : (s.docs.firstIndex { $0.url.path == st.activeFile } ?? 0)
        for u in st.previewTabs { s.webTabs.append(makeWebTab(u)) }
        s.activeWeb = min(st.activePreview, max(0, s.webTabs.count - 1))
        return s
    }

    private func switchProject(name: String, path: String) {
        stashEditor()
        persistState()
        let s = session(name: name, path: path)
        current = s
        cfg.lastProject = path
        if s.terminals.isEmpty, let saved = cfg.projects[path]?.agents, !saved.isEmpty { restoreAgents(s, saved) }
        if s.terminals.isEmpty && s.tiles.contains(.terminal) { addTerminal(s, title: "zsh", command: nil, agent: nil, focus: false) }
        loadNotes(s)
        if s.webTabs.isEmpty { suggestPreview(s) }
        fileTree.reloadData()
        refreshGit(s)
        refreshTerminalTile()
        refreshEditorTile()
        refreshPreviewTile()
        rebuildLayout()
        focusedKind = s.tiles.first ?? .terminal
        DispatchQueue.main.async { [weak self] in self?.focus(self?.focusedKind ?? .terminal) }
        cfg.save()
    }

    private func refreshGit(_ s: ProjectSession) {
        StudioShell.async({ (StudioShell.branch(s.path), StudioShell.changes(s.path), StudioShell.worktrees(s.path)) }) { [weak self] result in
            s.branch = result.0
            s.changes = result.1
            s.worktrees = result.2
            if self?.current === s { self?.refreshChrome() }
        }
    }

    private func refreshChrome() {
        let s = current
        titleButton.attributedTitle = NSAttributedString(string: (s?.name ?? "Open a project") + "  ⌄", attributes: [
            .foregroundColor: s == nil ? NSColor.secondaryLabelColor : NSColor.labelColor,
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
        ])
        titleButton.toolTip = s.map { "\($0.path)\nClick for projects and worktrees" } ?? "Choose a project"
        window?.title = s.map { "\($0.name) · Agentbar Studio" } ?? "Agentbar Studio"
        for (k, b) in paneButtons {
            let on = s?.tiles.contains(k) ?? false
            b.contentTintColor = on ? .labelColor : .tertiaryLabelColor
            b.layer?.backgroundColor = on ? NSColor.white.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor
        }
        branchStatus.title = s?.branch ?? ""
        branchStatus.isHidden = s?.branch == nil
        let n = s?.runningTerminals ?? 0
        termStatus.title = n == 1 ? "1 session" : "\(n) sessions"
        termStatus.contentTintColor = n > 0 ? StudioStyle.accent : .secondaryLabelColor
        termStatus.isHidden = n == 0
        let servers = serversProvider?().count ?? 0
        serverStatus.title = servers == 1 ? "1 server" : "\(servers) servers"
        serverStatus.contentTintColor = servers > 0 ? .systemGreen : .secondaryLabelColor
        serverStatus.isHidden = servers == 0
        layoutStatus.title = s?.layout.title ?? ""
        layoutStatus.isHidden = s == nil
        refreshUsageStatus()
        if sidebarMode == .projects { reloadSidebar() }
    }

    @objc private func launchClaude() { runInTerminal("claude", command: "claude", agent: "claude") }
    @objc private func launchCodex() { runInTerminal("codex", command: "codex", agent: "codex") }

    @objc private func projectMenuTapped(_ sender: NSButton) {
        let m = NSMenu()
        let projects = projectsProvider?() ?? []
        for p in projects.prefix(25) {
            let i = NSMenuItem(title: p.name, action: #selector(projectMenuPicked(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = p.path
            i.state = p.path == current?.path ? .on : .off
            if #available(macOS 14.0, *), let s = sessions[p.path], s.runningTerminals > 0 { i.badge = NSMenuItemBadge(count: s.runningTerminals) }
            m.addItem(i)
        }
        if let s = current {
            let wts = StudioShell.worktrees(s.path)
            if wts.count > 1 {
                m.addItem(.separator())
                m.addItem(studioSectionHeader( "Worktrees"))
                for (i, wt) in wts.enumerated() {
                    let item = NSMenuItem(title: "\(wt.branch)  ·  \(URL(fileURLWithPath: wt.path).lastPathComponent)",
                                          action: #selector(projectMenuPicked(_:)), keyEquivalent: i < 3 ? "\(i + 1)" : "")
                    item.keyEquivalentModifierMask = [.control, .shift]
                    item.target = self
                    item.representedObject = wt.path
                    item.state = wt.path == s.path ? .on : .off
                    m.addItem(item)
                }
            }
        }
        m.addItem(.separator())
        let nw = NSMenuItem(title: "New Worktree…", action: #selector(newWorktree), keyEquivalent: "n")
        nw.keyEquivalentModifierMask = [.control, .shift]
        nw.target = self
        m.addItem(nw)
        let add = NSMenuItem(title: "Add Project…", action: #selector(addProjectTapped), keyEquivalent: "")
        add.target = self
        m.addItem(add)
        if current != nil {
            let rev = NSMenuItem(title: "Reveal in Finder", action: #selector(revealProject), keyEquivalent: "")
            rev.target = self
            m.addItem(rev)
        }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func projectMenuPicked(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        openProject(path)
    }

    private func openProject(_ path: String) {
        let projects = projectsProvider?() ?? []
        if !projects.contains(where: { $0.path == path }) { registerProject?(path) }
        let name = projects.first { $0.path == path }?.name ?? URL(fileURLWithPath: path).lastPathComponent
        switchProject(name: name, path: path)
    }

    @objc private func addProjectTapped() { addProject?() }
    @objc private func revealProject() { if let p = current?.path { NSWorkspace.shared.open(URL(fileURLWithPath: p)) } }

    // MARK: Sidebar

    func reloadSidebar() {
        guard window != nil else { return }
        var items: [SidebarItem] = [.header("Projects")]
        let projects = projectsProvider?() ?? []
        if projects.isEmpty { items.append(.empty("Add a folder with ＋")) }
        // Most recent ten (plus the open one); the rest are a ⌘K away.
        var shown = Array(projects.prefix(10))
        if let p = current, !shown.contains(where: { $0.path == p.path }) { shown.insert((name: p.name, path: p.path), at: 0) }
        items += shown.map { .project(name: $0.name, path: $0.path) }
        if projects.count > shown.count { items.append(.empty("\(projects.count - shown.count) more in ⌘K")) }
        if let s = current {
            let wts = s.worktrees
            if wts.count > 1 {
                items.append(.header("Worktrees"))
                items += wts.enumerated().map { .worktree(branch: $0.element.branch, path: $0.element.path, index: $0.offset) }
            }
        }
        let agents = allAgents()
        if !agents.isEmpty {
            items.append(.header("Agents"))
            items += agents.map { .agent(id: $0.1.id) }
        }
        if let s = current, !s.changes.isEmpty, let root = StudioShell.repoRoot(s.path) {
            items.append(.header("Changes"))
            items += s.changes.prefix(40).map { .change(file: $0, root: root) }
            if s.changes.count > 40 { items.append(.empty("\(s.changes.count - 40) more changed files")) }
        }
        items.append(.header("Pinned"))
        items += cfg.pins.map { .pin($0) }
        items.append(.header("Servers"))
        let servers = serversProvider?() ?? []
        if servers.isEmpty { items.append(.empty("No localhost servers")) }
        items += servers.map { .server(port: $0.port, command: $0.command, pid: $0.pid, project: projectName(forCwd: $0.cwd, projects: projects), cwd: $0.cwd) }
        sidebarItems = items
        sidebar.reloadData()
        if let p = current, let idx = sidebarItems.firstIndex(where: { if case .project(_, let path) = $0 { return path == p.path }; return false }) {
            sidebar.selectRowIndexes([idx], byExtendingSelection: false)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { sidebarItems.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = sidebarItems[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { sidebarItems[row].selectable }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header = sidebarItems[row] { return row == 0 ? 22 : 30 }
        return 26
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = sidebarItems[row]
        if case .header(let t) = item {
            let l = StudioStyle.sectionLabel(t)
            let v = NSView()
            l.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(l)
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 6),
                l.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -4),
            ])
            return v
        }
        let cell = (tableView.makeView(withIdentifier: .init("side"), owner: nil) as? SidebarCell) ?? {
            let c = SidebarCell(); c.identifier = .init("side"); return c
        }()
        cell.detail.stringValue = ""
        cell.title.textColor = .labelColor
        cell.icon.contentTintColor = .secondaryLabelColor
        cell.toolTip = nil
        cell.onStop = nil
        switch item {
        case .project(let name, let path):
            cell.title.stringValue = name
            cell.toolTip = path
            let n = sessions[path]?.runningTerminals ?? 0
            cell.icon.image = StudioStyle.symbol(n > 0 ? "folder.fill" : "folder")
            cell.icon.contentTintColor = n > 0 ? StudioStyle.accent : .secondaryLabelColor
            cell.detail.stringValue = n > 0 ? "\(n)" : ""
        case .worktree(let branch, let path, let index):
            cell.title.stringValue = branch
            cell.toolTip = path
            cell.icon.image = StudioStyle.symbol("arrow.triangle.branch", 12)
            if path == current?.path { cell.icon.contentTintColor = StudioStyle.accent }
            cell.detail.stringValue = index < 3 ? "⌃⇧\(index + 1)" : ""
        case .pin(let p):
            cell.title.stringValue = p.name
            cell.toolTip = p.url
            if let logo = StudioSiteIcons.icon(for: p.url, done: { [weak self] in self?.reloadSidebar() }) {
                cell.icon.image = logo
                cell.icon.contentTintColor = nil
            } else {
                cell.icon.image = StudioStyle.symbol(pinSymbol(p))
            }
        case .server(let port, let command, let pid, let project, let cwd):
            cell.title.stringValue = project ?? command
            cell.detail.stringValue = project == nil ? ":\(port)" : "\(command) :\(port)"
            cell.toolTip = "http://localhost:\(port)\n\(command) (pid \(pid))" + (cwd.map { "\n\($0)" } ?? "")
            cell.onStop = { [weak self] in self?.confirmStopServer(port: port, command: command, pid: pid, project: project) }
            cell.icon.image = StudioStyle.symbol("circle.fill", 7)
            cell.icon.contentTintColor = .systemGreen
        case .agent(let id):
            if let (_, t) = findAgent(id) {
                cell.title.stringValue = t.displayName
                cell.icon.image = StudioStyle.symbol(t.symbol, 12)
                cell.icon.contentTintColor = agentTint(t)
                cell.detail.stringValue = agentDetail(t)
                cell.toolTip = [t.task, t.worktree].compactMap { $0 }.joined(separator: "\n")
            }
        case .change(let file, _):
            cell.title.stringValue = file
            cell.toolTip = file
            cell.icon.image = StudioStyle.symbol("plusminus", 11)
            cell.icon.contentTintColor = .systemOrange
        case .empty(let t):
            cell.title.stringValue = t
            cell.title.textColor = .tertiaryLabelColor
            cell.icon.image = nil
        case .header: break
        }
        return cell
    }

    /// Which project a server runs from: the deepest known project containing
    /// its working directory, else the folder name (nil for apps run from /).
    private func projectName(forCwd cwd: String?, projects: [(name: String, path: String)]) -> String? {
        guard let cwd, cwd != "/" else { return nil }
        let known = projects.filter { cwd == $0.path || cwd.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
        if let k = known { return k.name }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard cwd != home, cwd.hasPrefix(home + "/") else { return nil }
        return URL(fileURLWithPath: cwd).lastPathComponent
    }

    /// Dev servers stop straight away; anything not tied to a project (an app
    /// like Zed or CleanMyMac) asks first, since stopping it quits the app.
    private func confirmStopServer(port: Int, command: String, pid: pid_t, project: String?) {
        if project == nil {
            let a = NSAlert()
            a.messageText = "Stop \(command) on port \(port)?"
            a.informativeText = "This isn't running from a project folder, so it's probably an app. Stopping it quits that app."
            a.addButton(withTitle: "Stop")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        stopServer?(pid)
    }

    private func pinSymbol(_ p: StudioPin) -> String {
        let host = URL(string: p.url)?.host ?? ""
        if host.contains("github") { return "chevron.left.forwardslash.chevron.right" }
        if host.contains("figma") { return "paintbrush.pointed" }
        if host.contains("linear") { return "checklist" }
        if host.contains("vercel") { return "triangle" }
        if host.contains("supabase") { return "cylinder.split.1x2" }
        return "globe"
    }

    @objc private func sidebarClicked() {
        let row = sidebar.clickedRow >= 0 ? sidebar.clickedRow : sidebar.selectedRow
        guard row >= 0, row < sidebarItems.count else { return }
        switch sidebarItems[row] {
        case .project(_, let path): if path != current?.path { openProject(path) }
        case .worktree(_, let path, _): if path != current?.path { openProject(path) }
        case .pin(let p): ensureTile(.preview); openWebTab(p.url)
        case .server(let port, _, _, _, _): ensureTile(.preview); openWebTab("http://localhost:\(port)")
        case .agent(let id): focusAgent(id)
        case .change(let file, let root): openDiff(title: (file as NSString).lastPathComponent, root: root, args: ["diff", "HEAD", "--", file], untracked: file)
        default: break
        }
        // Keep the project highlighted; the other rows act like buttons.
        reloadSidebar()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === sidebar.menu else { return }
        menu.removeAllItems()
        let row = sidebar.clickedRow
        guard row >= 0, row < sidebarItems.count else { return }
        switch sidebarItems[row] {
        case .pin(let p):
            menu.addItem(menuItem("Unpin \(p.name)", "pin.slash") { [weak self] in
                self?.cfg.pins.removeAll { $0.url == p.url }
                self?.cfg.save()
                self?.reloadSidebar()
            })
        case .project(_, let path), .worktree(_, let path, _):
            menu.addItem(menuItem("Open", "folder") { [weak self] in self?.openProject(path) })
            menu.addItem(menuItem("Reveal in Finder", "magnifyingglass") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) })
            if path == current?.path {
                menu.addItem(.separator())
                menu.addItem(menuItem("New Worktree…", "arrow.triangle.branch") { [weak self] in self?.newWorktree() })
            }
        case .agent(let id):
            guard let (_, t) = findAgent(id) else { return }
            menu.addItem(menuItem("Show Pane", "rectangle.inset.filled") { [weak self] in self?.focusAgent(id) })
            if t.running {
                menu.addItem(menuItem(t.paused ? "Resume" : "Pause", t.paused ? "play.fill" : "pause.fill") { [weak self] in
                    t.paused ? t.resume() : t.pause(); self?.reloadSidebar()
                })
                menu.addItem(menuItem("Stop", "stop.fill") { [weak self] in t.terminate(); self?.reloadSidebar() })
            }
            menu.addItem(menuItem("Replay Session", "clock.arrow.circlepath") { [weak self] in self?.showReplay(t) })
            menu.addItem(.separator())
            if let wt = t.worktree {
                menu.addItem(menuItem("Review Changes", "plusminus") { [weak self] in self?.openDiff(title: t.displayName, root: wt, args: t.baseCommit.map { ["diff", $0] } ?? ["diff", "HEAD"], untracked: nil) })
                menu.addItem(menuItem("Open Worktree as Project", "folder") { [weak self] in self?.openProject(wt) })
                menu.addItem(menuItem("Reveal in Finder", "magnifyingglass") { NSWorkspace.shared.open(URL(fileURLWithPath: wt)) })
            }
        case .change(let file, let root):
            menu.addItem(menuItem("Open File", "doc") { [weak self] in self?.openEditor(URL(fileURLWithPath: root + "/" + file)) })
            menu.addItem(menuItem("Reveal in Finder", "magnifyingglass") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root + "/" + file)]) })
        case .server(let port, let command, let pid, let project, let cwd):
            let head = NSMenuItem(title: "\(project ?? command) · \(command) :\(port)", action: nil, keyEquivalent: "")
            head.isEnabled = false
            menu.addItem(head)
            menu.addItem(.separator())
            menu.addItem(menuItem("Open in Preview", "globe") { [weak self] in self?.ensureTile(.preview); self?.openWebTab("http://localhost:\(port)") })
            menu.addItem(menuItem("Open in Default Browser", "arrow.up.right.square") {
                if let u = URL(string: "http://localhost:\(port)") { NSWorkspace.shared.open(u) }
            })
            if let cwd {
                menu.addItem(menuItem("Reveal Folder", "folder") { NSWorkspace.shared.open(URL(fileURLWithPath: cwd)) })
            }
            menu.addItem(.separator())
            menu.addItem(menuItem("Stop Server", "trash") { [weak self] in
                self?.confirmStopServer(port: port, command: command, pid: pid, project: project)
            })
        default: break
        }
    }

    @objc private func addPinTapped() {
        guard let w = window else { return }
        let alert = NSAlert()
        alert.messageText = "Pin a web app"
        alert.informativeText = "It opens as a tab in the preview pane."
        let name = NSTextField(frame: NSRect(x: 0, y: 30, width: 300, height: 24))
        name.placeholderString = "Name (e.g. Notion)"
        let url = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        url.placeholderString = "https://…"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 54))
        box.addSubview(name); box.addSubview(url)
        alert.accessoryView = box
        alert.addButton(withTitle: "Pin")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = name
        alert.beginSheetModal(for: w) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self else { return }
            guard let u = Self.normalizeURL(url.stringValue), let parsed = URL(string: u) else { return }
            let n = name.stringValue.trimmingCharacters(in: .whitespaces)
            self.cfg.pins.append(StudioPin(name: n.isEmpty ? (parsed.host ?? u) : n, url: u))
            self.cfg.save()
            self.reloadSidebar()
        }
    }

    // MARK: Worktrees

    private func switchWorktree(_ i: Int) {
        guard let s = current else { return }
        let wts = StudioShell.worktrees(s.path)
        guard i < wts.count else { NSSound.beep(); return }
        openProject(wts[i].path)
    }

    @objc func newWorktree() {
        guard let s = current, let w = window else { return }
        guard let root = StudioShell.repoRoot(s.path) else { alert("\(s.name) is not a git repository."); return }
        prompt(title: "New worktree", info: "Creates a branch and checks it out in a folder beside \(URL(fileURLWithPath: root).lastPathComponent).",
               placeholder: "branch-name", on: w) { [weak self] raw in
            let branch = raw.trimmingCharacters(in: .whitespaces)
            guard !branch.isEmpty else { return }
            guard StudioShell.git(root, ["check-ref-format", "--branch", branch]).status == 0, !branch.hasPrefix("-") else {
                self?.alert("“\(branch)” is not a valid branch name.")
                return
            }
            let safe = branch.replacingOccurrences(of: "/", with: "-")
            let dest = (root as NSString).deletingLastPathComponent + "/" + URL(fileURLWithPath: root).lastPathComponent + "-" + safe
            StudioShell.async({ StudioShell.git(root, ["worktree", "add", "-b", branch, dest]) }) { r in
                if r.status == 0 { self?.openProject(dest) } else { self?.alert("git worktree add failed:\n\(r.out)") }
            }
        }
    }

    // MARK: Layout

    @objc private func layoutTapped(_ sender: NSButton) {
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
    private func layoutIcon(_ l: StudioLayout) -> NSImage {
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

    @objc private func layoutPicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let l = StudioLayout(rawValue: raw) else { return }
        setLayout(l)
    }

    func setLayout(_ l: StudioLayout) {
        current?.layout = l
        rebuildLayout()
        persistState()
    }

    @objc private func tileMenuPicked(_ sender: NSMenuItem) { toggleTile(StudioTileKind.allCases[sender.tag]) }
    @objc private func emptyTileTapped(_ sender: NSButton) { toggleTile(StudioTileKind.allCases[sender.tag]) }

    func toggleTile(_ k: StudioTileKind) {
        guard let s = current else { NSSound.beep(); return }
        if s.tiles.contains(k) { s.tiles.removeAll { $0 == k } } else { ensureTile(k, rebuild: false) }
        rebuildLayout()
        if s.tiles.contains(k) { focus(k) }
        persistState()
    }

    private func ensureTile(_ k: StudioTileKind, rebuild: Bool = true) {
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

    private func rebuildLayout() {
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

    private func equalize(_ v: NSView) {
        guard let sv = v as? NSSplitView else { return }
        let n = sv.arrangedSubviews.count
        let total = sv.isVertical ? sv.bounds.width : sv.bounds.height
        for i in 0..<max(0, n - 1) { sv.setPosition(total * CGFloat(i + 1) / CGFloat(n), ofDividerAt: i) }
        sv.layoutSubtreeIfNeeded()
        sv.arrangedSubviews.forEach(equalize)
    }

    // MARK: Terminal tile

    @discardableResult
    private func addTerminal(_ s: ProjectSession, title: String, command: String?, agent: String?, focus: Bool = true,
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

    private func refreshTerminalTabsOnly() {
        guard let s = current else { tiles[.terminal]?.setTabs([], active: 0); return }
        tiles[.terminal]?.setTabs(s.terminals.enumerated().map { i, t in
            StudioTabSpec(title: t.displayName, symbol: t.symbol, dimmed: t.exited, dot: statusDot(t, active: i == s.activeTerminal))
        }, active: s.activeTerminal)
        updateAgentControls()
    }

    private func refreshTerminalTile() {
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

    private func selectTerminal(_ i: Int, focus f: Bool) {
        guard let s = current, i < s.terminals.count else { return }
        s.activeTerminal = i
        refreshTerminalTile()
        if f { focus(.terminal) }
    }

    private func closeTerminal(at i: Int) {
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

    private func npmScripts(_ s: ProjectSession) -> [String] {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: s.path + "/package.json")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let scripts = j["scripts"] as? [String: Any] else { return [] }
        return scripts.keys.sorted()
    }

    private func menuItem(_ title: String, _ sym: String?, _ fn: @escaping () -> Void) -> NSMenuItem {
        let box = ClosureMenuItem(fn)
        let i = NSMenuItem(title: title, action: #selector(ClosureMenuItem.fire(_:)), keyEquivalent: "")
        i.target = box
        i.representedObject = box     // keeps the box alive with the item
        i.image = sym.flatMap { StudioStyle.symbol($0, 12) }
        return i
    }

    private func terminalPlusMenu(_ anchor: NSView) {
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

    // MARK: Editor tile

    private func loadDoc(_ url: URL) -> EditorDoc? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if data.count > 2_000_000 || data.prefix(8000).contains(0) { return nil }
        return EditorDoc(url: url, text: String(decoding: data, as: UTF8.self))
    }

    /// Copy the text view back into the active doc before switching away.
    private func stashEditor() {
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

    private func goTo(line: Int) {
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

    private func editorTabSpecs(_ s: ProjectSession) -> [StudioTabSpec] {
        s.docs.map { StudioTabSpec(title: $0.url.lastPathComponent, symbol: nil, dirty: $0.dirty) }
    }

    private func refreshEditorTile() {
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

    private func selectDoc(_ i: Int) {
        guard let s = current, i < s.docs.count else { return }
        stashEditor()
        s.activeDoc = i
        refreshEditorTile()
        focus(.editor)
    }

    private func closeDoc(at i: Int) {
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

    private func write(_ d: EditorDoc) -> Bool {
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

    @objc private func revealFile() {
        if let s = current, let i = s.activeDoc, i < s.docs.count { NSWorkspace.shared.activateFileViewerSelecting([s.docs[i].url]) }
        else { revealProject() }
    }

    @objc private func toggleTree() {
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

    @objc private func fileClicked() {
        guard let node = fileTree.item(atRow: fileTree.clickedRow) as? StudioFileNode else { return }
        if node.isDir { fileTree.isItemExpanded(node) ? fileTree.collapseItem(node) : fileTree.expandItem(node) }
        else { openEditor(node.url) }
    }

    private func projectFiles(limit: Int = 5000) -> [URL] {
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

    // MARK: Preview tile

    static func isWeb(_ u: URL) -> Bool { ["http", "https"].contains(u.scheme?.lowercased() ?? "") }

    static func normalizeURL(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if s.hasPrefix(":") { s = "localhost" + s }
        if Int(s) != nil { s = "localhost:" + s }
        if !s.contains("://") {
            s = (s.hasPrefix("localhost") || s.hasPrefix("127.") || s.hasPrefix("0.0.0.0") ? "http://" : "https://") + s
        }
        guard let u = URL(string: s), isWeb(u) else { return nil }
        return u.absoluteString
    }

    private func makeWebTab(_ url: String) -> WebTab {
        let conf = WKWebViewConfiguration()
        conf.processPool = processPool
        conf.websiteDataStore = .default()
        let wv = WKWebView(frame: .zero, configuration: conf)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        if #available(macOS 13.3, *) { wv.isInspectable = true }
        titleObservations[ObjectIdentifier(wv)] = wv.observe(\.title) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshPreviewTabsOnly() }
        }
        return WebTab(webView: wv, url: url)
    }

    private func suggestPreview(_ s: ProjectSession) {
        refreshServers?()
        // Dev servers live on 3000–9999; higher ports are usually app helpers.
        if let sv = (serversProvider?() ?? []).first(where: { (3000...9999).contains($0.port) }) {
            s.webTabs.append(makeWebTab("http://localhost:\(sv.port)"))
        }
    }

    private static func hostKey(_ s: String) -> String? { URL(string: s).map { "\($0.host ?? ""):\($0.port ?? 0)" } }

    func openWebTab(_ raw: String, newTab: Bool = true) {
        guard let s = current, let url = Self.normalizeURL(raw), let u = URL(string: url) else { NSSound.beep(); return }
        if newTab, let i = s.webTabs.firstIndex(where: { Self.hostKey($0.url) == Self.hostKey(url) }) {
            s.activeWeb = i
            if s.webTabs[i].url != url { s.webTabs[i].webView.load(URLRequest(url: u)) }
        } else if !newTab, s.activeWeb < s.webTabs.count {
            s.webTabs[s.activeWeb].webView.load(URLRequest(url: u))
        } else {
            s.webTabs.append(makeWebTab(url))
            s.activeWeb = s.webTabs.count - 1
        }
        ensureTile(.preview)
        refreshPreviewTile()
        persistState()
    }

    private func refreshPreviewTabsOnly() {
        guard let s = current else { return }
        tiles[.preview]?.setTabs(s.webTabs.map { StudioTabSpec(title: $0.title, symbol: "globe") }, active: s.activeWeb)
    }

    private func refreshPreviewTile() {
        webHost.subviews.forEach { $0.removeFromSuperview() }
        refreshPreviewTabsOnly()
        guard let s = current, s.activeWeb < s.webTabs.count else {
            urlField.stringValue = ""
            let hint = NSTextField(wrappingLabelWithString: "Start your dev server in the terminal, then pick it from + or type a URL above.")
            hint.textColor = .secondaryLabelColor
            hint.alignment = .center
            hint.translatesAutoresizingMaskIntoConstraints = false
            webHost.layer?.backgroundColor = StudioStyle.tileBG.cgColor
            webHost.addSubview(hint)
            NSLayoutConstraint.activate([
                hint.centerXAnchor.constraint(equalTo: webHost.centerXAnchor),
                hint.centerYAnchor.constraint(equalTo: webHost.centerYAnchor),
                hint.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            ])
            return
        }
        webHost.layer?.backgroundColor = NSColor.white.cgColor
        let tab = s.webTabs[s.activeWeb]
        pin(tab.webView, in: webHost)
        if let p = tab.pendingURL, tab.webView.url == nil, let u = URL(string: p) { tab.webView.load(URLRequest(url: u)) }
        tab.pendingURL = nil
        urlField.stringValue = tab.url
    }

    private func selectWebTab(_ i: Int) {
        guard let s = current, i < s.webTabs.count else { return }
        s.activeWeb = i
        refreshPreviewTile()
        focus(.preview)
        persistState()
    }

    private func closeWebTab(at i: Int) {
        guard let s = current, i < s.webTabs.count else { return }
        let tab = s.webTabs.remove(at: i)
        tab.webView.stopLoading()
        tab.webView.pauseAllMediaPlayback(completionHandler: nil)
        tab.webView.removeFromSuperview()
        titleObservations[ObjectIdentifier(tab.webView)] = nil
        s.activeWeb = max(0, min(s.activeWeb >= i ? s.activeWeb - 1 : s.activeWeb, s.webTabs.count - 1))
        refreshPreviewTile()
        persistState()
    }

    private func previewPlusMenu(_ anchor: NSView) {
        let m = NSMenu()
        m.addItem(menuItem("New Tab…", "plus") { [weak self] in
            guard let self, let w = self.window else { return }
            self.prompt(title: "Open URL", info: "A port (5173), localhost:3000 or any https URL.", placeholder: "localhost:3000", on: w) { self.openWebTab($0) }
        })
        let servers = serversProvider?() ?? []
        if !servers.isEmpty {
            m.addItem(.separator())
            m.addItem(studioSectionHeader( "Servers"))
            for sv in servers {
                m.addItem(menuItem("localhost:\(sv.port)  ·  \(sv.command)", "server.rack") { [weak self] in self?.openWebTab("http://localhost:\(sv.port)") })
            }
        }
        m.addItem(.separator())
        m.addItem(studioSectionHeader( "Pinned"))
        for p in cfg.pins { m.addItem(menuItem(p.name, "pin") { [weak self] in self?.openWebTab(p.url) }) }
        m.addItem(menuItem("Pin Current Page", "pin.fill") { [weak self] in self?.pinCurrentPage() })
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.maxY + 4), in: anchor)
    }

    private func pinCurrentPage() {
        guard let s = current, s.activeWeb < s.webTabs.count else { return }
        let t = s.webTabs[s.activeWeb]
        guard !t.url.isEmpty, !cfg.pins.contains(where: { $0.url == t.url }) else { return }
        cfg.pins.append(StudioPin(name: t.title, url: t.url))
        cfg.save()
        reloadSidebar()
    }

    private var activeWebView: WKWebView? {
        guard let s = current, s.activeWeb < s.webTabs.count else { return nil }
        return s.webTabs[s.activeWeb].webView
    }

    @objc private func urlEntered() { openWebTab(urlField.stringValue, newTab: current?.webTabs.isEmpty ?? true) }
    @objc private func webBack() { activeWebView?.goBack() }
    @objc private func webForward() { activeWebView?.goForward() }
    @objc func webReload() {
        if focusedKind == .canvas { canvasView?.reload(); return }
        activeWebView?.reload()
    }
    @objc private func webExternal() { if let u = activeWebView?.url, Self.isWeb(u) { NSWorkspace.shared.open(u) } }

    /// WebKit's inspector has no public "show" call; use it when present.
    @objc func toggleDevTools() {
        guard let wv = (focusedKind == .canvas ? canvasView : activeWebView) else { NSSound.beep(); return }
        let sel = NSSelectorFromString("_inspector")
        guard wv.responds(to: sel), let insp = wv.perform(sel)?.takeUnretainedValue() as? NSObject,
              insp.responds(to: NSSelectorFromString("show")) else {
            alert("Right-click the page and choose Inspect Element.")
            return
        }
        insp.perform(NSSelectorFromString("show"))
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === activeWebView, let u = webView.url, Self.isWeb(u) { urlField.stringValue = u.absoluteString }
        refreshPreviewTabsOnly()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { refreshPreviewTabsOnly() }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let failing = (error as NSError).userInfo[NSURLErrorFailingURLStringErrorKey] as? String ?? ""
        guard let u = URL(string: failing), u.host == "localhost" || u.host == "127.0.0.1" else { return }
        webView.loadHTMLString("""
        <html><body style="font:14px -apple-system;color:#8a8fa3;background:#16171c;display:flex;height:100vh;margin:0;
        align-items:center;justify-content:center;text-align:center"><div><div style="font-size:28px">🫐</div>
        <p>Nothing is listening at <b>\(failing.replacingOccurrences(of: "<", with: "&lt;"))</b> yet.</p>
        <p>Start the dev server in the terminal, then press ⌘R.</p></div></body></html>
        """, baseURL: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let u = action.request.url else { decisionHandler(.cancel); return }
        if Self.isWeb(u) || ["about", "blob", "data"].contains(u.scheme ?? "") { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        if ["mailto", "tel", "zoommtg", "figma", "slack", "vscode", "cursor"].contains(u.scheme ?? "") { NSWorkspace.shared.open(u) }
    }

    /// target=_blank opens a new preview tab instead of a popup window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = navigationAction.request.url, Self.isWeb(u) {
            if webView === canvasView { NSWorkspace.shared.open(u) } else { openWebTab(u.absoluteString, newTab: true) }
        }
        return nil
    }

    // MARK: Canvas tile

    private func loadCanvasIfNeeded() {
        guard canvasView == nil, let tile = tiles[.canvas] else { return }
        let conf = WKWebViewConfiguration()
        conf.processPool = processPool
        conf.websiteDataStore = .default()
        let wv = WKWebView(frame: .zero, configuration: conf)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        if #available(macOS 13.3, *) { wv.isInspectable = true }
        pin(wv, in: tile.body)
        if let u = URL(string: cfg.canvasURL) { wv.load(URLRequest(url: u)) }
        canvasView = wv
    }

    @objc private func reloadCanvas() { canvasView?.reload() }
    @objc private func closeCanvas() { if current?.tiles.contains(.canvas) == true { toggleTile(.canvas) } }

    // MARK: Tabs (⌘W, ⌥⌘←/→)

    @objc func closeFocusedTab() {
        guard let s = current else { return }
        switch focusedKind {
        case .terminal: if !s.terminals.isEmpty { closeTerminal(at: s.activeTerminal) }
        case .editor: if let i = s.activeDoc { closeDoc(at: i) }
        case .preview: if !s.webTabs.isEmpty { closeWebTab(at: s.activeWeb) }
        case .canvas: closeCanvas()
        case .notes: closeNotes()
        }
    }

    private func cycleTab(_ d: Int) {
        guard let s = current else { return }
        func wrap(_ i: Int, _ n: Int) -> Int { ((i + d) % n + n) % n }
        switch focusedKind {
        case .terminal where !s.terminals.isEmpty: selectTerminal(wrap(s.activeTerminal, s.terminals.count), focus: true)
        case .editor where !s.docs.isEmpty: selectDoc(wrap(s.activeDoc ?? 0, s.docs.count))
        case .preview where !s.webTabs.isEmpty: selectWebTab(wrap(s.activeWeb, s.webTabs.count))
        default: NSSound.beep()
        }
    }

    // MARK: Command bar

    @objc func showCommandBar() { presentBar(.all) }
    @objc func showFileSearch() { presentBar(.files) }
    @objc func showGlobalSearch() { presentBar(.grep) }

    private func presentBar(_ mode: StudioCommandMode) {
        guard let w = window, w.attachedSheet == nil else { return }
        stashEditor()
        commandBar.rootProvider = { [weak self] in self?.rootCommands() ?? [] }
        commandBar.filesProvider = { [weak self] in
            guard let self, let s = self.current else { return [] }
            return self.projectFiles().map { f in
                StudioCommand(title: f.lastPathComponent, detail: String(f.path.dropFirst(s.path.count + 1)), symbol: "doc", section: "Files") { [weak self] in
                    self?.openEditor(f)
                }
            }
        }
        commandBar.grepProvider = { [weak self] q, done in self?.grep(q, done) }
        commandBar.present(over: w, mode: mode)
    }

    private func rootCommands() -> [StudioCommand] {
        guard let s = current else {
            return (projectsProvider?() ?? []).map { p in
                StudioCommand(title: p.name, detail: "open project", symbol: "folder", section: "Projects") { [weak self] in self?.openProject(p.path) }
            }
        }
        var c: [StudioCommand] = []
        let n = s.terminals.count
        c.append(StudioCommand(title: "Terminal", detail: n == 1 ? "1 session" : "\(n) sessions", symbol: StudioTileKind.terminal.symbol, section: "Tiles",
                               children: { [weak self] in self?.terminalCommands() ?? [] }))
        c.append(StudioCommand(title: "Editor", detail: s.changes.isEmpty ? "" : "\(s.changes.count) changes", symbol: StudioTileKind.editor.symbol, section: "Tiles",
                               children: { [weak self] in self?.editorCommands() ?? [] }))
        c.append(StudioCommand(title: "Preview", detail: s.webTabs.isEmpty ? "" : (s.webTabs.count == 1 ? "1 tab" : "\(s.webTabs.count) tabs"),
                               symbol: StudioTileKind.preview.symbol, section: "Tiles",
                               children: { [weak self] in self?.previewCommands() ?? [] }))
        c.append(StudioCommand(title: "Canvas", symbol: StudioTileKind.canvas.symbol, section: "Tiles") { [weak self] in
            self?.ensureTile(.canvas); self?.focus(.canvas)
        })
        for l in StudioLayout.allCases {
            c.append(StudioCommand(title: "Layout: \(l.title)", detail: s.layout == l ? "current" : "", symbol: "square.grid.2x2", section: "Layout") { [weak self] in
                self?.setLayout(l)
            })
        }
        for p in (projectsProvider?() ?? []) where p.path != s.path {
            c.append(StudioCommand(title: p.name, detail: "switch project", symbol: "folder", section: "Projects") { [weak self] in self?.openProject(p.path) })
        }
        let actions: [(String, String, String, () -> Void)] = [
            ("New Terminal", "⌘T", "plus.rectangle", { [weak self] in self?.newTerminal() }),
            ("Start Claude Code", "agent", "sparkle", { [weak self] in self?.runInTerminal("claude", command: "claude", agent: "claude") }),
            ("Start Codex", "agent", "chevron.left.forwardslash.chevron.right", { [weak self] in self?.runInTerminal("codex", command: "codex", agent: "codex") }),
            ("New File", "⌘N", "doc.badge.plus", { [weak self] in self?.newFile() }),
            ("New Worktree", "⌃⇧N", "arrow.triangle.branch", { [weak self] in self?.newWorktree() }),
            (focusMode ? "Exit Focus Mode" : "Focus Mode", "⌘.", "viewfinder", { [weak self] in self?.toggleFocusMode() }),
            ("Close All Tiles", "⌃⎋", "rectangle.slash", { [weak self] in self?.closeAllTiles() }),
            ("Global Search", "⇧⌘F", "text.magnifyingglass", { [weak self] in self?.showGlobalSearch() }),
            ("Settings", "⌘,", "gearshape", { [weak self] in self?.showSettings() }),
            ("Reveal Project in Finder", "", "folder", { [weak self] in self?.revealProject() }),
        ]
        for a in actions { c.append(StudioCommand(title: a.0, detail: a.1, symbol: a.2, section: "Actions", run: a.3)) }
        return c
    }

    private func terminalCommands() -> [StudioCommand] {
        guard let s = current else { return [] }
        var c = s.terminals.enumerated().map { i, t in
            StudioCommand(title: t.displayName, detail: t.exited ? "exited" : "running", symbol: t.symbol, section: "Sessions") { [weak self] in
                self?.ensureTile(.terminal); self?.selectTerminal(i, focus: true)
            }
        }
        c.append(StudioCommand(title: "New Shell", detail: "⌘T", symbol: "plus", section: "Sessions") { [weak self] in self?.newTerminal() })
        c.append(StudioCommand(title: "Claude Code", detail: "new tab", symbol: "sparkle", section: "Sessions") { [weak self] in
            self?.runInTerminal("claude", command: "claude", agent: "claude")
        })
        c.append(StudioCommand(title: "Codex", detail: "new tab", symbol: "chevron.left.forwardslash.chevron.right", section: "Sessions") { [weak self] in
            self?.runInTerminal("codex", command: "codex", agent: "codex")
        })
        for name in npmScripts(s) {
            c.append(StudioCommand(title: "npm run \(name)", detail: "script", symbol: "play.fill", section: "Sessions") { [weak self] in
                self?.runInTerminal(name, command: "npm run \(name)", agent: name)
            })
        }
        return c
    }

    private func editorCommands() -> [StudioCommand] {
        guard let s = current else { return [] }
        var c = s.docs.enumerated().map { i, d in
            StudioCommand(title: d.url.lastPathComponent, detail: (d.dirty ? "unsaved · " : "") + "open", symbol: "doc.text", section: "Open") { [weak self] in
                self?.ensureTile(.editor); self?.selectDoc(i)
            }
        }
        let root = StudioShell.repoRoot(s.path) ?? s.path
        for rel in s.changes.prefix(300) {
            let url = URL(fileURLWithPath: root).appendingPathComponent(rel)
            c.append(StudioCommand(title: url.lastPathComponent, detail: rel, symbol: "pencil", section: "Changes") { [weak self] in self?.openEditor(url) })
        }
        return c
    }

    private func previewCommands() -> [StudioCommand] {
        guard let s = current else { return [] }
        var c = s.webTabs.enumerated().map { i, t in
            StudioCommand(title: t.title, detail: t.url, symbol: "globe", section: "Tabs") { [weak self] in self?.ensureTile(.preview); self?.selectWebTab(i) }
        }
        if !s.webTabs.isEmpty {
            c.append(StudioCommand(title: "Close Current Tab", detail: "⌘W", symbol: "xmark", section: "Tabs") { [weak self] in
                guard let self, let s = self.current else { return }
                self.closeWebTab(at: s.activeWeb)
            })
        }
        for sv in serversProvider?() ?? [] {
            c.append(StudioCommand(title: "localhost:\(sv.port)", detail: sv.command, symbol: "server.rack", section: "Servers") { [weak self] in
                self?.openWebTab("http://localhost:\(sv.port)")
            })
        }
        for p in cfg.pins {
            c.append(StudioCommand(title: p.name, detail: p.url, symbol: "pin", section: "Pinned") { [weak self] in self?.openWebTab(p.url) })
        }
        return c
    }

    /// Global search: `git grep` in repos (respects .gitignore), grep otherwise.
    private func grep(_ q: String, _ done: @escaping ([StudioCommand]) -> Void) {
        guard let s = current else { done([]); return }
        let path = s.path
        StudioShell.async({ () -> [(String, Int, String)] in
            var r = StudioShell.git(path, ["grep", "-n", "-I", "-i", "--no-color", "--untracked", "-F", "-e", q, "--", "."])
            if r.status > 1 {    // not a git repo
                r = StudioShell.run("/usr/bin/grep", ["-rnIiF", "--exclude-dir=node_modules", "--exclude-dir=.git", "--exclude-dir=.build", "-e", q, "."], cwd: path)
            }
            return r.out.split(separator: "\n").prefix(250).compactMap { line in
                let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3, let n = Int(parts[1]) else { return nil }
                var file = String(parts[0])
                if file.hasPrefix("./") { file = String(file.dropFirst(2)) }
                return (file, n, parts[2].trimmingCharacters(in: .whitespaces))
            }
        }) { hits in
            done(hits.map { hit in
                StudioCommand(title: String(hit.2.prefix(120)), detail: "\(hit.0):\(hit.1)", symbol: "text.magnifyingglass", section: "Results") { [weak self] in
                    self?.openEditor(URL(fileURLWithPath: path).appendingPathComponent(hit.0), line: hit.1)
                }
            })
        }
    }

    // MARK: Settings

    @objc func showSettings() {
        guard let w = window, w.attachedSheet == nil else { return }
        settings.present(on: w, host: self)
    }

    func updateConfig(_ change: (inout StudioConfig) -> Void) {
        let before = cfg
        change(&cfg)
        if !before.remoteEnabled && cfg.remoteEnabled && cfg.remoteToken.isEmpty { cfg.remoteToken = StudioRemoteServer.newToken() }
        cfg.save()
        if before.terminalFontSize != cfg.terminalFontSize {
            for t in sessions.values.flatMap(\.terminals) { t.view.font = NSFont.monospacedSystemFont(ofSize: cfg.terminalFontSize, weight: .regular) }
        }
        if before.editorFontSize != cfg.editorFontSize { stashEditor(); refreshEditorTile() }
        if before.showFileTree != cfg.showFileTree { setSidebarVisible(cfg.showFileTree) }
        if before.layout != cfg.layout, current != nil { current?.layout = cfg.layout; rebuildLayout() }
        if before.canvasURL != cfg.canvasURL, let u = URL(string: cfg.canvasURL) { canvasView?.load(URLRequest(url: u)) }
        if before.mcpEnabled && !cfg.mcpEnabled { StudioSnapshot.remove() }
        if !before.mcpEnabled && cfg.mcpEnabled && !sessions.isEmpty { snapshot().write() }
        applyServices()
    }

    private func applyServices() {
        music.spotify = cfg.musicSpotify
        music.appleMusic = cfg.musicAppleMusic
        if !(cfg.musicSpotify || cfg.musicAppleMusic) { music.stop(); updateMusic(nil) }
        else if isVisible { music.start() }
        if cfg.remoteEnabled {
            if cfg.remoteToken.isEmpty { cfg.remoteToken = StudioRemoteServer.newToken(); cfg.save() }
            if !remote.isRunning || remote.token != cfg.remoteToken { remote.start(port: cfg.remotePort, token: cfg.remoteToken) }
        } else if remote.isRunning {
            remote.stop()
        }
        if cfg.notificationsEnabled { StudioNotify.requestAuth() }
    }

    func remoteURLs() -> [String] { remote.isRunning ? remote.urls() : [] }

    func regenerateRemoteToken() {
        cfg.remoteToken = StudioRemoteServer.newToken()
        cfg.save()
        applyServices()
    }

    func installMCPInClaude(_ done: @escaping (Bool, String) -> Void) {
        let exe = Bundle.main.executablePath ?? ""
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        // Login shell so `claude` resolves like it does in Terminal; the
        // executable path is passed as $1, never spliced into the script.
        StudioShell.async({
            StudioShell.run(shell, ["-lc", "claude mcp add --scope user agentbar -- \"$1\" --mcp", "agentbar-mcp", exe])
        }) { [weak self] r in
            if r.status == 0 { self?.updateConfig { $0.mcpEnabled = true } }
            let msg = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            done(r.status == 0, msg.isEmpty ? "exit \(r.status)" : String(msg.suffix(180)))
        }
    }

    // MARK: Music

    private func updateMusic(_ np: StudioMusic.NowPlaying?) {
        guard let np else { musicButton.isHidden = true; return }
        musicButton.isHidden = false
        musicButton.image = StudioStyle.symbol(np.playing ? "music.note" : "pause.fill", 10.5)
        musicButton.title = " \(np.track) — \(np.artist)"
        musicButton.toolTip = "\(np.app): \(np.track) — \(np.artist)"
        musicButton.contentTintColor = np.playing ? (np.app == "Spotify" ? NSColor.systemGreen : NSColor.systemPink) : .secondaryLabelColor
    }

    @objc private func musicTapped(_ sender: NSButton) {
        guard let np = music.now else { return }
        let m = NSMenu()
        m.addItem(menuItem(np.playing ? "Pause" : "Play", np.playing ? "pause.fill" : "play.fill") { [weak self] in self?.music.command("playpause") })
        m.addItem(menuItem("Next Track", "forward.fill") { [weak self] in self?.music.command("next track") })
        m.addItem(menuItem("Previous Track", "backward.fill") { [weak self] in self?.music.command("previous track") })
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    // MARK: Background tick (notifications + MCP snapshot)

    private var tickCount = 0
    private func tick() {
        tickCount += 1
        tickAgents()
        if cfg.notificationsEnabled { checkIdleAgents() }
        if cfg.mcpEnabled && tickCount % 3 == 0 && !sessions.isEmpty { snapshot().write() }
        // Skip chrome refresh while the window is covered or on another Space.
        if tickCount % 5 == 0, isVisible, window?.occlusionState.contains(.visible) == true { refreshChrome() }
    }

    /// An agent tab that streamed output and then went quiet for the delay is
    /// waiting on you; notify unless you are already looking at it.
    private func checkIdleAgents() {
        let now = Date()
        for s in sessions.values {
            for (i, t) in s.terminals.enumerated() where t.isAgent {
                guard t.running, t.bytesSinceNotice > 25, now.timeIntervalSince(t.lastOutput) >= cfg.notificationDelay else { continue }
                t.bytesSinceNotice = 0
                let looking = (window?.isKeyWindow ?? false) && NSApp.isActive && current === s && s.activeTerminal == i && s.tiles.contains(.terminal)
                if looking { continue }
                StudioNotify.post(title: "\(t.displayName) needs your attention", body: "\(s.name) is waiting for input", project: s.path, terminal: i)
            }
        }
    }

    private func snapshot() -> StudioSnapshot {
        stashEditor()
        let projects = sessions.values.sorted { $0.name < $1.name }.map { s in
            StudioSnapshot.Proj(
                name: s.name, path: s.path, branch: s.branch,
                openFiles: s.docs.map(\.url.path), dirtyFiles: s.docs.filter(\.dirty).map(\.url.path),
                activeFile: s.activeDoc.flatMap { $0 < s.docs.count ? s.docs[$0].url.path : nil },
                previewURL: s.activeWeb < s.webTabs.count ? s.webTabs[s.activeWeb].url : nil,
                previewTabs: s.webTabs.map(\.url),
                terminals: s.terminals.enumerated().map { i, t in
                    let out = t.view.plainOutput.split(separator: "\n", omittingEmptySubsequences: false).suffix(2000).joined(separator: "\n")
                    return StudioSnapshot.Term(index: i, title: t.displayName, running: t.running, output: out)
                })
        }
        return StudioSnapshot(updated: Date().timeIntervalSince1970, activeProject: current?.path, projects: projects)
    }

    // MARK: Persistence

    private func persistState() {
        for s in sessions.values {
            var st = cfg.projects[s.path] ?? StudioProjectState()
            st.tiles = s.tiles
            st.layout = s.layout
            st.openFiles = s.docs.map(\.url.path)
            st.activeFile = s.activeDoc.flatMap { $0 < s.docs.count ? s.docs[$0].url.path : nil }
            st.previewTabs = s.webTabs.map(\.url).filter { !$0.isEmpty }
            st.activePreview = s.activeWeb
            st.agents = s.terminals.filter { $0.isAgent && $0.running }.map {
                StudioSavedAgent(name: $0.displayName, role: $0.role, harness: $0.harness?.id ?? "claude", cwd: $0.cwd,
                                 worktree: $0.worktree, branch: $0.branch, baseCommit: $0.baseCommit, task: $0.task)
            }
            cfg.projects[s.path] = st
        }
        cfg.save()
    }

    // MARK: Window lifecycle

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        stashEditor()
        let dirty = sessions.values.flatMap(\.docs).filter(\.dirty)
        guard !dirty.isEmpty else { return true }
        let a = NSAlert()
        a.messageText = dirty.count == 1 ? "Save changes to \(dirty[0].url.lastPathComponent)?" : "Save changes to \(dirty.count) files?"
        a.informativeText = "Unsaved edits stay in memory while Agentbar runs, but are lost when it quits."
        a.addButton(withTitle: "Save All")
        a.addButton(withTitle: "Keep Unsaved")
        a.addButton(withTitle: "Cancel")
        switch a.runModal() {
        case .alertFirstButtonReturn: return dirty.allSatisfy { write($0) }
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    func windowWillClose(_ notification: Notification) {
        if focusMode { toggleFocusMode() }
        persistState()
        removeMonitors()
        music.stop()
        if let saved = savedMainMenu { NSApp.mainMenu = saved; savedMainMenu = nil }
        // Terminals keep running; back to menu-bar-only mode.
        DispatchQueue.main.async { NSApp.setActivationPolicy(.accessory) }
    }

    func windowWillMiniaturize(_ notification: Notification) { hideFlowBackdrop() }
    func windowDidDeminiaturize(_ notification: Notification) { if focusMode { showFlowBackdrop() } }

    func windowDidBecomeKey(_ notification: Notification) {
        installMainMenu()
        // Coming back from another app: put the blur back right under Studio.
        if focusMode, let window { flowBackdrops.forEach { $0.order(.below, relativeTo: window.windowNumber) } }
        refreshServers?()
        if let s = current { refreshGit(s) }
    }

    // MARK: Small helpers

    private func alert(_ text: String) {
        let a = NSAlert()
        a.messageText = text
        if let w = window, w.attachedSheet == nil { a.beginSheetModal(for: w) } else { a.runModal() }
    }

    private func prompt(title: String, info: String, placeholder: String, initial: String = "", on w: NSWindow, _ done: @escaping (String) -> Void) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        f.placeholderString = placeholder
        f.stringValue = initial
        a.accessoryView = f
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: w) { r in if r == .alertFirstButtonReturn { done(f.stringValue) } }
    }
}

/// Retains a closure for an NSMenuItem action.
final class ClosureMenuItem: NSObject {
    let fn: () -> Void
    init(_ fn: @escaping () -> Void) { self.fn = fn }
    @objc func fire(_ sender: Any?) { fn() }
}

/// Bold, disabled menu row (NSMenuItem.sectionHeader needs macOS 14).
func studioSectionHeader(_ title: String) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    i.attributedTitle = NSAttributedString(string: title, attributes: [
        .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor,
    ])
    i.isEnabled = false
    return i
}

// MARK: - Agent grid: Coordinator + worker agents

enum StudioAgentEnv {
    /// harness id → installed on PATH (login shell). Filled once at launch.
    static var available: [String: Bool] = [:]

    static func detect() {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let bins = AgentHarness.all.map(\.binary)
        StudioShell.async({
            StudioShell.run(shell, ["-lc", #"for b in "$@"; do command -v "$b" >/dev/null 2>&1 && echo "$b"; done"#, "probe"] + bins)
        }) { r in
            let found = Set(r.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
            for h in AgentHarness.all { available[h.id] = found.contains(h.binary) }
        }
    }

    /// Whether the user already trusted `path` (or a parent) in Claude Code.
    /// Read-only look at ~/.claude.json.
    static func claudeTrusts(_ path: String) -> Bool {
        guard let d = FileManager.default.contents(atPath: ("~/.claude.json" as NSString).expandingTildeInPath),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let projects = root["projects"] as? [String: Any] else { return false }
        var p = URL(fileURLWithPath: path).standardizedFileURL.path
        while p.count > 1 {
            if let e = projects[p] as? [String: Any], e["hasTrustDialogAccepted"] as? Bool == true { return true }
            p = (p as NSString).deletingLastPathComponent
        }
        return false
    }

    static let worktreeRoot = ("~/.island/worktrees" as NSString).expandingTildeInPath
    static let coordinatorMCPPath = ("~/.island/coordinator-mcp.json" as NSString).expandingTildeInPath

    static let coordinatorPrompt = """
    You are the Coordinator in Agentbar Studio. You plan work and delegate it to worker agents that run \
    in their own terminal panes, each in its own git worktree, using the `studio` MCP tools:
    - spawn_agent(task, harness, name, worktree, accept_edits): start a worker. Give it one focused, \
    self-contained task with acceptance criteria. Harnesses: claude, codex, cursor, gemini, opencode.
    - list_agents: status of every agent (starting, working, idle, exited) and whether it has unread output.
    - wait_for_agents(ids, timeout_seconds): block until those agents go idle or exit.
    - read_agent(id, lines): the agent's recent terminal screen. Always read before deciding what an agent needs.
    - send_to_agent(id, text, keys): follow-up instructions, or answers to its prompts. For arrow-key menus use keys, \
    e.g. keys ["down","enter"]; for numbered menus send the number as text.
    - agent_diff(id): what a worker changed in its worktree compared with where it started.
    - stop_agent(id), pause_agent(id) / resume_agent(id), arrange(layout).
    Workflow: break the request into independent tasks, spawn workers in parallel, wait, read their output, \
    answer trust or permission prompts only when the action is clearly safe and within the task (otherwise ask the user), \
    review each diff (spawn a reviewer agent for larger changes), then summarise for the user and propose how to merge \
    (worker branches are named agent/<name>-<id>). Never merge, push or delete branches without the user's go-ahead. \
    Keep the user informed in short updates.
    """
}

extension StudioWindowController {

    /// Status dot colour for a terminal tab.
    fileprivate func statusDot(_ t: StudioTerminal, active: Bool) -> NSColor? {
        guard t.isAgent else { return nil }
        switch t.status {
        case .starting, .working: return StudioStyle.accent
        case .idle: return t.unread && !active ? .systemYellow : nil
        case .paused: return .systemOrange
        case .exited: return nil
        }
    }

    /// Once a second: mark what the user is looking at as seen, type pending
    /// tasks into CLIs that have settled, and repaint tab dots when they change.
    fileprivate func tickAgents() {
        let looking = (window?.isKeyWindow ?? false) && NSApp.isActive
        var sig = ""
        for s in sessions.values {
            for (i, t) in s.terminals.enumerated() {
                if looking, current === s, s.activeTerminal == i, s.tiles.contains(.terminal) { t.lastSeen = Date() }
                if t.autoTrust, t.running, t.status == .idle {
                    if Date().timeIntervalSince(t.startedAt) > 60 { t.autoTrust = false }
                    else if t.view.plainOutput.suffix(1500).contains("Yes, I trust this folder") {
                        t.autoTrust = false
                        sendKeys(t, ["down", "enter"])
                    }
                }
                if let task = t.pendingTypedTask, t.running, Date().timeIntervalSince(t.startedAt) > 2,
                   Date().timeIntervalSince(t.lastOutput) > 1.5 {
                    t.pendingTypedTask = nil
                    typeInto(t, task, submit: true)
                }
                if current === s, t.isAgent {
                    sig += "\(t.id)\(t.status.rawValue)\(statusDot(t, active: s.activeTerminal == i)?.description ?? "-");"
                }
            }
        }
        if sig != lastAgentSignature {
            lastAgentSignature = sig
            refreshTerminalTabsOnly()
        }
        if tickCount % 2 == 0, sidebarMode == .projects, !sideView.isHidden, !allAgents().isEmpty { reloadSidebar() }
    }

    /// Types text into a TUI. Paste-style (bracketed) so multi-line text stays
    /// one message, then Enter separately so the CLI submits it.
    fileprivate func typeInto(_ t: StudioTerminal, _ text: String, submit: Bool) {
        let clean = text.replacingOccurrences(of: "\u{1b}", with: "")
        if clean.contains("\n") {
            t.view.send(txt: "\u{1b}[200~" + clean + "\u{1b}[201~")
        } else {
            t.view.send(txt: clean)
        }
        if submit {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { t.view.send(txt: "\r") }
        }
    }

    static let keyCodes: [String: String] = [
        "enter": "\r", "return": "\r", "esc": "\u{1b}", "escape": "\u{1b}", "tab": "\t", "shift-tab": "\u{1b}[Z",
        "up": "\u{1b}[A", "down": "\u{1b}[B", "right": "\u{1b}[C", "left": "\u{1b}[D",
        "backspace": "\u{7f}", "space": " ", "ctrl-c": "\u{03}", "y": "y", "n": "n",
    ]

    /// Named keys, sent one by one with a short gap so TUIs register each.
    fileprivate func sendKeys(_ t: StudioTerminal, _ keys: [String], after: Double = 0) {
        for (i, k) in keys.enumerated() {
            guard let seq = Self.keyCodes[k.lowercased()] else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + after + Double(i) * 0.15) { t.view.send(txt: seq) }
        }
    }

    // MARK: Coordinator

    /// Starts a Claude Code Coordinator in the project root, wired to the
    /// Studio MCP server through a private --mcp-config (no global config edits).
    func startCoordinator(in session: ProjectSession? = nil, resume: Bool = false) {
        guard let s = session ?? current else { alert("Open a project first."); return }
        if !cfg.agentControl { updateConfig { $0.agentControl = true } }
        let exe = Bundle.main.executablePath ?? ""
        let mcp: [String: Any] = ["mcpServers": ["studio": ["type": "stdio", "command": exe, "args": ["--mcp"]]]]
        if let d = try? JSONSerialization.data(withJSONObject: mcp, options: [.prettyPrinted]) {
            FileManager.default.createFile(atPath: StudioAgentEnv.coordinatorMCPPath, contents: d, attributes: [.posixPermissions: 0o600])
        }
        let h = AgentHarness.named("claude")!
        let cmd = h.command(task: nil, extraArgs: [
            "--mcp-config", StudioAgentEnv.coordinatorMCPPath,
            "--allowedTools", "mcp__studio",
            "--append-system-prompt", StudioAgentEnv.coordinatorPrompt,
        ], resume: resume).line
        if current === s { ensureTile(.terminal) }
        addTerminal(s, title: "Coordinator", command: cmd, agent: "claude", focus: !resume) { t in
            t.agentName = "Coordinator"
            t.role = "coordinator"
        }
    }

    // MARK: Control-socket ops (from `agentbar --mcp`)

    /// Handles {"op":"agents","action":…}. Runs on the main thread.
    func handleAgentOp(_ body: [String: Any]) -> [String: Any] {
        guard cfg.agentControl else {
            return ["ok": false, "error": "Agent control is off. Turn it on in Studio Settings → MCP, or start a Coordinator from the Claude menu."]
        }
        let action = body["action"] as? String ?? ""
        switch action {
        case "list":
            return ["ok": true, "agents": allAgents().map { agentInfo($0.1, $0.0) }]
        case "spawn":
            return spawnAgent(body)
        case "send":
            guard let (_, t) = findAgent(body["id"]) else { return notFound(body["id"]) }
            guard t.running else { return ["ok": false, "error": "\(t.displayName) has exited"] }
            let text = body["text"] as? String ?? ""
            let keys = body["keys"] as? [String] ?? []
            if let bad = keys.first(where: { Self.keyCodes[$0.lowercased()] == nil }) {
                return ["ok": false, "error": "Unknown key \(bad). Keys: " + Self.keyCodes.keys.sorted().joined(separator: ", ")]
            }
            if !text.isEmpty { typeInto(t, text, submit: body["submit"] as? Bool ?? keys.isEmpty) }
            sendKeys(t, keys, after: text.isEmpty ? 0 : 0.4)
            return ["ok": true]
        case "read":
            guard let (_, t) = findAgent(body["id"]) else { return notFound(body["id"]) }
            let n = min(2000, max(1, body["lines"] as? Int ?? 120))
            let out = t.view.plainOutput.split(separator: "\n", omittingEmptySubsequences: false).suffix(n).joined(separator: "\n")
            return ["ok": true, "status": t.status.rawValue, "output": out]
        case "stop":
            guard let (s, t) = findAgent(body["id"]) else { return notFound(body["id"]) }
            t.terminate()
            if current === s { refreshTerminalTabsOnly() }
            return ["ok": true]
        case "pause", "resume":
            guard let (s, t) = findAgent(body["id"]) else { return notFound(body["id"]) }
            guard t.running else { return ["ok": false, "error": "\(t.displayName) has exited"] }
            action == "pause" ? t.pause() : t.resume()
            if current === s { refreshTerminalTabsOnly() }
            return ["ok": true]
        case "diff":
            guard let (_, t) = findAgent(body["id"]) else { return notFound(body["id"]) }
            guard let wt = t.worktree else { return ["ok": false, "error": "\(t.displayName) has no worktree of its own"] }
            return ["ok": true, "worktree": wt, "branch": t.branch ?? "", "base": t.baseCommit ?? ""]
        case "layout":
            guard let raw = body["layout"] as? String, let l = StudioLayout(rawValue: raw) else {
                return ["ok": false, "error": "layout must be one of " + StudioLayout.allCases.map(\.rawValue).joined(separator: ", ")]
            }
            current?.layout = l
            rebuildLayout()
            return ["ok": true]
        default:
            return ["ok": false, "error": "unknown action \(action)"]
        }
    }

    private func notFound(_ id: Any?) -> [String: Any] {
        ["ok": false, "error": "No agent with id \(id.map { "\($0)" } ?? "(missing)"). Call list_agents."]
    }

    private func allAgents() -> [(ProjectSession, StudioTerminal)] {
        sessions.values.sorted { $0.name < $1.name }.flatMap { s in s.terminals.filter(\.isAgent).map { (s, $0) } }
    }

    private func findAgent(_ id: Any?) -> (ProjectSession, StudioTerminal)? {
        guard let key = (id as? String)?.lowercased() else { return nil }
        return allAgents().first { $0.1.id == key || $0.1.agentName?.lowercased() == key }
    }

    private func agentInfo(_ t: StudioTerminal, _ s: ProjectSession) -> [String: Any] {
        var d: [String: Any] = [
            "id": t.id, "name": t.displayName, "harness": t.harness?.id ?? t.agent ?? "", "status": t.status.rawValue,
            "unread": t.unread, "project": s.path, "cwd": t.cwd,
            "secondsSinceOutput": Int(Date().timeIntervalSince(t.lastOutput)),
        ]
        if let r = t.role { d["role"] = r }
        if let v = t.task { d["task"] = v }
        if let v = t.worktree { d["worktree"] = v }
        if let v = t.branch { d["branch"] = v }
        return d
    }

    /// Project for new workers: explicit path, else the one running a
    /// Coordinator, else the open project.
    private func targetSession(_ path: String?) -> ProjectSession? {
        if let path { return sessions[path] ?? sessions.values.first { $0.path == path } }
        return sessions.values.first { $0.terminals.contains { $0.role == "coordinator" && $0.running } } ?? current
    }

    // MARK: Pick up where you left off

    /// Re-create the agent panes saved at quit, continuing their conversations
    /// where the CLI supports it (claude --continue, codex resume --last).
    private func restoreAgents(_ s: ProjectSession, _ saved: [StudioSavedAgent]) {
        for a in saved {
            guard FileManager.default.fileExists(atPath: a.cwd), let h = AgentHarness.named(a.harness) else { continue }
            if a.role == "coordinator" {
                startCoordinator(in: s, resume: true)
                continue
            }
            let cmd = h.command(task: nil, resume: true).line
            addTerminal(s, title: a.name, command: cmd, agent: h.id, focus: false, cwd: a.cwd) { t in
                t.agentName = a.name
                t.role = a.role
                t.task = a.task
                t.worktree = a.worktree
                t.branch = a.branch
                t.baseCommit = a.baseCommit
            }
        }
    }

    // MARK: Team list helpers

    fileprivate func agentTint(_ t: StudioTerminal) -> NSColor {
        switch t.status {
        case .starting, .working: return StudioStyle.accent
        case .idle: return t.unread ? .systemYellow : .secondaryLabelColor
        case .paused: return .systemOrange
        case .exited: return .tertiaryLabelColor
        }
    }

    fileprivate func agentDetail(_ t: StudioTerminal) -> String {
        func ago(_ d: Date) -> String {
            let s = Int(Date().timeIntervalSince(d))
            return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h"
        }
        switch t.status {
        case .starting: return "Starting"
        case .working: return "Working · \(ago(t.startedAt))"
        case .idle: return t.unread ? "Idle · unread" : "Idle · \(ago(t.lastOutput))"
        case .paused: return "Paused"
        case .exited: return "Exited"
        }
    }

    fileprivate func focusAgent(_ id: String) {
        guard let (s, t) = findAgent(id), let i = s.terminals.firstIndex(where: { $0 === t }) else { return }
        if current !== s { openProject(s.path) }
        guard let cur = current, cur === s else { return }
        ensureTile(.terminal)
        selectTerminal(i, focus: true)
    }

    private var activeAgent: StudioTerminal? {
        guard let s = current, s.activeTerminal < s.terminals.count else { return nil }
        let t = s.terminals[s.activeTerminal]
        return t.isAgent ? t : nil
    }

    fileprivate func updateAgentControls() {
        guard termPause != nil else { return }
        let t = activeAgent
        termPause.isHidden = t == nil || t?.running == false
        termStop.isHidden = termPause.isHidden
        termReplay.isHidden = t == nil || (t?.frames.isEmpty ?? true)
        termPause.image = StudioStyle.symbol(t?.paused == true ? "play.fill" : "pause.fill", 11)
        termPause.toolTip = t?.paused == true ? "Resume agent" : "Pause agent"
    }

    @objc fileprivate func pauseActiveAgent() { guard let t = activeAgent else { return }; t.paused ? t.resume() : t.pause(); updateAgentControls() }
    @objc fileprivate func stopActiveAgent() { activeAgent?.terminate(); updateAgentControls() }
    @objc fileprivate func replayActiveAgent() { if let t = activeAgent { showReplay(t) } }

    // MARK: Diff review (opens a read-only-ish .diff in the editor)

    fileprivate func openDiff(title: String, root: String, args: [String], untracked: String?) {
        let dir = ("~/.island/diffs" as NSString).expandingTildeInPath
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        StudioShell.async({ () -> String in
            var out = StudioShell.git(root, args).out
            // Untracked files: git diff skips them, so diff against /dev/null.
            let others = untracked.map { [$0] } ?? StudioShell.git(root, ["ls-files", "--others", "--exclude-standard"]).out
                .split(separator: "\n").map(String.init)
            for f in others.prefix(50) where out.count < 400_000 {
                let full = root + "/" + f
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
                if untracked != nil, StudioShell.git(root, ["ls-files", "--error-unmatch", "--", f]).status == 0 { continue }
                out += StudioShell.git(root, ["diff", "--no-index", "--", "/dev/null", f]).out
            }
            return out.isEmpty ? "No changes." : out
        }) { [weak self] text in
            guard let self else { return }
            let file = dir + "/" + AgentSlug.make(title, fallback: "changes") + ".diff"
            try? text.write(toFile: file, atomically: true, encoding: .utf8)
            if let s = self.current, let i = s.docs.firstIndex(where: { $0.url.path == file }) { s.docs.remove(at: i); if s.activeDoc == i { s.activeDoc = nil } }
            self.openEditor(URL(fileURLWithPath: file))
        }
    }

    // MARK: Notes

    private func notesPath(_ s: ProjectSession) -> String {
        let h = s.path.utf8.reduce(UInt32(5381)) { ($0 &* 33) &+ UInt32($1) }
        let dir = ("~/.island/notes" as NSString).expandingTildeInPath
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir + "/" + AgentSlug.make(s.name) + "-\(h).md"
    }

    fileprivate func loadNotes(_ s: ProjectSession) {
        guard notesView != nil else { return }
        saveNotesNow()
        notesView.string = (try? String(contentsOfFile: notesPath(s), encoding: .utf8)) ?? ""
        notesView.undoManager?.removeAllActions()
    }

    fileprivate func scheduleNotesSave() {
        notesSave?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveNotesNow() }
        notesSave = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
    }

    fileprivate func saveNotesNow() {
        notesSave?.cancel(); notesSave = nil
        guard let s = current, notesView != nil else { return }
        let text = notesView.string
        let path = notesPath(s)
        if text.isEmpty { try? FileManager.default.removeItem(atPath: path) } else { try? text.write(toFile: path, atomically: true, encoding: .utf8) }
    }

    @objc fileprivate func closeNotes() { if current?.tiles.contains(.notes) == true { toggleTile(.notes) } }

    // MARK: Provider usage (from the menu-bar usage scan)

    fileprivate func refreshUsageStatus() {
        guard usageStatus != nil else { return }
        let file = ("~/.island/usage.json" as NSString).expandingTildeInPath
        guard let d = FileManager.default.contents(atPath: file),
              let u = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { usageStatus.isHidden = true; return }
        func money(_ k: String) -> String { String(format: "$%.2f", (u[k] as? NSNumber)?.doubleValue ?? 0) }
        let ctx = (u["contextTokens"] as? NSNumber)?.intValue ?? 0, win = (u["contextWindow"] as? NSNumber)?.intValue ?? 200_000
        let pct = win > 0 ? min(100, ctx * 100 / win) : 0
        usageStatus.title = "Claude \(money("cost5h")) · 5h"
        usageStatus.contentTintColor = pct >= 85 ? .systemOrange : .secondaryLabelColor
        usageStatus.toolTip = "Claude Code usage (estimated)\nLast 5h: \(money("cost5h"))\nLast 7 days: \(money("cost7d"))\nThis month: \(money("costCalendarMonth"))\nCurrent session: \(money("sessionCost")) · context \(pct)% of \(win / 1000)K"
        usageStatus.isHidden = false
    }

    @objc fileprivate func usageStatusTapped() {
        guard let tip = usageStatus.toolTip else { return }
        let a = NSAlert(); a.messageText = "Provider usage"; a.informativeText = tip; a.runModal()
    }

    // MARK: Replay

    fileprivate func showReplay(_ t: StudioTerminal) {
        guard let w = window else { return }
        guard !t.frames.isEmpty else { alert("No replay yet for \(t.displayName): frames are recorded as the agent produces output."); return }
        StudioReplayPanel(frames: t.frames, title: t.displayName).present(on: w)
    }

    private func spawnAgent(_ body: [String: Any]) -> [String: Any] {
        guard let s = targetSession(body["project"] as? String) else { return ["ok": false, "error": "No project open in Studio"] }
        guard let h = AgentHarness.named(body["harness"] as? String) else {
            return ["ok": false, "error": "Unknown harness. Use one of " + AgentHarness.all.map(\.id).joined(separator: ", ")]
        }
        if StudioAgentEnv.available[h.id] == false { return ["ok": false, "error": "\(h.binary) is not installed on this Mac"] }
        let task = (body["task"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = AgentSlug.make(body["name"] as? String ?? String(task.prefix(24)), fallback: h.id)
        let wantWorktree = body["worktree"] as? Bool ?? true
        let autoEdit = body["accept_edits"] as? Bool ?? false
        let cmd = h.command(task: task.isEmpty ? nil : task, autoEdit: autoEdit)

        func launch(cwd: String, worktree: String?, branch: String?, base: String?) -> StudioTerminal {
            ensureTile(.terminal)
            return addTerminal(s, title: name, command: cmd.line, agent: h.id, focus: false, cwd: cwd) { t in
                t.agentName = name
                t.role = "worker"
                t.task = task
                t.worktree = worktree
                t.branch = branch
                t.baseCommit = base
                t.autoTrust = h.id == "claude" && worktree != nil && StudioAgentEnv.claudeTrusts(s.path)
                if cmd.typeTask { t.pendingTypedTask = task }
            }
        }

        guard wantWorktree, let root = StudioShell.repoRoot(s.path) else {
            let t = launch(cwd: s.path, worktree: nil, branch: nil, base: nil)
            var info = agentInfo(t, s)
            if wantWorktree { info["note"] = "\(s.name) is not a git repository, so the agent works in the project folder" }
            return ["ok": true, "agent": info]
        }
        // Worktree under ~/.island/worktrees/<repo>/<name>-<id>, branch agent/<name>-<id>.
        let suffix = String(UUID().uuidString.prefix(4)).lowercased()
        let branch = "agent/\(name)-\(suffix)"
        let repo = AgentSlug.make(URL(fileURLWithPath: root).lastPathComponent, fallback: "repo")
        let dest = StudioAgentEnv.worktreeRoot + "/\(repo)/\(name)-\(suffix)"
        try? FileManager.default.createDirectory(atPath: (dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let base = StudioShell.git(root, ["rev-parse", "HEAD"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = StudioShell.git(root, ["worktree", "add", "-b", branch, dest, "HEAD"])
        guard r.status == 0 else { return ["ok": false, "error": "git worktree add failed: " + String(r.out.suffix(300))] }
        // Same subfolder as the project when the project is inside the repo.
        let sub = s.path.hasPrefix(root + "/") ? String(s.path.dropFirst(root.count)) : ""
        let t = launch(cwd: dest + sub, worktree: dest, branch: branch, base: base.isEmpty ? nil : base)
        return ["ok": true, "agent": agentInfo(t, s)]
    }
}


/// Scrub through an agent's recorded screens.
final class StudioReplayPanel: NSObject {
    private let frames: [(at: Date, text: String)]
    private let panel: NSPanel
    private let text = NSTextView()
    private let slider = NSSlider()
    private let stamp = NSTextField(labelWithString: "")
    private let play = NSButton(title: "Play", target: nil, action: nil)
    private var timer: Timer?
    private var keepAlive: StudioReplayPanel?

    init(frames: [(at: Date, text: String)], title: String) {
        self.frames = frames
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 860, height: 560), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        panel.title = "Replay · \(title)"
        panel.appearance = NSAppearance(named: .darkAqua)
        let scroll = NSScrollView()
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        text.backgroundColor = StudioStyle.termBG
        text.textColor = StudioStyle.termFG
        text.textContainerInset = NSSize(width: 10, height: 10)
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        slider.minValue = 0
        slider.maxValue = Double(max(0, frames.count - 1))
        slider.doubleValue = slider.maxValue
        slider.target = self
        slider.action = #selector(scrub)
        slider.isContinuous = true
        play.target = self
        play.action = #selector(togglePlay)
        play.bezelStyle = .rounded
        stamp.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        stamp.textColor = .secondaryLabelColor
        let bar = NSStackView(views: [play, slider, stamp])
        bar.spacing = 10
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        slider.setContentHuggingPriority(.init(1), for: .horizontal)
        let root = NSStackView(views: [scroll, bar])
        root.orientation = .vertical
        root.spacing = 0
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        panel.contentView = root
        panel.center()
        show(frames.count - 1)
    }

    func present(on parent: NSWindow) {
        keepAlive = self
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { [weak self] _ in
            self?.timer?.invalidate(); self?.keepAlive = nil
        }
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    private func show(_ i: Int) {
        guard frames.indices.contains(i) else { return }
        text.string = frames[i].text
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        stamp.stringValue = "\(i + 1)/\(frames.count) · \(f.string(from: frames[i].at))"
        text.scrollToEndOfDocument(nil)
    }

    @objc private func scrub() { show(Int(slider.doubleValue.rounded())) }

    @objc private func togglePlay() {
        if let t = timer { t.invalidate(); timer = nil; play.title = "Play"; return }
        if Int(slider.doubleValue) >= frames.count - 1 { slider.doubleValue = 0 }
        play.title = "Pause"
        timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            guard let self else { return }
            let next = Int(self.slider.doubleValue) + 1
            guard next < self.frames.count else { self.togglePlay(); return }
            self.slider.doubleValue = Double(next)
            self.show(next)
        }
    }
}
