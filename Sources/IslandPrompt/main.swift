// island-prompt.swift — a Dynamic Island-style approve/disapprove prompt at the MacBook notch.
//
// Usage:   island-prompt "Bash: rm -rf /tmp/build" [--source "Terminal · proj · ttys003"]
//                                                   [--app-path /Applications/Cursor.app] [--timeout 30] [--notify]
//                                                   [--relay-terminal --tty ttys003 --bridge-path ~/.island/bar.sock]
// Prints:  "Approve" | "AlwaysApprove" | "Disapprove"  to stdout, or nothing on
//          timeout/dismiss. AlwaysApprove = allow AND save a don't-ask-again rule.
// --notify: announcement-only mode for interactive prompts (questions, plan
//           approval) that must be answered in the terminal. No decision
//           buttons, never prints; clicking the pill focuses the requester.
// --relay-terminal: keep Allow/Deny buttons while Codex shows its native prompt;
//           clicks are relayed through the Agentbar menu-bar app to that prompt.
// --no-always: hide the "Always" button — used when the terminal's own prompt
//           offers no don't-ask-again option (no permission_suggestions).
// --app-path: a .app bundle whose real icon is shown in the source pill — lets
//             the prompt display whichever IDE/terminal is asking, generically.
// Build:   swiftc -O -o island-prompt island-prompt.swift -framework SwiftUI -framework AppKit
//
// Faceless GUI (no Dock icon). Renders a black pill hanging under the notch,
// springs open with the request + two buttons, returns the click, exits.

import SwiftUI
import AppKit
import AgentbarCore

// MARK: - Args
/// The command is what the human approves, so render it faithfully: newlines
/// become a visible ↵ (a second command can't hide below the fold), other
/// control characters become spaces, and bidi overrides / zero-width
/// characters (which can visually reorder or hide text) become a visible �.
func visibleText(_ s: String) -> String {
    var out = String.UnicodeScalarView()
    for u in s.unicodeScalars {
        switch u.value {
        case 0x0A, 0x0D: out.append(contentsOf: " ↵ ".unicodeScalars)
        case 0x00...0x1F, 0x7F...0x9F: out.append(" ")
        case 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF:
            out.append("\u{FFFD}")
        default: out.append(u)
        }
    }
    return String(out)
}

let rawArgs = Array(CommandLine.arguments.dropFirst())
var message = "Claude wants to run a tool"
var source = ""                 // which terminal is asking: "Terminal · project · ttys003"
var appPath = ""                // .app bundle of the requesting IDE, for its logo
var timeout: Double = 30
let notice = ProcessInfo.processInfo.environment["AGENTBAR_NOTICE"]
var notifyMode = notice != nil          // announce-only: no decision buttons, no output
var canAlways = true            // false when the terminal offers no don't-ask-again
var slot = 0                    // concurrent-request offset so pills never stack
var persistAfterParent = false  // native CLI prompt owns the decision after hook exits
var relayTerminal = false       // buttons answer the already-open native CLI prompt
var requestTTY = ""             // exact terminal session, e.g. ttys003
var termProgram = ""            // Apple_Terminal / iTerm.app / vscode / ...
var bridgePath = (NSHomeDirectory() as NSString).appendingPathComponent(".island/bar.sock")
do {
    var i = 0
    var msgParts: [String] = []
    while i < rawArgs.count {
        let a = rawArgs[i]
        if a == "--timeout",  i + 1 < rawArgs.count { timeout = clampTimeout(Double(rawArgs[i + 1]) ?? 30); i += 2; continue }
        if a == "--source",   i + 1 < rawArgs.count { source = rawArgs[i + 1]; i += 2; continue }
        if a == "--app-path", i + 1 < rawArgs.count { appPath = rawArgs[i + 1]; i += 2; continue }
        if a == "--notify" { notifyMode = true; i += 1; continue }
        if a == "--persist-after-parent" { persistAfterParent = true; i += 1; continue }
        if a == "--relay-terminal" { relayTerminal = true; i += 1; continue }
        if a == "--tty", i + 1 < rawArgs.count { requestTTY = rawArgs[i + 1]; i += 2; continue }
        if a == "--term-program", i + 1 < rawArgs.count { termProgram = rawArgs[i + 1]; i += 2; continue }
        if a == "--bridge-path", i + 1 < rawArgs.count { bridgePath = rawArgs[i + 1]; i += 2; continue }
        if a == "--no-always" { canAlways = false; i += 1; continue }
        if a == "--slot", i + 1 < rawArgs.count { slot = max(0, min(Int(rawArgs[i + 1]) ?? 0, 4)); i += 2; continue }
        msgParts.append(a); i += 1
    }
    if !msgParts.isEmpty { message = visibleText(msgParts.joined(separator: " ")) }
}
timeout = clampTimeout(timeout)

