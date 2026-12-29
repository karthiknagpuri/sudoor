import Foundation

/// Incremental index over Claude Code transcripts (`~/.claude/projects/**/*.jsonl`).
///
/// Transcripts are append-only, so each file remembers how many bytes it has
/// consumed and only the new tail is read on the next refresh. Only lines that
/// carry a `"usage"` object are JSON-parsed; every other line contributes just
/// its timestamp (compared as an ISO string, no date parsing) and, once per
/// file, its `cwd`. A full rescan used to read ~1 GB and parse every line on
/// each hook event; this keeps a refresh to a few stat calls plus the new bytes.
///
/// Not thread-safe: own it from one serial queue.
public final class TranscriptUsageIndex {
    public struct Entry {
        public var ts: TimeInterval?
        /// Hash of message id + request id, nil when the line has no id.
        public var key: Int?
        public var cost: Double
        public var ctx: Int
    }

    public struct FileState {
        public var size: UInt64 = 0
        public var offset: UInt64 = 0
        public var entries: [Entry] = []
        public var firstTs: String?
        public var lastTs: String?
        public var cwdName: String?
        public var mtime: TimeInterval = 0
    }

    public private(set) var files: [String: FileState] = [:]
    private let cost: ([String: Any], String?) -> Double
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoNoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// `cost(usage, model)` prices one API response's usage block.
    public init(cost: @escaping ([String: Any], String?) -> Double) {
        self.cost = cost
    }

    /// Bring the index in line with `present` (path → (size, mtime)). Files no
    /// longer present are dropped; shrunk files are re-read from the start.
    public func sync(_ present: [String: (size: UInt64, mtime: TimeInterval)]) {
        for path in files.keys where present[path] == nil { files[path] = nil }
        for (path, info) in present {
            var st = files[path] ?? FileState()
            if info.size < st.offset { st = FileState() }   // truncated / rewritten
            st.mtime = info.mtime
            if info.size > st.offset { consume(path: path, into: &st) }
            st.size = info.size
            files[path] = st
        }
    }

    public func parseISO(_ s: String?) -> TimeInterval? {
        guard let s else { return nil }
        return (iso.date(from: s) ?? isoNoFrac.date(from: s))?.timeIntervalSince1970
    }

    // MARK: - Parsing

    private static let nl = UInt8(ascii: "\n")
    private static let usageNeedle = Data("\"usage\"".utf8)
    private static let tsNeedle = Data("\"timestamp\":\"".utf8)
    private static let cwdNeedle = Data("\"cwd\":\"".utf8)

    private func consume(path: String, into st: inout FileState) {
        guard let fh = FileHandle(forReadingAtPath: path) else { return }
        defer { try? fh.close() }
        do { try fh.seek(toOffset: st.offset) } catch { return }
        guard let data = try? fh.readToEnd(), !data.isEmpty else { return }
        // Only complete lines; a half-written trailing line waits for next time.
        guard let lastNL = data.lastIndex(of: Self.nl) else { return }
        let body = data[data.startIndex...lastNL]
        st.offset += UInt64(body.count)

        var start = body.startIndex
        while start < body.endIndex {
            let end = body[start...].firstIndex(of: Self.nl) ?? body.endIndex
            if end > start { handle(line: body[start..<end], st: &st) }
            start = body.index(after: end)
        }
    }

    private func handle(line: Data, st: inout FileState) {
        let ts = Self.stringValue(after: Self.tsNeedle, in: line)
        if let ts {
            if st.firstTs.map({ ts < $0 }) ?? true { st.firstTs = ts }
            if st.lastTs.map({ ts > $0 }) ?? true { st.lastTs = ts }
        }
        if st.cwdName == nil, let cwd = Self.stringValue(after: Self.cwdNeedle, in: line), !cwd.isEmpty {
            st.cwdName = (cwd as NSString).lastPathComponent
        }
        guard line.range(of: Self.usageNeedle) != nil,
              let d = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let msg = d["message"] as? [String: Any],
              let u = msg["usage"] as? [String: Any] else { return }
        var key: Int?
        if let id = msg["id"] as? String, !id.isEmpty {
            key = (id + "|" + ((d["requestId"] as? String) ?? "")).hashValue
        }
        let ctx = Self.int(u["input_tokens"]) + Self.int(u["cache_read_input_tokens"]) + Self.int(u["cache_creation_input_tokens"])
        st.entries.append(Entry(ts: parseISO(ts), key: key, cost: cost(u, msg["model"] as? String), ctx: ctx))
    }

    /// Value of the first `"needle":"value"` occurrence, without JSON parsing.
    /// Values containing escaped quotes are returned raw up to the escape; fine
    /// for timestamps and paths.
    static func stringValue(after needle: Data, in line: Data) -> String? {
        guard let r = line.range(of: needle) else { return nil }
        let q = UInt8(ascii: "\"")
        guard let end = line[r.upperBound...].firstIndex(of: q) else { return nil }
        return String(data: line[r.upperBound..<end], encoding: .utf8)
    }

    static func int(_ any: Any?) -> Int { (any as? NSNumber)?.intValue ?? 0 }
}
