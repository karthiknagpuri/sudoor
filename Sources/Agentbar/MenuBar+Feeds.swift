import AppKit
import Darwin
import AgentbarCore

extension MenuBarDelegate {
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
    func guestFollowerCount(handle: String) -> Int? {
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
        let features = """
            {"hidden_profile_subscriptions_enabled":true,"rweb_tipjar_consumption_enabled":true,"responsive_web_graphql_exclude_directive_enabled":true,\
            "verified_phone_label_enabled":false,"subscriptions_verification_info_is_identity_verified_enabled":true,"subscriptions_verification_info_verified_sin\
            ce_enabled":true,"highlights_tweets_tab_ui_enabled":true,"responsive_web_twitter_article_notes_tab_enabled":true,\
            "subscriptions_feature_can_gift_premium":true,"creator_subscriptions_tweet_preview_api_enabled":true,"responsive_web_graphql_skip_user_profile_image_e\
            xtensions_enabled":false,"responsive_web_graphql_timeline_navigation_enabled":true}
            """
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

    func twJSON(_ d: Data) -> [String: Any]? {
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
    func editClaudeSettings(_ mutate: (inout [String: Any]) -> Bool) {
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
    func syncRequest(_ req: URLRequest) -> Data? {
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
}
