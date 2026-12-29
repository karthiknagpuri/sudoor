import Foundation
import Darwin

/// Local-only control bridge: a Unix-domain stream socket speaking one line of
/// JSON per connection (request in, response out, close). Lets the permission
/// hook and other local tools wake or query the menu bar app without polling —
/// and is the foundation for richer agent integration later.
///
/// Zero idle cost: a kqueue-backed DispatchSource waits for connections; no
/// threads or timers run while the socket is quiet. The socket file is owner-
/// only (0600) — same trust boundary as the ~/.island state directory itself.
public final class LocalBridge {
    public typealias Handler = (String) -> String
    /// Also receives the connecting process's pid (LOCAL_PEERPID), so ops
    /// that act on the user's behalf can check who is asking.
    public typealias PeerHandler = (String, pid_t) -> String

    private let path: String
    private let handler: PeerHandler
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let acceptQueue = DispatchQueue(label: "sudoor.bridge.accept")
    private let acceptQueueKey = DispatchSpecificKey<Void>()
    private let clientQueue = DispatchQueue(label: "sudoor.bridge.clients", attributes: .concurrent)

    /// `handler` is called on a background queue with the request line and must
    /// return the response line. Returns nil if the socket can't be created
    /// (e.g. the path exceeds the sun_path limit).
    public convenience init?(path: String, handler: @escaping Handler) {
        self.init(path: path, peerHandler: { line, _ in handler(line) })
    }

    public init?(path: String, peerHandler: @escaping PeerHandler) {
        self.path = path
        self.handler = peerHandler
        acceptQueue.setSpecific(key: acceptQueueKey, value: ())
        guard startListening() else { return nil }
    }

    /// Absolute executable path of a process, or nil.
    public static func executablePath(pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)   // PROC_PIDPATHINFO_MAXSIZE
        guard pid > 0, proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
    }

    /// Send one JSON line to a local bridge and return its one-line response.
    /// Used by short-lived helpers such as IslandPrompt; failures are nil so
    /// callers can leave the native terminal prompt untouched as a fallback.
    public static func request(path: String, line: String, timeout: Int = 2) -> String? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard path.utf8.count <= maxLen else { return nil }
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            path.withCString { src in
                strlcpy(dst.baseAddress!.assumingMemoryBound(to: CChar.self), src, dst.count)
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        let payload = line.hasSuffix("\n") ? line : line + "\n"
        let bytes = Array(payload.utf8)
        let sentAll = bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return bytes.isEmpty }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base.advanced(by: offset), raw.count - offset)
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        guard sentAll else { return nil }

        // Read until the newline that ends the reply: a large state/diag
        // reply can arrive in several chunks.
        var reply = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while reply.count < 4 << 20 {
            let n = read(fd, &buf, buf.count)
            guard n > 0 else { break }
            reply.append(contentsOf: buf[0..<n])
            if buf[0..<n].contains(0x0A) { break }
        }
        guard !reply.isEmpty else { return nil }
        return String(data: reply, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    deinit { stop() }

    public func stop() {
        if DispatchQueue.getSpecific(key: acceptQueueKey) != nil {
            stopOnAcceptQueue()
        } else {
            acceptQueue.sync { stopOnAcceptQueue() }
        }
    }

    private func stopOnAcceptQueue() {
        acceptSource?.cancel()
        acceptSource = nil
        // Only remove a socket this instance bound. A failed init still runs
        // deinit, and must not unlink a live instance's socket.
        if listenFD >= 0 { unlink(path) }
        listenFD = -1
    }

    private func startListening() -> Bool {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard path.utf8.count <= maxLen else { return false }
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            path.withCString { src in
                strlcpy(dst.baseAddress!.assumingMemoryBound(to: CChar.self), src, dst.count)
            }
        }

        // A socket that still answers belongs to a running instance; taking
        // it over would silently orphan that app's bridge.
        if Self.request(path: path, line: #"{"op":"ping"}"#) != nil { return false }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        unlink(path)   // clear a stale socket from a previous run
        // Create the socket owner-only from the start (no window between
        // bind and chmod where another user could connect).
        let oldMask = umask(0o177)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(oldMask)
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); return false }
        chmod(path, 0o600)

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptOne() }
        source.setCancelHandler { close(fd) }
        source.resume()
        acceptSource = source
        return true
    }

    private func acceptOne() {
        let client = accept(listenFD, nil, nil)
        guard client >= 0 else { return }
        // Bound a slow or stuck peer so it can never pin a queue worker.
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var peer: pid_t = 0
        var peerLen = socklen_t(MemoryLayout<pid_t>.size)
        if getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &peer, &peerLen) != 0 { peer = 0 }
        let handler = self.handler
        clientQueue.async {
            defer { close(client) }
            var buf = [UInt8](repeating: 0, count: 65536)
            var line = Data()
            while line.count < buf.count {
                let n = read(client, &buf, buf.count - line.count)
                guard n > 0 else { break }
                line.append(contentsOf: buf[0..<n])
                if buf[0..<n].contains(0x0A) { break }   // newline ends the request
            }
            guard let request = String(data: line, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !request.isEmpty else { return }
            var response = handler(request, peer)
            if !response.hasSuffix("\n") { response += "\n" }
            _ = response.withCString { write(client, $0, strlen($0)) }
        }
    }
}
