import AppKit
import Darwin
import AgentbarCore

extension MenuBarDelegate {
    // MARK: - Local bridge (called on a background queue)

    /// One JSON line in, one out. Ops:
    ///   {"op":"ping"}    -> liveness check
    ///   {"op":"refresh"} -> re-read state now (hook nudge after a write)
    ///   {"op":"state"}   -> pending requests + handled counter, as JSON
    ///   {"op":"browser"} -> toggle the companion browser; optional "url" opens it
    ///   {"op":"studio"}  -> open the Studio window; optional "path" picks the project
    ///   {"op":"approval","decision":"allow|deny","tty":"ttys003"} -> answer native prompt
    func handleBridgeRequest(_ line: String, peer: pid_t = 0) -> String {
        let body = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        let op = body?["op"] as? String
        switch op {
        case "approval":
            guard let decision = body?["decision"] as? String,
                  decision == "allow" || decision == "deny" else {
                return #"{"ok":false,"error":"invalid decision"}"#
            }
            // This op types into a terminal on the user's behalf. Only our own
            // bundled island-prompt (the UI the human clicked) may ask, so an
            // agent's background process can't approve its own prompt.
            guard let mine = islandExecutablePath,
                  LocalBridge.executablePath(pid: peer) == mine else {
                return #"{"ok":false,"error":"unauthorized"}"#
            }
            let tty = body?["tty"] as? String ?? ""
            let termProgram = body?["termProgram"] as? String ?? ""
            let appPath = body?["appPath"] as? String ?? ""
            // Runs here on the bridge queue (not main.sync): focusing can block
            // on AppleScript or a first-run Automation prompt, and the app's
            // UI must not freeze meanwhile.
            let accepted = relayNativeApproval(decision: decision, tty: tty,
                                               termProgram: termProgram, appPath: appPath)
            return accepted ? #"{"ok":true}"# : #"{"ok":false,"error":"relay unavailable"}"#
        case "browser":
            let url = (body?["url"] as? String).flatMap(URL.init(string:))
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let url { self.browserPanel.open(url: url) } else { self.browserPanel.toggle() }
            }
            return #"{"ok":true}"#
        case "studio":
            // Open (or bring forward) the Studio window; optional "path" picks the project.
            let path = body?["path"] as? String
            DispatchQueue.main.async { [weak self] in self?.studio.show(projectPath: path) }
            return #"{"ok":true}"#
        case "agents":
            // Agent grid control from the Studio MCP server. Only our own
            // executable (`agentbar --mcp`, started by the Coordinator) may
            // drive agent panes, and only while Settings → Agent control is on.
            guard let mine = Bundle.main.executablePath.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }),
                  LocalBridge.executablePath(pid: peer) == mine, let body else {
                return #"{"ok":false,"error":"unauthorized"}"#
            }
            var out: [String: Any] = ["ok": false, "error": "Studio is not running"]
            DispatchQueue.main.sync { [weak self] in
                if let self { out = self.studio.handleAgentOp(body) }
            }
            let d = (try? JSONSerialization.data(withJSONObject: out)) ?? Data(#"{"ok":false,"error":"encode failed"}"#.utf8)
            return String(decoding: d, as: UTF8.self)
        case "tabs":
            DispatchQueue.main.async { [weak self] in self?.terminalTabs.toggle() }
            return #"{"ok":true}"#
        case "tab":
            let index = body?["index"] as? Int ?? 0
            DispatchQueue.main.async { [weak self] in self?.terminalTabs.selectTab(index) }
            return #"{"ok":true}"#
        case "diag":
            // Introspection for auditing tab/browser behavior from the CLI.
            var out: [String: Any] = ["ok": true]
            DispatchQueue.main.sync { [weak self] in
                guard let self else { return }
                let wins = AXWindows.terminalWindows()
                out["axTrusted"] = AXIsProcessTrusted()
                out["tabsEnabled"] = self.terminalTabs.enabled
                out["terminalWindows"] = wins.map { w -> [String: Any] in
                    ["app": w.appName, "title": w.title, "axResolved": w.axWindow != nil,
                     "frame": [w.bounds.minX, w.bounds.minY, w.bounds.width, w.bounds.height]]
                }
                out["slot"] = self.terminalTabs.slotDescription
            }
            if let d = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]),
               let s = String(data: d, encoding: .utf8) { return s }
            return #"{"ok":false,"error":"encode failed"}"#
        case "water":
            // Show the water reminder now (testing / scripting).
            DispatchQueue.main.async { [weak self] in self?.waterReminder.showNow() }
            return #"{"ok":true}"#
        case "ping":
            return #"{"ok":true,"app":"agentbar"}"#
        case "refresh":
            DispatchQueue.main.async { [weak self] in self?.updateStatus() }
            return #"{"ok":true}"#
        case "state":
            // File reads only — safe off the main thread; UI state isn't touched.
            let reqs = pendingRequests().map { r -> [String: Any] in
                ["term": r.term, "project": r.project, "cwd": r.cwd, "tool": r.tool,
                 "detail": r.detail, "risk": r.risk, "time": r.time]
            }
            let body: [String: Any] = ["ok": true, "pending": reqs, "handled": readCount()]
            if let d = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
               let s = String(data: d, encoding: .utf8) { return s }
            return #"{"ok":false,"error":"encode failed"}"#
        default:
            return #"{"ok":false,"error":"unknown op"}"#
        }
    }

    /// Focus the exact requesting terminal, then send the native Codex approval
    /// controls: `y` approves once and Escape denies. A plain `y` is safer than
    /// Return if the prompt disappeared during the click animation because it
    /// cannot execute a partially typed shell command. An unavailable AX grant
    /// fails closed with the native prompt still waiting.
    ///
    /// Called off the main thread. The island client waits 2s for our reply
    /// and then falls back to the terminal; past that point we must not type
    /// anything, so focusing runs under a 1.5s deadline.
    func relayNativeApproval(decision: String, tty: String,
                             termProgram: String, appPath: String) -> Bool {
        guard decision == "allow" || decision == "deny" else { return false }
        let deadline = Date().addingTimeInterval(1.5)
        guard AXIsProcessTrusted() else {
            DispatchQueue.main.async {
                _ = AXIsProcessTrustedWithOptions(
                    [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                        as CFDictionary
                )
            }
            return false
        }
        let safeTTY = tty.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0)
        } ? tty : ""
        var focused = false
        var expectedBundle: String?
        var expectedPath: String?

        if !safeTTY.isEmpty && termProgram == "Apple_Terminal" {
            expectedBundle = "com.apple.Terminal"
            focused = runFocusScript([
                "on run argv",
                "tell application \"Terminal\"",
                "activate",
                "repeat with w in windows",
                "repeat with t in tabs of w",
                "try",
                "if tty of t is (item 1 of argv) then",
                "set selected of t to true",
                "set index of w to 1",
                "return \"ok\"",
                "end if",
                "end try",
                "end repeat",
                "end repeat",
                "end tell",
                "return \"missing\"",
                "end run",
            ], arg: "/dev/\(safeTTY)", deadline: deadline)
        } else if !safeTTY.isEmpty && termProgram == "iTerm.app" {
            expectedBundle = "com.googlecode.iterm2"
            focused = runFocusScript([
                "on run argv",
                "tell application \"iTerm\"",
                "activate",
                "repeat with w in windows",
                "repeat with t in tabs of w",
                "repeat with s in sessions of t",
                "try",
                "if tty of s is (item 1 of argv) then",
                "select w",
                "select t",
                "select s",
                "return \"ok\"",
                "end if",
                "end try",
                "end repeat",
                "end repeat",
                "end repeat",
                "end tell",
                "return \"missing\"",
                "end run",
            ], arg: "/dev/\(safeTTY)", deadline: deadline)
        } else if !appPath.isEmpty, FileManager.default.fileExists(atPath: appPath) {
            // Electron/integrated terminals do not expose tty-specific tab
            // selection. The Island is a non-activating panel, so only relay
            // while the original requesting app still owns keyboard focus.
            expectedPath = URL(fileURLWithPath: appPath).standardizedFileURL.path
            focused = true
        }

        guard focused, Date() < deadline else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            // Re-check focus at the moment we type: if anything else came
            // forward meanwhile, the keystroke would land in the wrong app.
            let front = NSWorkspace.shared.frontmostApplication
            if let expectedBundle, front?.bundleIdentifier != expectedBundle { return }
            if let expectedPath, front?.bundleURL?.standardizedFileURL.path != expectedPath { return }
            Self.postApprovalKey(allow: decision == "allow")
        }
        return true
    }

    /// Runs an AppleScript (lines, one argv item) via osascript with a hard
    /// deadline. Returns true only on an "ok" result.
    func runFocusScript(_ lines: [String], arg: String, deadline: Date) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = lines.flatMap { ["-e", $0] } + [arg]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let remaining = max(0, deadline.timeIntervalSinceNow)
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + remaining, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        let result = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.terminationStatus == 0 && result == "ok"
    }

    /// `y` is sent as a character, not keycode 16 (which is `f` on Dvorak and
    /// other layouts). Escape's keycode is layout-independent.
    static func postApprovalKey(allow: Bool) {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: allow ? 0 : 53, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: allow ? 0 : 53, keyDown: false) else {
            return
        }
        if allow {
            var y: [UniChar] = [UniChar(UInt8(ascii: "y"))]
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &y)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &y)
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    // Drives the Workspaces row's selection color — fires for both mouse hover
    // and keyboard navigation, replacing the old highlight-polling timer.
    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for mi in menu.items {
            if let row = mi.view as? WorkspacesRowView { row.setHighlighted(mi === item) }
        }
    }
}
