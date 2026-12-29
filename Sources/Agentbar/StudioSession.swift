import AppKit
import SwiftTerm
import WebKit
import AgentbarCore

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

/// One listening port of a local dev server.
struct StudioServer {
    let port: Int
    let command: String
    let pid: pid_t
    let cwd: String?
}
