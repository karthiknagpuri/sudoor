import AppKit
import Darwin
import AgentbarCore

// MARK: - MCP bridge (agentbar --mcp)

/// A stdio MCP server agents launch (`claude mcp add agentbar -- …/agentbar --mcp`).
/// It reads the snapshot the running Studio writes (Settings → MCP), so it
/// works without talking to the app and never writes anything.
enum StudioMCP {
    static func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = msg["method"] as? String else { continue }
            let id = msg["id"]
            let params = msg["params"] as? [String: Any] ?? [:]
            guard id != nil else { continue }    // notifications need no reply
            switch method {
            case "initialize":
                let version = params["protocolVersion"] as? String ?? "2025-06-18"
                reply(id, ["protocolVersion": version, "capabilities": ["tools": [:]],
                           "serverInfo": ["name": "agentbar-studio", "version": "1.0"],
                           "instructions": """
                               Read what the user sees in Agentbar Studio (open project, editor files, terminal output, preview URL) and \
                               coordinate worker agents: spawn_agent starts a coding agent in its own pane and git worktree; list_agents,\
                                wait_for_agents, read_agent, send_to_agent, agent_diff and stop_agent manage them.
                               """])
            case "ping": reply(id, [:])
            case "tools/list": reply(id, ["tools": tools])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                let text = call(name, args)
                reply(id, ["content": [["type": "text", "text": text]], "isError": text.hasPrefix("Error:")])
            default:
                write(["jsonrpc": "2.0", "id": id!, "error": ["code": -32601, "message": "Method not found"]])
            }
        }
        exit(0)
    }

    private static let tools: [[String: Any]] = [
        ["name": "studio_state",
         "description": "The Agentbar Studio workspace: active project, open editor files, unsaved files, preview URL/tabs and terminal sessions.",
         "inputSchema": ["type": "object", "properties": [:]]],
        ["name": "terminal_output",
         "description": "Recent plain-text output of a Studio terminal session (dev server logs, test runs, other agents).",
         "inputSchema": ["type": "object", "properties": [
            "project": ["type": "string", "description": "Project path; defaults to the active project"],
            "index": ["type": "integer", "description": "Terminal index from studio_state; defaults to 0"],
            "lines": ["type": "integer", "description": "How many trailing lines (default 200, max 2000)"],
         ]]],
        ["name": "preview_url",
         "description": "The URL currently shown in the Studio preview pane.",
         "inputSchema": ["type": "object", "properties": [:]]],
    ] + agentTools

    // MARK: Agent grid tools (live, over ~/.island/bar.sock)

    private static let idProp: [String: Any] = ["type": "string", "description": "Agent id (or name) from list_agents"]
    private static let agentTools: [[String: Any]] = [
        ["name": "spawn_agent",
         "description": """
             Start a worker coding agent in a new Studio terminal pane. By default it gets its own git worktree on a new \
             branch agent/<name>-<id>, so parallel workers never touch each other's files. Returns the agent id.
             """,
         "inputSchema": ["type": "object", "required": ["task"], "properties": [
            "task": ["type": "string", "description": "One focused, self-contained task with acceptance criteria"],
            "harness": ["type": "string", "enum": AgentHarness.all.map(\.id), "description": "Which agent CLI (default claude)"],
            "name": ["type": "string", "description": "Short role name, e.g. builder, reviewer, tests"],
            "worktree": ["type": "boolean", "description": "Own git worktree (default true). false = work in the project folder, e.g. for a read-only reviewer"],
            "accept_edits": ["type": "boolean", "description": "Let the agent edit files without asking each time (default false)"],
            "project": ["type": "string", "description": "Project path; defaults to the Coordinator's project"],
         ]]],
        ["name": "list_agents",
         "description": "Every agent pane: id, name, harness, status (starting, working, idle, exited), unread output, task, worktree and branch.",
         "inputSchema": ["type": "object", "properties": [:]]],
        ["name": "wait_for_agents",
         "description": "Block until the given agents (default: all workers) are idle or exited, or the timeout passes. Use after spawning or messaging.",
         "inputSchema": ["type": "object", "properties": [
            "ids": ["type": "array", "items": ["type": "string"]],
            "timeout_seconds": ["type": "integer", "description": "Default 300, max 1800"],
         ]]],
        ["name": "read_agent",
         "description": "The agent's recent terminal screen as plain text, to see progress, results or a prompt waiting for an answer.",
         "inputSchema": ["type": "object", "required": ["id"], "properties": [
            "id": idProp, "lines": ["type": "integer", "description": "Trailing lines (default 120, max 2000)"],
         ]]],
        ["name": "send_to_agent",
         "description": """
             Type into an agent: follow-up instructions (Enter is pressed for you), or answers to its prompts. Arrow-key \
             menus: send keys such as ["down","enter"]. Numbered menus: send the number as text.
             """,
         "inputSchema": ["type": "object", "required": ["id"], "properties": [
            "id": idProp, "text": ["type": "string"],
            "keys": ["type": "array", "items": ["type": "string", "enum": ["enter", "esc", "tab", "shift-tab", "up", "down", "left", "right", "backspace", "space", "ctrl-c", "y", "n"]],
                     "description": "Named keys pressed after the text"],
            "submit": ["type": "boolean", "description": "Press Enter after the text (default true when no keys are given)"],
         ]]],
        ["name": "agent_diff",
         "description": "What a worker changed in its worktree since it started: commits, file status and the diff (committed and uncommitted).",
         "inputSchema": ["type": "object", "required": ["id"], "properties": ["id": idProp]]],
        ["name": "stop_agent",
         "description": "Stop an agent's process. Its pane, worktree and branch stay so you can inspect them.",
         "inputSchema": ["type": "object", "required": ["id"], "properties": ["id": idProp]]],
        ["name": "pause_agent",
         "description": "Freeze an agent (SIGSTOP) without losing its conversation; resume_agent continues it.",
         "inputSchema": ["type": "object", "required": ["id"], "properties": ["id": idProp]]],
        ["name": "resume_agent",
         "description": "Continue a paused agent.",
         "inputSchema": ["type": "object", "required": ["id"], "properties": ["id": idProp]]],
        ["name": "arrange",
         "description": "Change the Studio pane layout.",
         "inputSchema": ["type": "object", "required": ["layout"], "properties": [
            "layout": ["type": "string", "enum": StudioLayout.allCases.map(\.rawValue)],
         ]]],
    ]

    private static let socketPath = ("~/.island/bar.sock" as NSString).expandingTildeInPath

    /// One request to the running app; nil-safe errors come back as text.
    private static func agents(_ action: String, _ extra: [String: Any] = [:], timeout: Int = 30) -> [String: Any] {
        var body = extra
        body["op"] = "agents"
        body["action"] = action
        guard let d = try? JSONSerialization.data(withJSONObject: body),
              let reply = LocalBridge.request(path: socketPath, line: String(decoding: d, as: UTF8.self), timeout: timeout),
              let obj = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any] else {
            return ["ok": false, "error": "Agentbar is not running or did not answer"]
        }
        return obj
    }

    private static func json(_ obj: Any) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return String(decoding: d, as: UTF8.self)
    }

    private static func agentCall(_ name: String, _ args: [String: Any]) -> String? {
        func fail(_ r: [String: Any]) -> String? { (r["ok"] as? Bool) == true ? nil : "Error: " + (r["error"] as? String ?? "failed") }
        switch name {
        case "spawn_agent":
            let r = agents("spawn", args, timeout: 60)
            return fail(r) ?? json(r["agent"] ?? [:])
        case "list_agents":
            let r = agents("list")
            return fail(r) ?? json(r["agents"] ?? [])
        case "read_agent":
            let r = agents("read", args)
            return fail(r) ?? "[status: \(r["status"] as? String ?? "?")]\n" + (r["output"] as? String ?? "")
        case "send_to_agent":
            let r = agents("send", args)
            return fail(r) ?? "Sent."
        case "stop_agent":
            let r = agents("stop", args)
            return fail(r) ?? "Stopped."
        case "pause_agent":
            let r = agents("pause", args)
            return fail(r) ?? "Paused."
        case "resume_agent":
            let r = agents("resume", args)
            return fail(r) ?? "Resumed."
        case "arrange":
            let r = agents("layout", args)
            return fail(r) ?? "Layout changed."
        case "wait_for_agents":
            let wanted = Set((args["ids"] as? [String] ?? []).map { $0.lowercased() })
            let limit = Date().addingTimeInterval(TimeInterval(min(1800, max(5, args["timeout_seconds"] as? Int ?? 300))))
            // Two quiet polls in a row, so a pause between tool calls is not taken as done.
            var settledOnce = false
            while true {
                let r = agents("list")
                if let e = fail(r) { return e }
                let all = r["agents"] as? [[String: Any]] ?? []
                let watch = all.filter { a in
                    wanted.isEmpty ? (a["role"] as? String) != "coordinator"
                        : wanted.contains((a["id"] as? String ?? "")) || wanted.contains((a["name"] as? String ?? "").lowercased())
                }
                if watch.isEmpty { return "Error: no matching agents" }
                let busy = watch.filter { ["starting", "working"].contains($0["status"] as? String ?? "") }
                // Paused agents never finish on their own; do not wait on them.
                if busy.isEmpty {
                    if settledOnce { return json(["done": true, "agents": watch]) }
                    settledOnce = true
                } else { settledOnce = false }
                if Date() > limit { return json(["done": false, "timedOut": true, "agents": watch]) }
                Thread.sleep(forTimeInterval: 3)
            }
        case "agent_diff":
            let r = agents("diff", args)
            if let e = fail(r) { return e }
            let wt = r["worktree"] as? String ?? "", base = r["base"] as? String ?? ""
            let git = { (a: [String]) in StudioShell.git(wt, a).out }
            var out = "Worktree: \(wt)\nBranch: \(r["branch"] as? String ?? "")\n"
            if !base.isEmpty { out += "\nCommits since start:\n" + git(["log", "--oneline", "\(base)..HEAD"]) }
            out += "\nStatus:\n" + git(["status", "--short"])
            var diff = base.isEmpty ? git(["diff", "HEAD"]) : git(["diff", base])
            // New files the agent has not committed: git diff leaves them out.
            for f in git(["ls-files", "--others", "--exclude-standard"]).split(separator: "\n").prefix(50) where diff.count < 60_000 {
                diff += StudioShell.git(wt, ["diff", "--no-index", "--", "/dev/null", String(f)]).out
            }
            out += "\nDiff:\n" + (diff.count > 60_000 ? String(diff.prefix(60_000)) + "\n… (truncated, run git diff in the worktree for the rest)" : diff)
            return out
        default:
            return nil
        }
    }

    private static func call(_ name: String, _ args: [String: Any]) -> String {
        if let agentResult = agentCall(name, args) { return agentResult }
        guard let snap = StudioSnapshot.read() else {
            return "Error: Agentbar Studio is not sharing context. Open Studio and enable Settings → MCP."
        }
        let proj = (args["project"] as? String).flatMap { p in snap.projects.first { $0.path == p } }
            ?? snap.projects.first { $0.path == snap.activeProject } ?? snap.projects.first
        switch name {
        case "studio_state":
            let slim = snap.projects.map { p -> [String: Any] in
                ["name": p.name, "path": p.path, "branch": p.branch ?? "", "openFiles": p.openFiles,
                 "unsavedFiles": p.dirtyFiles, "activeFile": p.activeFile ?? "", "previewURL": p.previewURL ?? "",
                 "previewTabs": p.previewTabs,
                 "terminals": p.terminals.map { ["index": $0.index, "title": $0.title, "running": $0.running] }]
            }
            let obj: [String: Any] = ["activeProject": snap.activeProject ?? "", "projects": slim,
                                      "updatedSecondsAgo": Int(Date().timeIntervalSince1970 - snap.updated)]
            let d = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            return String(decoding: d, as: UTF8.self)
        case "terminal_output":
            guard let p = proj else { return "Error: no project open" }
            let idx = args["index"] as? Int ?? 0
            guard let t = p.terminals.first(where: { $0.index == idx }) else { return "Error: no terminal \(idx) in \(p.name)" }
            let n = min(2000, max(1, args["lines"] as? Int ?? 200))
            return t.output.split(separator: "\n", omittingEmptySubsequences: false).suffix(n).joined(separator: "\n")
        case "preview_url":
            return proj?.previewURL ?? "No preview open"
        default:
            return "Error: unknown tool \(name)"
        }
    }

    private static func reply(_ id: Any?, _ result: [String: Any]) {
        write(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result])
    }

    private static func write(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        FileHandle.standardOutput.write(d + Data("\n".utf8))
    }
}

