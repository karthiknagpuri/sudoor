// island-menubar.swift — IslandBar menu bar agent (monochrome rocket).
//
// Shows a 🚀 in the menu bar with a blinking dot when a terminal is waiting on
// a permission prompt, a live "Requesting now" list, recent history, a handled
// counter, a "Show requesting terminal" toggle, and "Start at login".
//
// State lives in ~/.island/config.json (atomic, flock-protected so the hook
// and this app never corrupt it). Built into IslandBar.app — see build-app.sh.

import AppKit
import ServiceManagement
import Darwin
import WebKit
import Carbon.HIToolbox
import AgentbarCore

struct Req  { let term: String; let project: String; let cwd: String; let tool: String; let detail: String; let risk: String; let time: Double }
struct Hist { let agent: String; let term: String; let project: String; let cwd: String; let tool: String; let detail: String; let outcome: String; let risk: String; let ruleId: String; let gitBase: String; let time: Double }
struct Workspace { let name: String; let path: String; let lastSeen: Double }
struct Bookmark { let name: String; let url: String }

// A single bookmark icon in the horizontal strip. Clicking opens it; hovering
// reveals a red minus badge (top-right) to remove it.
final class BookmarkCell: NSView {
    private let onOpen: () -> Void
    private let onRemove: () -> Void
    private let removable: Bool
    private let removeButton = NSButton()

    init(frame: NSRect, icon: NSImage?, name: String, removable: Bool = true,
         onOpen: @escaping () -> Void, onRemove: @escaping () -> Void = {}) {
        self.onOpen = onOpen
        self.onRemove = onRemove
        self.removable = removable
        super.init(frame: frame)

        let iconButton = NSButton(frame: bounds)
        iconButton.isBordered = false
        iconButton.bezelStyle = .shadowlessSquare
        iconButton.imageScaling = .scaleProportionallyDown
        iconButton.image = icon
        iconButton.toolTip = name
        iconButton.target = self
        iconButton.action = #selector(openTapped)
        iconButton.autoresizingMask = [.width, .height]
        iconButton.setAccessibilityLabel(name)   // icon-only: VoiceOver needs the name
        addSubview(iconButton)

        guard removable else { return }   // the "+" add cell has no remove badge
        let d: CGFloat = 15
        removeButton.frame = NSRect(x: bounds.maxX - d, y: bounds.maxY - d, width: d, height: d)
        removeButton.isBordered = false
        removeButton.bezelStyle = .shadowlessSquare
        removeButton.image = BookmarkCell.minusBadge(d)
        removeButton.toolTip = "Remove \(name)"
        removeButton.target = self
        removeButton.action = #selector(removeTapped)
        removeButton.isHidden = true
        removeButton.setAccessibilityLabel("Remove \(name)")
        addSubview(removeButton)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Hover is not the only path to remove: right-click offers it too, for
    // trackpad-averse and accessibility users.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard removable else { return nil }
        let m = NSMenu()
        let item = NSMenuItem(title: "Remove Bookmark", action: #selector(removeTapped), keyEquivalent: "")
        item.target = self
        m.addItem(item)
        return m
    }

    func setRemoveVisible(_ visible: Bool) {
        guard removable else { return }
        if removeButton.isHidden == visible { removeButton.isHidden = !visible }
    }

    @objc private func openTapped() { onOpen() }
    @objc private func removeTapped() { onRemove() }

    private static func minusBadge(_ d: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: d, height: d))
        img.lockFocus()
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: d, height: d)).fill()
        let bar = NSBezierPath()
        bar.lineWidth = 1.6
        bar.move(to: NSPoint(x: d * 0.28, y: d * 0.5))
        bar.line(to: NSPoint(x: d * 0.72, y: d * 0.5))
        NSColor.white.setStroke()
        bar.stroke()
        img.unlockFocus()
        img.isTemplate = false
        return img
    }
}

// Horizontal container for bookmark cells. Toggles each cell's remove badge on
// hover via an NSTrackingArea — no polling. Menu tracking runs as a mouse-drag
// session, so the area needs `.enabledDuringMouseDrag` (and `.activeAlways`,
// since the menu can be open while the app is inactive) for events to fire.
final class BookmarkBarView: NSView {
    var cells: [BookmarkCell] = []

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .enabledDuringMouseDrag],
            owner: self))
    }

    override func mouseEntered(with event: NSEvent) { updateHover(event) }
    override func mouseMoved(with event: NSEvent) { updateHover(event) }
    override func mouseExited(with event: NSEvent) {
        for cell in cells { cell.setRemoveVisible(false) }
    }

    private func updateHover(_ event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        for cell in cells { cell.setRemoveVisible(cell.frame.contains(local)) }
    }
}
struct ReviewRow { let oldNumber: Int?; let newNumber: Int?; let oldText: String?; let newText: String?; let kind: String }
struct ReviewHunk { let header: String; let rows: [ReviewRow] }
struct ReviewFile { let path: String; let additions: Int; let deletions: Int; let hunks: [ReviewHunk] }


/// Extracts the <title> of each <entry> from an arXiv Atom feed (skips the
/// feed-level title, which is the query echo, not a paper).
final class ArxivTitleParser: NSObject, XMLParserDelegate {
    private(set) var titles: [String] = []
    private var inEntry = false, inTitle = false, buf = ""
    func parser(_ p: XMLParser, didStartElement el: String, namespaceURI: String?,
                qualifiedName q: String?, attributes: [String: String]) {
        if el == "entry" { inEntry = true }
        else if el == "title", inEntry { inTitle = true; buf = "" }
    }
    func parser(_ p: XMLParser, foundCharacters s: String) { if inTitle { buf += s } }
    func parser(_ p: XMLParser, didEndElement el: String, namespaceURI: String?, qualifiedName q: String?) {
        if el == "title", inTitle {
            let t = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            if !t.isEmpty { titles.append(t) }
            inTitle = false
        } else if el == "entry" { inEntry = false }
    }
}

/// Minimal SVG path data → NSBezierPath. Supports M/m L/l H/h V/v C/c A/a Z/z —
/// enough to render bundled-free vector glyphs (e.g. the GitHub octocat mark).
final class SVGPathParser {
    private let t: [Character]; private var i = 0
    private var cur = NSPoint.zero; private var start = NSPoint.zero
    private let path = NSBezierPath()
    init(_ d: String) { t = Array(d) }

    private func skipSep() { while i < t.count, " ,\n\t".contains(t[i]) { i += 1 } }
    private func num() -> CGFloat {
        skipSep(); var s = ""
        if i < t.count, t[i] == "-" || t[i] == "+" { s.append(t[i]); i += 1 }
        var dot = false
        while i < t.count {
            let c = t[i]
            if c.isNumber { s.append(c); i += 1 }
            else if c == "." && !dot { dot = true; s.append(c); i += 1 }
            else { break }
        }
        return CGFloat(Double(s) ?? 0)
    }
    private func flag() -> Bool { skipSep(); let f = i < t.count && t[i] == "1"; if i < t.count { i += 1 }; return f }

    func build() -> NSBezierPath {
        var cmd: Character = " "
        while i < t.count {
            skipSep(); if i >= t.count { break }
            if t[i].isLetter { cmd = t[i]; i += 1 }
            switch cmd {
            case "M": cur = NSPoint(x: num(), y: num()); path.move(to: cur); start = cur; cmd = "L"
            case "m": cur = NSPoint(x: cur.x + num(), y: cur.y + num()); path.move(to: cur); start = cur; cmd = "l"
            case "L": cur = NSPoint(x: num(), y: num()); path.line(to: cur)
            case "l": cur = NSPoint(x: cur.x + num(), y: cur.y + num()); path.line(to: cur)
            case "H": cur = NSPoint(x: num(), y: cur.y); path.line(to: cur)
            case "h": cur = NSPoint(x: cur.x + num(), y: cur.y); path.line(to: cur)
            case "V": cur = NSPoint(x: cur.x, y: num()); path.line(to: cur)
            case "v": cur = NSPoint(x: cur.x, y: cur.y + num()); path.line(to: cur)
            case "C":
                let c1 = NSPoint(x: num(), y: num()), c2 = NSPoint(x: num(), y: num())
                cur = NSPoint(x: num(), y: num()); path.curve(to: cur, controlPoint1: c1, controlPoint2: c2)
            case "c":
                let c1 = NSPoint(x: cur.x + num(), y: cur.y + num()), c2 = NSPoint(x: cur.x + num(), y: cur.y + num())
                let e = NSPoint(x: cur.x + num(), y: cur.y + num()); path.curve(to: e, controlPoint1: c1, controlPoint2: c2); cur = e
            case "A", "a":
                let rx = num(), ry = num(); _ = num(); let large = flag(), sweep = flag()
                let end = cmd == "A" ? NSPoint(x: num(), y: num()) : NSPoint(x: cur.x + num(), y: cur.y + num())
                arc(to: end, rx: rx, ry: ry, large: large, sweep: sweep); cur = end
            case "Z", "z": path.close(); cur = start
            default: i += 1
            }
        }
        return path
    }

    // Endpoint-parameterized arc → small line segments (ample at icon scale).
    private func arc(to end: NSPoint, rx: CGFloat, ry: CGFloat, large: Bool, sweep: Bool) {
        guard rx > 0, ry > 0 else { path.line(to: end); return }
        let x1 = cur.x, y1 = cur.y
        let px = (x1 - end.x) / 2, py = (y1 - end.y) / 2
        var rxa = abs(rx), rya = abs(ry)
        let l = (px*px)/(rxa*rxa) + (py*py)/(rya*rya)
        if l > 1 { let s = sqrt(l); rxa *= s; rya *= s }
        let sign: CGFloat = (large != sweep) ? 1 : -1
        let numr = max(0, rxa*rxa*rya*rya - rxa*rxa*py*py - rya*rya*px*px)
        let den = rxa*rxa*py*py + rya*rya*px*px
        let co = sign * sqrt(numr / max(den, 1e-9))
        let cxp = co * rxa * py / rya, cyp = -co * rya * px / rxa
        let cx = cxp + (x1 + end.x)/2, cy = cyp + (y1 + end.y)/2
        func ang(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let dd = sqrt((ux*ux+uy*uy)*(vx*vx+vy*vy))
            var a = acos(max(-1, min(1, (ux*vx+uy*vy)/dd)))
            if ux*vy - uy*vx < 0 { a = -a }; return a
        }
        let theta1 = ang(1, 0, (px-cxp)/rxa, (py-cyp)/rya)
        var dtheta = ang((px-cxp)/rxa, (py-cyp)/rya, (-px-cxp)/rxa, (-py-cyp)/rya)
        if !sweep && dtheta > 0 { dtheta -= 2 * .pi }
        if sweep && dtheta < 0 { dtheta += 2 * .pi }
        let steps = max(8, Int(abs(dtheta) / (.pi/16)))
        for s in 1...steps {
            let th = theta1 + dtheta * CGFloat(s)/CGFloat(steps)
            path.line(to: NSPoint(x: cx + rxa*cos(th), y: cy + rya*sin(th)))
        }
    }
}

/// The "Workspaces" menu row with inline quick-action buttons (＋ add, GitHub
/// clone, ▶ terminal) and a disclosure chevron beside the label. The native
/// submenu (the workspace list) still opens on hover. Mirrors the system's blue
/// selection via `menu(_:willHighlight:)` from the menu delegate — event-driven
/// (covers keyboard navigation too), no polling.
final class WorkspacesRowView: NSView {
    private let titleField = NSTextField(labelWithString: "Workspaces")
    private let folderView = NSImageView()
    private let chevron = NSImageView()
    private let addButton = NSButton()
    private let cloneButton = NSButton()
    private let terminalButton = NSButton()
    private let onAdd: () -> Void
    private let onClone: () -> Void
    private let onTerminal: () -> Void
    private var highlighted = false

