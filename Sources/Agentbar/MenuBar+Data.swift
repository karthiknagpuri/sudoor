import AppKit
import AgentbarCore

extension MenuBarDelegate {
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
}
