import AppKit
import AgentbarCore

struct AgentSnapshot: Decodable {
    struct Health: Decodable {
        let provider, registration, guardStatus, receipt: String
        let last: Double
        var issue: String? {
            if registration != "Registered" { return registration }
            return receipt == "No display receipt" ? receipt : nil
        }
    }
    struct Session: Decodable {
        let provider, id, cwd, phase: String
        let time: Double
        var waiting: Bool { phase.hasPrefix("Needs ") }
        var active: Bool { waiting || phase == "Working" }
        var project: String { (cwd as NSString).lastPathComponent }
    }
    let health: [Health]
    let sessions: [Session]
    let day: String
    let counts: [String: Int]
    let tokens: Int
    let usd, fraction: Double
    let unpriced: [String]
}

final class AgentMonitor {
    private var process: Process?
    private var watcher: DirWatcher?
    private var checkTimer: Timer?
    private var popup: Process?
    private var queue: [(String, String)] = []
    private var waitingToDisplay = false
    private var started = Date()
    private let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".island/monitor")
    private weak var owner: MenuBarDelegate?
    private(set) var state: AgentSnapshot?
    private(set) var error: String?
    var waiting: Int { state?.sessions.filter(\.waiting).count ?? 0 }

    func start(_ owner: MenuBarDelegate) {
        self.owner = owner
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        watcher = DirWatcher(path: dir.path) { [weak self] in self?.read() }
        launch()
        checkTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.watcher?.refresh()
            if self.process?.isRunning != true { self.launch() }
            self.read()
        }
    }

    private func launch() {
        let p = Process()
        let script = Bundle.main.url(forResource: "agent-monitor", withExtension: "py")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Scripts/agent-monitor.py")
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", script.path]
        p.standardInput = FileHandle.nullDevice
        started = Date()
        do { try p.run(); process = p }
        catch { self.error = "Monitor unavailable" }
    }

    func refresh() {
        try? Data().write(to: dir.appendingPathComponent("refresh"), options: .atomic)
        if process?.isRunning != true { launch() }
    }

    private func read() {
        let url = dir.appendingPathComponent("status.json")
        guard let owner else { return }
        guard let changed = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              changed >= started, Date().timeIntervalSince(changed) < 90,
              let data = try? Data(contentsOf: url),
              let next = try? JSONDecoder().decode(AgentSnapshot.self, from: data) else {
            if Date().timeIntervalSince(started) > 90 {
                error = "Activity data unavailable"
                state = nil
                owner.rebuildMenu()
            }
            return
        }
        if next.health.contains(where: { $0.last > Date().timeIntervalSince1970 - 5 && $0.receipt != "No display receipt" }), popup?.isRunning == true { popup?.terminate() }
        let old = state
        state = next
        error = nil
        owner.updateStatus()
        owner.rebuildMenu()
        let cfg = owner.readConfig()
        for h in next.health {
            let past = old?.health.first { $0.provider == h.provider }
            if let issue = h.issue, issue != past?.issue {
                notify("\(h.provider) hook needs attention", issue == "Review in /hooks" ?
                    "Run /hooks in Codex and review Agentbar’s permission hook." : "\(issue). Check Hook Health in Agentbar.")
            }
        }
        for s in next.sessions where s.time > started.timeIntervalSince1970 && Date().timeIntervalSince1970 - s.time < 60 {
            let past = old?.sessions.first { $0.id == s.id }
            guard s.time != past?.time else { continue }
            let source = "\(s.provider) · \(String(s.project.prefix(45)))"
            if s.phase == "Completed", cfg["completionAlerts"] as? Bool != false {
                notify("Task complete", source)
            } else if s.waiting, past?.waiting != true, cfg["inputAlerts"] as? Bool != false {
                let provider = next.health.first { $0.provider == s.provider }
                if let h = provider, abs(h.last - s.time) < 8, h.receipt != "No display receipt" { continue }
                notify("Input needed", "\(source) · Check your terminal")
            }
        }
        let level = next.fraction >= 1 ? 100 : next.fraction >= 0.8 ? 80 : 0
        let last = cfg["limitAlertDay"] as? String == next.day ? (cfg["limitAlertLevel"] as? Int ?? 0) : 0
        if level > last {
            notify("Daily limit · \(level)%", owner.usageSummary(next))
            owner.updateConfig { $0["limitAlertDay"] = next.day; $0["limitAlertLevel"] = level }
        }

    }

    func notify(_ title: String, _ detail: String) {
        if queue.count >= 8 { queue.removeFirst() }
        queue.append((title, detail))
        displayNext()
    }

    private func displayNext() {
        guard let owner, popup == nil, !queue.isEmpty else { return }
        guard !waitingToDisplay else { return }
        if !owner.pendingRequests().isEmpty || state?.health.contains(where: { $0.last > Date().timeIntervalSince1970 - 25 && $0.receipt == "Shown" }) == true {
            waitingToDisplay = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.waitingToDisplay = false; self?.displayNext() }
            return
        }
        let (title, detail) = queue.removeFirst()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: owner.islandPath)
        p.arguments = [detail, "--source", "Agentbar", "--notify", "--timeout", "6"]
        p.environment = ProcessInfo.processInfo.environment.merging(["AGENTBAR_NOTICE": title]) { _, value in value }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.popup = nil; self?.displayNext() }
        }
        do { try p.run(); popup = p }
        catch { self.error = "Notch helper unavailable" }
    }
}

