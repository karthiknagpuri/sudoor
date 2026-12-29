// StudioServices.swift — everything behind the Studio's Settings sheet:
// persisted config, git helpers, music control, "agent needs you"
// notifications, the read-only LAN view (Network → Allow remote access) and
// the MCP bridge that lets agents see the Studio (files, terminals, preview).

import AppKit
import Network
import UserNotifications
import AgentbarCore

// MARK: - Config

enum StudioTileKind: String, Codable, CaseIterable {
    case terminal, editor, preview, canvas, notes

    var title: String {
        switch self {
        case .terminal: return "Terminal"
        case .editor: return "Editor"
        case .preview: return "Preview"
        case .canvas: return "Canvas"
        case .notes: return "Notes"
        }
    }

    var symbol: String {
        switch self {
        case .terminal: return "apple.terminal"
        case .editor: return "chevron.left.forwardslash.chevron.right"
        case .preview: return "globe"
        case .canvas: return "pencil.tip.crop.circle"
        case .notes: return "note.text"
        }
    }
}

/// An agent pane as saved at quit, so it can be picked up again after a restart.
struct StudioSavedAgent: Codable {
    var name: String
    var role: String?
    var harness: String
    var cwd: String
    var worktree: String?
    var branch: String?
    var baseCommit: String?
    var task: String?
}

enum StudioLayout: String, Codable, CaseIterable {
    case classic, fibonacci, grid, columns, rows

    var title: String {
        switch self {
        case .classic: return "Classic"
        case .fibonacci: return "Fibonacci"
        case .grid: return "Grid 2x2"
        case .columns: return "Columns"
        case .rows: return "Rows"
        }
    }
}

struct StudioPin: Codable, Equatable {
    var name: String
    var url: String
}

struct StudioProjectState: Codable {
    var tiles: [StudioTileKind] = [.terminal, .editor, .preview]
    var layout: StudioLayout?
    var openFiles: [String] = []
    var activeFile: String?
    var previewTabs: [String] = []
    var activePreview: Int = 0
    var agents: [StudioSavedAgent] = []

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        agents = (try? c.decodeIfPresent([StudioSavedAgent].self, forKey: .agents)) ?? []
        tiles = (try? c.decodeIfPresent([StudioTileKind].self, forKey: .tiles)) ?? [.terminal, .editor, .preview]
        layout = try? c.decodeIfPresent(StudioLayout.self, forKey: .layout)
        openFiles = (try? c.decodeIfPresent([String].self, forKey: .openFiles)) ?? []
        activeFile = try? c.decodeIfPresent(String.self, forKey: .activeFile)
        previewTabs = (try? c.decodeIfPresent([String].self, forKey: .previewTabs)) ?? []
        activePreview = (try? c.decodeIfPresent(Int.self, forKey: .activePreview)) ?? 0
    }
}

struct StudioConfig: Codable {
    var lastProject: String?
    var pins: [StudioPin] = StudioConfig.defaultPins
    var projects: [String: StudioProjectState] = [:]
    // General
    var layout: StudioLayout = .classic
    /// 2 = classic Studio chrome; older files had Blueberry-style layouts saved per project.
    var uiVersion = 2
    var terminalFontSize: Double = 12
    var editorFontSize: Double = 12.5
    var showFileTree = true
    var canvasURL = "https://excalidraw.com"
    // Music
    var musicSpotify = true
    var musicAppleMusic = true
    // Network
    var remoteEnabled = false
    var remoteToken = ""
    var remotePort = 7799
    // Notifications
    var notificationsEnabled = true
    var notificationDelay: Double = 10
    // MCP
    var mcpEnabled = false
    /// Lets the Coordinator (via `agentbar --mcp`) start, message and stop agent panes.
    var agentControl = false

    static let defaultPins = [
        StudioPin(name: "GitHub", url: "https://github.com"),
        StudioPin(name: "Figma", url: "https://www.figma.com/files"),
        StudioPin(name: "Linear", url: "https://linear.app"),
        StudioPin(name: "Vercel", url: "https://vercel.com/dashboard"),
        StudioPin(name: "Supabase", url: "https://supabase.com/dashboard/projects"),
    ]

