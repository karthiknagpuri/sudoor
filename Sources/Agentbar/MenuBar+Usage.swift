import AppKit
import Darwin
import ServiceManagement
import WebKit
import AgentbarCore

extension MenuBarDelegate {
    // MARK: - Session usage (context / time / cost from Claude Code transcripts)

    struct SessionUsage {
        let pct: Int, ctx: Int, win: Int
        let runningSec: Double, costLine: String, computedAt: TimeInterval
    }

    func cachedUsage() -> SessionUsage? {
        guard let data = FileManager.default.contents(atPath: usageFile),
              let r = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func num(_ k: String) -> Double { ((r[k] as? NSNumber)?.doubleValue) ?? 0 }
        let ctx = Int(num("contextTokens")), win = max(Int(num("contextWindow")), 1)
        let pct = min(100, Int((Double(ctx) / Double(win)) * 100))
        let costLine = "Session \(money(num("sessionCost")))  ·  5h \(money(num("cost5h")))  ·  7d \(money(num("cost7d")))"
        return SessionUsage(pct: pct, ctx: ctx, win: win, runningSec: num("runningSec"), costLine: costLine, computedAt: num("computedAt"))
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
        return (Double(intVal(u["input_tokens"])) * p.input
              + Double(intVal(u["output_tokens"])) * p.output
              + Double(intVal(u["cache_creation_input_tokens"])) * p.cacheWrite
              + Double(intVal(u["cache_read_input_tokens"])) * p.cacheRead) / 1_000_000
    }

    /// USD per 1M tokens. Estimates.
    struct ModelPrice { let input: Double, output: Double, cacheWrite: Double, cacheRead: Double }

    func pricing(_ model: String?) -> ModelPrice {
        let m = (model ?? "").lowercased()
        if m.contains("opus") { return ModelPrice(input: 15, output: 75, cacheWrite: 18.75, cacheRead: 1.5) }
        if m.contains("sonnet") { return ModelPrice(input: 3, output: 15, cacheWrite: 3.75, cacheRead: 0.3) }
        if m.contains("haiku") { return ModelPrice(input: 0.8, output: 4, cacheWrite: 1.0, cacheRead: 0.08) }
        if m.contains("fable") { return ModelPrice(input: 5, output: 25, cacheWrite: 6.25, cacheRead: 0.5) }
        return ModelPrice(input: 15, output: 75, cacheWrite: 18.75, cacheRead: 1.5)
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
    func pngData(from img: NSImage) -> Data? {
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

    func showReviewWindow(project: String, request: String, files: [ReviewFile]) {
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
            """
                <button class="file-link" data-path="\(htmlEscape(file.path.lowercased()))" onclick="document.getElementById('file-\(index)').scrollIntoView({behavior\
                :'smooth'})"><span>\(htmlEscape(file.path))</span><b class="adds">+\(file.additions)</b><b class="dels">−\(file.deletions)</b>\
                </button>
                """
        }.joined()
        let panels = files.enumerated().map { index, file in
            let hunks = file.hunks.map { hunk in
                let body = hunk.rows.map { row in
                    """
                        <tr class="\(row.kind)"><td class="ln">\(row.oldNumber.map(String.init) ?? "")</td><td class="code old">\(htmlEscape(row.oldText ?? ""))</td>\
                        <td class="ln">\(row.newNumber.map(String.init) ?? "")</td><td class="code new">\(htmlEscape(row.newText ?? ""))</td>\
                        </tr>
                        """
                }.joined()
                return "<tr class=\"hunk\"><td colspan=\"4\">\(htmlEscape(hunk.header))</td></tr>" + body
            }.joined()
            return """
                <section class="file" id="file-\(index)"><header><span>⌄ &nbsp; \(htmlEscape(file.path))</span><span><b class="adds">\
                +\(file.additions)</b> <b class="dels">−\(file.deletions)</b></span></header><div class="diff-scroll"><table>\
                \(hunks)</table></div></section>
                """
        }.joined()
        let empty = files.isEmpty ? "<div class=\"empty\"><h2>No changes found</h2><p>The workspace still matches its state before this request.</p></div>" : ""

        return """
        <!doctype html><html><head><meta charset="utf-8"><style>
        *{box-sizing:border-box}
        html,body{margin:0;height:100%;background:#0d1117;color:#d7dde5;font:13px -apple-system,BlinkMacSystemFont,sans-serif}
        body{overflow:hidden}
        .app{display:grid;grid-template-columns:290px 1fr;height:100%}
        aside{border-right:1px solid #30363d;background:#0b1016;padding:18px 14px;overflow:auto}
        .side-title{font-size:17px;font-weight:700;margin:2px 8px 14px}
        .search{width:100%;background:#111820;border:1px solid #3b4552;border-radius:8px;color:#d7dde5;padding:10px 12px;outline:none}
        .summary{color:#8b949e;margin:14px 8px 10px}
        .file-link{width:100%;display:grid;grid-template-columns:1fr auto auto;gap:7px;text-align:left;border:0;background:transparent;color:#c9d1d9;padding:9px 8px;border-radius:7px;cursor:pointer}
        .file-link:hover{background:#161f29}
        .file-link span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        main{overflow:auto;padding:0 24px 40px}
        .top{position:sticky;top:0;z-index:3;background:rgba(13,17,23,.94);backdrop-filter:blur(14px);padding:20px 0 16px;border-bottom:1px solid #21262d}
        .top h1{font-size:20px;margin:0 0 6px}
        .top p{color:#8b949e;margin:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
        .file{margin-top:22px;border:1px solid #30363d;border-radius:10px;overflow:hidden;background:#0d1117}
        .file>header{display:flex;justify-content:space-between;padding:13px 16px;background:#111820;border-bottom:1px solid #30363d;font:600 13px ui-monospace,SFMono-Regular,Menlo,monospace}
        .adds{color:#3fb950}
        .dels{color:#f85149}
        .diff-scroll{overflow:auto}
        table{width:100%;min-width:980px;border-collapse:collapse;table-layout:fixed;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace}
        td{vertical-align:top}
        .ln{width:48px;padding:0 9px;text-align:right;color:#6e7681;background:#0b1016;border-right:1px solid #21262d;user-select:none}
        .code{width:calc(50% - 48px);padding:0 12px;white-space:pre;border-right:1px solid #30363d}
        .changed .old,.removed .old{background:#3f1d24}
        .changed .new,.added .new{background:#173b24}
        .removed .new,.added .old{background:#090d12}
        .hunk td{padding:5px 12px;background:#14213a;color:#8ab4f8;border-top:1px solid #23385f;border-bottom:1px solid #23385f}
        .empty{text-align:center;color:#8b949e;padding:120px 20px}
        .empty h2{color:#d7dde5}
        ::-webkit-scrollbar{width:10px;height:10px}
        ::-webkit-scrollbar-thumb{background:#30363d;border-radius:8px}
        </style></head><body><div class="app"><aside><div class="side-title">Changes</div><input class="search" placeholder="Search \
        changed files" oninput="var q=this.value.toLowerCase();document.querySelectorAll('.file-link').forEach(function(x){x.style.display=x.dataset.path.incl\
        udes(q)?'grid':'none'})"><div class="summary">\(files.count) files &nbsp; <b class="adds">+\(totalAdditions)</b>\
         &nbsp; <b class="dels">−\(totalDeletions)</b></div>\(navigation)</aside><main><div class="top"><h1>\(htmlEscape(project))</h1>\
        <p>Request: \(htmlEscape(request))</p></div>\(empty)\(panels)</main></div></body></html>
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
