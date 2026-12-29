// AXWindowUtil.swift — shared terminal-window discovery, AX helpers, and
// event-driven observers used by the companion browser panel and the terminal
// tab strip. One mechanism, no polling:
//  - discovery via CGWindowListCopyWindowInfo (no permission needed)
//  - titles/raise/follow via the Accessibility API (rides Agentbar's existing
//    Accessibility grant; everything degrades gracefully without it)

import AppKit
import ApplicationServices

/// Private-but-ubiquitous AX call (yabai, Rectangle, AltTab all rely on it):
/// the CGWindowID behind an AXUIElement. It is the ONLY exact CG↔AX identity
/// bridge — frame matching cannot tell slotted windows apart, since sharing
/// one frame is the whole point of the tab slot.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement,
                                   _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

enum TerminalApps {
    /// Terminals first; editors with built-in terminals after. Front-to-back
    /// window order decides which one is "the" terminal at any moment.
    static let bundleIDs: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
        "com.github.wez.wezterm", "net.kovidgoyal.kitty", "org.alacritty",
        "dev.warp.Warp", "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode",
    ]

    static func isTerminal(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier.map(bundleIDs.contains) ?? false
    }
}

/// One on-screen terminal window: CG identity + (when Accessibility is
/// granted) its resolved AX element and title.
struct TermWindow {
    let pid: pid_t
    let windowID: CGWindowID    // CG identity — stable while the window lives
    let bounds: CGRect          // CG top-left coords
    let appName: String
    let axWindow: AXUIElement?
    let title: String           // AX title, "" without Accessibility
}

enum AXWindows {
    // MARK: - AX value helpers

    static func point(_ el: AXUIElement, _ attr: String) -> CGPoint? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let v = ref, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        return AXValueGetValue(unsafeDowncast(v, to: AXValue.self), .cgPoint, &pt) ? pt : nil
    }

    static func size(_ el: AXUIElement, _ attr: String) -> CGSize? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let v = ref, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(unsafeDowncast(v, to: AXValue.self), .cgSize, &s) ? s : nil
    }

    static func title(_ el: AXUIElement) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &ref) == .success else { return "" }
        return (ref as? String) ?? ""
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = point(el, kAXPositionAttribute), let s = size(el, kAXSizeAttribute) else { return nil }
        return CGRect(origin: p, size: s)
    }

    /// CGWindowID for an AX window element, nil if the private call fails.
    static func windowID(_ el: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        guard _AXUIElementGetWindow(el, &wid) == .success, wid != 0 else { return nil }
        return wid
    }

    /// The app's AX-focused window — the only reliable "active window"
    /// identity when several windows share the same frame (slotted terminal
    /// windows all report the slot's bounds, so frames can't tell them apart;
    /// compare the returned element with CFEqual).
    static func focusedWindow(pid: pid_t) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                                            kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let v = ref, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(v, to: AXUIElement.self)
    }

    // MARK: - Discovery

    /// All on-screen terminal windows, front-to-back. AX fields are filled in
    /// when the process is AX-trusted (prompting is the caller's decision).
    static func terminalWindows() -> [TermWindow] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return [] }
        var appsByPID: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications where TerminalApps.isTerminal(app) {
            appsByPID[app.processIdentifier] = app
        }
        let trusted = AXIsProcessTrusted()
        var axWindowsByPID: [pid_t: [AXUIElement]] = [:]
        var out: [TermWindow] = []
        var usedAX: [AXUIElement] = []   // each AX element backs at most one tab
        for w in info {   // front-to-back order
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let app = appsByPID[pid],
                  let cgNum = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0,
                           width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            // Filter only palettes/sheets/find bars — no real terminal window
            // is this small, but users do keep genuinely tiny terminals (the
            // old 200×150 cut silently dropped them from the tab strip).
            guard r.width > 120, r.height > 80 else { continue }
            var ax: AXUIElement?
            if trusted {
                if axWindowsByPID[pid] == nil {
                    var winsRef: CFTypeRef?
                    AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                                                  kAXWindowsAttribute as CFString, &winsRef)
                    axWindowsByPID[pid] = (winsRef as? [AXUIElement]) ?? []
                }
                let els = axWindowsByPID[pid] ?? []
                // Exact identity first: CGWindowID via _AXUIElementGetWindow.
                // Frames CANNOT distinguish slotted windows — they all share
                // the slot's frame by design, and the old nearest-frame match
                // resolved every tab to the same AX window (same title, and
                // ✕/switch acting on the wrong window).
                ax = els.first { windowID($0) == CGWindowID(cgNum) }
                if ax == nil {
                    // Fallback (private call unavailable): nearest frame among
                    // AX windows not already claimed by an earlier tab —
                    // claiming prevents N stacked windows collapsing onto one.
                    let candidates = els.compactMap { el -> (AXUIElement, CGFloat)? in
                        guard !usedAX.contains(where: { CFEqual($0, el) }),
                              let f = frame(el) else { return nil }
                        let d = abs(f.minX - r.minX) + abs(f.minY - r.minY)
                              + abs(f.width - r.width) + abs(f.height - r.height)
                        return (el, d)
                    }
                    if let best = candidates.min(by: { $0.1 < $1.1 }), best.1 <= 40 {
                        ax = best.0
                    }
                }
                if let ax { usedAX.append(ax) }
            }
            out.append(TermWindow(pid: pid, windowID: CGWindowID(cgNum), bounds: r,
                                  appName: app.localizedName ?? "Terminal",
                                  axWindow: ax,
                                  title: ax.map(title) ?? ""))
        }
        return out
    }

    static func frontmost() -> TermWindow? { terminalWindows().first }

    /// Bring a specific window forward. `activate` steals app focus, so only
    /// explicit user actions (tab clicks) pass true — programmatic raises
    /// (settle passes, re-attach) must not yank focus to a backgrounded
    /// terminal. Without AX the app-level activation is the only lever, and
    /// it too runs only when activating (best effort).
    static func raise(_ window: TermWindow, activate: Bool = false) {
        if let ax = window.axWindow { AXUIElementPerformAction(ax, kAXRaiseAction as CFString) }
        guard activate else { return }
        NSRunningApplication(processIdentifier: window.pid)?
            .activate(options: [.activateIgnoringOtherApps])
    }

    /// Close a window by pressing its close button (what ⌘W would do) — the
    /// app decides about confirmation dialogs, so nothing is force-killed.
    static func close(_ window: TermWindow) {
        guard let ax = window.axWindow else { return }
        var btnRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXCloseButtonAttribute as CFString, &btnRef) == .success,
              let btn = btnRef, CFGetTypeID(btn) == AXUIElementGetTypeID() else { return }
        AXUIElementPerformAction(unsafeDowncast(btn, to: AXUIElement.self), kAXPressAction as CFString)
    }

    /// Move/resize a window (CG top-left coords). Position is set again after
    /// size — some apps clamp the origin against the pre-resize size.
    static func setFrame(_ el: AXUIElement, to rect: CGRect) {
        var pt = rect.origin
        var size = rect.size
        if let v = AXValueCreate(.cgPoint, &pt) {
            AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
        }
        if let v = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v)
        }
        if let v = AXValueCreate(.cgPoint, &pt) {
            AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
        }
    }
}