    static let path = ("~/.island/studio.json" as NSString).expandingTildeInPath

    init() {}

    // Every key optional so older studio.json files keep loading.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? def }
        lastProject = v(.lastProject, nil as String?)
        pins = v(.pins, Self.defaultPins)
        projects = v(.projects, [:])
        layout = v(.layout, .classic)
        uiVersion = v(.uiVersion, 1)
        if uiVersion < 2 {
            // Back to the original Studio arrangement once; layouts stay switchable.
            layout = .classic
            for k in projects.keys { projects[k]?.layout = nil }
            uiVersion = 2
        }
        terminalFontSize = v(.terminalFontSize, 12)
        editorFontSize = v(.editorFontSize, 12.5)
        showFileTree = v(.showFileTree, true)
        canvasURL = v(.canvasURL, "https://excalidraw.com")
        musicSpotify = v(.musicSpotify, true)
        musicAppleMusic = v(.musicAppleMusic, true)
        remoteEnabled = v(.remoteEnabled, false)
        remoteToken = v(.remoteToken, "")
        remotePort = v(.remotePort, 7799)
        notificationsEnabled = v(.notificationsEnabled, true)
        notificationDelay = v(.notificationDelay, 10)
        mcpEnabled = v(.mcpEnabled, false)
        agentControl = v(.agentControl, false)
    }

    static func load() -> StudioConfig {
        guard let data = FileManager.default.contents(atPath: path),
              let cfg = try? JSONDecoder().decode(StudioConfig.self, from: data) else { return StudioConfig() }
        return cfg
    }

    func save() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(self) else { return }
        try? data.write(to: URL(fileURLWithPath: Self.path), options: .atomic)
        chmod(Self.path, 0o600)
    }
}

// MARK: - Shortcuts (displayed in Settings, handled in StudioWindow)

struct StudioShortcut {
    let title: String
    let keys: [String]
}

enum StudioShortcuts {
    static let sections: [(String, [StudioShortcut])] = [
        ("Global", [
            .init(title: "Command Bar", keys: ["⌘", "K"]),
            .init(title: "File Search", keys: ["⌘", "P"]),
            .init(title: "Global Search", keys: ["Shift", "⌘", "F"]),
            .init(title: "Close Tab", keys: ["⌘", "W"]),
            .init(title: "Close All Panels", keys: ["Ctrl", "⎋"]),
            .init(title: "Focus Mode", keys: ["⌘", "."]),
            .init(title: "Focus ← Panel", keys: ["Ctrl", "⌘", "←"]),
            .init(title: "Focus → Panel", keys: ["Ctrl", "⌘", "→"]),
            .init(title: "Focus ↑ Panel", keys: ["Ctrl", "⌘", "↑"]),
            .init(title: "Focus ↓ Panel", keys: ["Ctrl", "⌘", "↓"]),
            .init(title: "Toggle Terminal", keys: ["Ctrl", "1"]),
            .init(title: "Toggle Editor", keys: ["Ctrl", "2"]),
            .init(title: "Toggle Preview", keys: ["Ctrl", "3"]),
            .init(title: "Toggle Canvas", keys: ["Ctrl", "4"]),
            .init(title: "Worktree 1", keys: ["Ctrl", "Shift", "1"]),
            .init(title: "Worktree 2", keys: ["Ctrl", "Shift", "2"]),
            .init(title: "Worktree 3", keys: ["Ctrl", "Shift", "3"]),
            .init(title: "New Worktree", keys: ["Ctrl", "Shift", "N"]),
            .init(title: "Previous Tab", keys: ["Alt", "⌘", "←"]),
            .init(title: "Next Tab", keys: ["Alt", "⌘", "→"]),
            .init(title: "Settings", keys: ["⌘", ","]),
            .init(title: "Open / Close Studio (anywhere)", keys: ["Alt", "⌘", "J"]),
        ]),
        ("Editor", [
            .init(title: "New File", keys: ["⌘", "N"]),
            .init(title: "Save File", keys: ["⌘", "S"]),
            .init(title: "Find", keys: ["⌘", "F"]),
        ]),
        ("Terminal", [
            .init(title: "New Terminal", keys: ["⌘", "T"]),
            .init(title: "Delete to Line Start", keys: ["⌘", "⌫"]),
            .init(title: "Delete Word", keys: ["Alt", "⌫"]),
            .init(title: "Delete to Line End", keys: ["⌘", "⌦"]),
            .init(title: "Delete Word Forward", keys: ["Alt", "⌦"]),
            .init(title: "Jump to Line Start", keys: ["⌘", "←"]),
            .init(title: "Jump to Line End", keys: ["⌘", "→"]),
            .init(title: "Jump Word Left", keys: ["Alt", "←"]),
            .init(title: "Jump Word Right", keys: ["Alt", "→"]),
        ]),
        ("Preview", [
            .init(title: "Reload Preview", keys: ["⌘", "R"]),
            .init(title: "Toggle DevTools", keys: ["Alt", "⌘", "I"]),
        ]),
    ]
}

