// BrowserPanel.swift — the companion browser that docks beside your terminal
// so a video (Netflix, YouTube, …) stays watchable while you code.
//
// Design: docs/superpowers/specs/2026-07-03-companion-browser-design.md
//  - NSPanel with .nonactivatingPanel + .floating level: clicking the video
//    doesn't steal keyboard focus from the terminal, and the panel is never
//    buried behind other windows.
//  - WKWebView with Safari's user agent (Netflix FairPlay needs it) and the
//    persistent default data store (log in once).
//  - Docks to the frontmost terminal window (CGWindowList) and follows it via
//    AXObserver moved/resized/destroyed notifications — event-driven, no
//    polling. Without Accessibility it degrades to snap-once.

import AppKit
import WebKit
import ApplicationServices
import Carbon.HIToolbox
import AgentbarCore

final class BrowserPanelController: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    // Persisted via the closures below (main.swift wires them to config.json).
    var side: DockSide = .right
    var panelWidth: CGFloat = 420
    var lastURL: String = ""
    var persist: (() -> Void)?

    private var panel: NSPanel?
    private var webView: WKWebView?
    private let urlField = NSTextField()
    private var backButton: NSButton?
    private var forwardButton: NSButton?
    private let spinner = NSProgressIndicator()
    private let hintLabel = NSTextField(labelWithString: "")
    private var shownHints = Set<String>()   // one-time hints, per session

    // Toolbar layout — one set of shared constants instead of scattered magic
    // numbers, so item positions stay derivable from each other.
    private enum Toolbar {
        static let barHeight: CGFloat = 34
        static let pad: CGFloat = 6
        static let buttonWidth: CGFloat = 26
        static let buttonHeight: CGFloat = 24
        static let buttonY: CGFloat = 5
        static let pitch: CGFloat = 28              // button width + 2pt gap
        static let spinnerSize: CGFloat = 16
        static let fieldY: CGFloat = 6
        static let fieldHeight: CGFloat = 22
        static let hintHeight: CGFloat = 18
        static let minPanelWidth: CGFloat = 380     // keeps the URL field usable
    }

    // AX follow state (shared machinery in AXWindowUtil.swift)
    private var follower: AXWindowFollower?
    private var minimizeWatcher: AXMinimizeWatcher?
    private var trackedWindow: AXUIElement?

    var isVisible: Bool { panel?.isVisible ?? false }

    // MARK: - Public entry points

    func toggle() {
        if isVisible { close() } else { open(url: nil) }
    }

    func close() {
        stopFollowing()
        webView?.pauseAllMediaPlayback(completionHandler: nil)
        panel?.orderOut(nil)
    }

    /// Only web pages load in the panel. file:// would hand WebKit read
    /// access to local files, and URLs also arrive over bar.sock.
    static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Open (or re-dock) the panel; `url` nil restores the last page.
    func open(url: URL?) {
        let p = ensurePanel()
        dockToFrontmostTerminal()
        if let url, Self.isWebURL(url) {
            webView?.load(URLRequest(url: url))
        } else if webView?.url == nil {
            let start = URL(string: lastURL).flatMap { Self.isWebURL($0) ? $0 : nil }
                ?? URL(string: "https://www.netflix.com")!
            webView?.load(URLRequest(url: start))
        }
        p.orderFrontRegardless()
    }

    // MARK: - Panel construction

    private func ensurePanel() -> NSPanel {
        if let p = panel { return p }

        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 640),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.title = "Agentbar · browser"
        p.isFloatingPanel = true
        p.level = .floating
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        // 380pt floor keeps the URL field usable (DockGeometry's 320 docking
        // clamp left it at ~216pt, too narrow to read an address).
        p.minSize = NSSize(width: Toolbar.minPanelWidth, height: 240)
        // .managed (not .moveToActiveSpace): the panel stays on the Space it
        // was docked on, beside its terminal, instead of chasing the user
        // across Spaces while the terminal stays behind.
        p.collectionBehavior = [.fullScreenAuxiliary, .managed]
        p.delegate = self

        let content = NSView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 640))

        let bar = NSView(frame: NSRect(x: 0, y: content.bounds.height - Toolbar.barHeight,
                                       width: content.bounds.width, height: Toolbar.barHeight))
        bar.autoresizingMask = [.width, .minYMargin]

        func toolButton(_ symbol: String, _ tip: String, _ action: Selector, x: CGFloat) -> NSButton {
            let b = NSButton(frame: NSRect(x: x, y: Toolbar.buttonY,
                                           width: Toolbar.buttonWidth, height: Toolbar.buttonHeight))
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            b.isBordered = true
            b.showsBorderOnlyWhileMouseInside = true   // flat at rest, hover feedback
            b.bezelStyle = .shadowlessSquare
            b.imageScaling = .scaleProportionallyDown
            b.toolTip = tip
            b.target = self
            b.action = action
            return b
        }
        let back = toolButton("chevron.left", "Back", #selector(goBack), x: Toolbar.pad)
        let forward = toolButton("chevron.right", "Forward", #selector(goForward),
                                 x: Toolbar.pad + Toolbar.pitch)
        back.isEnabled = false      // enabled once history exists (updateNavButtons)
        forward.isEnabled = false
        backButton = back
        forwardButton = forward
        bar.addSubview(back)
        bar.addSubview(forward)
        bar.addSubview(toolButton("arrow.clockwise", "Reload", #selector(reload),
                                  x: Toolbar.pad + 2 * Toolbar.pitch))
        let flip = toolButton("rectangle.2.swap", "Dock on the other side", #selector(flipSide),
                              x: bar.bounds.width - Toolbar.pad - Toolbar.buttonWidth)
        flip.autoresizingMask = [.minXMargin]
        bar.addSubview(flip)

        // Load spinner — spins from didStartProvisionalNavigation until
        // didFinish/didFail, hidden otherwise.
        spinner.frame = NSRect(x: Toolbar.pad + 3 * Toolbar.pitch,
                               y: (Toolbar.barHeight - Toolbar.spinnerSize) / 2,
                               width: Toolbar.spinnerSize, height: Toolbar.spinnerSize)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        bar.addSubview(spinner)

        let urlX = Toolbar.pad + 3 * Toolbar.pitch + Toolbar.spinnerSize + Toolbar.pad
        urlField.frame = NSRect(x: urlX, y: Toolbar.fieldY,
                                width: bar.bounds.width - urlX
                                     - (Toolbar.pad + Toolbar.buttonWidth + Toolbar.pad),
                                height: Toolbar.fieldHeight)
        urlField.autoresizingMask = [.width]
        urlField.placeholderString = "Search or enter address"
        urlField.font = .systemFont(ofSize: 12)
        urlField.bezelStyle = .roundedBezel
        urlField.target = self
        urlField.action = #selector(urlEntered)
        urlField.cell?.sendsActionOnEndEditing = false
        bar.addSubview(urlField)
        content.addSubview(bar)

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()                      // persistent — stay logged in
        cfg.mediaTypesRequiringUserActionForPlayback = []
        if #available(macOS 12.3, *) {
            // Without this, video fullscreen buttons silently no-op.
            cfg.preferences.isElementFullscreenEnabled = true
        }
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: content.bounds.width,
                                         height: content.bounds.height - Toolbar.barHeight),
                           configuration: cfg)
        // Netflix serves FairPlay/EME playback only to Safari — present as it.
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"
        wv.allowsBackForwardNavigationGestures = true
        wv.autoresizingMask = [.width, .height]
        wv.navigationDelegate = self
        wv.uiDelegate = self
        content.addSubview(wv)

        // Hint strip (hidden until needed) just under the toolbar — explains
        // degraded modes (no Accessibility, no terminal to dock to) instead
        // of failing silently. showHint() reveals it once per message.
        hintLabel.frame = NSRect(x: 0,
                                 y: content.bounds.height - Toolbar.barHeight - Toolbar.hintHeight,
                                 width: content.bounds.width, height: Toolbar.hintHeight)
        hintLabel.autoresizingMask = [.width, .minYMargin]
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.alignment = .center
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.drawsBackground = true
        hintLabel.backgroundColor = .windowBackgroundColor
        hintLabel.isHidden = true
        content.addSubview(hintLabel)

        p.contentView = content
        webView = wv
        panel = p
        return p
    }

    // MARK: - Toolbar actions

    @objc private func goBack() { webView?.goBack() }
    @objc private func goForward() { webView?.goForward() }
    @objc private func reload() { webView?.reload() }

    @objc private func flipSide() {
        side = side.flipped
        persist?()
        if repositionFromTracked() == nil { dockToFrontmostTerminal() }
    }

    @objc private func urlEntered() {
        let text = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let url: URL?
        if text.contains("://") {
            url = URL(string: text)
        } else if text.contains("."), !text.contains(" ") {
            url = URL(string: "https://" + text)
        } else {
            let q = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
            url = URL(string: "https://www.google.com/search?q=" + q)
        }
        if let url, Self.isWebURL(url) { webView?.load(URLRequest(url: url)) }
    }

    // MARK: - WKNavigationDelegate / WKUIDelegate

    /// Web schemes load in place; about/data/blob are allowed for subframes
    /// and the inline error page. A clicked mailto:/app link goes to the OS
    /// (otherwise it renders as an error page); anything else, notably
    /// file://, is refused.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
        let scheme = url.scheme?.lowercased() ?? ""
        if Self.isWebURL(url) || ["about", "data", "blob"].contains(scheme) {
            return decisionHandler(.allow)
        }
        if scheme != "file", scheme != "javascript", navigationAction.navigationType == .linkActivated {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        spinner.startAnimation(nil)
        updateNavButtons()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        spinner.stopAnimation(nil)
        updateNavButtons()
        // http(s) only — the inline error page (loadHTMLString → about:blank)
        // must not clobber the URL field with what the user typed still in it.
        if let s = webView.url?.absoluteString, s.hasPrefix("http") {
            urlField.stringValue = s
            lastURL = s
            persist?()
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        showLoadError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showLoadError(error)
    }

    /// Network failure / bad URL: render a minimal inline error page instead
    /// of leaving a blank webview with no feedback. The URL field keeps what
    /// the user typed (didFinish ignores the error page's about:blank URL).
    private func showLoadError(_ error: Error) {
        spinner.stopAnimation(nil)
        updateNavButtons()
        let ns = error as NSError
        // Cancelled loads (redirect races, a reload mid-flight) and frame
        // interruptions (a download taking over) aren't user-facing failures.
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain", ns.code == 102 { return }
        let attempted = (ns.userInfo[NSURLErrorFailingURLStringErrorKey] as? String)
            ?? urlField.stringValue
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
             .replacingOccurrences(of: "<", with: "&lt;")
        }
        // Canvas/CanvasText + color-scheme meta track light/dark automatically.
        let html = """
        <!doctype html><meta name="color-scheme" content="light dark">
        <style>body{margin:0;height:100vh;display:flex;align-items:center;justify-content:center;
        font:13px -apple-system,sans-serif;background:Canvas;color:CanvasText}
        div{text-align:center;max-width:80%}small{color:GrayText;word-break:break-all}</style>
        <div><p>\(esc(error.localizedDescription))</p><small>\(esc(attempted))</small></div>
        """
        webView?.loadHTMLString(html, baseURL: nil)
    }

    private func updateNavButtons() {
        backButton?.isEnabled = webView?.canGoBack ?? false
        forwardButton?.isEnabled = webView?.canGoForward ?? false
    }

    // target=_blank links open in the same panel instead of nowhere.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, Self.isWebURL(url) {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    // JS alert/confirm/prompt would otherwise vanish silently in WKWebView —
    // surface them as sheets on the panel.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard let panel else { return completionHandler() }
        let a = NSAlert()
        a.messageText = message
        a.beginSheetModal(for: panel) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard let panel else { return completionHandler(false) }
        let a = NSAlert()
        a.messageText = message
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: panel) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard let panel else { return completionHandler(nil) }
        let a = NSAlert()
        a.messageText = prompt
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 22))
        field.stringValue = defaultText ?? ""
        a.accessoryView = field
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: panel) {
            completionHandler($0 == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }

    // MARK: - NSWindowDelegate

    // Persist once at the end of a live resize — not on every tick — then
    // re-dock so the glued edge realigns with the terminal (dragging the far
    // edge otherwise leaves an overlap or gap). Programmatic setFrame calls
    // from place() don't fire this, so there's no feedback loop.
    func windowDidEndLiveResize(_ notification: Notification) {
        guard let p = panel, p.isVisible else { return }
        if abs(p.frame.width - panelWidth) > 1 {
            panelWidth = p.frame.width
            persist?()
        }
        repositionFromTracked()
    }

    func windowWillClose(_ notification: Notification) {
        stopFollowing()
        webView?.pauseAllMediaPlayback(completionHandler: nil)
    }

    // MARK: - Docking + AX follow

    private func dockToFrontmostTerminal() {
        stopFollowing()
        // Ask for Accessibility at most once ever (enables follow + exact
        // window matching; discovery itself works without it). Re-prompting a
        // user who already declined is nagging — remember the ask, and explain
        // the degraded snap-once mode in-panel instead.
        let trusted = AXIsProcessTrusted()
        let promptKey = "browserAXPrompted"
        if !trusted, !UserDefaults.standard.bool(forKey: promptKey) {
            UserDefaults.standard.set(true, forKey: promptKey)
            _ = AXIsProcessTrustedWithOptions(
                [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
        if !trusted {
            showHint("Snapped once — window-following needs Accessibility "
                   + "(System Settings › Privacy & Security)")
        }
        guard let term = AXWindows.frontmost() else {
            // No terminal — stand alone on the persisted side: 70% of the
            // visible frame, vertically centered, and say so.
            if let screen = NSScreen.main {
                let v = screen.visibleFrame
                let w = max(panelWidth, DockGeometry.minPanelWidth)
                let h = v.height * 0.7
                let x = side == .right ? v.maxX - w : v.minX
                panel?.setFrame(NSRect(x: x, y: v.midY - h / 2, width: w, height: h),
                                display: true)
            }
            showHint("No terminal window found — showing standalone")
            return
        }
        place(besideTerminalCG: term.bounds)
        if let win = term.axWindow {
            trackedWindow = win
            follower = AXWindowFollower(
                pid: term.pid, window: win,
                onChange: { [weak self] in self?.repositionFromTracked() },
                onDestroyed: { [weak self] in
                    self?.stopFollowing()   // terminal closed — panel stays, video plays on
                })
            // Follow miniaturize too: a minimized terminal must not leave the
            // panel floating over the desktop (AXWindowFollower only reports
            // moved/resized/destroyed).
            minimizeWatcher = AXMinimizeWatcher(
                pid: term.pid, window: win,
                onMiniaturize: { [weak self] in self?.panel?.orderOut(nil) },
                onDeminiaturize: { [weak self] in
                    self?.repositionFromTracked()
                    self?.panel?.orderFrontRegardless()
                })
        }
    }

    /// One-time (per session, per message) hint strip under the toolbar —
    /// explains degraded modes instead of failing silently. Auto-hides.
    private func showHint(_ message: String) {
        guard !shownHints.contains(message) else { return }
        shownHints.insert(message)
        hintLabel.stringValue = message
        hintLabel.isHidden = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.hintLabel.stringValue == message else { return }
            self.hintLabel.isHidden = true
        }
    }

    private func place(besideTerminalCG termCG: CGRect) {
        guard let panel else { return }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let termAppKit = DockGeometry.appKitRect(fromCG: termCG, primaryScreenHeight: primaryH)
        let screen = NSScreen.screens.first { $0.frame.intersects(termAppKit) } ?? NSScreen.main
        guard let screen else { return }
        let visibleCG = DockGeometry.cgRect(fromAppKit: screen.visibleFrame, primaryScreenHeight: primaryH)
        let frameCG = DockGeometry.panelFrame(terminal: termCG, visibleScreen: visibleCG,
                                              side: side, width: panelWidth)
        panel.setFrame(DockGeometry.appKitRect(fromCG: frameCG, primaryScreenHeight: primaryH),
                       display: true)
    }

    /// Re-dock against the tracked window's current AX frame. Returns nil when
    /// nothing is tracked (lets callers chain a fresh discovery instead).
    @discardableResult
    private func repositionFromTracked() -> Void? {
        guard let win = trackedWindow, let frame = AXWindows.frame(win) else { return nil }
        place(besideTerminalCG: frame)
        return ()
    }

    private func stopFollowing() {
        follower?.stop()
        follower = nil
        minimizeWatcher?.stop()
        minimizeWatcher = nil
        trackedWindow = nil
    }
}

/// Hide-on-minimize companion to AXWindowFollower (AXWindowUtil.swift), which
/// only reports moved/resized/destroyed. Observes miniaturize/deminiaturize on
/// ONE window so the panel can vanish into the Dock with its terminal and
/// come back when it does.
private final class AXMinimizeWatcher {
    private var observer: AXObserver?
    private let onMiniaturize: () -> Void
    private let onDeminiaturize: () -> Void

    init?(pid: pid_t, window: AXUIElement,
          onMiniaturize: @escaping () -> Void, onDeminiaturize: @escaping () -> Void) {
        self.onMiniaturize = onMiniaturize
        self.onDeminiaturize = onDeminiaturize
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon else { return }
            let me = Unmanaged<AXMinimizeWatcher>.fromOpaque(refcon).takeUnretainedValue()
            if (notification as String) == kAXWindowMiniaturizedNotification {
                me.onMiniaturize()
            } else {
                me.onDeminiaturize()
            }
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return nil }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for note in [kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification] {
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

/// Minimal Carbon global-hotkey wrapper (RegisterEventHotKey — works from an
/// LSUIElement app with no extra permissions, unlike CGEvent taps).
final class GlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void
    private let hotKeyID: UInt32

    /// `id` must be unique per hotkey: Carbon delivers every hot-key event to
    /// every installed handler, so each handler matches the event's id and
    /// only fires its own action.
    init?(id: UInt32, keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.action = action
        self.hotKeyID = id
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData, let event else { return noErr }
            var hkID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            let me = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            if hkID.id == me.hotKeyID { me.action() }
            return noErr
        }, 1, &eventType, selfPtr, &handlerRef)
        guard status == noErr else { return nil }

        let eventHotKeyID = EventHotKeyID(signature: OSType(0x53554452 /* 'SUDR' */), id: id)
        guard RegisterEventHotKey(keyCode, modifiers, eventHotKeyID,
                                  GetApplicationEventTarget(), 0, &hotKeyRef) == noErr else {
            // deinit still runs for a failed init (all properties are set),
            // so nil the ref after removing it to avoid a double remove.
            RemoveEventHandler(handlerRef)
            handlerRef = nil
            return nil
        }
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}
