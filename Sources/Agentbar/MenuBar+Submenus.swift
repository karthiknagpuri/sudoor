import AppKit
import Darwin
import AgentbarCore

extension MenuBarDelegate {
    // MARK: - Tinytosh menu

    func tinytoshTitle() -> String {
        if !tinytosh.devices.isEmpty { return "Tinytosh — online" }
        return tinytosh.hasScanned ? "Tinytosh — not found" : "Tinytosh"
    }

    func populateTinytoshMenu(_ m: NSMenu) {
        m.removeAllItems()
        let devices = tinytosh.devices
        if devices.isEmpty {
            m.addItem(disabledItem(tinytosh.hasScanned ? "No Tinytosh on this network" : "Scanning…"))
        }
        for d in devices {
            let status = tinytosh.statusLines[d.host]
            m.addItem(disabledItem(clipped("\(d.name) — \(status ?? "checking…")", limit: 56)))

            let open = NSMenuItem(title: "Open Web Panel", action: #selector(openTinytoshPanel(_:)), keyEquivalent: "")
            open.target = self
            open.representedObject = d.host
            open.toolTip = "http://\(d.host)/"
            if let img = symbolIcon("safari") { open.image = img }
            m.addItem(open)

            let companion = NSMenuItem(title: "Open in Companion Browser",
                                       action: #selector(openTinytoshInCompanion(_:)), keyEquivalent: "")
            companion.target = self
            companion.representedObject = d.host
            if let img = symbolIcon("sidebar.right") { companion.image = img }
            m.addItem(companion)
        }
        m.addItem(.separator())

        // The Rust/Tauri bridge streams CPU/RAM/media to the device — launch
        // (or raise) it from here instead of hunting through /Applications.
        let bridge = NSMenuItem(title: "Open PC Bridge App", action: #selector(openTinytoshBridge), keyEquivalent: "")
        bridge.target = self
        bridge.isEnabled = FileManager.default.fileExists(atPath: Self.tinytoshBridgePath)
        bridge.toolTip = bridge.isEnabled ? Self.tinytoshBridgePath
                                          : "TinytoshPC.app not found in /Applications"
        if let img = symbolIcon("app.connected.to.app.below.fill", label: "PC bridge") { bridge.image = img }
        m.addItem(bridge)

        let rescan = NSMenuItem(title: "Rescan", action: #selector(rescanTinytosh), keyEquivalent: "")
        rescan.target = self
        if let img = symbolIcon("arrow.clockwise") { rescan.image = img }
        m.addItem(rescan)
    }

    static let tinytoshBridgePath = "/Applications/TinytoshPC.app"

    @objc func openTinytoshPanel(_ sender: NSMenuItem) {
        guard let host = sender.representedObject as? String,
              let url = URL(string: "http://\(host)/") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func openTinytoshInCompanion(_ sender: NSMenuItem) {
        guard let host = sender.representedObject as? String else { return }
        browserPanel.open(url: URL(string: "http://\(host)/"))
    }

    @objc func openTinytoshBridge() {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: Self.tinytoshBridgePath),
                                           configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func rescanTinytosh() { tinytosh.scan() }
    @objc func toggleBookmarkStrip() {
        bookmarkStrip.setEnabled(!bookmarkStrip.enabled)
        bookmarkStrip.refresh(bookmarkRegistry())
        rebuildMenu()
    }

    /// Menu row with a trailing NSSwitch. Custom-view items don't auto-close
    /// the menu, so the readout appears/disappears while the user watches.
    func networkSpeedToggleRow() -> NSView {
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        let icon = NSImageView(frame: NSRect(x: 14, y: 6, width: 16, height: 16))
        icon.image = symbolIcon("speedometer", label: "Network speed")
        icon.contentTintColor = .labelColor
        row.addSubview(icon)
        let label = NSTextField(labelWithString: "Network Speed")
        label.font = .menuFont(ofSize: 0)
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: 38, y: (28 - label.frame.height) / 2))
        row.addSubview(label)
        let sw = NSSwitch()
        sw.controlSize = .mini
        sw.sizeToFit()
        sw.state = netSpeed.enabled ? .on : .off
        sw.target = self
        sw.action = #selector(netSpeedSwitchChanged(_:))
        sw.setFrameOrigin(NSPoint(x: row.frame.width - 14 - sw.frame.width,
                                  y: (28 - sw.frame.height) / 2))
        row.addSubview(sw)
        row.toolTip = "Show live download/upload speed beside the handled counter."
        return row
    }

    @objc func netSpeedSwitchChanged(_ sender: NSSwitch) {
        netSpeed.setEnabled(sender.state == .on)
        updateConfig { $0["networkSpeed"] = netSpeed.enabled }
        updateStatus()   // remove or reseed the readout immediately
    }

    @objc func showSubscriptions() {
        subscriptionPanel.show(claudeMonthUSD: cachedCalendarMonthCost())
    }

    @objc func addSubscription() {
        subscriptionPanel.showAddEditor(claudeMonthUSD: cachedCalendarMonthCost())
    }

    @objc func revealSubscriptionsFile() {
        NSWorkspace.shared.activateFileViewerSelecting([
            URL(fileURLWithPath: subscriptionsFile)
        ])
    }

    @objc func toggleShow() { showTerminals.toggle(); rebuildMenu() }

    @objc func toggleUsageTips() { usageTipsEnabled.toggle(); rebuildMenu(); syncSpinnerTips() }

    /// Accessory (menu-bar-only) apps never become the active app for text
    /// input, so a save/open panel's text fields can't take keyboard focus.
    /// Promote to a regular app, let the activation land on the next run-loop
    /// turn, then present the panel as the key window.
    func presentAsRegularApp(_ panel: NSSavePanel, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        NSApp.setActivationPolicy(.regular)
        NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSApp.activate(ignoringOtherApps: true)
            panel.center()
            panel.makeKeyAndOrderFront(nil)
            let response = panel.runModal()
            if !self.studio.isVisible { NSApp.setActivationPolicy(.accessory) }
            completion(response)
        }
    }

    @objc func addWorkspace() {
        let panel = NSOpenPanel()
        panel.title = "Add Workspace Folders"
        panel.prompt = "Add Workspace"
        panel.message = "Choose one or more existing folders. Use New Folder if you want to create one."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.resolvesAliases = true
        panel.directoryURL = URL(fileURLWithPath: defaultWorkspaceDirectory(), isDirectory: true)
        presentAsRegularApp(panel) { [weak self] response in
            guard let self, response == .OK else { return }
            let folders = panel.urls.filter { url in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                    && isDirectory.boolValue
            }
            guard !folders.isEmpty else { return }
            for folder in folders {
                self.upsertWorkspace(path: folder.standardizedFileURL.path)
            }
            self.rebuildMenu()
        }
    }

    func defaultWorkspaceDirectory() -> String {
        let codingProjects = (("~/Desktop/Coding Projects" as NSString).expandingTildeInPath)
        if FileManager.default.fileExists(atPath: codingProjects) {
            return codingProjects
        }
        return NSHomeDirectory()
    }

    @objc func removeWorkspace(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        removeWorkspace(path: path)
        rebuildMenu()
    }

    @objc func cloneRepository() {
        let alert = NSAlert()
        alert.messageText = "Clone Repository"
        alert.informativeText = "Paste or drop a Git repository URL."
        alert.addButton(withTitle: "Clone")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        input.placeholderString = "https://github.com/org/repo.git"
        if let pasted = NSPasteboard.general.string(forType: .string), looksLikeGitURL(pasted) {
            input.stringValue = pasted
        }
        alert.accessoryView = input
        NSApp.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let repo = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard looksLikeGitURL(repo) else {
            NSSound.beep()
            return
        }

        chooseCloneDestination { [weak self] base in
            guard let self, let base else { return }
            let clonedPath = URL(fileURLWithPath: base, isDirectory: true)
                .appendingPathComponent(self.repositoryName(from: repo), isDirectory: true)
                .path
            self.upsertWorkspace(path: clonedPath)
            self.rebuildMenu()
            self.runTerminal(command: "mkdir -p \(self.quotedForShell(base)); cd \(self.quotedForShell(base)); git clone -- \(self.quotedForShell(repo))")
        }
    }

    @objc func openWorkspaceFolder(_ sender: Any) {
        guard let path = path(from: sender), FileManager.default.fileExists(atPath: path) else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: true)])
    }

    // Opens a regular terminal window that plays an animated dino banner, then ~.
    @objc func openTerminalPanel() {
        ensureDinoBanner()
        runTerminal(command: "clear; bash '\(dinoBannerFile)'; cd ~")
    }

    /// Write the animated ASCII-dino banner script (idempotent; overwrites so
    /// updates ship). Quoted heredocs keep the art literal — no bash escaping.
    func ensureDinoBanner() {
        let script = """
        #!/usr/bin/env bash
        # Agentbar — animated dino banner shown when opening Terminal from the menu bar.
        show(){ tput cnorm 2>/dev/null; }
        trap show EXIT
        tput civis 2>/dev/null

        fa(){ clear; cat <<'EOF'

              ___
            /(o o)\\        s u d o o r
           /   -   \\
          |  |---|  |   reading papers .
          |  |___|  |
           \\_     _/
            |_| |_|

        EOF
        }
        fb(){ clear; cat <<'EOF'

              ___
            /(- -)\\        s u d o o r
           /   -   \\
          |  |---|  |   reading papers ..
          |  |___|  |
           \\_     _/
            |_| |_|

        EOF
        }
        fc(){ clear; cat <<'EOF'

              ___
            /(o o)\\        s u d o o r
           /   -   \\
          |  |---|  |   reading papers ...
          |  |___|  |
           \\_     _/
            |_| |_|

        EOF
        }
        for i in 1 2 3 4 5; do
          fa; sleep 0.16
          fc; sleep 0.16
          fb; sleep 0.16
        done
        clear
        cat <<'EOF'
          🦖  Agentbar — happy hacking

        EOF
        show
        """
        try? FileManager.default.createDirectory(atPath: islandDir, withIntermediateDirectories: true)
        try? script.write(toFile: dinoBannerFile, atomically: true, encoding: .utf8)
        chmod(dinoBannerFile, 0o755)
    }

    @objc func openWorkspaceTerminal(_ sender: Any) {
        guard let path = path(from: sender), FileManager.default.fileExists(atPath: path) else {
            NSSound.beep()
            return
        }
        runTerminal(command: "cd \(quotedForShell(path)); clear")
    }

    func runTerminal(command: String) {
        let script = """
        on run argv
            set commandText to item 1 of argv
            tell application "Terminal"
                activate
                do script commandText
            end tell
        end run
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, command]
        try? process.run()
    }

    @objc func runWorkspaceProject(_ sender: Any) {
        guard let path = path(from: sender),
              FileManager.default.fileExists(atPath: path) else {
            NSSound.beep()
            return
        }
        guard let command = detectRunCommand(in: path) else {
            // No known dev command — drop the user into a shell so they can run it manually.
            runTerminal(command: "cd \(quotedForShell(path)); clear; echo 'No run command detected — start your dev server manually.'")
            return
        }
        // Print a clickable local-URL header before launching, when we can infer
        // the port — OSC 8 hyperlinks are single-click in Terminal.app and iTerm2.
        let name = URL(fileURLWithPath: path).lastPathComponent
        var prefix = "cd \(quotedForShell(path)); clear; "
        if let url = localURL(forCommand: command, in: path) {
            prefix += clickableHeader(name: name, url: url) + "; "
        }
        runTerminal(command: prefix + command)
    }

    /// A shell `printf` that renders a bold, single-click OSC 8 hyperlink header.
    func clickableHeader(name: String, url: String) -> String {
        // ESC[1m … ESC[0m = bold; ESC]8;;URL BEL text ESC]8;; BEL = OSC 8 hyperlink.
        let fmt = "printf '\\033[1m▶ %s\\033[0m  →  \\033]8;;%s\\007%s\\033]8;;\\007\\n\\n' "
        return fmt + quotedForShell(name) + " " + quotedForShell(url) + " " + quotedForShell(url)
    }

    /// Best-effort local URL a project's dev command will serve, or nil if unknown.
    func localURL(forCommand cmd: String, in dir: String) -> String? {
        // Explicit port baked into the command (e.g. `python3 -m http.server 8000`).
        if let r = cmd.range(of: "http\\.server\\s+(\\d+)", options: .regularExpression) {
            let port = cmd[r].split(separator: " ").last.map(String.init) ?? "8000"
            return "http://localhost:\(port)"
        }
        if cmd.contains("manage.py runserver") { return "http://localhost:8000" }
        if cmd.contains("rails server") { return "http://localhost:3000" }
        if cmd.hasPrefix("npm run") || cmd.hasPrefix("pnpm") || cmd.hasPrefix("yarn") || cmd.hasPrefix("bun run") {
            // Vite defaults to 5173; Next/CRA and most others to 3000.
            return dependsOnVite(in: dir) ? "http://localhost:5173" : "http://localhost:3000"
        }
        return nil
    }

    /// Whether a Node project lists `vite` as a (dev)dependency.
    func dependsOnVite(in dir: String) -> Bool {
        let url = URL(fileURLWithPath: (dir as NSString).appendingPathComponent("package.json"))
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        for key in ["dependencies", "devDependencies"] {
            if let deps = json[key] as? [String: Any], deps.keys.contains("vite") { return true }
        }
        return false
    }

    /// Best-effort detection of a project's dev/run command from manifest files.
    func detectRunCommand(in dir: String) -> String? {
        let fm = FileManager.default
        func has(_ name: String) -> Bool { fm.fileExists(atPath: (dir as NSString).appendingPathComponent(name)) }

        // Node — pick a script (dev > start > serve) and the matching package manager.
        if has("package.json") {
            let scripts = packageScripts(in: dir)
            let script = ["dev", "start", "serve"].compactMap { safeRunToken($0) }.first { scripts.contains($0) }
            if let script = script {
                let pm: String
                if has("bun.lockb") { pm = "bun run" }
                else if has("pnpm-lock.yaml") { pm = "pnpm" }
                else if has("yarn.lock") { pm = "yarn" }
                else { pm = "npm run" }
                return "\(pm) \(script)"
            }
        }
        if has("Cargo.toml") { return "cargo run" }
        if has("go.mod") { return "go run ." }
        if has("manage.py") { return "python3 manage.py runserver" }
        if has("Gemfile") && has("bin/rails") { return "bin/rails server" }
        if has("Makefile") {
            let targets = makeTargets(in: dir)
            if let target = ["dev", "run", "serve"].compactMap({ safeRunToken($0) }).first(where: { targets.contains($0) }) {
                return "make \(target)"
            }
        }
        if has("pyproject.toml") || has("requirements.txt") {
            for entry in ["main.py", "app.py", "run.py"] where has(entry) {
                guard safeRunToken(entry) != nil else { continue }
                return "python3 \(entry)"
            }
        }
        if has("index.html") { return "python3 -m http.server 8000" }
        return nil
    }

    /// Names of scripts declared in a package.json (empty on any failure).
    func packageScripts(in dir: String) -> Set<String> {
        let url = URL(fileURLWithPath: (dir as NSString).appendingPathComponent("package.json"))
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scripts = json["scripts"] as? [String: Any] else { return [] }
        return Set(scripts.keys.compactMap { safeRunToken($0) })
    }

    /// Phony/explicit target names parsed from a Makefile's `target:` lines.
    func makeTargets(in dir: String) -> Set<String> {
        let path = (dir as NSString).appendingPathComponent("Makefile")
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        var targets = Set<String>()
        for line in text.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix("\t"), !line.hasPrefix(" ") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces)
            if let safe = safeRunToken(name), !name.hasPrefix(".") { targets.insert(safe) }
        }
        return targets
    }

    @objc func copyWorkspacePath(_ sender: Any) {
        guard let path = path(from: sender) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    func path(from sender: Any) -> String? {
        if let item = sender as? NSMenuItem { return item.representedObject as? String }
        return nil
    }

    func quotedForShell(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func looksLikeGitURL(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // Pre-filled from the clipboard: "--upload-pack=….git" must never
        // reach git as an option.
        if text.hasPrefix("-") || text.contains("\n") { return false }
        if text.hasPrefix("https://") || text.hasPrefix("http://") || text.hasPrefix("git@") || text.hasPrefix("ssh://") {
            return text.contains(".") || text.contains(":")
        }
        return text.hasSuffix(".git")
    }

    func chooseCloneDestination(completion: @escaping (String?) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Choose Clone Destination"
        panel.prompt = "Clone Here"
        panel.message = "Select the folder where the repository should be cloned."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: defaultCloneBaseDirectory(), isDirectory: true)
        presentAsRegularApp(panel) { response in
            guard response == .OK, let url = panel.url else { completion(nil); return }
            completion(url.path)
        }
    }

    func defaultCloneBaseDirectory() -> String {
        let codingProjects = (("~/Desktop/Coding Projects" as NSString).expandingTildeInPath)
        if FileManager.default.fileExists(atPath: codingProjects) {
            return codingProjects
        }
        return NSHomeDirectory()
    }

    func repositoryName(from repo: String) -> String {
        var value = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasSuffix("/") { value.removeLast() }
        if value.contains(":"), !value.hasPrefix("http://"), !value.hasPrefix("https://"), !value.hasPrefix("ssh://") {
            value = value.split(separator: ":").last.map(String.init) ?? value
        }
        let last = value.split(separator: "/").last.map(String.init) ?? "Repository"
        if last.hasSuffix(".git") {
            return String(last.dropLast(4))
        }
        return last
    }

    func upsertWorkspace(path: String) {
        let name = URL(fileURLWithPath: path).lastPathComponent
        writeWorkspaceRegistry { items in
            items.removeAll { $0.path == path }
            items.insert(Workspace(name: name, path: path, lastSeen: Date().timeIntervalSince1970), at: 0)
        }
    }

    func removeWorkspace(path: String) {
        writeWorkspaceRegistry { items in
            items.removeAll { $0.path == path }
        }
    }
}