// The requesting app's real icon, loaded from its bundle. Whatever IDE/terminal
// launched Claude — VS Code, Cursor, Ghostty, Blueberry, anything — this renders
// its actual logo. nil when no resolvable bundle was passed (falls back to the
// generic terminal glyph in the view).
let appIcon: NSImage? = {
    guard !appPath.isEmpty, FileManager.default.fileExists(atPath: appPath) else { return nil }
    return NSWorkspace.shared.icon(forFile: appPath)
}()

// MARK: - Decision plumbing
let decisionGate = DecisionGate()

func relayToNativePrompt(_ value: String) {
    let decision: String
    switch value {
    case "Approve": decision = "allow"
    case "Disapprove": decision = "deny"
    default: return
    }
    let body: [String: String] = [
        "op": "approval",
        "decision": decision,
        "tty": requestTTY,
        "termProgram": termProgram,
        "appPath": appPath,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
          let line = String(data: data, encoding: .utf8),
          let reply = LocalBridge.request(path: bridgePath, line: line),
          reply.contains(#""ok":true"#) else {
        // Fail closed: focus the requester but inject no key if the trusted
        // menu-bar relay is unavailable. The native prompt remains actionable.
        if !appPath.isEmpty {
            NSWorkspace.shared.openApplication(
                at: URL(fileURLWithPath: appPath),
                configuration: NSWorkspace.OpenConfiguration()
            )
        }
        return
    }
}

func decide(_ value: String?) -> Never {
    decisionGate.runOnce {
        if relayTerminal {
            if let v = value { relayToNativePrompt(v) }
        } else if let v = value {
            FileHandle.standardOutput.write(Data((v + "\n").utf8))
        }
    }
    NSApplication.shared.terminate(nil)
    exit(0)
}

// MARK: - Notch transition
/// Lay out the panel once at its final size. The compositor reveals it from
/// the hardware notch without scaling type, buttons or the command preview.
final class NotchSurface: NSView {
    private let aperture = CALayer()
    private let countdown = CALayer()
    private let content = NSView()
    private let collapsed: CGRect
    private let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private var closing = false

    init(host: NSView, size: CGSize, notch: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        let attached = notch.height > 0
        collapsed = CGRect(x: 0, y: 0, width: attached ? notch.width : size.width * 0.86,
                           height: attached ? notch.height : 12)
        super.init(frame: rect)
        wantsLayer = true
        guard let layer else { return }
        layer.backgroundColor = NSColor.black.cgColor
        aperture.backgroundColor = NSColor.black.cgColor
        aperture.cornerRadius = attached ? 26 : 22
        aperture.cornerCurve = .continuous
        // This NSView is unflipped. Its top edge is at maxY.
        aperture.maskedCorners = attached ? [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        aperture.anchorPoint = CGPoint(x: 0.5, y: 1)
        aperture.position = CGPoint(x: rect.midX, y: rect.maxY)
        aperture.bounds = reduced ? rect : collapsed
        layer.mask = aperture

        content.frame = rect
        content.wantsLayer = true
        content.alphaValue = 0
        addSubview(content)
        host.frame = rect
        content.addSubview(host)
        host.layoutSubtreeIfNeeded()

        let track = CALayer()
        track.frame = CGRect(x: 26, y: 12, width: size.width - 52, height: 2)
        track.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        track.cornerRadius = 1
        content.layer?.addSublayer(track)
        countdown.anchorPoint = CGPoint(x: 0, y: 0.5)
        countdown.frame = track.bounds
        countdown.cornerRadius = 1
        countdown.backgroundColor = NSColor.white.withAlphaComponent(0.52).cgColor
        track.addSublayer(countdown)
    }

    required init?(coder: NSCoder) { fatalError("NotchSurface is created programmatically") }

    private func animate(_ layer: CALayer, _ key: String, from: Any, to: Any,
                         duration: Double, timing: CAMediaTimingFunction) {
        let motion = CABasicAnimation(keyPath: key)
        motion.fromValue = from
        motion.toValue = to
        motion.duration = duration
        motion.timingFunction = timing
        layer.add(motion, forKey: key)
    }

    func reveal(timeout: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        aperture.bounds = bounds
        if !reduced {
            animate(aperture, "bounds", from: collapsed, to: bounds, duration: 0.32,
                    timing: CAMediaTimingFunction(controlPoints: 0.18, 0.86, 0.24, 1))
        }
        content.alphaValue = 1
        if let layer = content.layer {
            animate(layer, "opacity", from: 0, to: 1, duration: reduced ? 0.12 : 0.26,
                    timing: CAMediaTimingFunction(controlPoints: 0.42, 0, 0.28, 1))
        }
        if !reduced {
            countdown.transform = CATransform3DMakeScale(0, 1, 1)
            animate(countdown, "transform.scale.x", from: 1, to: 0, duration: timeout,
                    timing: CAMediaTimingFunction(name: .linear))
        }
        CATransaction.commit()
    }

    func retract(_ decision: String?) {
        guard !closing else { return }
        closing = true
        window?.ignoresMouseEvents = true
        let duration = reduced ? 0.09 : 0.18
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !reduced {
            let current = aperture.presentation()?.bounds ?? aperture.bounds
            aperture.bounds = collapsed
            animate(aperture, "bounds", from: current, to: collapsed, duration: duration,
                    timing: CAMediaTimingFunction(controlPoints: 0.46, 0, 0.72, 0.55))
        }
        if let layer = content.layer {
            let current = layer.presentation()?.opacity ?? layer.opacity
            content.alphaValue = 0
            animate(layer, "opacity", from: current, to: 0, duration: duration * 0.75,
                    timing: CAMediaTimingFunction(name: .easeOut))
        }
        CATransaction.commit()
        // A bounded delay also completes the decision if the display sleeps.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { decide(decision) }
    }
}


// Keyboard / lifecycle events routed from AppKit into the SwiftUI view.
extension Notification.Name {
    static let islandDefer = Notification.Name("sudoor.island.defer")   // Esc / SIGTERM: dismiss without a decision
    static let islandAllow = Notification.Name("sudoor.island.allow")   // ⌘⏎
    static let islandDeny  = Notification.Name("sudoor.island.deny")    // ⌘D
}

// MARK: - Island view
struct IslandView: View {
    let title: String
    let detail: String
    let source: String
    let appIcon: NSImage?               // requesting IDE's real logo, if resolved
    let notify: Bool                    // announce-only: the answer lives in the CLI
    let showAlways: Bool                // mirror the terminal: only when it offers don't-ask-again
    let inset: CGFloat
    let onDecision: (String?) -> Void   // "Approve" | "AlwaysApprove" | "Disapprove" | nil(timeout)

    // Bring the asking IDE/terminal forward so the user can answer its prompt.
    func focusRequester() {
        if !appPath.isEmpty {
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath),
                                               configuration: NSWorkspace.OpenConfiguration())
        }
    }

    @State private var hoverApprove = false
    @State private var hoverAlways = false
    @State private var hoverDeny = false

    var body: some View {
        VStack(alignment: .leading, spacing: notice == nil ? 13 : 7) {
            HStack(spacing: 9) {
                Image(systemName: notice == "Task complete" ? "checkmark.circle.fill" : (notify ? "bell.fill" : "lock.shield.fill"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(notice == "Task complete" ? Color.mint : Color.orange)
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                Button(action: { onDecision(nil) }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 24, height: 24)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(notice == nil ? "Dismiss and defer to terminal" : "Dismiss")
            }
            if notice != nil {
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.82))
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(4)
                    .padding(.leading, 24)
            } else {
                // Which terminal window is asking — the prominent identifier.
                if !source.isEmpty {
                    HStack(spacing: 6) {
                        if let icon = appIcon {
                            // The real logo of whatever IDE/terminal is asking.
                            Image(nsImage: icon)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 16, height: 16)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        } else {
                            Image(systemName: "terminal.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        Text(source)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.13))
                    .clipShape(Capsule())
                }

                // The actual command / file being requested — the content the
                // decision is about, so it gets legible weight (not fine
                // print) and enough lines that chained commands stay visible.
                // Never truncate: a benign head and tail must not hide a
                // "; curl … | sh" in the middle. Long commands scroll.
                if !detail.isEmpty {
                    let commandText = Text(detail)
                        .font(.system(size: 12, weight: .regular, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityLabel("Command: \(detail)")
                    if detail.count > 220 {
                        ScrollView(.vertical) { commandText.frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(height: 96)
                        Text("Scroll to read the full command")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.5))
                    } else {
                        commandText
                    }
                }

                // Notify mode: the options live in the terminal — one action,
                // jump there. Decision mode: No / Yes-don't-ask-again / Yes.
                if notify {
                    Button(action: { focusRequester(); onDecision(nil) }) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.right.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text("Answer in the terminal")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Color.white.opacity(hoverApprove ? 1.0 : 0.92))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .onHover { hoverApprove = $0 }
                } else {
                    HStack(spacing: 8) {
                        Button(action: { onDecision("Disapprove") }) {
                            Text("Deny")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.9))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(Color.white.opacity(hoverDeny ? 0.16 : 0.10))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .onHover { hoverDeny = $0 }
                        .accessibilityLabel("Deny")
                        .accessibilityHint("Refuse this command")

                        if showAlways {
                            // "Always Allow", not "Always": the label itself must
                            // say this persists a rule — tooltips rarely render on
                            // a shielding-level borderless window.
                            Button(action: { onDecision("AlwaysApprove") }) {
                                Text("Always Allow")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(Color.white.opacity(hoverAlways ? 0.30 : 0.22))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .onHover { hoverAlways = $0 }
                            .help("Allow and don't ask again for this command")
                            .accessibilityLabel("Always allow")
                            .accessibilityHint("Allow and save a rule so this command is not asked about again")
                        }

                        Button(action: { onDecision("Approve") }) {
                            Text("Allow")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.black)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(Color.white.opacity(hoverApprove ? 1.0 : 0.92))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .onHover { hoverApprove = $0 }
                        .accessibilityLabel("Allow")
                        .accessibilityHint("Approve this command once")
                    }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, inset + 10)
        .padding(.bottom, 26)
        .frame(width: notice == nil ? 400 : 350)
        .fixedSize(horizontal: false, vertical: true)
        .preferredColorScheme(.dark)
        // Keyboard (once the pill is clicked and the panel becomes key) and
        // SIGTERM (superseded by a newer request) both route through AppKit.
        .onReceive(NotificationCenter.default.publisher(for: .islandDefer)) { _ in onDecision(nil) }
        .onReceive(NotificationCenter.default.publisher(for: .islandAllow)) { _ in if !notify { onDecision("Approve") } }
        .onReceive(NotificationCenter.default.publisher(for: .islandDeny))  { _ in if !notify { onDecision("Disapprove") } }
    }
}

// MARK: - App / window
/// Non-activating panel: buttons work on first click WITHOUT stealing focus
/// from whatever the user is typing in — a permission prompt must never
/// swallow mid-word keystrokes. Clicking the pill makes the panel key
/// (Spotlight-style, still no app activation), which enables its keyboard
/// shortcuts: Esc defers, ⌘⏎ allows, ⌘D denies. Plain unmodified keys are
/// deliberately ignored — a stray "y"/Return must not decide anything.
final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { NotificationCenter.default.post(name: .islandDefer, object: nil); return }  // Esc
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers {
            case "\r": NotificationCenter.default.post(name: .islandAllow, object: nil); return
            case "d":  NotificationCenter.default.post(name: .islandDeny,  object: nil); return
            default: break
            }
        }
        super.keyDown(with: event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSPanel!
    var surface: NotchSurface!
    var parentExitSource: DispatchSourceProcess?   // keeps the kqueue parent-exit watch alive
    var termSource: DispatchSourceSignal?          // smooth dismissal on supersede

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // Keep alerts on the MacBook notch even with an external monitor.
        // With the lid closed, use the display under the pointer instead.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
            ?? NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { decide(nil) }   // headless: nothing to show, defer
        let f = screen.frame
        // Notched screens get the hangs-from-the-notch look; flat screens get
        // a free-floating rounded pill just under the menu bar instead of a
        // fake square-topped notch shape over the clock.
        let notched = screen.safeAreaInsets.top > 0

        let title = notice ?? (notifyMode ? "Input needed"
            : (relayTerminal ? "Codex needs permission" : "Claude needs permission"))
        let detail = message

        let inset = screen.safeAreaInsets.top
        let notchWidth = (screen.auxiliaryTopRightArea?.minX ?? f.midX + 90)
            - (screen.auxiliaryTopLeftArea?.maxX ?? f.midX - 90)
        let host = NSHostingView(rootView: IslandView(
            title: title, detail: detail, source: source, appIcon: appIcon,
            notify: notifyMode, showAlways: canAlways && !relayTerminal, inset: inset,
            onDecision: { [weak self] in self?.surface?.retract($0) }
        ))
        let size = host.fittingSize
        let w = ceil(size.width), h = ceil(size.height)
        surface = NotchSurface(host: host, size: CGSize(width: w, height: h),
                               notch: CGSize(width: min(w, max(140, notchWidth)), height: inset))
        // Concurrent requests offset sideways per --slot so two pills never
        // stack invisibly on the same pixels: slot 1 right of center, 2 left,
        // 3 further right, 4 further left.
        let slotMagnitude = CGFloat((slot + 1) / 2) * (w * 0.55)
        let slotShift = slot == 0 ? 0 : slotMagnitude * (slot % 2 == 1 ? 1 : -1)
        var x = f.midX - w / 2 + slotShift
        x = max(f.minX + 8, min(x, f.maxX - w - 8))
        let y = notched ? f.maxY - h : f.maxY - h - 30   // flat screens: below the menu bar
        let rect = NSRect(x: x, y: y, width: w, height: h)

        window = IslandPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        // Above the menu bar / notch so the pill is never clipped.
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.ignoresMouseEvents = false
        window.animationBehavior = .none
        window.contentView = surface
        window.setFrame(rect, display: true)
        // No NSApp.activate: .nonactivatingPanel takes clicks on first click
        // while the user's current app keeps keyboard focus.
        window.orderFrontRegardless()
        surface.reveal(timeout: timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.surface?.retract(nil)
        }
        if window.isVisible, let receipt = ProcessInfo.processInfo.environment["AGENTBAR_RECEIPT"],
           !receipt.isEmpty, URL(fileURLWithPath: receipt).lastPathComponent.hasPrefix("request.") {
            try? Data().write(to: URL(fileURLWithPath: receipt + ".shown"), options: .withoutOverwriting)
        }

        // VoiceOver: announce the request — the pill is otherwise easy to miss
        // inside its auto-timeout budget.
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: "\(title): \(detail)",
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])

        // Superseded by a newer request: retract smoothly instead of the
        // abrupt SIGTERM pop that reads as a crash.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { NotificationCenter.default.post(name: .islandDefer, object: nil) }
        term.resume()
        termSource = term

        // Backstop: if our parent (the permission hook) goes away — e.g. Claude
        // resolved the request in the terminal and tore the hook down — there's
        // nothing left to approve. Self-dismiss instead of hanging at the notch
        // until the timeout. (A follow-up same-session request also kills us via
        // the hook; this covers the orphaned-with-no-follow-up case.)
        // Event-driven via kqueue NOTE_EXIT — fires the moment the hook exits,
        // no polling. The post-arm getppid() check closes the race where the
        // parent died before the source was armed.
        if !persistAfterParent {
            let bornPPID = getppid()
            let src = DispatchSource.makeProcessSource(identifier: bornPPID, eventMask: .exit, queue: .main)
            src.setEventHandler { decide(nil) }
            src.resume()
            parentExitSource = src
            if getppid() != bornPPID { decide(nil) }   // already reparented → parent gone
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