// MARK: - Shell helpers

enum StudioShell {
    /// Runs a binary (no shell, so arguments are never interpreted).
    static func run(_ exe: String, _ args: [String], cwd: String? = nil) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        guard (try? p.run()) != nil else { return (-1, "") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func git(_ path: String, _ args: [String]) -> (status: Int32, out: String) {
        run("/usr/bin/git", ["-C", path] + args)
    }

    static func async<T>(_ work: @escaping () -> T, _ done: @escaping (T) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let v = work()
            DispatchQueue.main.async { done(v) }
        }
    }

    static func branch(_ path: String) -> String? {
        let r = git(path, ["rev-parse", "--abbrev-ref", "HEAD"])
        return r.status == 0 ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    /// Changed paths (relative to the repo root) from `git status`.
    static func changes(_ path: String) -> [String] {
        let r = git(path, ["status", "--porcelain", "-uall"])
        guard r.status == 0 else { return [] }
        return r.out.split(separator: "\n").compactMap { line in
            guard line.count > 3 else { return nil }
            var p = String(line.dropFirst(3))
            if let arrow = p.range(of: " -> ") { p = String(p[arrow.upperBound...]) }
            return p.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
    }

    static func repoRoot(_ path: String) -> String? {
        let r = git(path, ["rev-parse", "--show-toplevel"])
        return r.status == 0 ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    /// Worktrees of the repo containing `path`: (path, branch).
    static func worktrees(_ path: String) -> [(path: String, branch: String)] {
        let r = git(path, ["worktree", "list", "--porcelain"])
        guard r.status == 0 else { return [] }
        var out: [(String, String)] = []
        var cur: String?
        for line in r.out.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") { cur = String(line.dropFirst(9)) }
            else if line.hasPrefix("branch "), let c = cur {
                out.append((c, String(line.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "")))
                cur = nil
            } else if line == "detached", let c = cur { out.append((c, "detached")); cur = nil }
        }
        return out
    }

    /// Strips ANSI/OSC escapes and carriage-return redraws from terminal output.
    static func plainText(_ raw: String) -> String {
        var s = raw
        for pattern in ["\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)", "\u{1B}\\[[0-?]*[ -/]*[@-~]", "\u{1B}[@-Z\\\\-_]", "[\u{00}-\u{08}\u{0B}\u{0C}\u{0E}-\u{1F}\u{7F}]"] {
            s = s.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return s.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let parts = line.split(separator: "\r", omittingEmptySubsequences: false)
            return String(parts.last(where: { !$0.isEmpty }) ?? "")
        }.joined(separator: "\n")
    }
}

// MARK: - Music

final class StudioMusic {
    struct NowPlaying: Equatable { let app: String; let track: String; let artist: String; let playing: Bool }

    private(set) var now: NowPlaying?
    var onChange: ((NowPlaying?) -> Void)?
    var spotify = true
    var appleMusic = true
    private var timer: Timer?
    private let queue = DispatchQueue(label: "studio.music")

    private static let players: [(name: String, bundle: String)] = [
        ("Spotify", "com.spotify.client"), ("Music", "com.apple.Music"),
    ]

    func start() {
        guard timer == nil else { return }
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.poll() }
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// Only asks players that are already running, so polling never
    /// launches Spotify or Music.
    private func enabledRunning() -> [String] {
        Self.players.filter { p in
            (p.name == "Spotify" ? spotify : appleMusic)
                && !NSRunningApplication.runningApplications(withBundleIdentifier: p.bundle).isEmpty
        }.map(\.name)
    }

    private func poll() {
        let apps = enabledRunning()
        guard !apps.isEmpty else { update(nil); return }
        queue.async { [weak self] in
            var found: NowPlaying?
            for app in apps {
                let script = """
                tell application "\(app)"
                  if player state is playing or player state is paused then
                    return (player state as string) & "\t" & (name of current track) & "\t" & (artist of current track)
                  end if
                end tell
                return ""
                """
                let r = StudioShell.run("/usr/bin/osascript", ["-e", script])
                let parts = r.out.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
                if r.status == 0, parts.count == 3 {
                    let np = NowPlaying(app: app, track: parts[1], artist: parts[2], playing: parts[0] == "playing")
                    if np.playing || found == nil { found = np }
                    if np.playing { break }
                }
            }
            DispatchQueue.main.async { self?.update(found) }
        }
    }

    private func update(_ np: NowPlaying?) {
        guard np != now else { return }
        now = np
        onChange?(np)
    }

    func command(_ verb: String) {
        guard let app = now?.app else { return }
        queue.async { [weak self] in
            _ = StudioShell.run("/usr/bin/osascript", ["-e", "tell application \"\(app)\" to \(verb)"])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.poll() }
        }
    }
}

// MARK: - Notifications

enum StudioNotify {
    static let projectKey = "studioProject"
    static let terminalKey = "studioTerminal"
    /// Set by the Studio; SubscriptionNotifier (the center's delegate) routes
    /// clicks on Studio notifications here.
    static var onOpen: ((String, Int) -> Void)?

