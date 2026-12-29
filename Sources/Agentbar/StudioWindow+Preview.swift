import AppKit
import Darwin
import WebKit
import AgentbarCore

extension StudioWindowController {
    // MARK: Preview tile

    static func isWeb(_ u: URL) -> Bool { ["http", "https"].contains(u.scheme?.lowercased() ?? "") }

    static func normalizeURL(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if s.hasPrefix(":") { s = "localhost" + s }
        if Int(s) != nil { s = "localhost:" + s }
        if !s.contains("://") {
            s = (s.hasPrefix("localhost") || s.hasPrefix("127.") || s.hasPrefix("0.0.0.0") ? "http://" : "https://") + s
        }
        guard let u = URL(string: s), isWeb(u) else { return nil }
        return u.absoluteString
    }

    func makeWebTab(_ url: String) -> WebTab {
        let conf = WKWebViewConfiguration()
        conf.processPool = processPool
        conf.websiteDataStore = .default()
        let wv = WKWebView(frame: .zero, configuration: conf)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        if #available(macOS 13.3, *) { wv.isInspectable = true }
        titleObservations[ObjectIdentifier(wv)] = wv.observe(\.title) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshPreviewTabsOnly() }
        }
        return WebTab(webView: wv, url: url)
    }

    func suggestPreview(_ s: ProjectSession) {
        refreshServers?()
        // Dev servers live on 3000–9999; higher ports are usually app helpers.
        if let sv = (serversProvider?() ?? []).first(where: { (3000...9999).contains($0.port) }) {
            s.webTabs.append(makeWebTab("http://localhost:\(sv.port)"))
        }
    }

    static func hostKey(_ s: String) -> String? { URL(string: s).map { "\($0.host ?? ""):\($0.port ?? 0)" } }

    func openWebTab(_ raw: String, newTab: Bool = true) {
        guard let s = current, let url = Self.normalizeURL(raw), let u = URL(string: url) else { NSSound.beep(); return }
        if newTab, let i = s.webTabs.firstIndex(where: { Self.hostKey($0.url) == Self.hostKey(url) }) {
            s.activeWeb = i
            if s.webTabs[i].url != url { s.webTabs[i].webView.load(URLRequest(url: u)) }
        } else if !newTab, s.activeWeb < s.webTabs.count {
            s.webTabs[s.activeWeb].webView.load(URLRequest(url: u))
        } else {
            s.webTabs.append(makeWebTab(url))
            s.activeWeb = s.webTabs.count - 1
        }
        ensureTile(.preview)
        refreshPreviewTile()
        persistState()
    }

    func refreshPreviewTabsOnly() {
        guard let s = current else { return }
        tiles[.preview]?.setTabs(s.webTabs.map { StudioTabSpec(title: $0.title, symbol: "globe") }, active: s.activeWeb)
    }

    func refreshPreviewTile() {
        webHost.subviews.forEach { $0.removeFromSuperview() }
        refreshPreviewTabsOnly()
        guard let s = current, s.activeWeb < s.webTabs.count else {
            urlField.stringValue = ""
            let hint = NSTextField(wrappingLabelWithString: "Start your dev server in the terminal, then pick it from + or type a URL above.")
            hint.textColor = .secondaryLabelColor
            hint.alignment = .center
            hint.translatesAutoresizingMaskIntoConstraints = false
            webHost.layer?.backgroundColor = StudioStyle.tileBG.cgColor
            webHost.addSubview(hint)
            NSLayoutConstraint.activate([
                hint.centerXAnchor.constraint(equalTo: webHost.centerXAnchor),
                hint.centerYAnchor.constraint(equalTo: webHost.centerYAnchor),
                hint.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            ])
            return
        }
        webHost.layer?.backgroundColor = NSColor.white.cgColor
        let tab = s.webTabs[s.activeWeb]
        pin(tab.webView, in: webHost)
        if let p = tab.pendingURL, tab.webView.url == nil, let u = URL(string: p) { tab.webView.load(URLRequest(url: u)) }
        tab.pendingURL = nil
        urlField.stringValue = tab.url
    }

    func selectWebTab(_ i: Int) {
        guard let s = current, i < s.webTabs.count else { return }
        s.activeWeb = i
        refreshPreviewTile()
        focus(.preview)
        persistState()
    }

    func closeWebTab(at i: Int) {
        guard let s = current, i < s.webTabs.count else { return }
        let tab = s.webTabs.remove(at: i)
        tab.webView.stopLoading()
        tab.webView.pauseAllMediaPlayback(completionHandler: nil)
        tab.webView.removeFromSuperview()
        titleObservations[ObjectIdentifier(tab.webView)] = nil
        s.activeWeb = max(0, min(s.activeWeb >= i ? s.activeWeb - 1 : s.activeWeb, s.webTabs.count - 1))
        refreshPreviewTile()
        persistState()
    }

    func previewPlusMenu(_ anchor: NSView) {
        let m = NSMenu()
        m.addItem(menuItem("New Tab…", "plus") { [weak self] in
            guard let self, let w = self.window else { return }
            self.prompt(title: "Open URL", info: "A port (5173), localhost:3000 or any https URL.", placeholder: "localhost:3000", on: w) { self.openWebTab($0) }
        })
        let servers = serversProvider?() ?? []
        if !servers.isEmpty {
            m.addItem(.separator())
            m.addItem(studioSectionHeader( "Servers"))
            for sv in servers {
                m.addItem(menuItem("localhost:\(sv.port)  ·  \(sv.command)", "server.rack") { [weak self] in self?.openWebTab("http://localhost:\(sv.port)") })
            }
        }
        m.addItem(.separator())
        m.addItem(studioSectionHeader( "Pinned"))
        for p in cfg.pins { m.addItem(menuItem(p.name, "pin") { [weak self] in self?.openWebTab(p.url) }) }
        m.addItem(menuItem("Pin Current Page", "pin.fill") { [weak self] in self?.pinCurrentPage() })
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.maxY + 4), in: anchor)
    }

    func pinCurrentPage() {
        guard let s = current, s.activeWeb < s.webTabs.count else { return }
        let t = s.webTabs[s.activeWeb]
        guard !t.url.isEmpty, !cfg.pins.contains(where: { $0.url == t.url }) else { return }
        cfg.pins.append(StudioPin(name: t.title, url: t.url))
        cfg.save()
        reloadSidebar()
    }

    var activeWebView: WKWebView? {
        guard let s = current, s.activeWeb < s.webTabs.count else { return nil }
        return s.webTabs[s.activeWeb].webView
    }

    @objc func urlEntered() { openWebTab(urlField.stringValue, newTab: current?.webTabs.isEmpty ?? true) }
    @objc func webBack() { activeWebView?.goBack() }
    @objc func webForward() { activeWebView?.goForward() }
    @objc func webReload() {
        if focusedKind == .canvas { canvasView?.reload(); return }
        activeWebView?.reload()
    }
    @objc func webExternal() { if let u = activeWebView?.url, Self.isWeb(u) { NSWorkspace.shared.open(u) } }

    /// WebKit's inspector has no public "show" call; use it when present.
    @objc func toggleDevTools() {
        guard let wv = (focusedKind == .canvas ? canvasView : activeWebView) else { NSSound.beep(); return }
        let sel = NSSelectorFromString("_inspector")
        guard wv.responds(to: sel), let insp = wv.perform(sel)?.takeUnretainedValue() as? NSObject,
              insp.responds(to: NSSelectorFromString("show")) else {
            alert("Right-click the page and choose Inspect Element.")
            return
        }
        insp.perform(NSSelectorFromString("show"))
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === activeWebView, let u = webView.url, Self.isWeb(u) { urlField.stringValue = u.absoluteString }
        refreshPreviewTabsOnly()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { refreshPreviewTabsOnly() }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let failing = (error as NSError).userInfo[NSURLErrorFailingURLStringErrorKey] as? String ?? ""
        guard let u = URL(string: failing), u.host == "localhost" || u.host == "127.0.0.1" else { return }
        webView.loadHTMLString("""
        <html><body style="font:14px -apple-system;color:#8a8fa3;background:#16171c;display:flex;height:100vh;margin:0;
        align-items:center;justify-content:center;text-align:center"><div><div style="font-size:28px">🫐</div>
        <p>Nothing is listening at <b>\(failing.replacingOccurrences(of: "<", with: "&lt;"))</b> yet.</p>
        <p>Start the dev server in the terminal, then press ⌘R.</p></div></body></html>
        """, baseURL: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let u = action.request.url else { decisionHandler(.cancel); return }
        if Self.isWeb(u) || ["about", "blob", "data"].contains(u.scheme ?? "") { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        if ["mailto", "tel", "zoommtg", "figma", "slack", "vscode", "cursor"].contains(u.scheme ?? "") { NSWorkspace.shared.open(u) }
    }

    /// target=_blank opens a new preview tab instead of a popup window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = navigationAction.request.url, Self.isWeb(u) {
            if webView === canvasView { NSWorkspace.shared.open(u) } else { openWebTab(u.absoluteString, newTab: true) }
        }
        return nil
    }

    // MARK: Canvas tile

    func loadCanvasIfNeeded() {
        guard canvasView == nil, let tile = tiles[.canvas] else { return }
        let conf = WKWebViewConfiguration()
        conf.processPool = processPool
        conf.websiteDataStore = .default()
        let wv = WKWebView(frame: .zero, configuration: conf)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        if #available(macOS 13.3, *) { wv.isInspectable = true }
        pin(wv, in: tile.body)
        if let u = URL(string: cfg.canvasURL) { wv.load(URLRequest(url: u)) }
        canvasView = wv
    }

    @objc func reloadCanvas() { canvasView?.reload() }
    @objc func closeCanvas() { if current?.tiles.contains(.canvas) == true { toggleTile(.canvas) } }
}
