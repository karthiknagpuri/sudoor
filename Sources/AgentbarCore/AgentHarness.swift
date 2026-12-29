import Foundation

/// A coding-agent CLI Studio can start in a terminal pane (Claude Code,
/// Codex, Cursor, …) and how to hand it a first task.
public struct AgentHarness: Equatable {
    public enum PromptStyle: Equatable {
        /// The task goes on the command line as one argument after `flag` (or bare).
        case argument(flag: String?)
        /// The CLI starts empty; Studio types the task once its UI settles.
        case typed
    }

    public let id: String
    public let name: String
    public let binary: String
    public let symbol: String
    public let prompt: PromptStyle
    /// Extra arguments that let the agent edit files without asking each time.
    public let autoEditArgs: [String]
    /// Arguments that pick the previous conversation up again after a restart.
    public let resumeArgs: [String]

    public static let all: [AgentHarness] = [
        AgentHarness(id: "claude", name: "Claude Code", binary: "claude", symbol: "sparkle",
                     prompt: .argument(flag: nil), autoEditArgs: ["--permission-mode", "acceptEdits"], resumeArgs: ["--continue"]),
        AgentHarness(id: "codex", name: "Codex", binary: "codex", symbol: "chevron.left.forwardslash.chevron.right",
                     prompt: .argument(flag: nil), autoEditArgs: ["--full-auto"], resumeArgs: ["resume", "--last"]),
        AgentHarness(id: "cursor", name: "Cursor Agent", binary: "cursor-agent", symbol: "cursorarrow.rays",
                     prompt: .argument(flag: nil), autoEditArgs: [], resumeArgs: []),
        AgentHarness(id: "gemini", name: "Gemini CLI", binary: "gemini", symbol: "diamond",
                     prompt: .argument(flag: "-i"), autoEditArgs: ["--approval-mode", "auto_edit"], resumeArgs: []),
        AgentHarness(id: "opencode", name: "OpenCode", binary: "opencode", symbol: "curlybraces",
                     prompt: .typed, autoEditArgs: [], resumeArgs: []),
        // Interactive-only CLIs: the task is typed in once the UI settles.
        AgentHarness(id: "kimi", name: "Kimi CLI", binary: "kimi", symbol: "moon.stars",
                     prompt: .typed, autoEditArgs: [], resumeArgs: []),
        AgentHarness(id: "grok", name: "Grok CLI", binary: "grok", symbol: "bolt",
                     prompt: .typed, autoEditArgs: [], resumeArgs: []),
        AgentHarness(id: "pi", name: "Pi", binary: "pi", symbol: "sum",
                     prompt: .typed, autoEditArgs: [], resumeArgs: []),
    ]

    public static func named(_ id: String?) -> AgentHarness? {
        let key = (id ?? "claude").lowercased()
        return all.first { $0.id == key || $0.binary == key || $0.name.lowercased() == key }
    }

    /// Shell command line that starts this agent. `task` is quoted, never spliced.
    /// Returns the command and whether the task still has to be typed in.
    public func command(task: String?, autoEdit: Bool = false, extraArgs: [String] = [], resume: Bool = false) -> (line: String, typeTask: Bool) {
        var parts = [binary] + (resume ? resumeArgs : []) + (autoEdit ? autoEditArgs : []) + extraArgs
        var typeTask = false
        if let task, !task.isEmpty {
            switch prompt {
            case .argument(let flag):
                if let flag { parts.append(flag) }
                parts.append(task)
            case .typed:
                typeTask = true
            }
        }
        return (parts.enumerated().map { $0.offset == 0 ? $0.element : ShellQuote.quote($0.element) }.joined(separator: " "), typeTask)
    }
}

public enum ShellQuote {
    /// POSIX single-quote quoting: safe for any byte sequence except NUL.
    public static func quote(_ s: String) -> String {
        if !s.isEmpty, s.allSatisfy({ $0.isLetter || $0.isNumber || "-_./=:@%+,".contains($0) }), s.unicodeScalars.allSatisfy(\.isASCII) {
            return s
        }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Git-safe, filesystem-safe slug for agent names and branch suffixes.
public enum AgentSlug {
    public static func make(_ s: String, fallback: String = "agent") -> String {
        let lowered = s.lowercased()
        var out = ""
        var lastDash = false
        for ch in lowered.unicodeScalars {
            if (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9") {
                out.unicodeScalars.append(ch); lastDash = false
            } else if !lastDash, !out.isEmpty {
                out.append("-"); lastDash = true
            }
            if out.count >= 32 { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? fallback : out
    }
}

public enum AgentResume {
    public static func command(provider: String, id: String, cwd: String) -> String? {
        guard UUID(uuidString: id) != nil, cwd.hasPrefix("/"),
              cwd.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let cli: String
        switch provider {
        case "Codex": cli = "codex resume"
        case "Claude": cli = "claude --resume"
        default: return nil
        }
        return "cd -- " + ShellQuote.quote(cwd) + " && " + cli + " " + id
    }
}