    static var available: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app") }

    static func requestAuth() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String, project: String, terminal: Int) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        c.userInfo = [projectKey: project, terminalKey: terminal]
        let req = UNNotificationRequest(identifier: "studio-\(project)-\(terminal)", content: c, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    /// Returns true when the response belonged to the Studio.
    static func handle(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let p = userInfo[projectKey] as? String else { return false }
        let t = userInfo[terminalKey] as? Int ?? 0
        DispatchQueue.main.async { onOpen?(p, t) }
        return true
    }
}

// MARK: - Snapshot (shared by the LAN view and the MCP bridge)

struct StudioSnapshot: Codable {
    struct Term: Codable { let index: Int; let title: String; let running: Bool; let output: String }
    struct Proj: Codable {
        let name: String
        let path: String
        let branch: String?
        let openFiles: [String]
        let dirtyFiles: [String]
        let activeFile: String?
        let previewURL: String?
        let previewTabs: [String]
        let terminals: [Term]
    }
    let updated: Double
    let activeProject: String?
    let projects: [Proj]

    static let path = ("~/.island/studio-state.json" as NSString).expandingTildeInPath

    func write() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: URL(fileURLWithPath: Self.path), options: .atomic)
        chmod(Self.path, 0o600)
    }

    static func read() -> StudioSnapshot? {
        guard let d = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(StudioSnapshot.self, from: d)
    }

    static func remove() { try? FileManager.default.removeItem(atPath: path) }
}

// MARK: - Remote access (read-only LAN page)

final class StudioRemoteServer {
    var snapshot: (() -> StudioSnapshot)?
    private var listener: NWListener?
    private(set) var port: Int = 7799
    private(set) var token = ""
    var isRunning: Bool { listener != nil }