extension MenuBarDelegate {
    private func monitorAction(_ name: String, _ action: Selector, _ icon: String) -> NSMenuItem {
        let row = NSMenuItem(title: name, action: action, keyEquivalent: "")
        row.target = self
        row.image = symbolIcon(icon)
        return row
    }

    func usageSummary(_ snapshot: AgentSnapshot) -> String {
        let tokens = snapshot.tokens.formatted()
        let price = snapshot.unpriced.count == 2 || snapshot.unpriced.count == 1 && snapshot.usd == 0
            ? "Set rates" : "≈ \(money(snapshot.usd))" + (snapshot.unpriced.isEmpty ? "" : " partial")
        return "\(tokens) tokens · \(price)"
    }

    func addMonitorItems() {
        let snapshot = monitor.state
        let cfg = readConfig()
        let health = NSMenuItem()
        let issue = snapshot?.health.first { $0.issue != nil }
        health.title = monitor.error ?? issue.map { "\($0.provider) · \($0.issue!)" }
            ?? (snapshot == nil ? "Checking hooks…" : "Hook Health")
        health.image = symbolIcon(issue == nil ? "heart.text.square" : "exclamationmark.triangle.fill")
        let details = NSMenu()
        for h in snapshot?.health ?? [] {
            details.addItem(disabledItem("\(h.provider) · \(h.registration)"))
            details.addItem(disabledItem(h.last == 0 ? h.receipt : "\(h.receipt) · \(ago(h.last))"))
            if h.registration != "Registered" {
                details.addItem(disabledItem(h.provider == "Codex" ? "Review PermissionRequest in /hooks" : "Check PermissionRequest in Claude settings"))
            }
            details.addItem(.separator())
        }
        details.addItem(monitorAction("Check Again", #selector(refreshMonitor), "arrow.clockwise"))
        details.addItem(monitorAction("Test Notch Display", #selector(previewMonitor), "bell"))
        health.submenu = details
        menu.addItem(health)

        let sessions = snapshot?.sessions ?? []
        let active = sessions.filter(\.active)
        let activity = NSMenuItem()
        activity.title = "Agent Activity · \(active.count) active" + (monitor.waiting > 0 ? " · \(monitor.waiting) waiting" : "")
        activity.image = symbolIcon("waveform.path.ecg")
        let rows = NSMenu()
        if active.isEmpty { rows.addItem(disabledItem("No active sessions")) }
        for s in active.sorted(by: { $0.waiting && !$1.waiting }) {
            rows.addItem(disabledItem("\(s.phase) · \(s.provider) · \(clipped(s.project, limit: 27)) · \(ago(s.time)) · \(s.id.suffix(5))"))
        }
        rows.addItem(.separator())
        rows.addItem(disabledItem("Resume in Terminal"))
        for s in sessions.filter({ !$0.active }).prefix(12) {
            let row = monitorAction("\(s.provider) · \(clipped(s.project, limit: 23)) · \(ago(s.time)) · \(s.id.suffix(5))",
                                    #selector(resumeAgent(_:)), "arrow.counterclockwise")
            row.representedObject = s
            row.toolTip = "\(s.phase) · \(s.cwd)\n\(s.id)"
            rows.addItem(row)
        }
        rows.addItem(.separator())
        for (label, key) in [("Completion Alerts", "completionAlerts"), ("Input Reminders", "inputAlerts")] {
            let row = monitorAction(label, #selector(toggleMonitor(_:)), "bell")
            row.representedObject = key
            row.state = cfg[key] as? Bool == false ? .off : .on
            rows.addItem(row)
        }
        activity.submenu = rows
        menu.addItem(activity)

        let daily = NSMenuItem()
        daily.title = "Daily Limits" + (snapshot.map { $0.fraction > 0 ? " · \(Int(min($0.fraction, 10)*100))% used" : "" } ?? "")
        daily.image = symbolIcon("gauge.with.dots.needle.33percent")
        let usage = NSMenu()
        if let snapshot {
            usage.addItem(disabledItem("Today · \(usageSummary(snapshot))"))
            for h in snapshot.health {
                usage.addItem(disabledItem("\(h.provider) · \((snapshot.counts[h.provider] ?? 0).formatted()) tokens"))
                if cfg["guardPrompts"] as? Bool == true {
                    usage.addItem(disabledItem("Prompt guard · \(h.guardStatus)"))
                }
            }
        }
        usage.addItem(monitorAction("Set Daily Limits…", #selector(editLimits), "slider.horizontal.3"))
        daily.submenu = usage
        menu.addItem(daily)
    }

    @objc func refreshMonitor() { monitor.refresh() }
    @objc func previewMonitor() { monitor.notify("Agentbar is ready", "This checks the notch display only.") }
    @objc func toggleMonitor(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        updateConfig { $0[key] = sender.state != .on }
        rebuildMenu()
    }

    @objc func resumeAgent(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? AgentSnapshot.Session,
              let command = AgentResume.command(provider: s.provider, id: s.id, cwd: s.cwd),
              FileManager.default.fileExists(atPath: s.cwd) else {
            let alert = NSAlert()
            alert.messageText = "Session folder unavailable"
            alert.informativeText = "Check whether the original project folder moved."
            alert.runModal()
            return
        }
        runTerminal(command: command)
    }

    @objc func editLimits() {
        let cfg = readConfig()
        let panel = NSAlert()
        panel.messageText = "Daily limits"
        panel.informativeText = "Alerts at 80% and 100%. Resets at local midnight. Enter an estimated USD rate per million total tokens for each provider. Zero disables that field."
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 8
        var fields = [String: NSTextField]()
        for (label, key) in [("Token limit", "dailyTokens"), ("USD limit", "dailyUSD"),
                             ("Claude USD / 1M", "rateClaude"), ("Codex USD / 1M", "rateCodex")] {
            let text = NSTextField(labelWithString: label)
            text.widthAnchor.constraint(equalToConstant: 150).isActive = true
            let field = NSTextField(string: (cfg[key] as? NSNumber)?.stringValue ?? "0")
            field.widthAnchor.constraint(equalToConstant: 146).isActive = true
            fields[key] = field
            box.addArrangedSubview(NSStackView(views: [text, field]))
        }
        let guardBox = NSButton(checkboxWithTitle: "Block new prompts with installed budget hooks", target: nil, action: nil)
        guardBox.state = cfg["guardPrompts"] as? Bool == true ? .on : .off
        box.addArrangedSubview(guardBox)
        let help = NSTextField(wrappingLabelWithString: "Blocking requires ~/bin/agentbar-limit in UserPromptSubmit for each CLI. Check registration in Daily Limits.")
        help.font = .systemFont(ofSize: 11)
        help.textColor = .secondaryLabelColor
        help.widthAnchor.constraint(equalToConstant: 318).isActive = true
        box.addArrangedSubview(help)
        box.frame.size = box.fittingSize
        panel.accessoryView = box
        panel.addButton(withTitle: "Save")
        panel.addButton(withTitle: "Cancel")
        panel.window.initialFirstResponder = fields["dailyTokens"]
        while panel.runModal() == .alertFirstButtonReturn {
            var values = [String: Double]()
            for (key, field) in fields {
                if let n = Double(field.stringValue), n.isFinite, (0...1e14).contains(n),
                   key != "dailyTokens" || n.rounded() == n { values[key] = n }
            }
            guard values.count == fields.count else {
                panel.informativeText = "Enter nonnegative amounts and a whole token count."
                continue
            }
            if guardBox.state == .on && (values["dailyTokens"] == 0 && values["dailyUSD"] == 0) {
                panel.informativeText = "Set a token or spending limit before enabling the prompt guard."
                continue
            }
            if values["dailyUSD"]! > 0 && (values["rateClaude"]! == 0 || values["rateCodex"]! == 0) {
                panel.informativeText = "Enter both rates for a combined spending limit."
                continue
            }
            updateConfig { c in
                for (key, value) in values { c[key] = value }
                c["guardPrompts"] = guardBox.state == .on
                c["limitAlertLevel"] = 0
            }
            monitor.refresh()
            return
        }
    }
}