/// Event-driven follow of ONE window: moved / resized / destroyed.
final class AXWindowFollower {
    private var observer: AXObserver?
    private let onChange: () -> Void
    private let onDestroyed: () -> Void

    init?(pid: pid_t, window: AXUIElement,
          onChange: @escaping () -> Void, onDestroyed: @escaping () -> Void) {
        self.onChange = onChange
        self.onDestroyed = onDestroyed
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon else { return }
            let me = Unmanaged<AXWindowFollower>.fromOpaque(refcon).takeUnretainedValue()
            if (notification as String) == kAXUIElementDestroyedNotification {
                me.onDestroyed()
            } else {
                me.onChange()
            }
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return nil }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for note in [kAXMovedNotification, kAXResizedNotification, kAXUIElementDestroyedNotification] {
            AXObserverAddNotification(obs, window, note as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
    }

    func stop() {
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        observer = nil
    }

    deinit { stop() }
}

/// App-level AX events (window created, focused window changed) for keeping a
/// window list fresh without polling. The callback receives the notification
/// name and the subject element (for windowCreated, that IS the new window —
/// use it synchronously only; the reference is borrowed).
final class AXAppObserver {
    private var observer: AXObserver?
    private let callback: (String, AXUIElement) -> Void

    init?(pid: pid_t, callback: @escaping (String, AXUIElement) -> Void) {
        self.callback = callback
        var obs: AXObserver?
        let cb: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            Unmanaged<AXAppObserver>.fromOpaque(refcon).takeUnretainedValue()
                .callback(notification as String, element)
        }
        guard AXObserverCreate(pid, cb, &obs) == .success, let obs else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for note in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification] {
            AXObserverAddNotification(obs, appEl, note as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
    }

    func stop() {
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        observer = nil
    }

    deinit { stop() }
}