    static func newToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func start(port: Int, token: String) {
        stop()
        self.port = port
        self.token = token
        guard let p = NWEndpoint.Port(rawValue: UInt16(port)), let l = try? NWListener(using: .tcp, on: p) else { return }
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.start(queue: .main)
        listener = l
    }

    func stop() { listener?.cancel(); listener = nil }

    /// LAN URLs for this Mac (IPv4 on active interfaces).
    func urls() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = ptr.pointee
            guard let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  (a.ifa_flags & UInt32(IFF_UP)) != 0, (a.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append("http://\(String(cString: host)):\(port)/\(token)")
            }
        }
        return out
    }

    private func serve(_ c: NWConnection) {
        c.start(queue: .main)
        c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else { c.cancel(); return }
            let path = req.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let (status, type, body) = self.route(path)
            var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            head += "Cache-Control: no-store\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
        }
    }

    /// Constant-time token check; every route lives under /<token>.
    private func authorized(_ candidate: Substring) -> Bool {
        let a = Array(candidate.utf8), b = Array(token.utf8)
        guard !b.isEmpty, a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    private func route(_ path: String) -> (String, String, Data) {
        let parts = path.split(separator: "/", maxSplits: 1)
        guard let first = parts.first, authorized(first) else {
            return ("404 Not Found", "text/plain", Data("Not found".utf8))
        }
        if parts.count > 1, parts[1] == "state.json" {
            let snap = snapshot?() ?? StudioSnapshot(updated: Date().timeIntervalSince1970, activeProject: nil, projects: [])
            return ("200 OK", "application/json", (try? JSONEncoder().encode(snap)) ?? Data())
        }
        return ("200 OK", "text/html; charset=utf-8", Data(Self.page.utf8))
    }

    private static let page = """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Agentbar Studio</title><style>
    body{margin:0;background:#0e0f13;color:#e4e6ee;font:14px -apple-system,system-ui,sans-serif}
    header{padding:14px 16px;border-bottom:1px solid #22242c;display:flex;gap:8px;align-items:center}
    header b{font-size:16px}.muted{color:#8a8fa3;font-size:12px}
    .proj{margin:12px 16px;border:1px solid #22242c;border-radius:12px;overflow:hidden;background:#15161c}
    .proj h2{font-size:15px;margin:0;padding:12px 14px;border-bottom:1px solid #22242c}
    .term{border-top:1px solid #22242c}.term h3{margin:0;padding:8px 14px;font-size:12px;color:#a9adc1}
    pre{margin:0;padding:10px 14px;background:#0b0c10;color:#d7dae5;font:12px/1.45 ui-monospace,Menlo,monospace;
    white-space:pre-wrap;word-break:break-word;max-height:50vh;overflow:auto}
    .dot{display:inline-block;width:7px;height:7px;border-radius:50%;background:#3fb950;margin-right:6px}
    .off{background:#6e7681}</style></head><body>
    <header><b>🫐 Agentbar Studio</b><span class="muted" id="u">connecting…</span></header><div id="app"></div>
    <script>
    const base=location.pathname.replace(/\\/$/,'');
    const esc=s=>String(s??'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
    async function tick(){try{const r=await fetch(base+'/state.json',{cache:'no-store'});const s=await r.json();
    document.getElementById('u').textContent='read-only · updated '+new Date(s.updated*1000).toLocaleTimeString();
    document.getElementById('app').innerHTML=s.projects.map(p=>`<div class="proj"><h2>${esc(p.name)}
    <span class="muted">${esc(p.branch||'')} ${p.previewURL?'· '+esc(p.previewURL):''}</span></h2>
    ${p.terminals.map(t=>`<div class="term"><h3><span class="dot ${t.running?'':'off'}"></span>${esc(t.title)}</h3>
    <pre>${esc(t.output.split('\\n').slice(-80).join('\\n'))}</pre></div>`).join('')}</div>`).join('')
    ||'<p class="muted" style="padding:16px">No open projects.</p>';}catch(e){document.getElementById('u').textContent='offline';}}
    tick();setInterval(tick,2000);
    </script></body></html>
    """
}

