// LocalServers.swift — discovery of the user's listening localhost servers
// (dev servers: vite, next, flask, rails, …) for the menu-bar dropdown, with
// one-click stop. Discovery shells out to `lsof` (TCP LISTEN, this user only)
// off the main thread and caches the result; the menu renders the cache and
// refreshes it on every open.

import AppKit

struct LocalServer: Equatable {
    let pid: pid_t
    let command: String
    let ports: [Int]        // sorted; one process can listen on several
    var cwd: String? = nil  // working directory: tells you which project it belongs to
}

final class LocalServersModel {
    private(set) var servers: [LocalServer] = []
    private(set) var hasScanned = false
    /// Fires on the main thread whenever a scan lands (even when unchanged —
    /// the menu also wants "Scanning…" to settle into "none").
    var onChange: (() -> Void)?
    private var scanning = false

    /// System daemons and consumer apps listen on loopback too; they are not
    /// the user's dev servers, and stopping them is at best a no-op (launchd
    /// restarts them) and at worst breaks AirPlay/Handoff. Prefix match,
    /// lowercased.
    private static let ignoredPrefixes: [String] = [
        "rapportd", "sharingd", "controlce", "airplay", "identityservices",
        "assistantd", "commcenter", "remoted", "spotify", "dropbox", "onedrive",
        "adobe", "creativecloud", "globalprotect", "zoom.us", "figmaagent",
        "coreaudiod", "airdrop", "universalcontrol", "continuityc", "rdd",
        "raycast", "alfred", "1password", "docker desktop", "com.docker",
        "ollama", "code helper", "cursor helper", "google chrome", "slack",
        "discord", "steam",
    ]

    func scan() {
        guard !scanning else { return }
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = Self.listListeners()
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanning = false
                self.hasScanned = true
                self.servers = found
                self.onChange?()
            }
        }
    }

    /// SIGTERM — the polite stop every dev server honors (same as ⌃C).
    /// Never SIGKILL: build caches and DB files deserve a clean shutdown.
    func stop(pid: pid_t) {
        if let s = servers.first(where: { $0.pid == pid }) { terminate(s) }
        rescanSoon()
    }

    func stopAll() {
        for s in servers { terminate(s) }
        rescanSoon()
    }

    /// The PID comes from a cached scan; if that process exited and the PID
    /// was recycled, SIGTERM would hit an unrelated process. Only signal when
    /// the live process name still matches what the scan saw.
    private func terminate(_ s: LocalServer) {
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(s.pid, &buf, UInt32(buf.count)) > 0 else { return }
        let live = String(cString: buf).lowercased()
        let seen = s.command.lowercased()
        guard !live.isEmpty, live.hasPrefix(seen) || seen.hasPrefix(live) else { return }
        kill(s.pid, SIGTERM)
    }

    /// Re-scan shortly after a stop so the menu reflects reality — servers
    /// need a beat to shut down and release their ports.
    private func rescanSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.scan() }
    }

    /// One `lsof` pass: this user's TCP listeners, machine-parsable output
    /// (-F: `p<pid>` / `c<command>` / `n<addr:port>` lines, in that order).
    static func listListeners() -> [LocalServer] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        // -a ANDs the selectors — without it lsof ORs them and returns every
        // fd of every user process, not just TCP listeners.
        // +c 0: full command names (default truncates to 9 chars, which
        // defeats the ignore list). -b/-w: never block on kernel calls such
        // as stat() of a dead network mount; drop the warnings that causes.
        p.arguments = ["-nP", "+c", "0", "-b", "-w", "-a", "-iTCP", "-sTCP:LISTEN",
                       "-u", "\(getuid())", "-Fpcn"]
        let out = Pipe()
        p.standardOutput = out
        // An unread stderr Pipe fills at 64KB and deadlocks lsof.
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        // A wedged lsof must not leave `scanning` stuck true forever.
        let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return parse(lsofOutput: text, myPID: ProcessInfo.processInfo.processIdentifier).map {
            var s = $0
            s.cwd = workingDirectory(s.pid)
            return s
        }
    }

    /// The process's current directory (dev servers run from the project root).
    static func workingDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        return path.isEmpty ? nil : path
    }

    static func parse(lsofOutput: String, myPID: Int32) -> [LocalServer] {
        var byPID: [pid_t: (cmd: String, ports: Set<Int>)] = [:]
        var pid: pid_t = 0
        var cmd = ""
        for line in lsofOutput.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let rest = String(line.dropFirst())
            switch tag {
            case "p": pid = pid_t(rest) ?? 0
            case "c": cmd = rest
            case "n":
                // "127.0.0.1:3000", "[::1]:8080", "*:5173"
                guard pid > 0, pid != myPID, !cmd.isEmpty,
                      let portStr = rest.split(separator: ":").last,
                      let port = Int(portStr) else { continue }
                let host = rest.dropLast(portStr.count + 1).lowercased()
                let isLocal = host == "*" || host.contains("127.0.0.1")
                    || host.contains("[::1]") || host.contains("localhost")
                guard isLocal else { continue }
                let lower = cmd.lowercased()
                guard !ignoredPrefixes.contains(where: { lower.hasPrefix($0) }) else { continue }
                byPID[pid, default: (cmd, [])].ports.insert(port)
            default: break
            }
        }
        return byPID
            .map { LocalServer(pid: $0.key, command: $0.value.cmd, ports: $0.value.ports.sorted()) }
            .sorted { ($0.ports.first ?? 0, $0.pid) < ($1.ports.first ?? 0, $1.pid) }
    }
}
