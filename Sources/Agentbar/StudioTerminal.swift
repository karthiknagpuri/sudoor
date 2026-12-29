import AppKit
import Darwin
import SwiftTerm
import AgentbarCore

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