// MARK: - Site icons (real brand logos for pinned apps)

/// Fetches a site's own app icon (apple-touch-icon, else its largest PNG
/// icon, else favicon.ico) straight from that site, caches it under
/// ~/.island/icons, and hands back a rounded 16pt image. No third-party
/// favicon service is involved.
@MainActor
enum StudioSiteIcons {
    private static var memory: [String: NSImage] = [:]
    private static var loading: Set<String> = []
    private static let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".island/icons", isDirectory: true)

    /// Cached icon for the URL's host, or nil (and a fetch starts; `done`
    /// fires on the main thread once it lands).
    static func icon(for urlString: String, done: @escaping () -> Void) -> NSImage? {
        guard let url = URL(string: urlString), let host = url.host?.lowercased(), let scheme = url.scheme else { return nil }
        if let img = memory[host] { return img }
        let file = dir.appendingPathComponent(host + ".png")
        if let data = try? Data(contentsOf: file), let img = rounded(data) { memory[host] = img; return img }
        guard !loading.contains(host) else { return nil }
        loading.insert(host)
        Task.detached {
            let data = await fetchIcon(origin: URL(string: "\(scheme)://\(host)/")!)
            await MainActor.run {
                loading.remove(host)
                guard let data, let img = rounded(data) else { return }
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? data.write(to: file)
                memory[host] = img
                done()
            }
        }
        return nil
    }

    private nonisolated static func fetchIcon(origin: URL) async -> Data? {
        var candidates: [URL] = []
        if let html = await get(origin).flatMap({ String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .isoLatin1) }) {
            candidates += parseIconLinks(html, base: origin)
        }
        candidates += ["apple-touch-icon.png", "favicon.ico"].compactMap { URL(string: $0, relativeTo: origin)?.absoluteURL }
        var seen = Set<String>()
        for c in candidates where seen.insert(c.absoluteString).inserted {
            if let d = await get(c), let img = NSImage(data: d), img.isValid, img.size.width >= 16 { return d }
        }
        return nil
    }

    /// Ordered best-first: apple-touch-icon, then PNG icons by declared size.
    private nonisolated static func parseIconLinks(_ html: String, base: URL) -> [URL] {
        guard let tagRe = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: .caseInsensitive) else { return [] }
        func attr(_ name: String, _ tag: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: "\\b\(name)\\s*=\\s*[\"']([^\"']*)[\"']", options: .caseInsensitive),
                  let m = re.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)),
                  let r = Range(m.range(at: 1), in: tag) else { return nil }
            return String(tag[r])
        }
        var scored: [(Int, URL)] = []
        for m in tagRe.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let r = Range(m.range, in: html) else { continue }
            let tag = String(html[r])
            guard let rel = attr("rel", tag)?.lowercased(), rel.contains("icon"), !rel.contains("mask"),
                  let href = attr("href", tag)?.replacingOccurrences(of: "&amp;", with: "&"),
                  let url = URL(string: href, relativeTo: base)?.absoluteURL else { continue }
            let lower = href.lowercased()
            if lower.contains(".svg") || (attr("type", tag) ?? "").contains("svg") { continue }
            let size = Int((attr("sizes", tag) ?? "").split(separator: "x").first ?? "") ?? 32
            let bonus = rel.contains("apple-touch") ? 10_000 : 0
            scored.append((bonus + min(size, 512), url))
        }
        return scored.sorted { $0.0 > $1.0 }.map(\.1)
    }

    private nonisolated static func get(_ url: URL) async -> Data? {
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue("Mozilla/5.0 (Macintosh) AppleWebKit/605.1.15 Agentbar", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode), data.count < 2_000_000 else { return nil }
        return data
    }

    private static func rounded(_ data: Data) -> NSImage? {
        guard let src = NSImage(data: data), src.isValid else { return nil }
        let side: CGFloat = 16
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
            NSBezierPath(roundedRect: r, xRadius: side * 0.24, yRadius: side * 0.24).addClip()
            src.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        img.isTemplate = false
        return img
    }
}