    init(width: CGFloat, folder: NSImage?, add: NSImage?, github: NSImage, play: NSImage?, chevron chevronImg: NSImage?,
         onAdd: @escaping () -> Void, onClone: @escaping () -> Void, onTerminal: @escaping () -> Void) {
        self.onAdd = onAdd; self.onClone = onClone; self.onTerminal = onTerminal
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 26))

        folderView.image = folder
        folderView.imageScaling = .scaleProportionallyDown
        folderView.frame = NSRect(x: 14, y: 5, width: 16, height: 16)
        addSubview(folderView)

        titleField.font = .systemFont(ofSize: 14, weight: .regular)
        titleField.frame = NSRect(x: 36, y: 4, width: 150, height: 18)
        addSubview(titleField)

        chevron.image = chevronImg
        chevron.imageScaling = .scaleProportionallyDown
        chevron.frame = NSRect(x: width - 22, y: 6, width: 12, height: 14)
        addSubview(chevron)

        // 24pt-wide targets on a 30pt pitch — sub-24pt buttons in a hover row
        // are hard to hit before the submenu drops over them.
        configure(cloneButton, image: github, x: width - 24 - 30, action: #selector(cloneTapped), tip: "Clone Repository…")
        configure(terminalButton, image: play, x: width - 24 - 30 - 30, action: #selector(terminalTapped), tip: "Open Terminal")
        configure(addButton, image: add, x: width - 24 - 30 - 30 - 30, action: #selector(addTapped), tip: "Add Workspace…")
        applyColors()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configure(_ b: NSButton, image: NSImage?, x: CGFloat, action: Selector, tip: String) {
        b.image = image; b.isBordered = false; b.bezelStyle = .shadowlessSquare
        b.imagePosition = .imageOnly; b.imageScaling = .scaleProportionallyDown
        b.frame = NSRect(x: x, y: 2, width: 24, height: 22)
        b.target = self; b.action = action; b.toolTip = tip
        b.setAccessibilityLabel(tip)   // icon-only: VoiceOver needs the name
        addSubview(b)
    }

    @objc private func addTapped() { onAdd() }
    @objc private func cloneTapped() { onClone() }
    @objc private func terminalTapped() { onTerminal() }

    func setHighlighted(_ h: Bool) {
        if h != highlighted { highlighted = h; applyColors(); needsDisplay = true }
    }

    private func applyColors() {
        let fg: NSColor = highlighted ? .selectedMenuItemTextColor : .labelColor
        titleField.textColor = fg
        let dim: NSColor = highlighted ? .selectedMenuItemTextColor : .secondaryLabelColor
        if #available(macOS 10.14, *) {
            folderView.contentTintColor = fg
            chevron.contentTintColor = highlighted ? .selectedMenuItemTextColor : .tertiaryLabelColor
            addButton.contentTintColor = dim
            cloneButton.contentTintColor = dim
            terminalButton.contentTintColor = dim
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}

final class MenuBarDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    let monitor = AgentMonitor()
    var timer: Timer?
    let islandPath  = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("island-prompt").path ?? ("~/IslandPrompt/island-prompt" as NSString).expandingTildeInPath
    let islandDir   = ("~/.island" as NSString).expandingTildeInPath
    let pendingDir  = ("~/.island/pending" as NSString).expandingTildeInPath
    let historyFile = ("~/.island/history.jsonl" as NSString).expandingTildeInPath
    let workspacesFile = ("~/.island/workspaces.json" as NSString).expandingTildeInPath
    let bookmarksFile  = ("~/.island/bookmarks.json" as NSString).expandingTildeInPath
    let bookmarkIconsDir = ("~/.island/bookmark-icons" as NSString).expandingTildeInPath
    var fetchingIcons = Set<String>()   // hosts with an in-flight favicon download
    var failedIcons: [String: Date] = [:]   // host -> last failed attempt (backoff)
    var lastContribFailure: Date?           // backoff for the GitHub heatmap fetch
    let contributionsFile = ("~/.island/contributions.json" as NSString).expandingTildeInPath
    var fetchingContrib = false
    var contributionsFetchFailed = false   // drives the "check gh auth" hint row
    let twitterFile = ("~/.island/twitter.json" as NSString).expandingTildeInPath
    var fetchingTwitter = false
    let claudeSettingsFile = ("~/.claude/settings.json" as NSString).expandingTildeInPath
    var fetchingResearch = false
    let dinoBannerFile = ("~/.island/dino-banner.sh" as NSString).expandingTildeInPath
    let usageFile = ("~/.island/usage.json" as NSString).expandingTildeInPath
    var computingUsage = false
    /// Serial, background-QoS queue that owns `usageIndex`.
    let usageQueue = DispatchQueue(label: "agentbar.usage", qos: .background)
    lazy var usageIndex = TranscriptUsageIndex { [unowned self] u, model in self.usageCost(u, model: model) }
    let configFile  = ("~/.island/config.json" as NSString).expandingTildeInPath
    let lockFile    = ("~/.island/.state.lock" as NSString).expandingTildeInPath
    let policyFile  = ("~/.island/policy.json" as NSString).expandingTildeInPath
    var blinkOn = false
    var changesWindow: NSWindow?
    var blinkTimer: Timer?         // 2Hz blink — runs only while a request is pending
    var animTimer: Timer?          // dino bob — runs only while a request is pending
    var animPhase: CGFloat = 0
    var dinoBase: NSImage?         // cached base icon, redrawn each animation frame
    var pillContent = StatusPill.Content()   // what the capsule currently shows
    var pendingWatcher: DirWatcher?   // kqueue watch on ~/.island/pending (instant, no polling)
    var stateWatcher: DirWatcher?     // kqueue watch on ~/.island (config.json / history updates)
    var bridge: LocalBridge?          // ~/.island/bar.sock — local control/query socket
    let browserPanel = BrowserPanelController()   // docked companion browser
    let subscriptionsFile = ("~/.island/subscriptions.json" as NSString).expandingTildeInPath
    lazy var subscriptionStore = SubscriptionStore(url: URL(fileURLWithPath: subscriptionsFile))
    let subscriptionPanel = SubscriptionPanelController()
    /// Lazy: UNUserNotificationCenter.current() throws when the binary runs
    /// outside an app bundle (e.g. `.build/debug/Agentbar`).
    lazy var subscriptionNotifier = SubscriptionNotifier()
    var subscriptionCheckTimer: Timer?
    let waterReminder = WaterReminderController()
    private var subscriptionReminderCheckInFlight = false
    private var subscriptionReminderCheckPending = false
    var browserHotKey: GlobalHotKey?              // ⌥⌘B toggle
    let terminalTabs = TerminalTabsController()   // tab strip above the terminal
    var tabsHotKey: GlobalHotKey?                 // ⌥⌘T toggle
    let bookmarkStrip = BookmarkStripController() // bookmark logos beside the icon
    let netSpeed = NetworkSpeedMonitor()          // ↓/↑ throughput beside the counter
    let localServers = LocalServersModel()        // localhost dev servers + stop
    let studio = StudioWindowController()         // editor + terminal + preview window
    var studioHotKey: GlobalHotKey?               // ⌥⌘J toggle
    private weak var localServersItemRef: NSMenuItem?
    let tinytosh = TinytoshModel()                // Tinytosh desk display on the LAN
    private weak var tinytoshItemRef: NSMenuItem?
    private lazy var subscriptionCurrencyFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter
    }()
    private lazy var subscriptionRenewalDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        return formatter
    }()
    private lazy var subscriptionRelativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    // MARK: - Atomic config (shared with the hook)
    func readConfigUnlocked() -> [String: Any] {
        guard let d = FileManager.default.contents(atPath: configFile),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return [:] }
        return o
    }

    func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        try? FileManager.default.createDirectory(atPath: islandDir, withIntermediateDirectories: true)
        let fd = open(lockFile, O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        return try body()
    }

    func readConfig() -> [String: Any] {
        withStateLock { readConfigUnlocked() }
    }

    func writeAtomicData(at path: String, data: Data) {
        let tmp = path + ".tmp"
        if (try? data.write(to: URL(fileURLWithPath: tmp))) != nil {
            if FileManager.default.fileExists(atPath: path) {
                _ = try? FileManager.default.replaceItemAt(URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: tmp))
            } else {
                try? FileManager.default.moveItem(atPath: tmp, toPath: path)
            }
        }
    }

    func writeAtomicJSON(at path: String, object: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        withStateLock { writeAtomicData(at: path, data: data) }
    }

    func updateConfig(_ mutate: (inout [String: Any]) -> Void) {
        try? FileManager.default.createDirectory(atPath: islandDir, withIntermediateDirectories: true)
        let fd = open(lockFile, O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        var cfg = readConfigUnlocked()
        mutate(&cfg)
        if let d = try? JSONSerialization.data(withJSONObject: cfg, options: [.sortedKeys]) {
            writeAtomicData(at: configFile, data: d)
        }
    }

    var showTerminals: Bool {
        get { (readConfig()["showTerminal"] as? Bool) ?? true }
        set { updateConfig { $0["showTerminal"] = newValue } }
    }
    var usageTipsEnabled: Bool {
        get { (readConfig()["usageTips"] as? Bool) ?? true }
        set { updateConfig { $0["usageTips"] = newValue } }
    }
    var deliveredSubscriptionKeys: Set<String> {
        get { Set((readConfig()["subscriptionNotificationKeys"] as? [String]) ?? []) }
        set {
            updateConfig {
                $0["subscriptionNotificationKeys"] = Array(newValue).sorted()
            }
        }
    }

    func loadSubscriptions() throws -> [Subscription] {
        try subscriptionStore.load().subscriptions
    }

    func saveSubscriptions(_ items: [Subscription]) throws {
        try subscriptionStore.save(SubscriptionRegistry(subscriptions: items))
        checkSubscriptionReminders()
        rebuildMenu()
    }

    func checkSubscriptionReminders() {
        if Thread.isMainThread {
            requestSubscriptionReminderCheck()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.requestSubscriptionReminderCheck()
            }
        }
    }

    private func requestSubscriptionReminderCheck() {
        dispatchPrecondition(condition: .onQueue(.main))
        if subscriptionReminderCheckInFlight {
            subscriptionReminderCheckPending = true
            return
        }
        subscriptionReminderCheckInFlight = true
        runSubscriptionReminderCheck()
    }

    private func runSubscriptionReminderCheck() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard Bundle.main.bundleIdentifier != nil else {   // unbundled dev run
            completeSubscriptionReminderCheck(updatedKeys: nil)
            return
        }
        let items: [Subscription]
        do {
            items = try loadSubscriptions()
        } catch {
            completeSubscriptionReminderCheck(updatedKeys: nil)
            return
        }
        let delivered = deliveredSubscriptionKeys
        subscriptionNotifier.check(
            subscriptions: items,
            deliveredKeys: delivered
        ) { [weak self] updated in
            guard let self else { return }
            self.completeSubscriptionReminderCheck(updatedKeys: updated)
        }
    }

    private func completeSubscriptionReminderCheck(updatedKeys: Set<String>?) {
        if Thread.isMainThread {
            finishSubscriptionReminderCheck(updatedKeys: updatedKeys)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.finishSubscriptionReminderCheck(updatedKeys: updatedKeys)
            }
        }
    }

    private func finishSubscriptionReminderCheck(updatedKeys: Set<String>?) {
        dispatchPrecondition(condition: .onQueue(.main))
        if let updatedKeys, updatedKeys != deliveredSubscriptionKeys {
            deliveredSubscriptionKeys = updatedKeys
        }
        subscriptionReminderCheckInFlight = false
        if subscriptionReminderCheckPending {
            subscriptionReminderCheckPending = false
            requestSubscriptionReminderCheck()
        }
    }

    func readCount() -> Int { (readConfig()["count"] as? NSNumber)?.intValue ?? 0 }

    private static let twitterBearerAccount = "twitterBearer"

    func twitterBearerToken() -> String? {
        KeychainStore.load(account: Self.twitterBearerAccount)
    }

    /// Move legacy plaintext bearer tokens from config.json into the Keychain.
    func migrateTwitterBearerFromConfig() {
        updateConfig { cfg in
            guard let legacy = cfg["twitterBearer"] as? String, !legacy.isEmpty else { return }
            // Drop the plaintext copy only once the Keychain holds it.
            if KeychainStore.save(legacy, account: Self.twitterBearerAccount) {
                cfg.removeValue(forKey: "twitterBearer")
            }
        }
    }

    // MARK: - Lifecycle
    /// Menu-bar app has no Dock window, so re-opening it (Finder, Spotlight,
    /// `open Agentbar.app`) would otherwise look like nothing happened.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        studio.show(projectPath: nil)
        return false
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // AX calls run on the main thread; the default ~6s messaging timeout
        // lets one hung editor freeze the menu, pill and bar.sock. Setting it
        // on the system-wide element makes 1s the global default.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
        // Dynamic Island buttons answer Codex's already-open terminal prompt
        // by posting its native approval keys. Ask for the required macOS
        // Accessibility grant up front instead of letting the first click
        // silently fall back to the terminal.
        if !AXIsProcessTrusted() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                _ = AXIsProcessTrustedWithOptions(
                    [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                        as CFDictionary
                )
            }
        }
        try? FileManager.default.createDirectory(atPath: islandDir, withIntermediateDirectories: true)
        // Default the toggle on first run.
        if readConfig()["showTerminal"] == nil { updateConfig { $0["showTerminal"] = true } }
        migrateTwitterBearerFromConfig()

        // Scan results land while the menu may already be open, so update the
        // existing item in place — NSMenu re-renders live; a full rebuild is
        // deferred until close and would leave "Scanning…" stuck on screen.
        localServers.onChange = { [weak self] in
            self?.studio.serversChanged()
            guard let self, let item = self.localServersItemRef else { return }
            item.title = self.localServersTitle()
            if let sub = item.submenu { self.populateLocalServersMenu(sub) }
        }
        localServers.scan()

        // Same in-place patch pattern as local servers: discovery and status
        // fetches land while the menu is open, so update the item live.
        tinytosh.onChange = { [weak self] in
            guard let self, let item = self.tinytoshItemRef else { return }
            item.title = self.tinytoshTitle()
            if let sub = item.submenu { self.populateTinytoshMenu(sub) }
        }
        tinytosh.scan()

        waterReminder.store = { [weak self] mutate in self?.updateConfig(mutate) }
        waterReminder.onChange = { [weak self] in self?.rebuildMenu() }
        waterReminder.isBusy = { [weak self] in !(self?.pendingRequests().isEmpty ?? true) }
        waterReminder.load(from: readConfig())

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // The whole status item is one capsule image (see StatusPill).
            button.imagePosition = .imageOnly
            button.image = StatusPill.render(StatusPill.Content(), mark: Self.rocketTemplate())
            button.toolTip = "Agentbar — Stop babysitting the terminal."
        }
        menu.delegate = self
        monitor.start(self)
        statusItem.menu = menu
        rebuildMenu()
        // Event-driven updates: kqueue watches fire the instant the hook writes a
        // pending request or updates state — no fast polling. The hook creates
        // ~/.island/pending lazily, so make sure it exists before attaching.
        try? FileManager.default.createDirectory(atPath: pendingDir, withIntermediateDirectories: true)
        pendingWatcher = DirWatcher(path: pendingDir) { [weak self] in self?.updateStatus() }
        stateWatcher = DirWatcher(path: islandDir) { [weak self] in
            self?.updateStatus()
            self?.rebuildMenu()
        }
        // Slow safety-net tick: catches missed events, re-attaches watchers if the
        // dirs were recreated, and expires stale pending files (>300s). The wide
        // tolerance lets macOS coalesce the wakeup with others (App Nap friendly).
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.pendingWatcher?.refresh()
            self?.stateWatcher?.refresh()
            self?.updateStatus()
        }
        timer?.tolerance = 5
        // Local control bridge (unix socket, owner-only). The hook nudges it
        // after writing state; local tools/agents can ping or query pending
        // requests. Files stay the source of truth — losing the socket only
        // loses immediacy, never data.
        bridge = LocalBridge(path: islandDir + "/bar.sock") { [weak self] line, peer in
            self?.handleBridgeRequest(line, peer: peer) ?? #"{"ok":false,"error":"shutting down"}"#
        }
        updateStatus()
        // Companion browser: restore remembered dock side / width / page, and
        // register the ⌥⌘B toggle (Carbon hotkey — no extra permissions).
        let cfg = readConfig()
        browserPanel.side = DockSide(rawValue: cfg["browserSide"] as? String ?? "") ?? .right
        browserPanel.panelWidth = (cfg["browserWidth"] as? NSNumber).map { CGFloat(truncating: $0) } ?? 420
        browserPanel.lastURL = cfg["browserURL"] as? String ?? ""
        browserPanel.persist = { [weak self] in
            guard let self else { return }
            let p = self.browserPanel
            self.updateConfig {
                $0["browserSide"] = p.side.rawValue
                $0["browserWidth"] = Double(p.panelWidth)
                $0["browserURL"] = p.lastURL
            }
        }
        subscriptionPanel.load = { [weak self] in
            try self?.loadSubscriptions() ?? []
        }
        subscriptionPanel.save = { [weak self] items in
            try self?.saveSubscriptions(items)
        }
        subscriptionPanel.openBillingURL = { [weak self] url in
            guard url.scheme?.lowercased() == "https" else { return }
            self?.browserPanel.open(url: url)
        }
        checkSubscriptionReminders()
        subscriptionCheckTimer = Timer.scheduledTimer(
            withTimeInterval: 24 * 60 * 60, repeats: true
        ) { [weak self] _ in
            self?.checkSubscriptionReminders()
        }
        subscriptionCheckTimer?.tolerance = 60 * 60
        // A 24h timer alone can skip a renewal day (asleep, or drift); once
        // the date passes, normalization rolls to the next period and that
        // reminder is gone. Also check on wake and whenever the day changes.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.checkSubscriptionReminders() }
        NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged, object: nil, queue: .main
        ) { [weak self] _ in self?.checkSubscriptionReminders() }
        browserHotKey = GlobalHotKey(id: 1, keyCode: UInt32(kVK_ANSI_B),
                                     modifiers: UInt32(cmdKey | optionKey)) { [weak self] in
            self?.browserPanel.toggle()
        }
        // Terminal tabs: strip above the frontmost terminal, one tab per window.
        terminalTabs.workspaceProvider = { [weak self] in
            (self?.workspaceRegistry() ?? []).map { (name: $0.name, path: $0.path) }
        }
        terminalTabs.openWorkspace = { [weak self] path in
            guard let self else { return }
            self.runTerminal(command: "cd \(self.quotedForShell(path)); clear")
        }
        terminalTabs.openNewTerminal = { [weak self] in
            self?.runTerminal(command: "clear")
        }
        terminalTabs.persist = { [weak self] in
            guard let self else { return }
            let on = self.terminalTabs.enabled
            self.updateConfig { $0["terminalTabs"] = on }
        }
        tabsHotKey = GlobalHotKey(id: 2, keyCode: UInt32(kVK_ANSI_T),
                                  modifiers: UInt32(cmdKey | optionKey)) { [weak self] in
            self?.terminalTabs.toggle()
        }
        if (cfg["terminalTabs"] as? Bool) == true { terminalTabs.enable() }
        // Studio: Blueberry-style project window (editor, terminals, preview).
        studio.projectsProvider = { [weak self] in
            (self?.workspaceRegistry() ?? []).sorted { $0.lastSeen > $1.lastSeen }.map { (name: $0.name, path: $0.path) }
        }
        studio.serversProvider = { [weak self] in
            (self?.localServers.servers ?? []).flatMap { s in s.ports.map { (port: $0, command: s.command, pid: s.pid, cwd: s.cwd) } }
        }
        studio.stopServer = { [weak self] pid in self?.localServers.stop(pid: pid) }
        studio.refreshServers = { [weak self] in self?.localServers.scan() }
        studio.addProject = { [weak self] in self?.addWorkspace() }
        studio.registerProject = { [weak self] path in self?.upsertWorkspace(path: path); self?.rebuildMenu() }
        studio.bootstrap()
        studioHotKey = GlobalHotKey(id: 3, keyCode: UInt32(kVK_ANSI_J),
                                    modifiers: UInt32(cmdKey | optionKey)) { [weak self] in
            self?.studio.toggle()
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.studio.shutdown() }
        // Bookmark strip beside the Agentbar icon — logos scroll when they
        // outgrow the cap. Unlike the dropdown strip (companion browser),
        // menu bar clicks go to the default browser.
        bookmarkStrip.open = { url in NSWorkspace.shared.open(url) }
        bookmarkStrip.remove = { [weak self] name, url in
            self?.confirmRemoveBookmark(name: name, url: url)
        }
        bookmarkStrip.icon = { [weak self] url, size in self?.bookmarkIcon(for: url, size: size) }
        bookmarkStrip.hasIcon = { [weak self] url in
            guard let self, let host = URL(string: url)?.host else { return false }
            return FileManager.default.fileExists(
                atPath: (self.bookmarkIconsDir as NSString).appendingPathComponent("\(host).png"))
        }
        bookmarkStrip.persist = { [weak self] in
            guard let self else { return }
            let on = self.bookmarkStrip.enabled
            self.updateConfig { $0["bookmarkStrip"] = on }
        }
        if (cfg["bookmarkStrip"] as? Bool) ?? true { bookmarkStrip.setEnabled(true) }
        bookmarkStrip.refresh(bookmarkRegistry())
        // Network speedometer beside the handled counter (2s sampling while on).
        // Speed ticks only change the speed text: patch the cached pill and
        // redraw, without re-reading pending/handled state from disk every 2s.
        netSpeed.onUpdate = { [weak self] in
            guard let self else { return }
            self.pillContent.speed = self.netSpeed.text
            self.redrawPill()
        }
        if (cfg["networkSpeed"] as? Bool) ?? true { netSpeed.setEnabled(true) }
        refreshResearchTips()   // refresh arXiv spinner tips if keywords are set (6h throttle)
        syncSpinnerTips()       // push current per-project usage into Claude Code's spinner tips
    }

    // The menu is rebuilt just before it opens; while it stays open, later
    // data refreshes are deferred (menuIsOpen) so rows never shift mid-track.
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        rebuildMenu()
        menuIsOpen = true
        // Fresh server list per open — results patch the item in place.
        localServers.scan()
        tinytosh.scan()
    }
    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        menuIsOpen = false
        if menuNeedsRebuild { menuNeedsRebuild = false; DispatchQueue.main.async { self.rebuildMenu() } }
    }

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

    /// Resolved path of the island-prompt binary bundled beside this app.
    /// A `let` (not lazy): it is read from the bridge's background queue.
    let islandExecutablePath: String? = Bundle.main.executableURL?
        .deletingLastPathComponent().appendingPathComponent("island-prompt")
        .resolvingSymlinksInPath().path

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
    private func runFocusScript(_ lines: [String], arg: String, deadline: Date) -> Bool {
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
    private static func postApprovalKey(allow: Bool) {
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

    // MARK: - Data
    func pendingRequests() -> [Req] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: pendingDir) else { return [] }
        let now = Date().timeIntervalSince1970
        var out: [Req] = []
        for f in files where f.hasSuffix(".json") && !f.contains("/") && f != ".." && !f.contains("..") {
            let path = (pendingDir as NSString).appendingPathComponent(f)
            guard let data = fm.contents(atPath: path),
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            let t = (o["time"] as? NSNumber)?.doubleValue ?? 0
            if now - t > 300 { try? fm.removeItem(atPath: path); continue }
            out.append(Req(term: o["term"] as? String ?? "Terminal",
                           project: o["project"] as? String ?? "",
                           cwd: o["cwd"] as? String ?? "",
                           tool: o["tool"] as? String ?? "",
                           detail: o["detail"] as? String ?? "",
                           risk: o["risk"] as? String ?? "low",
                           time: t))
        }
        return out.sorted { $0.time < $1.time }
    }

    func recentHistory(_ limit: Int = 5) -> [Hist] {
        guard let s = try? String(contentsOfFile: historyFile, encoding: .utf8) else { return [] }
        let now = Date().timeIntervalSince1970
        var out: [Hist] = []
        for line in s.split(separator: "\n").suffix(limit).reversed() {
            guard let data = line.data(using: .utf8),
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            let t = (o["time"] as? NSNumber)?.doubleValue ?? 0
            if now - t > 86400 { continue }
            out.append(Hist(agent: o["agent"] as? String ?? "claude-code",
                            term: o["term"] as? String ?? "Terminal",
                            project: o["project"] as? String ?? "",
                            cwd: o["cwd"] as? String ?? "",
                            tool: o["tool"] as? String ?? "",
                            detail: o["detail"] as? String ?? "",
                            outcome: o["outcome"] as? String ?? "",
                            risk: o["risk"] as? String ?? "low",
                            ruleId: o["ruleId"] as? String ?? "",
                            gitBase: o["gitBase"] as? String ?? "",
                            time: t))
        }
        return out
    }

    func workspaceRegistry() -> [Workspace] {
        guard let data = FileManager.default.contents(atPath: workspacesFile),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = root["workspaces"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let path = item["path"] as? String, !path.isEmpty else { return nil }
            let name = (item["name"] as? String) ?? URL(fileURLWithPath: path).lastPathComponent
            let lastSeen = (item["lastSeen"] as? NSNumber)?.doubleValue ?? 0
            return Workspace(name: name, path: path, lastSeen: lastSeen)
        }
    }

    func workspaces(reqs: [Req], history: [Hist]) -> [Workspace] {
        var byPath: [String: Workspace] = [:]
        for workspace in workspaceRegistry() {
            byPath[workspace.path] = workspace
        }
        for r in reqs where !r.cwd.isEmpty {
            byPath[r.cwd] = Workspace(name: r.project.isEmpty ? URL(fileURLWithPath: r.cwd).lastPathComponent : r.project, path: r.cwd, lastSeen: r.time)
        }
        for h in history where !h.cwd.isEmpty {
            let name = h.project.isEmpty ? URL(fileURLWithPath: h.cwd).lastPathComponent : h.project
            if let existing = byPath[h.cwd], existing.lastSeen >= h.time { continue }
            byPath[h.cwd] = Workspace(name: name, path: h.cwd, lastSeen: h.time)
        }
        return byPath.values
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { $0.lastSeen > $1.lastSeen }
    }



    func ago(_ t: Double) -> String {
        let s = Int(Date().timeIntervalSince1970 - t)
        if s < 60 { return "\(max(s,0))s ago" }
        if s < 3600 { return "\(s/60)m ago" }
        return "\(s/3600)h ago"
    }

    // MARK: - Menu
    // Rebuilding an open, tracking menu makes rows shift under the pointer
    // (and misclicks land near Quit). Data refreshes that arrive while the
    // menu is open wait until it closes.
    var menuIsOpen = false
    var menuNeedsRebuild = false
    func rebuildMenu() {
        if menuIsOpen { menuNeedsRebuild = true; return }
        menu.removeAllItems()

        let reqs = pendingRequests()
        let recent = recentHistory(12)
        let workspaceItems = workspaces(reqs: reqs, history: recent)

        let appTitle = disabledItem("Agentbar")
        appTitle.attributedTitle = NSAttributedString(
            string: "Agentbar",
            attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ]
        )
        menu.addItem(appTitle)
        menu.addItem(.separator())

        // The permission queue is what Agentbar exists for — it leads the menu.
        // Each pending row is clickable and focuses the terminal that asked.
        if reqs.isEmpty {
            menu.addItem(disabledItem(monitor.waiting > 0 ? "Waiting for input · \(monitor.waiting)" : "No pending requests"))
        } else {
            for r in reqs.prefix(5) {
                let item = NSMenuItem(title: "", action: #selector(focusPendingTerminal(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = r.term
                item.attributedTitle = pendingTitle(r)
                item.toolTip = "\(r.term) — \(r.detail.isEmpty ? r.tool : r.detail)\n\nClick to focus the requesting terminal."
                menu.addItem(item)
            }
        }
        addMonitorItems()
        menu.addItem(lastEncountersItem(recent))
        menu.addItem(.separator())

        // Workspaces — right under the queue, above the usage meter.
        menu.addItem(workspacesMenuItem(workspaceItems: workspaceItems, recent: recent))

        // Local servers — how many localhost dev servers are up, stop from here.
        let serversItem = NSMenuItem(title: localServersTitle(), action: nil, keyEquivalent: "")
        if let img = symbolIcon("server.rack") { serversItem.image = img }
        let serversMenu = NSMenu()
        populateLocalServersMenu(serversMenu)
        serversItem.submenu = serversMenu
        localServersItemRef = serversItem
        menu.addItem(serversItem)

        // Tinytosh — the desk display, discovered over mDNS. Status at a
        // glance, web panel / companion browser / PC bridge one click away.
        let ttItem = NSMenuItem(title: tinytoshTitle(), action: nil, keyEquivalent: "")
        if let img = symbolIcon("display") { ttItem.image = img }
        let ttMenu = NSMenu()
        populateTinytoshMenu(ttMenu)
        ttItem.submenu = ttMenu
        tinytoshItemRef = ttItem
        menu.addItem(ttItem)

        // Studio — one window with editor, terminals and live preview.
        let studioItem = NSMenuItem(title: "Studio", action: #selector(toggleStudio), keyEquivalent: "")
        studioItem.target = self
        studioItem.state = studio.isVisible ? .on : .off
        studioItem.toolTip = "Editor, terminals and live preview per project (⌥⌘J)"
        if let img = symbolIcon("rectangle.split.3x1") { studioItem.image = img }
        menu.addItem(studioItem)

        // Companion browser — docks beside the terminal (Netflix while you code).
        // One stable label + checkmark state; the label never flips wording.
        let browser = NSMenuItem(title: "Companion Browser",
                                 action: #selector(toggleBrowser), keyEquivalent: "")
        browser.target = self
        browser.state = browserPanel.isVisible ? .on : .off
        browser.toolTip = "Dock a browser beside the frontmost terminal (⌥⌘B)"
        if let img = symbolIcon("sidebar.right") { browser.image = img }
        menu.addItem(browser)

        // Terminal tabs — browser-style project tabs across terminal windows.
        let tabs = NSMenuItem(title: "Terminal Tabs", action: #selector(toggleTabs), keyEquivalent: "")
        tabs.target = self
        tabs.state = terminalTabs.enabled ? .on : .off
        if let img = symbolIcon("rectangle.topthird.inset.filled") { tabs.image = img }
        menu.addItem(tabs)

        // Bookmark strip — favicon quick-launch logos beside the Agentbar icon.
        let strip = NSMenuItem(title: "Bookmarks in Menu Bar", action: #selector(toggleBookmarkStrip), keyEquivalent: "")
        strip.target = self
        strip.state = bookmarkStrip.enabled ? .on : .off
        strip.toolTip = "Show bookmark logos beside the Agentbar icon. Scrolls when there are more than fit."
        if let img = symbolIcon("bookmark.fill") { strip.image = img }
        menu.addItem(strip)

        // Network speedometer — live ↓/↑ throughput beside the handled counter.
        // A real switch, not a checkmark, and flipping it keeps the menu open.
        menu.addItem(customItem(networkSpeedToggleRow()))
        if netSpeed.enabled, let totals = NetworkSpeedMonitor.totalsSinceBoot() {
            let row = disabledItem("    ↓ \(NetSpeed.totalCompact(totals.rx)) · ↑ \(NetSpeed.totalCompact(totals.tx)) since boot")
            row.toolTip = "Total data received / sent across all interfaces since the last restart."
            menu.addItem(row)
        }
        menu.addItem(waterReminderMenuItem())
        menu.addItem(.separator())

        // Session usage — context meter plus session / 5h / 7d spend, computed
        // from this session's Claude Code transcript. A placeholder row keeps
        // the section discoverable while the first computation runs.
        if let u = cachedUsage() {
            menu.addItem(customItem(contextMeter(pct: u.pct, ctx: u.ctx, win: u.win, runningSec: u.runningSec)))
            let cost = disabledItem(u.costLine)
            cost.toolTip = "Session · last 5 hours · last 7 days — as of \(ago(u.computedAt))"
            menu.addItem(cost)

            // Per-project breakdown — context %, tokens, cost, and time per project.
            let projects = cachedProjects()
            if !projects.isEmpty {
                let projItem = NSMenuItem(title: "Per-Project Usage", action: nil, keyEquivalent: "")
                let projMenu = NSMenu()
                for p in projects {
                    let head = clipped("\(p.name) — \(p.pct)% · \(shortTokens(p.ctx))/\(shortTokens(p.win)) tokens", limit: 56)
                    projMenu.addItem(disabledItem(head))
                    projMenu.addItem(disabledItem("    session \(money(p.sessCost)) · 7d \(money(p.cost7d)) · \(fmtDuration(p.runningSec))"))
                }
                projItem.submenu = projMenu
                menu.addItem(projItem)
            }

            if Date().timeIntervalSince1970 - u.computedAt > 60 { computeUsage() }
        } else {
            menu.addItem(disabledItem("Calculating usage…"))
            computeUsage()
        }
        // One entry point: Add lives inside the Subscriptions submenu.
        menu.addItem(subscriptionMenuItem())
        menu.addItem(.separator())

        // GitHub contributions — a compact heatmap. When the fetch fails
        // (no gh, offline, bad login) say so instead of vanishing silently.
        if let contrib = contributionsBar() {
            menu.addItem(customItem(contrib))
            menu.addItem(.separator())
        } else if contributionsFetchFailed {
            let hint = disabledItem("GitHub graph unavailable — check `gh auth status`")
            menu.addItem(hint)
            menu.addItem(.separator())
        }

        // X (Twitter) followers — a small stat. Click to set/change the handle.
        let twItem = NSMenuItem(title: twitterDisplay() ?? "Set X (Twitter) Handle…",
                                action: #selector(setTwitterHandle), keyEquivalent: "")
        twItem.target = self
        menu.addItem(twItem)
        menu.addItem(.separator())

        // Research Papers — manage keywords; recent arXiv papers feed Claude Code's
        // spinner tips (replacing the default news headlines).
        let researchItem = NSMenuItem(title: "Research Papers", action: nil, keyEquivalent: "")
        let researchMenu = NSMenu()
        let addKw = NSMenuItem(title: "Add Keyword…", action: #selector(addResearchKeyword), keyEquivalent: "")
        addKw.target = self
        researchMenu.addItem(addKw)
        let kws = researchKeywords()
        let refreshKw = NSMenuItem(title: "Refresh Now", action: #selector(refreshResearchNow), keyEquivalent: "")
        refreshKw.target = self
        refreshKw.isEnabled = !kws.isEmpty
        researchMenu.addItem(refreshKw)
        researchMenu.addItem(.separator())
        if kws.isEmpty {
            researchMenu.addItem(disabledItem("No keywords yet"))
        } else {
            researchMenu.addItem(disabledItem("Keywords (recent arXiv → tips)"))
            // Direct "Remove 'x'" rows — no single-item submenu three levels deep.
            for kw in kws {
                let rm = NSMenuItem(title: clipped("Remove “\(kw)”", limit: 48),
                                    action: #selector(removeResearchKeyword(_:)), keyEquivalent: "")
                rm.target = self
                rm.representedObject = kw
                researchMenu.addItem(rm)
            }
        }
        researchItem.submenu = researchMenu
        menu.addItem(researchItem)
        menu.addItem(.separator())

        // Bookmarks — a horizontal quick-launch strip of dev-tool favicons, right
        // below the Agentbar header. Hover an icon to reveal a minus badge to remove it.
        let bookmarks = bookmarkRegistry()
        menu.addItem(customItem(makeBookmarkBar(bookmarks)))
        menu.addItem(.separator())
        // Keep the menu bar strip in sync — favicon fetches and bookmark
        // edits both funnel through rebuildMenu.
        bookmarkStrip.refresh(bookmarks)

        // Demo/debug affordance — lives with the utilities, not above the queue.
        let test = NSMenuItem(title: "Test Agentbar Prompt", action: #selector(testIsland), keyEquivalent: "")
        test.target = self
        menu.addItem(test)
        menu.addItem(.separator())

        let toggle = NSMenuItem(title: "Show Requesting Terminal", action: #selector(toggleShow), keyEquivalent: "")
        toggle.target = self
        toggle.state = showTerminals ? .on : .off
        toggle.toolTip = "Raise and minimize the requesting terminal window. The permission queue and blink dot always stay visible."
        menu.addItem(toggle)

        let usageTip = NSMenuItem(title: "Show Usage in Terminal", action: #selector(toggleUsageTips), keyEquivalent: "")
        usageTip.target = self
        usageTip.state = usageTipsEnabled ? .on : .off
        usageTip.toolTip = "Show per-project token usage as a Claude Code spinner tip, like the Research Papers tips."
        menu.addItem(usageTip)

        let login = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = loginEnabled() ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())

        // No key equivalents: menu-item shortcuts only fire while the menu is
        // open, so showing ⌘E/⌘P implies global hotkeys that don't exist.
        let export = NSMenuItem(title: "Export Audit Log…", action: #selector(exportAudit), keyEquivalent: "")
        export.target = self
        menu.addItem(export)

        let policy = NSMenuItem(title: "Open Policy File", action: #selector(openPolicy), keyEquivalent: "")
        policy.target = self
        menu.addItem(policy)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Agentbar", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    func waterReminderMenuItem() -> NSMenuItem {
        let w = waterReminder
        // The top-level title carries the answer to "when is the next one?"
        let title = w.enabled
            ? "Water · \(w.todayCount)/\(w.dailyGoal)" + (w.nextDueText.map { " · next \($0)" } ?? "")
            : "Water Reminder · Off"
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let img = symbolIcon(w.enabled ? "drop.fill" : "drop") { item.image = img }
        let submenu = NSMenu()

        let toggle = NSMenuItem(title: w.enabled ? "Reminders On" : "Turn On Reminders",
                                action: #selector(toggleWaterReminder), keyEquivalent: "")
        toggle.target = self
        toggle.state = w.enabled ? .on : .off
        submenu.addItem(toggle)
        if w.enabled, let next = w.nextDueText {
            submenu.addItem(disabledItem("Next reminder \(next)"))
        }
        submenu.addItem(disabledItem("Today: \(w.todayCount) of \(w.dailyGoal) glasses"))
        submenu.addItem(.separator())

        let every = NSMenuItem(title: "Remind Every", action: nil, keyEquivalent: "")
        let everyMenu = NSMenu()
        for minutes in [15, 20, 30, 45, 60, 90, 120] {
            let label = minutes < 60 ? "\(minutes) minutes"
                : (minutes == 60 ? "1 hour" : (minutes % 60 == 0 ? "\(minutes / 60) hours" : "1.5 hours"))
            let choice = NSMenuItem(title: label, action: #selector(setWaterReminderInterval(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = minutes
            choice.state = w.schedule.intervalMinutes == minutes ? .on : .off
            everyMenu.addItem(choice)
        }
        every.submenu = everyMenu
        submenu.addItem(every)

        let hours = NSMenuItem(title: "Active Hours", action: nil, keyEquivalent: "")
        let hoursMenu = NSMenu()
        let windows: [(String, ActiveHours?)] = [
            ("All Day", nil),
            ("8 AM – 8 PM", ActiveHours(start: 8 * 60, end: 20 * 60)),
            ("9 AM – 6 PM", ActiveHours(start: 9 * 60, end: 18 * 60)),
            ("9 AM – 9 PM", ActiveHours(start: 9 * 60, end: 21 * 60)),
            ("10 AM – 10 PM", ActiveHours(start: 10 * 60, end: 22 * 60)),
        ]
        for (label, window) in windows {
            let choice = NSMenuItem(title: label, action: #selector(setWaterActiveHours(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = window.map { [$0.start, $0.end] } ?? []
            choice.state = w.schedule.activeHours == window ? .on : .off
            hoursMenu.addItem(choice)
        }
        hours.submenu = hoursMenu
        submenu.addItem(hours)

        let goal = NSMenuItem(title: "Daily Goal", action: nil, keyEquivalent: "")
        let goalMenu = NSMenu()
        for glasses in [6, 8, 10, 12] {
            let choice = NSMenuItem(title: "\(glasses) glasses", action: #selector(setWaterGoal(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = glasses
            choice.state = w.dailyGoal == glasses ? .on : .off
            goalMenu.addItem(choice)
        }
        goal.submenu = goalMenu
        submenu.addItem(goal)

        submenu.addItem(.separator())
        let logOne = NSMenuItem(title: "Log a Glass", action: #selector(logWaterGlass), keyEquivalent: "")
        logOne.target = self
        submenu.addItem(logOne)
        let test = NSMenuItem(title: "Remind Me Now", action: #selector(showWaterReminderNow), keyEquivalent: "")
        test.target = self
        submenu.addItem(test)
        if w.todayCount > 0 {
            let reset = NSMenuItem(title: "Reset Today", action: #selector(resetWaterToday), keyEquivalent: "")
            reset.target = self
            submenu.addItem(reset)
        }
        item.submenu = submenu
        return item
    }

    @objc func toggleWaterReminder() { waterReminder.setEnabled(!waterReminder.enabled) }

    @objc func setWaterReminderInterval(_ sender: NSMenuItem) {
        guard let minutes = sender.representedObject as? Int else { return }
        waterReminder.setInterval(minutes)
    }

    @objc func setWaterActiveHours(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Int] else { return }
        waterReminder.setActiveHours(pair.count == 2 ? ActiveHours(start: pair[0], end: pair[1]) : nil)
    }

    @objc func setWaterGoal(_ sender: NSMenuItem) {
        guard let goal = sender.representedObject as? Int else { return }
        waterReminder.setGoal(goal)
    }

    @objc func logWaterGlass() { waterReminder.logGlass() }
    @objc func resetWaterToday() { waterReminder.resetToday() }

    @objc func showWaterReminderNow() { waterReminder.showNow() }

    // Risk-colored pending row: colored badge + project/tool, full detail in
    // the tooltip (a 58-char clip is unreadable for exactly the commands that
    // need reading).
    func pendingTitle(_ r: Req) -> NSAttributedString {
        let s = NSMutableAttributedString()
        s.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: colorForRisk(r.risk)]))
        s.append(NSAttributedString(string: clipped("\(r.project) — \(r.tool)", limit: 44),
                                    attributes: [.foregroundColor: NSColor.labelColor]))
        let detail = r.detail.isEmpty ? r.term : r.detail
        s.append(NSAttributedString(string: "\n    " + clipped(detail, limit: 72),
                                    attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                                                 .font: NSFont.menuFont(ofSize: 11)]))
        return s
    }

    func lastEncountersItem(_ recent: [Hist]) -> NSMenuItem {
        let recentItem = NSMenuItem(title: "Last Encounters", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu()
        let visibleRecent = Array(recent.prefix(4))
        if visibleRecent.isEmpty {
            recentMenu.addItem(disabledItem("Nothing handled yet"))
        } else {
            for h in visibleRecent {
                let rule = h.ruleId.isEmpty ? "" : " · \(h.ruleId)"
                let title = clipped("\(outcomeMark(h.outcome))  \(h.project) - \(h.tool)", limit: 54)
                let detail = clipped("    \(h.agent)\(rule) - \(ago(h.time))", limit: 58)
                recentMenu.addItem(disabledItem(title))
                recentMenu.addItem(disabledItem(detail))
            }
        }
        recentItem.submenu = recentMenu
        return recentItem
    }

    // Clicking a pending request focuses the terminal app that is asking —
    // the queue is actionable, not a grayed-out list.
    @objc func focusPendingTerminal(_ sender: Any) {
        guard let term = (sender as? NSMenuItem)?.representedObject as? String else { return }
        let app = NSWorkspace.shared.runningApplications.first {
            ($0.localizedName ?? "") == term || ($0.localizedName ?? "").hasPrefix(term)
        }
        app?.activate(options: [.activateIgnoringOtherApps])
    }

    func subscriptionMenuItem() -> NSMenuItem {
        let root = NSMenuItem(title: "Subscriptions", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        do {
            let items = try loadSubscriptions()
            let monthly = SubscriptionMath.monthlyEquivalentCents(items)
            let annual = SubscriptionMath.annualizedCents(items)
            submenu.addItem(disabledItem("Recurring \(usdCents(monthly)) / month"))
            submenu.addItem(disabledItem("Annualized recurring \(usdCents(Decimal(annual))) / year"))
            let claude = cachedCalendarMonthCost().map(money) ?? "—"
            submenu.addItem(disabledItem("Claude this month \(claude)"))
            submenu.addItem(.separator())
            let upcoming = SubscriptionMath.upcoming(items, limit: 3)
            if upcoming.isEmpty {
                submenu.addItem(disabledItem("No upcoming renewals"))
            } else {
                for item in upcoming {
                    submenu.addItem(disabledItem(
                        "\(item.name) · \(usdIntegerCents(item.amountCents)) · \(relativeRenewal(item.nextRenewal))"
                    ))
                }
            }
        } catch {
            submenu.addItem(disabledItem("Could not read subscriptions"))
            let reveal = NSMenuItem(title: "Reveal Data File", action: #selector(revealSubscriptionsFile), keyEquivalent: "")
            reveal.target = self
            submenu.addItem(reveal)
        }
        submenu.addItem(.separator())
        // Add lives here too — one Subscriptions entry point in the top menu.
        let add = NSMenuItem(title: "Add Subscription…", action: #selector(addSubscription), keyEquivalent: "")
        add.target = self
        submenu.addItem(add)
        let manage = NSMenuItem(title: "Manage Subscriptions…", action: #selector(showSubscriptions), keyEquivalent: "")
        manage.target = self
        submenu.addItem(manage)
        root.submenu = submenu
        return root
    }

    /// The "Workspaces" row: inline ＋ (add) and GitHub (clone) buttons plus a
    /// chevron; its submenu is the recent-workspace list.
    func workspacesMenuItem(workspaceItems: [Workspace], recent: [Hist]) -> NSMenuItem {
        let workspacesItem = NSMenuItem(title: "Workspaces", action: nil, keyEquivalent: "")
        workspacesItem.view = WorkspacesRowView(
            width: 320,
            folder: symbolIcon("folder"),
            add: symbolIcon("plus"),
            github: MenuBarDelegate.githubMark,
            play: symbolIcon("play.fill"),
            chevron: symbolIcon("chevron.right"),
            onAdd: { [weak self] in self?.menu.cancelTracking(); DispatchQueue.main.async { self?.addWorkspace() } },
            onClone: { [weak self] in self?.menu.cancelTracking(); DispatchQueue.main.async { self?.cloneRepository() } },
            onTerminal: { [weak self] in self?.menu.cancelTracking(); DispatchQueue.main.async { self?.openTerminalPanel() } }
        )
        let workspacesMenu = NSMenu()

        let addExisting = NSMenuItem(title: "Add Existing Folder…",
                                     action: #selector(addWorkspace), keyEquivalent: "")
        addExisting.target = self
        addExisting.image = symbolIcon("folder.badge.plus")
        workspacesMenu.addItem(addExisting)

        let clone = NSMenuItem(title: "Clone Repository…",
                               action: #selector(cloneRepository), keyEquivalent: "")
        clone.target = self
        clone.image = MenuBarDelegate.githubMark
        workspacesMenu.addItem(clone)
        workspacesMenu.addItem(.separator())

        if workspaceItems.isEmpty {
            workspacesMenu.addItem(disabledItem("No recent workspaces"))
        } else {
            for workspace in workspaceItems.prefix(8) {
                let item = NSMenuItem(title: clipped(workspace.name, limit: 44), action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                let openStudio = NSMenuItem(title: "Open in Studio", action: #selector(openWorkspaceStudio(_:)), keyEquivalent: "")
                openStudio.target = self
                openStudio.representedObject = workspace.path
                submenu.addItem(openStudio)
                let openTerminal = NSMenuItem(title: "Open in Terminal", action: #selector(openWorkspaceTerminal(_:)), keyEquivalent: "")
                openTerminal.target = self
                openTerminal.representedObject = workspace.path
                submenu.addItem(openTerminal)

                let runProject = NSMenuItem(title: "Run Project", action: #selector(runWorkspaceProject(_:)), keyEquivalent: "")
                runProject.target = self
                runProject.representedObject = workspace.path
                submenu.addItem(runProject)

                let openFolder = NSMenuItem(title: "Reveal in Finder", action: #selector(openWorkspaceFolder(_:)), keyEquivalent: "")
                openFolder.target = self
                openFolder.representedObject = workspace.path
                submenu.addItem(openFolder)

                if let encounter = recent.first(where: { $0.cwd == workspace.path && !$0.gitBase.isEmpty }) {
                    let review = NSMenuItem(title: "Review Changes", action: #selector(reviewChanges(_:)), keyEquivalent: "")
                    review.target = self
                    review.representedObject = [
                        "path": workspace.path,
                        "base": encounter.gitBase,
                        "project": workspace.name,
                        "request": encounter.detail.isEmpty ? encounter.tool : encounter.detail
                    ]
                    submenu.addItem(review)
                }

                submenu.addItem(.separator())

                let copyPath = NSMenuItem(title: "Copy Path", action: #selector(copyWorkspacePath(_:)), keyEquivalent: "")
                copyPath.target = self
                copyPath.representedObject = workspace.path
                submenu.addItem(copyPath)

                let remove = NSMenuItem(title: "Remove from Workspaces", action: #selector(removeWorkspace(_:)), keyEquivalent: "")
                remove.target = self
                remove.representedObject = workspace.path
                submenu.addItem(remove)

                item.submenu = submenu
                workspacesMenu.addItem(item)
            }
        }
        workspacesItem.submenu = workspacesMenu
        return workspacesItem
    }

    func updateStatus() {
        guard let button = statusItem.button else { return }
        let n = max(monitor.waiting, pendingRequests().count)
        let handled = readCount()
        setAttentionTimers(active: n > 0)
        var content = StatusPill.Content(bob: pillContent.bob)
        if n > 0 { content.pendingDot = blinkOn }
        if handled > 0 { content.count = String(handled) }
        if netSpeed.enabled, let speed = netSpeed.text { content.speed = speed }
        pillContent = content
        redrawPill()
        button.toolTip = n > 0
            ? "Agentbar — \(n) requesting · \(handled) handled"
            : "Agentbar — \(handled) handled"
    }

    /// The blink and dino-bob timers exist only while a request is waiting, so an
    /// idle Agentbar schedules zero timer wakeups beyond the 15s safety net.
    private func setAttentionTimers(active: Bool) {
        if active {
            if blinkTimer == nil {
                let t = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    self?.blinkOn.toggle()
                    self?.updateStatus()
                }
                t.tolerance = 0.1
                blinkTimer = t
            }
            if animTimer == nil {
                let t = Timer.scheduledTimer(withTimeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
                    self?.animateIcon()
                }
                t.tolerance = 0.02
                animTimer = t
            }
        } else {
            blinkOn = false
            blinkTimer?.invalidate(); blinkTimer = nil
            if animTimer != nil {
                animTimer?.invalidate(); animTimer = nil
                animPhase = 0
                pillContent.bob = 0   // rest the dino
            }
        }
    }

    // MARK: - Menu item icons

    /// The GitHub octocat mark, rendered once from vector path data as a template
    /// image (tints to the menu's label color). Bundles no asset.
    static let githubMark: NSImage = {
        let d = "M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.001 8.001 0 0 0 16 8c0-4.42-3.58-8-8-8z"
        let bp = SVGPathParser(d).build()
        let px: CGFloat = 14
        let img = NSImage(size: NSSize(width: px, height: px))
        img.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.translateBy(x: 0, y: px); ctx.scaleBy(x: px / 16, y: -px / 16)   // SVG is y-down
            NSColor.black.setFill(); bp.fill()
        }
        img.unlockFocus()
        img.isTemplate = true
        return img
    }()

    /// A menu-sized SF Symbol image, or nil on macOS < 11 (item shows no icon).
    /// `label` feeds VoiceOver — icon-only buttons are unusable non-visually
    /// without it. Falls back to a humanized symbol name.
    func symbolIcon(_ name: String, label: String? = nil) -> NSImage? {
        guard #available(macOS 11.0, *) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let desc = label ?? name.replacingOccurrences(of: ".", with: " ")
        return NSImage(systemSymbolName: name, accessibilityDescription: desc)?.withSymbolConfiguration(cfg)
    }

    func customItem(_ view: NSView) -> NSMenuItem {
        let item = NSMenuItem()
        item.view = view
        return item
    }

    func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    func clipped(_ label: String, limit: Int) -> String {
        label.count > limit ? String(label.prefix(limit - 1)) + "…" : label
    }


    func colorForRisk(_ risk: String) -> NSColor {
        switch risk {
        case "critical", "high": return .systemRed
        case "medium": return .systemOrange
        default: return .tertiaryLabelColor
        }
    }

    func outcomeMark(_ outcome: String) -> String {
        if outcome.contains("approved") || outcome.contains("allowed") { return "OK" }
        if outcome.contains("denied") { return "DENY" }
        if outcome == "deferred" { return "WAIT" }
        return "ASK"
    }


    func loginEnabled() -> Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }

    static func rocketTemplate() -> NSImage {
        // Bundled alien mark, rendered as a template (tints to the menu bar).
        if let url = Bundle.main.url(forResource: "menubar", withExtension: "png"),
           let img = NSImage(contentsOf: url), img.size.height > 0 {
            let h: CGFloat = 27
            img.size = NSSize(width: (h * img.size.width / img.size.height).rounded(), height: h)
            img.isTemplate = true
            return img
        }
        // Fallback: 🚀 emoji silhouette.
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size)
        img.lockFocus()
        let glyph = "🚀" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14)]
        let g = glyph.size(withAttributes: attrs)
        glyph.draw(at: NSPoint(x: (size.width - g.width) / 2, y: (size.height - g.height) / 2), withAttributes: attrs)
        img.unlockFocus()
        img.isTemplate = true
        return img
    }

    /// The dino mark, loaded and sized once, tinted by StatusPill per frame.
    func dinoBaseImage() -> NSImage {
        if let d = dinoBase { return d }
        let img = Self.rocketTemplate()
        dinoBase = img
        return img
    }

    /// Re-renders the capsule from `pillContent` without touching disk —
    /// updateStatus() decides what to show; this only draws it.
    func redrawPill() {
        statusItem?.button?.image = StatusPill.render(pillContent, mark: dinoBaseImage())
    }

    /// Gentle vertical "bob" — the dino floats up and down inside the pill
    /// while a request is waiting (the timer is stopped when idle, see
    /// `setAttentionTimers`). Redraws only the capsule image ~12×/sec; the
    /// pending/handled counts come from the cached `pillContent`, so animating
    /// never re-reads the state files.
    @objc func animateIcon() {
        animPhase += 0.18
        pillContent.bob = sin(animPhase) * 1.5
        redrawPill()
    }

    // MARK: - Actions
    @objc func toggleBrowser() { browserPanel.toggle() }
    @objc func toggleStudio() { studio.toggle() }
    @objc func openWorkspaceStudio(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        studio.show(projectPath: path)
    }

    @objc func toggleTabs() { terminalTabs.toggle(); rebuildMenu() }

    // MARK: - Local servers menu

    func localServersTitle() -> String {
        let n = localServers.servers.count
        if !localServers.hasScanned { return "Local Servers" }
        return n == 0 ? "Local Servers — none"
            : "Local Servers — \(n) running"
    }

    func populateLocalServersMenu(_ m: NSMenu) {
        m.removeAllItems()
        let servers = localServers.servers
        if servers.isEmpty {
            m.addItem(disabledItem(localServers.hasScanned ? "No local servers running" : "Scanning…"))
            return
        }
        for s in servers {
            let ports = s.ports.map { ":\($0)" }.joined(separator: " ")
            let item = NSMenuItem(title: "\(s.command) \(ports)", action: nil, keyEquivalent: "")
            item.toolTip = "\(s.command) (pid \(s.pid)) listening on \(ports)"
            if let img = symbolIcon("server.rack") { item.image = img }
            let sub = NSMenu()
            for port in s.ports {
                let open = NSMenuItem(title: "Open localhost:\(port)",
                                      action: #selector(openLocalServer(_:)), keyEquivalent: "")
                open.target = self
                open.representedObject = NSNumber(value: port)
                if let img = symbolIcon("safari") { open.image = img }
                sub.addItem(open)
            }
            let companion = NSMenuItem(title: "Open in Companion Browser",
                                       action: #selector(openLocalServerInCompanion(_:)), keyEquivalent: "")
            companion.target = self
            companion.representedObject = NSNumber(value: s.ports.first ?? 80)
            if let img = symbolIcon("sidebar.right") { companion.image = img }
            sub.addItem(companion)
            sub.addItem(.separator())
            let stop = NSMenuItem(title: "Stop", action: #selector(stopLocalServer(_:)), keyEquivalent: "")
            stop.target = self
            stop.representedObject = NSNumber(value: s.pid)
            stop.toolTip = "Stop \(s.command) (pid \(s.pid)) — SIGTERM, same as ⌃C."
            if let img = symbolIcon("stop.circle") { stop.image = img }
            sub.addItem(stop)
            item.submenu = sub
            m.addItem(item)
        }
        if servers.count > 1 {
            m.addItem(.separator())
            let all = NSMenuItem(title: "Stop All", action: #selector(stopAllLocalServers), keyEquivalent: "")
            all.target = self
            m.addItem(all)
        }
    }

    @objc func stopLocalServer(_ sender: NSMenuItem) {
        guard let pid = (sender.representedObject as? NSNumber)?.int32Value else { return }
        localServers.stop(pid: pid)
    }

    @objc func openLocalServer(_ sender: NSMenuItem) {
        guard let port = (sender.representedObject as? NSNumber)?.intValue,
              let url = URL(string: "http://localhost:\(port)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func openLocalServerInCompanion(_ sender: NSMenuItem) {
        guard let port = (sender.representedObject as? NSNumber)?.intValue else { return }
        browserPanel.open(url: URL(string: "http://localhost:\(port)"))
    }

    @objc func stopAllLocalServers() {
        let names = localServers.servers.map { s in
            "\(s.command) " + s.ports.map { ":\($0)" }.joined(separator: " ")
        }
        let alert = NSAlert()
        alert.messageText = "Stop \(names.count) local servers?"
        alert.informativeText = names.joined(separator: "\n")
        alert.addButton(withTitle: "Stop All")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        localServers.stopAll()
    }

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

    // MARK: - Bookmarks

    /// Saved bookmarks, or a seeded default set written on first run.
    func bookmarkRegistry() -> [Bookmark] {
        guard FileManager.default.fileExists(atPath: bookmarksFile) else {
            let defaults = [
                Bookmark(name: "GitHub", url: "https://github.com"),
                Bookmark(name: "Vercel", url: "https://vercel.com/dashboard"),
                Bookmark(name: "Supabase", url: "https://supabase.com/dashboard"),
                Bookmark(name: "Slack", url: "https://app.slack.com")
            ]
            writeBookmarkRegistry { $0 = defaults }
            return defaults
        }
        guard let data = FileManager.default.contents(atPath: bookmarksFile),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = root["bookmarks"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let url = item["url"] as? String, !url.isEmpty else { return nil }
            let name = (item["name"] as? String) ?? (URL(string: url)?.host ?? url)
            return Bookmark(name: name, url: url)
        }
    }

    func writeBookmarkRegistry(_ mutate: (inout [Bookmark]) -> Void) {
        try? FileManager.default.createDirectory(atPath: islandDir, withIntermediateDirectories: true)
        var items = (FileManager.default.fileExists(atPath: bookmarksFile)) ? bookmarkRegistry() : []
        mutate(&items)
        var seen = Set<String>()
        let encoded = items.compactMap { b -> [String: Any]? in
            guard !b.url.isEmpty, !seen.contains(b.url) else { return nil }
            seen.insert(b.url)
            return ["name": b.name, "url": b.url]
        }
        let root: [String: Any] = ["bookmarks": Array(encoded.prefix(50))]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return }
        let tmp = bookmarksFile + ".tmp"
        do {
            try data.write(to: URL(fileURLWithPath: tmp))
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: bookmarksFile), withItemAt: URL(fileURLWithPath: tmp))
        } catch {
            try? data.write(to: URL(fileURLWithPath: bookmarksFile), options: .atomic)
        }
    }

    @objc func openBookmark(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let url = URL(string: raw) else { NSSound.beep(); return }
        NSWorkspace.shared.open(url)
    }

    @objc func removeBookmark(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? String else { return }
        writeBookmarkRegistry { $0.removeAll { $0.url == url } }
        rebuildMenu()
    }

    /// Ask before deleting a bookmark — the (−) badge is easy to hit by accident.
    func confirmRemoveBookmark(name: String, url: String) {
        menu.cancelTracking()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Remove “\(name)”?"
        alert.informativeText = "This bookmark will be removed from Agentbar."
        let remove = alert.addButton(withTitle: "Remove")
        remove.keyEquivalent = ""             // require a deliberate click
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"           // Return defaults to the safe choice
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        writeBookmarkRegistry { $0.removeAll { $0.url == url } }
        rebuildMenu()
    }

    @objc func addBookmark() {
        let alert = NSAlert()
        alert.messageText = "Add Bookmark"
        alert.informativeText = "Name and URL of the tool to bookmark."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")

        // Fixed-frame accessory: name on top, URL below (y grows upward).
        let acc = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 54))
        let nameField = NSTextField(frame: NSRect(x: 0, y: 30, width: 320, height: 24))
        nameField.placeholderString = "Name (e.g. GitHub)"
        let urlField = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        urlField.placeholderString = "https://github.com"
        if let pasted = NSPasteboard.general.string(forType: .string),
           pasted.hasPrefix("http://") || pasted.hasPrefix("https://") {
            urlField.stringValue = pasted
        }
        acc.addSubview(nameField)
        acc.addSubview(urlField)
        alert.accessoryView = acc
        NSApp.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var url = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !url.isEmpty, !url.contains("://") { url = "https://" + url }   // tolerate "github.com"
        guard let parsed = URL(string: url), let host = parsed.host, !host.isEmpty else { NSSound.beep(); return }
        var name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = host.replacingOccurrences(of: "www.", with: "") }

        writeBookmarkRegistry { items in
            items.removeAll { $0.url == url }
            items.append(Bookmark(name: name, url: url))
        }
        fetchIcon(forURL: url)   // prime the favicon cache, then refresh
        rebuildMenu()
    }

    /// Quick-launch grid of bookmark favicons followed by a "+" add cell.
    /// Wraps to new rows at a fixed 320pt width — a single strip would widen
    /// every menu row (50 bookmarks ≈ 2,000pt of menu). Each bookmark opens
    /// in the companion browser (tooltip says so) and reveals a remove (−)
    /// badge on hover; right-click offers Remove for non-hover users.
    func makeBookmarkBar(_ bookmarks: [Bookmark]) -> NSView {
        let cell: CGFloat = 30, gap: CGFloat = 10, padX: CGFloat = 14, rowH: CGFloat = 40
        let width: CGFloat = 320
        let perRow = max(1, Int((width - padX * 2 + gap) / (cell + gap)))
        let n = bookmarks.count + 1   // +1 for the trailing "+" add cell
        let rows = (n + perRow - 1) / perRow
        let h = CGFloat(rows) * rowH + 4
        let bar = BookmarkBarView(frame: NSRect(x: 0, y: 0, width: width, height: h))
        var cells: [BookmarkCell] = []
        func slot(_ index: Int) -> NSRect {
            let row = index / perRow, col = index % perRow
            let y = h - CGFloat(row + 1) * rowH + (rowH - cell) / 2   // top row first
            return NSRect(x: padX + CGFloat(col) * (cell + gap), y: y, width: cell, height: cell)
        }
        for (i, bookmark) in bookmarks.enumerated() {
            let url = bookmark.url
            let name = bookmark.name
            let c = BookmarkCell(
                frame: slot(i),
                icon: bookmarkIcon(for: url, size: 24),
                name: bookmark.name,
                onOpen: { [weak self] in
                    self?.menu.cancelTracking()
                    // Bookmarks open in the docked companion browser, beside
                    // the terminal — not in the default browser.
                    if let u = URL(string: url) {
                        DispatchQueue.main.async { self?.browserPanel.open(url: u) }
                    }
                },
                onRemove: { [weak self] in
                    self?.confirmRemoveBookmark(name: name, url: url)
                }
            )
            c.toolTip = "\(name) — opens in the companion browser. Right-click to remove."
            bar.addSubview(c)
            cells.append(c)
        }
        // Trailing "+" cell — opens the add-bookmark dialog. No remove badge.
        let plus = BookmarkCell(
            frame: slot(bookmarks.count),
            icon: plusTile(24),
            name: "Add bookmark",
            removable: false,
            onOpen: { [weak self] in self?.menu.cancelTracking(); self?.addBookmark() }
        )
        plus.toolTip = "Add bookmark…"
        bar.addSubview(plus)
        cells.append(plus)
        bar.cells = cells
        return bar
    }

    /// A subtle rounded "+" tile for the add cell, matching the favicon tiles.
    func plusTile(_ size: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size))
        img.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: size, height: size)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: size * 0.22, yRadius: size * 0.22).fill()
        let p = NSBezierPath()
        p.lineWidth = 1.8
        p.lineCapStyle = .round
        p.move(to: NSPoint(x: size * 0.5, y: size * 0.28)); p.line(to: NSPoint(x: size * 0.5, y: size * 0.72))
        p.move(to: NSPoint(x: size * 0.28, y: size * 0.5)); p.line(to: NSPoint(x: size * 0.72, y: size * 0.5))
        NSColor.secondaryLabelColor.setStroke()
        p.stroke()
        img.unlockFocus()
        img.isTemplate = false
        return img
    }

    // MARK: - GitHub contributions

    /// A dark panel heatmap of the last ~17 weeks of GitHub contributions, or nil
    /// (and a background fetch) when there's no cached data yet.
    func contributionsBar() -> NSView? {
        guard let cache = cachedContributions() else { fetchContributions(); return nil }
        if Date().timeIntervalSince1970 - cache.fetchedAt > 6 * 3600 { fetchContributions() }
        let img = contributionsImage(levels: cache.levels, firstDate: cache.firstDate)
        let padX: CGFloat = 14   // align with the other cards' insets
        let container = NSView(frame: NSRect(x: 0, y: 0, width: img.size.width + padX * 2, height: img.size.height + 6))
        let iv = NSImageView(frame: NSRect(x: padX, y: 3, width: img.size.width, height: img.size.height))
        iv.image = img
        iv.imageScaling = .scaleNone
        container.addSubview(iv)
        // The data lives in pixels — give VoiceOver a real description.
        let activeDays = cache.levels.filter { $0 > 0 }.count
        container.setAccessibilityElement(true)
        container.setAccessibilityRole(.image)
        container.setAccessibilityLabel("GitHub contributions, last 17 weeks: active on \(activeDays) days")
        return container
    }

    func cachedContributions() -> (levels: [Int], firstDate: String, fetchedAt: TimeInterval)? {
        guard let data = FileManager.default.contents(atPath: contributionsFile),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let raw = root["levels"] as? [Any] else { return nil }
        let levels = raw.compactMap { ($0 as? NSNumber)?.intValue }
        guard !levels.isEmpty else { return nil }
        let firstDate = (root["firstDate"] as? String) ?? ""
        let fetchedAt = (root["fetchedAt"] as? NSNumber)?.doubleValue ?? 0
        return (levels, firstDate, fetchedAt)
    }

    /// Refresh from the public contributions API (no auth). Username comes from the
    /// cache, else the gh CLI on first run.
    func fetchContributions() {
        guard !fetchingContrib else { return }
        // rebuildMenu runs on every ~/.island change; without a backoff, a
        // logged-out gh or offline Mac re-ran `gh api` + HTTP on each one.
        if let failed = lastContribFailure, Date().timeIntervalSince(failed) < 15 * 60 { return }
        fetchingContrib = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            defer { DispatchQueue.main.async { self.fetchingContrib = false } }
            guard let user = self.cachedGitHubUser() ?? self.detectGitHubUser(),
                  let url = URL(string: "https://github-contributions-api.jogruber.de/v4/\(user)?y=last"),
                  let data = try? Data(contentsOf: url),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let arr = root["contributions"] as? [[String: Any]], !arr.isEmpty else {
                // Surface the failure — a section that silently vanishes reads
                // as "feature doesn't exist", not "gh isn't logged in".
                DispatchQueue.main.async {
                    self.contributionsFetchFailed = true
                    self.lastContribFailure = Date()
                    self.rebuildMenu()
                }
                return
            }
            DispatchQueue.main.async { self.contributionsFetchFailed = false; self.lastContribFailure = nil }
            let levels = arr.map { ($0["level"] as? Int) ?? 0 }
            let firstDate = (arr.first?["date"] as? String) ?? ""
            let cache: [String: Any] = ["user": user, "fetchedAt": Int(Date().timeIntervalSince1970),
                                        "firstDate": firstDate, "levels": levels]
            self.writeAtomicJSON(at: self.contributionsFile, object: cache)
            DispatchQueue.main.async { self.rebuildMenu() }
        }
    }

    func cachedGitHubUser() -> String? {
        guard let data = FileManager.default.contents(atPath: contributionsFile),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return root["user"] as? String
    }

    func detectGitHubUser() -> String? {
        for path in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
        where FileManager.default.isExecutableFile(atPath: path) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["api", "user", "--jq", ".login"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            guard (try? p.run()) != nil else { continue }
            p.waitUntilExit()
            if let d = try? pipe.fileHandleForReading.readToEnd(),
               let s = String(data: d, encoding: .utf8) {
                let login = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !login.isEmpty { return login }
            }
        }
        return nil
    }

    /// Render the heatmap: columns = weeks (last 17), rows = weekdays (Sun→Sat).
    func contributionsImage(levels: [Int], firstDate: String) -> NSImage {
        let cols = 17, rows = 7
        let sq: CGFloat = 11, gap: CGFloat = 3, pad: CGFloat = 12, radius: CGFloat = 2.5
        let offset = contribWeekday(firstDate)
        let totalCols = (offset + levels.count + 6) / 7
        let startCol = max(0, totalCols - cols)
        let gridW = CGFloat(cols) * sq + CGFloat(cols - 1) * gap
        let gridH = CGFloat(rows) * sq + CGFloat(rows - 1) * gap
        let w = gridW + pad * 2, h = gridH + pad * 2
        // Follow the menu's appearance — a hardcoded GitHub-dark panel floats
        // as a black rectangle on a light menu.
        let dark = isDarkAppearance()
        let palette = (dark ? ["#2d333b", "#0e4429", "#006d32", "#26a641", "#39d353"]
                            : ["#ebedf0", "#9be9a8", "#40c463", "#30a14e", "#216e39"]).map(contribColor)
        func cellRect(_ c: Int, _ r: Int) -> NSRect {
            NSRect(x: pad + CGFloat(c) * (sq + gap),
                   y: h - pad - CGFloat(r + 1) * sq - CGFloat(r) * gap, width: sq, height: sq)
        }
        let img = NSImage(size: NSSize(width: w, height: h))
        img.lockFocus()
        contribColor(dark ? "#1b1f24" : "#f6f8fa").setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: w, height: h), xRadius: 10, yRadius: 10).fill()
        for c in 0..<cols { for r in 0..<rows {
            palette[0].setFill()
            NSBezierPath(roundedRect: cellRect(c, r), xRadius: radius, yRadius: radius).fill()
        } }
        for i in 0..<levels.count {
            let g = offset + i, col = g / 7, row = g % 7
            if col < startCol { continue }
            let c = col - startCol
            if c >= cols { break }
            palette[min(max(levels[i], 0), 4)].setFill()
            NSBezierPath(roundedRect: cellRect(c, row), xRadius: radius, yRadius: radius).fill()
        }
        img.unlockFocus()
        return img
    }

    /// Whether the menu will render dark — drives the pre-rendered card images.
    func isDarkAppearance() -> Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    func contribColor(_ s: String) -> NSColor {
        var h = s; if h.hasPrefix("#") { h.removeFirst() }
        let v = UInt32(h, radix: 16) ?? 0
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                       blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }

    func contribWeekday(_ ymd: String) -> Int {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.timeZone = TimeZone(identifier: "UTC")
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        guard let d = f.date(from: ymd) else { return 0 }
        return cal.component(.weekday, from: d) - 1
    }

    // MARK: - X (Twitter) followers

    /// The menu-row text, or nil when no handle is set yet (→ show "Set Handle…").
    /// Kicks off a background refresh when the cache is missing or older than 6h.
    func twitterDisplay() -> String? {
        let cfg = readConfig()
        guard let raw = cfg["twitterHandle"] as? String, !raw.isEmpty else { return nil }
        let handle = normalizeHandle(raw)
        if let c = cachedTwitter(), c.handle == handle {
            if Date().timeIntervalSince1970 - c.fetchedAt > 6 * 3600 { fetchTwitterFollowers() }
            if let f = c.followers { return "X @\(handle) · \(groupedNumber(f)) followers" }
            return "X @\(handle) · followers unavailable"
        }
        fetchTwitterFollowers()
        return "X @\(handle) · loading followers…"
    }

    func cachedTwitter() -> (handle: String, followers: Int?, fetchedAt: TimeInterval)? {
        guard let data = FileManager.default.contents(atPath: twitterFile),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let handle = root["handle"] as? String else { return nil }
        let followers = (root["followers"] as? NSNumber)?.intValue
        let fetchedAt = (root["fetchedAt"] as? NSNumber)?.doubleValue ?? 0
        return (handle, followers, fetchedAt)
    }

    /// Refresh the follower count in the background, caching success or failure
    /// (so we show "unavailable" instead of hammering a blocked endpoint).
    func fetchTwitterFollowers() {
        guard !fetchingTwitter else { return }
        let cfg = readConfig()
        guard let raw = cfg["twitterHandle"] as? String, !raw.isEmpty else { return }
        let handle = normalizeHandle(raw)
        let bearer = twitterBearerToken()
        fetchingTwitter = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            defer { DispatchQueue.main.async { self.fetchingTwitter = false } }
            let followers = self.fetchFollowerCount(handle: handle, bearer: bearer)
            var cache: [String: Any] = ["handle": handle, "fetchedAt": Int(Date().timeIntervalSince1970)]
            if let f = followers { cache["followers"] = f }
            self.writeAtomicJSON(at: self.twitterFile, object: cache)
            DispatchQueue.main.async { self.rebuildMenu() }
        }
    }

    /// Official X API v2 when a bearer token is configured (reliable), otherwise
    /// a best-effort guest-token fallback (X often blocks this).
    func fetchFollowerCount(handle: String, bearer: String?) -> Int? {
        if let bearer = bearer, !bearer.isEmpty {
            guard let url = URL(string: "https://api.twitter.com/2/users/by/username/\(handle)?user.fields=public_metrics")
            else { return nil }
            var req = URLRequest(url: url)
            req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            guard let data = syncRequest(req), let root = twJSON(data),
                  let d = root["data"] as? [String: Any],
                  let pm = d["public_metrics"] as? [String: Any],
                  let f = (pm["followers_count"] as? NSNumber)?.intValue else { return nil }
            return f
        }
        return guestFollowerCount(handle: handle)
    }

    /// Public-web guest path: activate a guest token, then read UserByScreenName.
    /// The GraphQL query id / features rotate, so this is best-effort only.
    private func guestFollowerCount(handle: String) -> Int? {
        let webBearer = "AAAAAAAAAAAAAAAAAAAAANRILgAAAAAAnNwIzUejRCOuH5E6I8xnZz4puTs%3D1Zv7ttfk8LF81IUq16cHjhLTvJu4FA33AGWWjCpTnA"
        guard let activate = URL(string: "https://api.twitter.com/1.1/guest/activate.json") else { return nil }
        var areq = URLRequest(url: activate)
        areq.httpMethod = "POST"
        areq.setValue("Bearer \(webBearer)", forHTTPHeaderField: "Authorization")
        guard let ad = syncRequest(areq), let aj = twJSON(ad),
              let guest = aj["guest_token"] as? String else { return nil }

        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        let qid = "sLVLhk0bGj3MVFEKTdax1w"   // UserByScreenName (may change over time)
        let vars = "{\"screen_name\":\"\(handle)\"}"
        let features = "{\"hidden_profile_subscriptions_enabled\":true,\"rweb_tipjar_consumption_enabled\":true,\"responsive_web_graphql_exclude_directive_enabled\":true,\"verified_phone_label_enabled\":false,\"subscriptions_verification_info_is_identity_verified_enabled\":true,\"subscriptions_verification_info_verified_since_enabled\":true,\"highlights_tweets_tab_ui_enabled\":true,\"responsive_web_twitter_article_notes_tab_enabled\":true,\"subscriptions_feature_can_gift_premium\":true,\"creator_subscriptions_tweet_preview_api_enabled\":true,\"responsive_web_graphql_skip_user_profile_image_extensions_enabled\":false,\"responsive_web_graphql_timeline_navigation_enabled\":true}"
        guard let url = URL(string: "https://api.twitter.com/graphql/\(qid)/UserByScreenName?variables=\(enc(vars))&features=\(enc(features))")
        else { return nil }
        var greq = URLRequest(url: url)
        greq.setValue("Bearer \(webBearer)", forHTTPHeaderField: "Authorization")
        greq.setValue(guest, forHTTPHeaderField: "x-guest-token")
        guard let gd = syncRequest(greq), let gj = twJSON(gd),
              let d = gj["data"] as? [String: Any],
              let user = d["user"] as? [String: Any],
              let result = user["result"] as? [String: Any],
              let legacy = result["legacy"] as? [String: Any],
              let f = (legacy["followers_count"] as? NSNumber)?.intValue else { return nil }
        return f
    }

    private func twJSON(_ d: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    /// Exact integer with thousands separators, e.g. 1375 → "1,375".
    func groupedNumber(_ n: Int) -> String {
        let f = NumberFormatter(); f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    // MARK: - Research papers → Claude Code spinner tips

    func researchKeywords() -> [String] { (readConfig()["researchKeywords"] as? [String]) ?? [] }

    @objc func addResearchKeyword() {
        let alert = NSAlert()
        alert.messageText = "Add Research Keyword"
        alert.informativeText = "Claude Code's spinner tips will show recent arXiv papers matching your keywords."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        input.placeholderString = "e.g. diffusion models, LLM agents"
        alert.accessoryView = input
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let kw = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return }
        var kws = researchKeywords()
        if !kws.contains(where: { $0.caseInsensitiveCompare(kw) == .orderedSame }) { kws.append(kw) }
        updateConfig { $0["researchKeywords"] = kws }
        rebuildMenu()
        refreshResearchTips(force: true)
    }

    @objc func removeResearchKeyword(_ sender: Any) {
        guard let kw = (sender as? NSMenuItem)?.representedObject as? String else { return }
        var kws = researchKeywords()
        kws.removeAll { $0 == kw }
        updateConfig { $0["researchKeywords"] = kws }
        rebuildMenu()
        if !kws.isEmpty { refreshResearchTips(force: true) }
    }

    @objc func refreshResearchNow() { refreshResearchTips(force: true) }

    /// Fetch recent arXiv papers for the configured keywords and write them into
    /// Claude Code's spinner tips. Throttled to every 6h unless forced.
    func refreshResearchTips(force: Bool = false) {
        guard !fetchingResearch else { return }
        let kws = researchKeywords()
        guard !kws.isEmpty else { return }
        if !force, let last = (readConfig()["researchFetchedAt"] as? NSNumber)?.doubleValue,
           Date().timeIntervalSince1970 - last < 6 * 3600 { return }
        fetchingResearch = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            defer { DispatchQueue.main.async { self.fetchingResearch = false } }
            var tips: [String] = []
            var seen = Set<String>()
            for kw in kws {
                for title in self.fetchArxivTitles(keyword: kw, max: 8) {
                    if seen.insert(title.lowercased()).inserted { tips.append("🦖 \(title) — arXiv") }
                    if tips.count >= 40 { break }
                }
                if tips.count >= 40 { break }
            }
            guard !tips.isEmpty else { return }
            self.updateConfig {
                $0["researchTips"] = tips
                $0["researchFetchedAt"] = Int(Date().timeIntervalSince1970)
            }
            DispatchQueue.main.async { self.syncSpinnerTips() }
        }
    }

    func fetchArxivTitles(keyword: String, max: Int) -> [String] {
        let q = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
        guard let url = URL(string: "https://export.arxiv.org/api/query?search_query=all:\(q)&sortBy=submittedDate&sortOrder=descending&max_results=\(max)")
        else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        guard let data = syncRequest(req) else { return [] }
        let parser = XMLParser(data: data)
        let delegate = ArxivTitleParser()
        parser.delegate = delegate
        parser.parse()
        return delegate.titles
    }

    // MARK: - Usage → Claude Code spinner tips

    /// Per-project token-usage tip lines, mirroring the menu's
    /// "name — pct% · ctx/win tokens" format. Empty when disabled or uncomputed.
    func usageTips() -> [String] {
        guard usageTipsEnabled else { return [] }
        let projects = cachedProjects()
        if !projects.isEmpty {
            return projects.prefix(6).map {
                "📊 \($0.name) — \($0.pct)% · \(shortTokens($0.ctx))/\(shortTokens($0.win)) tokens · \(money($0.sessCost)) session"
            }
        }
        if let u = cachedUsage() {
            return ["📊 \(u.pct)% · \(shortTokens(u.ctx))/\(shortTokens(u.win)) tokens"]
        }
        return []
    }

    /// Most recently fetched arXiv research tips (persisted in config).
    func storedResearchTips() -> [String] { (readConfig()["researchTips"] as? [String]) ?? [] }

    /// Push the combined usage + research tips into Claude Code's spinner. When
    /// both are empty, restore Claude's default spinner tips.
    func syncSpinnerTips() {
        let tips = usageTips() + storedResearchTips()
        if tips.isEmpty { clearClaudeSpinnerTips() } else { updateClaudeSpinnerTips(tips) }
    }

    /// Remove our spinner-tip override so Claude Code's default tips return.
    func clearClaudeSpinnerTips() {
        editClaudeSettings { root in
            guard root["spinnerTipsOverride"] != nil else { return false }
            root.removeValue(forKey: "spinnerTipsOverride")
            return true
        }
    }

    /// Read ~/.claude/settings.json, set the spinner tips to `tips`, write atomically.
    func updateClaudeSpinnerTips(_ tips: [String]) {
        editClaudeSettings { root in
            // Skip the rewrite when nothing changed — usage refreshes whenever the menu opens.
            if (root["spinnerTipsEnabled"] as? Bool) == true,
               let prev = root["spinnerTipsOverride"] as? [String: Any],
               (prev["tips"] as? [String]) == tips { return false }
            root["spinnerTipsEnabled"] = true
            root["spinnerTipsOverride"] = ["excludeDefault": true, "tips": tips]
            return true
        }
    }

    /// Read-modify-write of Claude Code's settings that can never lose the
    /// user's hooks/permissions/env: an existing file that fails to parse
    /// (mid-edit, or caught mid-write) is left alone instead of being replaced
    /// by just our keys; a symlinked settings file is written through to its
    /// target; and if the file changes while we work, we skip this round.
    /// `mutate` returns false when there is nothing to write.
    private func editClaudeSettings(_ mutate: (inout [String: Any]) -> Bool) {
        let url = URL(fileURLWithPath: claudeSettingsFile).resolvingSymlinksInPath()
        let fm = FileManager.default
        func stamp() -> (Date?, Int?) {
            let a = try? fm.attributesOfItem(atPath: url.path)
            return (a?[.modificationDate] as? Date, (a?[.size] as? NSNumber)?.intValue)
        }
        let before = stamp()
        var root: [String: Any] = [:]
        if fm.fileExists(atPath: url.path) {
            guard let d = fm.contents(atPath: url.path),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }
            root = o
        }
        guard mutate(&root),
              let out = try? JSONSerialization.data(withJSONObject: root,
                                                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return }
        let after = stamp()
        guard before.0 == after.0, before.1 == after.1 else { return }
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".settings.json.agentbar-\(getpid()).tmp")
        guard (try? out.write(to: tmp)) != nil else { return }
        if rename(tmp.path, url.path) != 0 { try? fm.removeItem(at: tmp) }
    }

    /// Synchronous GET/POST (already called from a background queue).
    private func syncRequest(_ req: URLRequest) -> Data? {
        /// Shared with the URLSession callback, which can outlive our wait.
        final class Result: @unchecked Sendable {
            let lock = NSLock()
            var data: Data?
            var abandoned = false
        }
        let sem = DispatchSemaphore(value: 0)
        let result = Result()
        let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
            result.lock.lock(); defer { result.lock.unlock() }
            guard !result.abandoned else { return }   // caller already returned
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) { result.data = nil }
            else { result.data = data }
            sem.signal()
        }
        task.resume()
        let deadline = max(10, req.timeoutInterval + 1)
        if sem.wait(timeout: .now() + deadline) == .timedOut {
            result.lock.lock(); result.abandoned = true; result.lock.unlock()
            task.cancel()
            return nil
        }
        result.lock.lock(); defer { result.lock.unlock() }
        return result.data
    }

    /// Strip @, URLs, and query strings down to a bare handle.
    func normalizeHandle(_ s: String) -> String {
        var h = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = h.range(of: "(twitter|x)\\.com/", options: [.regularExpression, .caseInsensitive]) {
            h = String(h[r.upperBound...])
        }
        h = h.split(separator: "/").first.map(String.init) ?? h
        h = h.split(separator: "?").first.map(String.init) ?? h
        if h.hasPrefix("@") { h.removeFirst() }
        return h
    }

    @objc func setTwitterHandle() {
        let alert = NSAlert()
        alert.messageText = "X (Twitter) Followers"
        alert.informativeText = "Enter your @handle. Optionally paste an X API bearer token for reliable counts (the free fetch is often blocked by X)."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let cfg = readConfig()
        let acc = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 58))
        let handleField = NSTextField(frame: NSRect(x: 0, y: 32, width: 420, height: 24))
        handleField.placeholderString = "@yourhandle"
        handleField.stringValue = (cfg["twitterHandle"] as? String) ?? ""
        let tokenField = NSSecureTextField(frame: NSRect(x: 0, y: 2, width: 420, height: 24))
        tokenField.placeholderString = "API bearer token (optional)"
        tokenField.stringValue = twitterBearerToken() ?? ""
        acc.addSubview(handleField)
        acc.addSubview(tokenField)
        alert.accessoryView = acc
        NSApp.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let handle = normalizeHandle(handleField.stringValue)
        let token = tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        updateConfig { $0["twitterHandle"] = handle }
        if token.isEmpty {
            KeychainStore.delete(account: Self.twitterBearerAccount)
        } else {
            KeychainStore.save(token, account: Self.twitterBearerAccount)
        }
        try? FileManager.default.removeItem(atPath: twitterFile)   // clear stale cache
        rebuildMenu()
        if !handle.isEmpty { fetchTwitterFollowers() }
    }

    // MARK: - Session usage (context / time / cost from Claude Code transcripts)

    func cachedUsage() -> (pct: Int, ctx: Int, win: Int, runningSec: Double, costLine: String, computedAt: TimeInterval)? {
        guard let data = FileManager.default.contents(atPath: usageFile),
              let r = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func num(_ k: String) -> Double { ((r[k] as? NSNumber)?.doubleValue) ?? 0 }
        let ctx = Int(num("contextTokens")), win = max(Int(num("contextWindow")), 1)
        let pct = min(100, Int((Double(ctx) / Double(win)) * 100))
        let costLine = "Session \(money(num("sessionCost")))  ·  5h \(money(num("cost5h")))  ·  7d \(money(num("cost7d")))"
        return (pct, ctx, win, num("runningSec"), costLine, num("computedAt"))
    }

    func cachedCalendarMonthCost() -> Double? {
        guard let data = FileManager.default.contents(atPath: usageFile),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let value = (root["costCalendarMonth"] as? NSNumber)?.doubleValue else {
            return nil
        }
        return value
    }

    struct ProjectUsage { let name: String; let pct: Int; let ctx: Int; let win: Int
                          let sessCost: Double; let cost7d: Double; let runningSec: Double }

    /// Per-project usage from the cached usage.json (most-recent-active first).
    func cachedProjects() -> [ProjectUsage] {
        guard let data = FileManager.default.contents(atPath: usageFile),
              let r = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let arr = r["projects"] as? [[String: Any]] else { return [] }
        return arr.map { p in
            let ctx = (p["ctx"] as? NSNumber)?.intValue ?? 0
            let win = max((p["win"] as? NSNumber)?.intValue ?? 1, 1)
            return ProjectUsage(
                name: (p["name"] as? String) ?? "?",
                pct: min(100, Int(Double(ctx) / Double(win) * 100)),
                ctx: ctx, win: win,
                sessCost: (p["sessCost"] as? NSNumber)?.doubleValue ?? 0,
                cost7d: (p["cost7d"] as? NSNumber)?.doubleValue ?? 0,
                runningSec: (p["runningSec"] as? NSNumber)?.doubleValue ?? 0)
        }
    }

    /// Compute per-project context/cost/duration from the incremental index.
    /// The project's "current" session is its most-recently-modified
    /// non-subagent transcript (context = that session's latest message tokens);
    /// cost7d sums all of the project's transcripts, filtered by line timestamp.
    func computeProjectUsage(index: TranscriptUsageIndex, byProject: [String: [String]],
                             now: TimeInterval) -> [[String: Any]] {
        var out: [(lastActive: TimeInterval, dict: [String: Any])] = []
        let sevenDayStart = now - 7 * 86400
        for (projDir, paths) in byProject {
            let files = paths.compactMap { p in index.files[p].map { (p, $0) } }
                .sorted { $0.1.mtime < $1.1.mtime }   // originals claim duplicate ids first
            guard !files.isEmpty else { continue }
            let projCur = files.last { !$0.0.contains("/subagents/") }?.0
            let lastActive = files.last?.1.mtime ?? 0
            var seen = Set<Int>()
            var name = "", ctx = 0, sess = 0.0, c7d = 0.0, running = 0.0
            for (path, st) in files {
                if name.isEmpty, let n = st.cwdName { name = n }
                for e in st.entries {
                    let c = (e.key.map { seen.insert($0).inserted } ?? true) ? e.cost : 0
                    if (e.ts ?? now) > sevenDayStart { c7d += c }
                    if path == projCur { sess += c; ctx = e.ctx }
                }
                if path == projCur, let a = index.parseISO(st.firstTs), let b = index.parseISO(st.lastTs) {
                    running = b - a
                }
            }
            if name.isEmpty { name = decodeProjectDir(projDir) }
            let win = ctx > 200_000 ? 1_000_000 : 200_000
            out.append((lastActive, ["name": name, "ctx": ctx, "win": win,
                                     "sessCost": sess, "cost7d": c7d, "runningSec": running]))
        }
        return out.sorted { $0.lastActive > $1.lastActive }.prefix(10).map { $0.dict }
    }

    /// Fallback project name from the encoded dir, e.g. "-Users-me-agentbar" → "agentbar".
    func decodeProjectDir(_ s: String) -> String {
        let parts = s.split(separator: "-").map(String.init).filter { !$0.isEmpty }
        return parts.last ?? s
    }

    /// Refresh usage metrics in the background. Transcripts are indexed
    /// incrementally (only appended bytes are read, only usage lines parsed),
    /// and refreshes are throttled, so frequent hook events stay cheap.
    func computeUsage() {
        guard !computingUsage else { return }
        computingUsage = true
        usageQueue.async { [weak self] in
            guard let self = self else { return }
            defer { DispatchQueue.main.async { self.computingUsage = false } }
            let fm = FileManager.default
            let base = ("~/.claude/projects" as NSString).expandingTildeInPath
            guard let en = fm.enumerator(at: URL(fileURLWithPath: base),
                                         includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                                         options: [.skipsHiddenFiles]) else { return }
            let nowDate = Date()
            let now = nowDate.timeIntervalSince1970
            let monthStart = SubscriptionMath.calendarMonthStart(containing: nowDate).timeIntervalSince1970
            let sevenDayStart = now - 7 * 86400
            let oldestNeeded = min(sevenDayStart, monthStart)
            var present: [String: (size: UInt64, mtime: TimeInterval)] = [:]
            var byProject7d: [String: [String]] = [:]   // project dir → transcript paths (≤7d)
            let baseLen = base.count + 1
            for case let url as URL in en where url.pathExtension == "jsonl" {
                guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      let mtime = v.contentModificationDate?.timeIntervalSince1970, mtime > oldestNeeded else { continue }
                let full = url.path
                present[full] = (UInt64(v.fileSize ?? 0), mtime)
                if mtime > sevenDayStart {
                    let rel = full.count > baseLen ? String(full.dropFirst(baseLen)) : full
                    let projDir = rel.split(separator: "/").first.map(String.init) ?? rel
                    byProject7d[projDir, default: []].append(full)
                }
            }
            let index = self.usageIndex
            index.sync(present)

            // Current session = most-recently-modified non-subagent transcript (≤7d).
            let ordered = index.files.sorted { $0.value.mtime < $1.value.mtime }
            let cur = ordered.last { !$0.key.contains("/subagents/") && $0.value.mtime > sevenDayStart }?.key

            var cost5h = 0.0, cost7d = 0.0, costCalendarMonth = 0.0, sessCost = 0.0
            var ctxTokens = 0, running = 0.0
            var seen = Set<Int>()
            for (path, st) in ordered {
                for e in st.entries {
                    let c = (e.key.map { seen.insert($0).inserted } ?? true) ? e.cost : 0
                    if let ts = e.ts {
                        if ts > now - 5 * 3600 { cost5h += c }
                        if ts > sevenDayStart { cost7d += c }
                        if ts >= monthStart { costCalendarMonth += c }
                    }
                    if path == cur { sessCost += c; ctxTokens = e.ctx }
                }
                if path == cur, let a = index.parseISO(st.firstTs), let b = index.parseISO(st.lastTs) {
                    running = b - a
                }
            }
            let window = ctxTokens > 200_000 ? 1_000_000 : 200_000
            let projects = self.computeProjectUsage(index: index, byProject: byProject7d, now: now)
            let cache: [String: Any] = [
                "contextTokens": ctxTokens, "contextWindow": window, "runningSec": running,
                "sessionCost": sessCost, "cost5h": cost5h, "cost7d": cost7d,
                "costCalendarMonth": costCalendarMonth,
                "computedAt": Int(now), "projects": projects
            ]
            self.writeAtomicJSON(at: self.usageFile, object: cache)
            DispatchQueue.main.async { self.rebuildMenu(); self.syncSpinnerTips() }
        }
    }

    func usageCost(_ u: [String: Any], model: String?) -> Double {
        let p = pricing(model)
        return (Double(intVal(u["input_tokens"])) * p.0
              + Double(intVal(u["output_tokens"])) * p.1
              + Double(intVal(u["cache_creation_input_tokens"])) * p.2
              + Double(intVal(u["cache_read_input_tokens"])) * p.3) / 1_000_000
    }

    // USD per 1M tokens: (input, output, cache-write, cache-read). Estimates.
    func pricing(_ model: String?) -> (Double, Double, Double, Double) {
        let m = (model ?? "").lowercased()
        if m.contains("opus") { return (15, 75, 18.75, 1.5) }
        if m.contains("sonnet") { return (3, 15, 3.75, 0.3) }
        if m.contains("haiku") { return (0.8, 4, 1.0, 0.08) }
        if m.contains("fable") { return (5, 25, 6.25, 0.5) }
        return (15, 75, 18.75, 1.5)
    }

    func intVal(_ any: Any?) -> Int { (any as? NSNumber)?.intValue ?? 0 }

    func parseISO(_ s: String?) -> TimeInterval? {
        guard let s = s else { return nil }
        return MenuBarDelegate.isoFormatter.date(from: s)?.timeIntervalSince1970
    }
    static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    func shortTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return n % 1_000_000 == 0 ? "\(n / 1_000_000)M" : String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return "\(n / 1_000)K" }
        return "\(n)"
    }

    func fmtDuration(_ secs: Double) -> String {
        let s = Int(secs)
        let h = s / 3600, m = (s % 3600) / 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    func money(_ v: Double) -> String {
        if v >= 100 {
            let f = NumberFormatter(); f.numberStyle = .decimal; f.maximumFractionDigits = 0
            return "$" + (f.string(from: NSNumber(value: Int(v.rounded()))) ?? "\(Int(v))")
        }
        return String(format: "$%.2f", v)
    }

    func usdCents(_ cents: Decimal) -> String {
        let dollars = cents / Decimal(100)
        let number = NSDecimalNumber(decimal: dollars)
        return subscriptionCurrencyFormatter.string(from: number) ?? "$0.00"
    }

    func usdIntegerCents(_ amountCents: Int) -> String {
        usdCents(Decimal(amountCents))
    }

    func relativeRenewal(_ date: Date) -> String {
        let calendar = Calendar.autoupdatingCurrent
        let today = calendar.startOfDay(for: Date())
        let renewal = calendar.startOfDay(for: date)
        let relative = subscriptionRelativeFormatter.localizedString(for: renewal, relativeTo: today)
        let absolute = subscriptionRenewalDateFormatter.string(from: date)
        if relative.isEmpty {
            return absolute
        }
        return "\(relative) (\(absolute))"
    }

    /// A gamified context "fuel gauge": a segmented bar that fills and shifts
    /// green → amber → orange → red as the context window fills up.
    func contextMeter(pct: Int, ctx: Int, win: Int, runningSec: Double) -> NSView {
        let img = contextMeterImage(pct: pct, ctx: ctx, win: win, runningSec: runningSec)
        let padX: CGFloat = 14   // align with the other cards' insets
        let container = NSView(frame: NSRect(x: 0, y: 0, width: img.size.width + padX * 2, height: img.size.height + 6))
        let iv = NSImageView(frame: NSRect(x: padX, y: 3, width: img.size.width, height: img.size.height))
        iv.image = img
        iv.imageScaling = .scaleNone
        container.addSubview(iv)
        // The data lives in pixels — give VoiceOver a real description.
        container.setAccessibilityElement(true)
        container.setAccessibilityRole(.image)
        container.setAccessibilityLabel(
            "Context \(pct) percent used, \(shortTokens(ctx)) of \(shortTokens(win)) tokens, running \(fmtDuration(runningSec))")
        return container
    }

    func contextMeterImage(pct: Int, ctx: Int, win: Int, runningSec: Double) -> NSImage {
        // Width 292 lines the card up with the 320pt workspaces row (14pt
        // insets each side); colors follow the menu appearance.
        let w: CGFloat = 292, pad: CGFloat = 12, barH: CGFloat = 10, row1H: CGFloat = 16, row3H: CGFloat = 13
        let dark = isDarkAppearance()
        let (zone, word): (NSColor, String) = {
            if pct < 50 { return (contribColor(dark ? "#39d353" : "#1a7f37"), "Fresh") }
            if pct < 75 { return (contribColor(dark ? "#e3b341" : "#9a6700"), "Cruising") }
            if pct < 90 { return (contribColor(dark ? "#db6d28" : "#bc4c00"), "Filling up") }
            return (contribColor(dark ? "#e5534b" : "#cf222e"), "Almost full")
        }()
        let h = pad + row1H + 7 + barH + 7 + row3H + pad
        let img = NSImage(size: NSSize(width: w, height: h))
        img.lockFocus()
        contribColor(dark ? "#1b1f24" : "#f6f8fa").setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: w, height: h), xRadius: 10, yRadius: 10).fill()

        func text(_ s: String, x: CGFloat, topY: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor, rightTo: CGFloat? = nil) {
            let str = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
            let sz = str.size()
            let drawX = rightTo != nil ? rightTo! - sz.width : x
            str.draw(at: NSPoint(x: drawX, y: h - topY - sz.height))
        }
        // Plain "Context" — emoji in menu content fights the Apple-minimal look.
        text("Context", x: pad, topY: pad, size: 12.5, weight: .semibold,
             color: dark ? .white : contribColor("#1f2328"))
        text("\(pct)%  \(word)", x: 0, topY: pad, size: 12.5, weight: .semibold, color: zone, rightTo: w - pad)

        let barY = h - (pad + row1H + 7 + barH)
        let barW = w - pad * 2
        let n = 24, gap: CGFloat = 3
        let cellW = (barW - CGFloat(n - 1) * gap) / CGFloat(n)
        let filled = max(pct > 0 ? 1 : 0, Int((Double(pct) / 100.0 * Double(n)).rounded()))
        for i in 0..<n {
            let cx = pad + CGFloat(i) * (cellW + gap)
            (i < filled ? zone : contribColor(dark ? "#2d333b" : "#d0d7de")).setFill()
            NSBezierPath(roundedRect: NSRect(x: cx, y: barY, width: cellW, height: barH), xRadius: 2, yRadius: 2).fill()
        }
        text("\(shortTokens(ctx)) / \(shortTokens(win)) tokens  ·  \(fmtDuration(runningSec)) running",
             x: pad, topY: pad + row1H + 7 + barH + 7, size: 10.5, weight: .regular,
             color: contribColor(dark ? "#8b949e" : "#59636e"))
        img.unlockFocus()
        return img
    }

    /// Cached favicon (on a light tile so dark logos stay visible in dark mode),
    /// or a globe placeholder while it downloads.
    func bookmarkIcon(for urlString: String, size: CGFloat = 16) -> NSImage? {
        guard let host = URL(string: urlString)?.host else { return globePlaceholder(size) }
        let cached = (bookmarkIconsDir as NSString).appendingPathComponent("\(host).png")
        if let fav = NSImage(contentsOfFile: cached) {
            return iconTile(fav, size: size)
        }
        fetchIcon(forURL: urlString)
        return globePlaceholder(size)
    }

    func globePlaceholder(_ size: CGFloat = 16) -> NSImage? {
        let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        globe?.size = NSSize(width: size, height: size)
        return globe   // SF symbol: a template image, tints to the menu's text colour
    }

    /// Composite a favicon onto a rounded tile. Without this, a solid black
    /// logo (GitHub, Vercel) is invisible against a dark-mode menu. The tile
    /// is bright in both appearances but slightly toned in light mode so it
    /// reads as an icon well, not a stray white box.
    func iconTile(_ favicon: NSImage, size: CGFloat = 16) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size))
        img.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: size, height: size)
        (isDarkAppearance() ? NSColor.white : NSColor(srgbRed: 0.94, green: 0.94, blue: 0.95, alpha: 1)).setFill()
        NSBezierPath(roundedRect: rect, xRadius: size * 0.22, yRadius: size * 0.22).fill()
        favicon.draw(in: rect.insetBy(dx: size * 0.14, dy: size * 0.14), from: .zero, operation: .sourceOver, fraction: 1)
        img.unlockFocus()
        img.isTemplate = false
        return img
    }

    /// Download a domain's favicon into the cache, then rebuild the menu so the
    /// real icon replaces the placeholder. No-op if cached or already in flight.
    ///
    /// Tries the site's own /favicon.ico first — that yields the correct
    /// per-subdomain icon (e.g. Gmail's "M", not Google's generic "G") — then
    /// falls back to icon services that collapse to the root domain.
    func fetchIcon(forURL urlString: String) {
        guard let url = URL(string: urlString), let host = url.host,
              !fetchingIcons.contains(host) else { return }
        let cached = (bookmarkIconsDir as NSString).appendingPathComponent("\(host).png")
        if FileManager.default.fileExists(atPath: cached) { return }
        // A host whose icon can't be fetched was retried on every menu
        // rebuild; back off for 6 hours after a failure.
        if let failed = failedIcons[host], Date().timeIntervalSince(failed) < 6 * 3600 { return }
        var candidates: [URL]
        if Self.isPrivateHost(host) {
            // Intranet/localhost names must never be sent to third-party
            // icon services; ask the host itself, on the bookmark's scheme.
            let scheme = url.scheme?.lowercased() == "http" ? "http" : "https"
            let port = url.port.map { ":\($0)" } ?? ""
            candidates = [URL(string: "\(scheme)://\(host)\(port)/favicon.ico")].compactMap { $0 }
        } else {
            candidates = [
                "https://\(host)/favicon.ico",
                "https://icons.duckduckgo.com/ip3/\(host).ico",
                "https://www.google.com/s2/favicons?domain=\(host)&sz=64",
            ].compactMap(URL.init)
        }
        fetchingIcons.insert(host)
        try? FileManager.default.createDirectory(atPath: bookmarkIconsDir, withIntermediateDirectories: true)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            defer { DispatchQueue.main.async { self.fetchingIcons.remove(host) } }
            for src in candidates {
                var req = URLRequest(url: src)
                req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                req.timeoutInterval = 8
                guard let data = self.syncRequest(req), let img = NSImage(data: data),
                      let png = self.pngData(from: img) else { continue }
                try? png.write(to: URL(fileURLWithPath: cached))
                DispatchQueue.main.async { self.failedIcons[host] = nil; self.rebuildMenu() }
                return
            }
            DispatchQueue.main.async { self.failedIcons[host] = Date() }
        }
    }

    /// Loopback, link-local/.local, RFC 1918 and single-label (intranet) hosts.
    static func isPrivateHost(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local")
            || h.hasSuffix(".internal") || h.hasSuffix(".lan") || h.hasSuffix(".home.arpa") { return true }
        if h.contains(":") { return h == "::1" || h.hasPrefix("fe80") || h.hasPrefix("fc") || h.hasPrefix("fd") }
        let octets = h.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 {
            switch (octets[0], octets[1]) {
            case (127, _), (10, _), (192, 168), (169, 254), (0, _): return true
            case (172, let b) where (16...31).contains(b): return true
            default: return false
            }
        }
        return !h.contains(".")
    }

    /// Normalise an NSImage to PNG, picking its largest pixel representation so
    /// multi-resolution .ico files come out crisp.
    private func pngData(from img: NSImage) -> Data? {
        if let rep = img.representations.compactMap({ $0 as? NSBitmapImageRep })
            .max(by: { $0.pixelsWide < $1.pixelsWide }),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        guard let tiff = img.tiffRepresentation, let bmp = NSBitmapImageRep(data: tiff) else { return nil }
        return bmp.representation(using: .png, properties: [:])
    }

    func writeWorkspaceRegistry(_ mutate: (inout [Workspace]) -> Void) {
        withStateLock {
            var items = workspaceRegistry()
            mutate(&items)
            var seen = Set<String>()
            let encodedItems = items.compactMap { workspace -> [String: Any]? in
                guard !workspace.path.isEmpty, !seen.contains(workspace.path) else { return nil }
                seen.insert(workspace.path)
                return [
                    "name": workspace.name,
                    "path": workspace.path,
                    "lastSeen": Int(workspace.lastSeen)
                ]
            }
            let root: [String: Any] = ["workspaces": Array(encodedItems.prefix(30))]
            guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return }
            writeAtomicData(at: workspacesFile, data: data)
        }
    }

    @objc func toggleLogin() {
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
                else { try SMAppService.mainApp.register() }
            } catch { NSLog("Agentbar login toggle error: \(error)") }
            // Registered but blocked in System Settings: re-registering does
            // nothing, so send the user to the switch that actually matters.
            if SMAppService.mainApp.status == .requiresApproval {
                let alert = NSAlert()
                alert.messageText = "Allow Agentbar in Login Items"
                alert.informativeText = "macOS needs you to turn Agentbar on in System Settings → General → Login Items before it can start at login."
                alert.addButton(withTitle: "Open Login Items")
                alert.addButton(withTitle: "Cancel")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
            }
        }
        rebuildMenu()
    }

    @objc func testIsland() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: islandPath)
        p.arguments = ["Terminal · demo — Bash: rm -rf /tmp/build  (test)", "--timeout", "20"]
        try? p.run()
    }

    // "Export" means a save dialog per the HIG — not opening raw .jsonl in
    // whatever app happens to claim the extension.
    @objc func exportAudit() {
        let panel = NSSavePanel()
        panel.title = "Export Audit Log"
        panel.nameFieldStringValue = "agentbar-audit-\(ISO8601DateFormatter().string(from: Date()).prefix(10)).jsonl"
        panel.canCreateDirectories = true
        presentAsRegularApp(panel) { [weak self] response in
            guard let self = self, response == .OK, let dest = panel.url else { return }
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: self.historyFile), to: dest)
                NSWorkspace.shared.activateFileViewerSelecting([dest])
            } catch {
                let alert = NSAlert()
                alert.messageText = "Could not export the audit log"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    @objc func openPolicy() {
        if !FileManager.default.fileExists(atPath: policyFile) {
            try? FileManager.default.createDirectory(atPath: islandDir, withIntermediateDirectories: true)
            let starter = """
            {
              "version": 1,
              "rules": []
            }
            """
            try? starter.write(toFile: policyFile, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: policyFile))
    }

    @objc func reviewChanges(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? [String: String],
              let path = payload["path"], let base = payload["base"],
              // gitBase comes from history.jsonl; only a commit id may reach
              // git as a positional argument (not e.g. "--output=…").
              base.range(of: "^[0-9a-f]{7,64}$", options: .regularExpression) != nil else { return }

        let project = payload["project"] ?? URL(fileURLWithPath: path).lastPathComponent
        let request = payload["request"] ?? "Agent request"
        // git diff + untracked reads can take seconds on a big repo: do them
        // off the main thread, then show the window.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var diff = self.gitOutput(path: path, arguments: ["diff", "--no-ext-diff", "--no-color", "--unified=3", base, "--"])
            diff += self.untrackedPatch(path: path)
            let files = self.parseReviewFiles(diff)
            DispatchQueue.main.async {
                self.showReviewWindow(project: project, request: request, files: files)
            }
        }
    }

    private func showReviewWindow(project: String, request: String, files: [ReviewFile]) {
        let window = changesWindow ?? NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Changes — \(project)"
        window.minSize = NSSize(width: 800, height: 500)
        window.isReleasedWhenClosed = false

        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: window.contentView?.bounds ?? .zero, configuration: configuration)
        webView.autoresizingMask = [.width, .height]
        webView.loadHTMLString(reviewHTML(project: project, request: request, files: files), baseURL: nil)
        window.contentView = webView

        if changesWindow == nil { window.center() }
        changesWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func untrackedPatch(path: String) -> String {
        let root = gitOutput(path: path, arguments: ["rev-parse", "--show-toplevel"])
        guard !root.isEmpty else { return "" }
        let names = gitOutput(path: path, arguments: ["ls-files", "--others", "--exclude-standard"])
            .split(separator: "\n").map(String.init)
        var patch = ""
        for name in names.prefix(100) {
            let rootURL = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
            // Resolve symlinks: an untracked link to ~/.ssh/… must not be
            // read into the review page.
            let fileURL = rootURL.appendingPathComponent(name).resolvingSymlinksInPath()
            guard fileURL.path.hasPrefix(rootURL.resolvingSymlinksInPath().path + "/"),
                  let data = try? Data(contentsOf: fileURL), data.count <= 512_000 else { continue }
            guard let content = String(data: data, encoding: .utf8), !content.contains("\0") else { continue }
            let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
            patch += "\ndiff --git a/\(name) b/\(name)\nnew file mode 100644\n--- /dev/null\n+++ b/\(name)\n@@ -0,0 +1,\(lines.count) @@\n"
            patch += lines.map { "+" + $0 }.joined(separator: "\n") + "\n"
        }
        return patch
    }

    func gitOutput(path: String, arguments: [String]) -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "core.fsmonitor=false", "-C", path] + arguments
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return "Unable to read repository changes: \(error.localizedDescription)"
        }
    }

    func parseReviewFiles(_ patch: String) -> [ReviewFile] {
        let hunkPattern = try? NSRegularExpression(pattern: #"@@ -(\d+)(?:,\d+)? \+(\d+)"#)
        var files: [ReviewFile] = []
        var path = ""
        var additions = 0, deletions = 0
        var hunks: [ReviewHunk] = []
        var header = ""
        var rows: [ReviewRow] = []
        var oldLine = 0, newLine = 0
        var removed: [(Int, String)] = [], added: [(Int, String)] = []

        func flushBlock() {
            let count = max(removed.count, added.count)
            for index in 0..<count {
                let left = index < removed.count ? removed[index] : nil
                let right = index < added.count ? added[index] : nil
                rows.append(ReviewRow(oldNumber: left?.0, newNumber: right?.0, oldText: left?.1, newText: right?.1, kind: left != nil && right != nil ? "changed" : (left != nil ? "removed" : "added")))
            }
            removed.removeAll(); added.removeAll()
        }
        func flushHunk() {
            flushBlock()
            if !header.isEmpty { hunks.append(ReviewHunk(header: header, rows: rows)) }
            header = ""; rows.removeAll()
        }
        func flushFile() {
            flushHunk()
            if !path.isEmpty { files.append(ReviewFile(path: path, additions: additions, deletions: deletions, hunks: hunks)) }
            path = ""; additions = 0; deletions = 0; hunks.removeAll()
        }

        for raw in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("diff --git ") {
                flushFile()
                if let range = line.range(of: " b/", options: .backwards) {
                    path = String(line[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                }
            } else if line.hasPrefix("+++ b/") {
                path = String(line.dropFirst(6))
            } else if line.hasPrefix("@@") {
                flushHunk()
                header = line
                let ns = line as NSString
                if let match = hunkPattern?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)), match.numberOfRanges >= 3 {
                    oldLine = Int(ns.substring(with: match.range(at: 1))) ?? 0
                    newLine = Int(ns.substring(with: match.range(at: 2))) ?? 0
                }
            } else if !header.isEmpty && line.hasPrefix("-") && !line.hasPrefix("---") {
                removed.append((oldLine, String(line.dropFirst()))); oldLine += 1; deletions += 1
            } else if !header.isEmpty && line.hasPrefix("+") && !line.hasPrefix("+++") {
                added.append((newLine, String(line.dropFirst()))); newLine += 1; additions += 1
            } else if !header.isEmpty && line.hasPrefix(" ") {
                flushBlock()
                let text = String(line.dropFirst())
                rows.append(ReviewRow(oldNumber: oldLine, newNumber: newLine, oldText: text, newText: text, kind: "context"))
                oldLine += 1; newLine += 1
            }
        }
        flushFile()
        return files
    }

    func reviewHTML(project: String, request: String, files: [ReviewFile]) -> String {
        let totalAdditions = files.reduce(0) { $0 + $1.additions }
        let totalDeletions = files.reduce(0) { $0 + $1.deletions }
        let navigation = files.enumerated().map { index, file in
            "<button class=\"file-link\" data-path=\"\(htmlEscape(file.path.lowercased()))\" onclick=\"document.getElementById('file-\(index)').scrollIntoView({behavior:'smooth'})\"><span>\(htmlEscape(file.path))</span><b class=\"adds\">+\(file.additions)</b><b class=\"dels\">−\(file.deletions)</b></button>"
        }.joined()
        let panels = files.enumerated().map { index, file in
            let hunks = file.hunks.map { hunk in
                let body = hunk.rows.map { row in
                    "<tr class=\"\(row.kind)\"><td class=\"ln\">\(row.oldNumber.map(String.init) ?? "")</td><td class=\"code old\">\(htmlEscape(row.oldText ?? ""))</td><td class=\"ln\">\(row.newNumber.map(String.init) ?? "")</td><td class=\"code new\">\(htmlEscape(row.newText ?? ""))</td></tr>"
                }.joined()
                return "<tr class=\"hunk\"><td colspan=\"4\">\(htmlEscape(hunk.header))</td></tr>" + body
            }.joined()
            return "<section class=\"file\" id=\"file-\(index)\"><header><span>⌄ &nbsp; \(htmlEscape(file.path))</span><span><b class=\"adds\">+\(file.additions)</b> <b class=\"dels\">−\(file.deletions)</b></span></header><div class=\"diff-scroll\"><table>\(hunks)</table></div></section>"
        }.joined()
        let empty = files.isEmpty ? "<div class=\"empty\"><h2>No changes found</h2><p>The workspace still matches its state before this request.</p></div>" : ""

        return """
        <!doctype html><html><head><meta charset="utf-8"><style>
        *{box-sizing:border-box}html,body{margin:0;height:100%;background:#0d1117;color:#d7dde5;font:13px -apple-system,BlinkMacSystemFont,sans-serif}body{overflow:hidden}.app{display:grid;grid-template-columns:290px 1fr;height:100%}aside{border-right:1px solid #30363d;background:#0b1016;padding:18px 14px;overflow:auto}.side-title{font-size:17px;font-weight:700;margin:2px 8px 14px}.search{width:100%;background:#111820;border:1px solid #3b4552;border-radius:8px;color:#d7dde5;padding:10px 12px;outline:none}.summary{color:#8b949e;margin:14px 8px 10px}.file-link{width:100%;display:grid;grid-template-columns:1fr auto auto;gap:7px;text-align:left;border:0;background:transparent;color:#c9d1d9;padding:9px 8px;border-radius:7px;cursor:pointer}.file-link:hover{background:#161f29}.file-link span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}main{overflow:auto;padding:0 24px 40px}.top{position:sticky;top:0;z-index:3;background:rgba(13,17,23,.94);backdrop-filter:blur(14px);padding:20px 0 16px;border-bottom:1px solid #21262d}.top h1{font-size:20px;margin:0 0 6px}.top p{color:#8b949e;margin:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.file{margin-top:22px;border:1px solid #30363d;border-radius:10px;overflow:hidden;background:#0d1117}.file>header{display:flex;justify-content:space-between;padding:13px 16px;background:#111820;border-bottom:1px solid #30363d;font:600 13px ui-monospace,SFMono-Regular,Menlo,monospace}.adds{color:#3fb950}.dels{color:#f85149}.diff-scroll{overflow:auto}table{width:100%;min-width:980px;border-collapse:collapse;table-layout:fixed;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace}td{vertical-align:top}.ln{width:48px;padding:0 9px;text-align:right;color:#6e7681;background:#0b1016;border-right:1px solid #21262d;user-select:none}.code{width:calc(50% - 48px);padding:0 12px;white-space:pre;border-right:1px solid #30363d}.changed .old,.removed .old{background:#3f1d24}.changed .new,.added .new{background:#173b24}.removed .new,.added .old{background:#090d12}.hunk td{padding:5px 12px;background:#14213a;color:#8ab4f8;border-top:1px solid #23385f;border-bottom:1px solid #23385f}.empty{text-align:center;color:#8b949e;padding:120px 20px}.empty h2{color:#d7dde5}::-webkit-scrollbar{width:10px;height:10px}::-webkit-scrollbar-thumb{background:#30363d;border-radius:8px}
        </style></head><body><div class="app"><aside><div class="side-title">Changes</div><input class="search" placeholder="Search changed files" oninput="var q=this.value.toLowerCase();document.querySelectorAll('.file-link').forEach(function(x){x.style.display=x.dataset.path.includes(q)?'grid':'none'})"><div class="summary">\(files.count) files &nbsp; <b class="adds">+\(totalAdditions)</b> &nbsp; <b class="dels">−\(totalDeletions)</b></div>\(navigation)</aside><main><div class="top"><h1>\(htmlEscape(project))</h1><p>Request: \(htmlEscape(request))</p></div>\(empty)\(panels)</main></div></body></html>
        """
    }

    func htmlEscape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    @objc func quit() { NSApp.terminate(nil) }
}

// `agentbar --mcp`: stdio MCP server agents launch to read the Studio.
if CommandLine.arguments.contains("--mcp") { StudioMCP.run() }

let app = NSApplication.shared
let delegate = MenuBarDelegate()
app.delegate = delegate
app.run()
