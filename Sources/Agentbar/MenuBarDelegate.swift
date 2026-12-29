// The menu bar app: stored state. Behaviour lives in the MenuBar+*.swift extensions.

import AppKit
import AgentbarCore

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
    var subscriptionReminderCheckInFlight = false
    var subscriptionReminderCheckPending = false
    var browserHotKey: GlobalHotKey?              // ⌥⌘B toggle
    let terminalTabs = TerminalTabsController()   // tab strip above the terminal
    var tabsHotKey: GlobalHotKey?                 // ⌥⌘T toggle
    let bookmarkStrip = BookmarkStripController() // bookmark logos beside the icon
    let netSpeed = NetworkSpeedMonitor()          // ↓/↑ throughput beside the counter
    let localServers = LocalServersModel()        // localhost dev servers + stop
    let studio = StudioWindowController()         // editor + terminal + preview window
    var studioHotKey: GlobalHotKey?               // ⌥⌘J toggle
    weak var localServersItemRef: NSMenuItem?
    let tinytosh = TinytoshModel()                // Tinytosh desk display on the LAN
    weak var tinytoshItemRef: NSMenuItem?
    lazy var subscriptionCurrencyFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter
    }()
    lazy var subscriptionRenewalDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        return formatter
    }()
    lazy var subscriptionRelativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()
    /// Resolved path of the island-prompt binary bundled beside this app.
    /// A `let` (not lazy): it is read from the bridge's background queue.
    let islandExecutablePath: String? = Bundle.main.executableURL?
        .deletingLastPathComponent().appendingPathComponent("island-prompt")
        .resolvingSymlinksInPath().path
    // Rebuilding an open, tracking menu makes rows shift under the pointer
    // (and misclicks land near Quit). Data refreshes that arrive while the
    // menu is open wait until it closes.
    var menuIsOpen = false
    var menuNeedsRebuild = false
}