// MARK: - MCP servers configured for Claude Code (Settings → MCP list)

enum StudioMCPConfig {
    struct Server { let name: String; let kind: String; let scope: String }

    /// Names and transport only: env, headers and args can hold secrets.
    static func servers(project: String?) -> [Server] {
        var out: [Server] = []
        func add(_ dict: [String: Any]?, scope: String) {
            for (name, v) in (dict ?? [:]).sorted(by: { $0.key < $1.key }) {
                let o = v as? [String: Any] ?? [:]
                var kind = o["type"] as? String ?? "stdio"
                if kind == "stdio", let cmd = o["command"] as? String { kind = "stdio · " + (cmd as NSString).lastPathComponent }
                out.append(Server(name: name, kind: kind, scope: scope))
            }
        }
        let home = ("~/.claude.json" as NSString).expandingTildeInPath
        if let d = FileManager.default.contents(atPath: home),
           let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            add(root["mcpServers"] as? [String: Any], scope: "user")
            if let project, let projs = root["projects"] as? [String: Any], let p = projs[project] as? [String: Any] {
                add(p["mcpServers"] as? [String: Any], scope: "local")
            }
        }
        if let project, let d = FileManager.default.contents(atPath: project + "/.mcp.json"),
           let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            add(root["mcpServers"] as? [String: Any], scope: "project")
        }
        return out
    }
}
