// StudioWindow.swift — Agentbar Studio: a project window for agent work.
//
//  ┌──────────────┬ project ⎇ main ─ ⌕ Search ⌘K  Claude  Codex  ▤▤▤▤ ◎ ▦ ⚙ ┐
//  │ Agentbar     │ EDITOR  files │ code      │ PREVIEW  :5173 ✕  github ✕  │
//  │ PROJECTS     │               │           │                              │
//  │  • project 2 ├───────────────┴───────────┴──────────────────────────────┤
//  │ PINNED       │ TERMINAL  zsh ✕  Claude ✕  +                             │
//  │ SERVERS      │                                                          │
//  └──────────────┴──────────────────────────────────────────────────────────┘
//
//  - Sidebar: projects (running-terminal counts), worktrees, pinned web
//    apps and localhost servers.
//  - Panes (terminal, editor, preview, canvas) each have their own tab strip.
//    Classic layout (editor + preview over terminal) plus Fibonacci, Grid 2x2,
//    Columns and Rows from the layout button.
//  - Focus mode (⌘.) blurs everything except the pane you are working in.
//  - ⌘K / ⌘P / ⇧⌘F command bar, ⌘, settings (StudioSettings.swift).
//  - Terminals are SwiftTerm PTYs started in the project with
//    TERM_PROGRAM=Agentbar; agent tabs notify when they go quiet.
//  - Each project keeps its own terminals, open files (with unsaved edits),
//    preview tabs, visible panes and layout; saved in ~/.island/studio.json.

import AppKit
import WebKit
import AgentbarCore

final class StudioWindowController: NSObject, NSWindowDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate,
                                    NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate,
                                    NSTextViewDelegate, WKNavigationDelegate, WKUIDelegate, StudioSettingsHost {

    // Wired by main.swift
    var projectsProvider: (() -> [(name: String, path: String)])?
    var serversProvider: (() -> [(port: Int, command: String, pid: pid_t, cwd: String?)])?
    var stopServer: ((pid_t) -> Void)?
    var refreshServers: (() -> Void)?
    var addProject: (() -> Void)?
    var registerProject: ((String) -> Void)?

    var cfg = StudioConfig.load()
    var window: NSWindow?
    var sessions: [String: ProjectSession] = [:]
    var current: ProjectSession?
    var focusedKind: StudioTileKind = .terminal
    var focusMode = false

    // Chrome
    let titleButton = NSButton(title: "", target: nil, action: nil)
    var branchStatus: NSButton!
    var termStatus: NSButton!
    var serverStatus: NSButton!
    var layoutStatus: NSButton!
    var musicButton: NSButton!
    var focusButton: NSButton!
    var paneButtons: [StudioTileKind: NSButton] = [:]
    var sideView: NSView!
    var rootSplit: NSSplitView!
    enum SidebarMode { case files, projects }
    var sidebarMode: SidebarMode = .files
    let sidebarTitle = NSTextField(labelWithString: "")
    var filesScroll: NSScrollView!
    var projectsScroll: NSScrollView!
    var filesTab: NSButton!
    var projectsTab: NSButton!
    var flowBackdrops: [NSWindow] = []
    let sidebar = NSTableView()
    var sidebarItems: [SidebarItem] = []
    let tileHost = NSView()
    let emptyState = NSStackView()

    // Tiles
    var tiles: [StudioTileKind: StudioTileView] = [:]

    // Terminal tile
    let termHost = NSView()

    // Editor tile
    let fileTree = NSOutlineView()
    var textView: NSTextView!
    let editorEmpty = NSTextField(labelWithString: "Open a file from the Explorer or press ⌘P")
    var highlightWork: DispatchWorkItem?
    var loadingDoc = false

    // Preview tile
    let webHost = NSView()
    let urlField = NSTextField()
    let processPool = WKProcessPool()
    var titleObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]

    // Canvas tile
    var canvasView: WKWebView?

    // Notes tile
    var notesView: NSTextView!
    var notesSave: DispatchWorkItem?

    // Agent pane controls (terminal tile header) + status bar usage
    var termPause: NSButton!
    var termStop: NSButton!
    var termReplay: NSButton!
    var usageStatus: NSButton!

    // Services
    lazy var commandBar = StudioCommandBar()
    let settings = StudioSettingsController()
    let music = StudioMusic()
    let remote = StudioRemoteServer()
    var keyMonitor: Any?
    var mouseMonitor: Any?
    var tickTimer: Timer?
    var lastAgentSignature = ""
    var savedMainMenu: NSMenu?

    var isVisible: Bool { window?.isVisible ?? false }
    var config: StudioConfig { cfg }
    var currentProjectPath: String? { current?.path }
    var tickCount = 0
}
