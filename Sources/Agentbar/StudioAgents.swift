import AppKit
import SwiftTerm
import AgentbarCore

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
    func statusDot(_ t: StudioTerminal, active: Bool) -> NSColor? {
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
    func tickAgents() {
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
    func typeInto(_ t: StudioTerminal, _ text: String, submit: Bool) {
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
    func sendKeys(_ t: StudioTerminal, _ keys: [String], after: Double = 0) {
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

    func notFound(_ id: Any?) -> [String: Any] {
        ["ok": false, "error": "No agent with id \(id.map { "\($0)" } ?? "(missing)"). Call list_agents."]
    }

    func allAgents() -> [(ProjectSession, StudioTerminal)] {
        sessions.values.sorted { $0.name < $1.name }.flatMap { s in s.terminals.filter(\.isAgent).map { (s, $0) } }
    }

    func findAgent(_ id: Any?) -> (ProjectSession, StudioTerminal)? {
        guard let key = (id as? String)?.lowercased() else { return nil }
        return allAgents().first { $0.1.id == key || $0.1.agentName?.lowercased() == key }
    }

    func agentInfo(_ t: StudioTerminal, _ s: ProjectSession) -> [String: Any] {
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
    func targetSession(_ path: String?) -> ProjectSession? {
        if let path { return sessions[path] ?? sessions.values.first { $0.path == path } }
        return sessions.values.first { $0.terminals.contains { $0.role == "coordinator" && $0.running } } ?? current
    }

    // MARK: Pick up where you left off

    /// Re-create the agent panes saved at quit, continuing their conversations
    /// where the CLI supports it (claude --continue, codex resume --last).
    func restoreAgents(_ s: ProjectSession, _ saved: [StudioSavedAgent]) {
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

    func agentTint(_ t: StudioTerminal) -> NSColor {
        switch t.status {
        case .starting, .working: return StudioStyle.accent
        case .idle: return t.unread ? .systemYellow : .secondaryLabelColor
        case .paused: return .systemOrange
        case .exited: return .tertiaryLabelColor
        }
    }

    func agentDetail(_ t: StudioTerminal) -> String {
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

    func focusAgent(_ id: String) {
        guard let (s, t) = findAgent(id), let i = s.terminals.firstIndex(where: { $0 === t }) else { return }
        if current !== s { openProject(s.path) }
        guard let cur = current, cur === s else { return }
        ensureTile(.terminal)
        selectTerminal(i, focus: true)
    }

    var activeAgent: StudioTerminal? {
        guard let s = current, s.activeTerminal < s.terminals.count else { return nil }
        let t = s.terminals[s.activeTerminal]
        return t.isAgent ? t : nil
    }

    func updateAgentControls() {
        guard termPause != nil else { return }
        let t = activeAgent
        termPause.isHidden = t == nil || t?.running == false
        termStop.isHidden = termPause.isHidden
        termReplay.isHidden = t == nil || (t?.frames.isEmpty ?? true)
        termPause.image = StudioStyle.symbol(t?.paused == true ? "play.fill" : "pause.fill", 11)
        termPause.toolTip = t?.paused == true ? "Resume agent" : "Pause agent"
    }

    @objc func pauseActiveAgent() { guard let t = activeAgent else { return }; t.paused ? t.resume() : t.pause(); updateAgentControls() }
    @objc func stopActiveAgent() { activeAgent?.terminate(); updateAgentControls() }
    @objc func replayActiveAgent() { if let t = activeAgent { showReplay(t) } }

    // MARK: Diff review (opens a read-only-ish .diff in the editor)

    func openDiff(title: String, root: String, args: [String], untracked: String?) {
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

    func notesPath(_ s: ProjectSession) -> String {
        let h = s.path.utf8.reduce(UInt32(5381)) { ($0 &* 33) &+ UInt32($1) }
        let dir = ("~/.island/notes" as NSString).expandingTildeInPath
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir + "/" + AgentSlug.make(s.name) + "-\(h).md"
    }

    func loadNotes(_ s: ProjectSession) {
        guard notesView != nil else { return }
        saveNotesNow()
        notesView.string = (try? String(contentsOfFile: notesPath(s), encoding: .utf8)) ?? ""
        notesView.undoManager?.removeAllActions()
    }

    func scheduleNotesSave() {
        notesSave?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveNotesNow() }
        notesSave = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
    }

    func saveNotesNow() {
        notesSave?.cancel(); notesSave = nil
        guard let s = current, notesView != nil else { return }
        let text = notesView.string
        let path = notesPath(s)
        if text.isEmpty { try? FileManager.default.removeItem(atPath: path) } else { try? text.write(toFile: path, atomically: true, encoding: .utf8) }
    }

    @objc func closeNotes() { if current?.tiles.contains(.notes) == true { toggleTile(.notes) } }

    // MARK: Provider usage (from the menu-bar usage scan)

    func refreshUsageStatus() {
        guard usageStatus != nil else { return }
        let file = ("~/.island/usage.json" as NSString).expandingTildeInPath
        guard let d = FileManager.default.contents(atPath: file),
              let u = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { usageStatus.isHidden = true; return }
        func money(_ k: String) -> String { String(format: "$%.2f", (u[k] as? NSNumber)?.doubleValue ?? 0) }
        let ctx = (u["contextTokens"] as? NSNumber)?.intValue ?? 0, win = (u["contextWindow"] as? NSNumber)?.intValue ?? 200_000
        let pct = win > 0 ? min(100, ctx * 100 / win) : 0
        usageStatus.title = "Claude \(money("cost5h")) · 5h"
        usageStatus.contentTintColor = pct >= 85 ? .systemOrange : .secondaryLabelColor
        usageStatus.toolTip = """
            Claude Code usage (estimated)
            Last 5h: \(money("cost5h"))
            Last 7 days: \(money("cost7d"))
            This month: \(money("costCalendarMonth"))
            Current session: \(money("sessionCost")) · context \(pct)% of \(win / 1000)K
            """
        usageStatus.isHidden = false
    }

    @objc func usageStatusTapped() {
        guard let tip = usageStatus.toolTip else { return }
        let a = NSAlert(); a.messageText = "Provider usage"; a.informativeText = tip; a.runModal()
    }

    // MARK: Replay

    func showReplay(_ t: StudioTerminal) {
        guard let w = window else { return }
        guard !t.frames.isEmpty else { alert("No replay yet for \(t.displayName): frames are recorded as the agent produces output."); return }
        StudioReplayPanel(frames: t.frames, title: t.displayName).present(on: w)
    }

    func spawnAgent(_ body: [String: Any]) -> [String: Any] {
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
