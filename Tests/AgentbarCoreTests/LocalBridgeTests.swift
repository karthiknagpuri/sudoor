import XCTest
import AgentbarCore

final class LocalBridgeTests: XCTestCase {
    private func connectAndSend(_ path: String, _ request: String) -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            path.withCString { src in
                strlcpy(dst.baseAddress!.assumingMemoryBound(to: CChar.self), src, dst.count)
            }
        }
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0 else { return nil }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = request.withCString { write(fd, $0, strlen($0)) }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(fd, &buf, buf.count)
        guard n > 0 else { return nil }
        return String(bytes: buf[0..<n], encoding: .utf8)
    }

    func testRoundTrip() throws {
        let sock = NSTemporaryDirectory() + "bridge-\(UUID().uuidString.prefix(8)).sock"
        let bridge = try XCTUnwrap(LocalBridge(path: sock) { line in
            line.contains("ping") ? #"{"ok":true,"app":"test"}"# : #"{"ok":false}"#
        })
        defer { bridge.stop() }

        let reply = connectAndSend(sock, "{\"op\":\"ping\"}\n")
        XCTAssertEqual(reply?.trimmingCharacters(in: .whitespacesAndNewlines),
                       #"{"ok":true,"app":"test"}"#)
        let bad = connectAndSend(sock, "{\"op\":\"nope\"}\n")
        XCTAssertEqual(bad?.trimmingCharacters(in: .whitespacesAndNewlines), #"{"ok":false}"#)
    }

    func testPublicRequestClient() throws {
        let sock = NSTemporaryDirectory() + "bridge-\(UUID().uuidString.prefix(8)).sock"
        let bridge = try XCTUnwrap(LocalBridge(path: sock) { line in
            line == #"{"op":"approval","decision":"allow"}"# ? #"{"ok":true}"# : #"{"ok":false}"#
        })
        defer { bridge.stop() }

        XCTAssertEqual(
            LocalBridge.request(path: sock, line: #"{"op":"approval","decision":"allow"}"#),
            #"{"ok":true}"#
        )
        XCTAssertNil(LocalBridge.request(path: sock + ".missing", line: #"{"op":"ping"}"#))
    }

    func testStalesocketIsReplacedOnRestart() throws {
        let sock = NSTemporaryDirectory() + "bridge-\(UUID().uuidString.prefix(8)).sock"
        let first = try XCTUnwrap(LocalBridge(path: sock) { _ in "1" })
        first.stop()
        // A crashed process leaves the socket file behind; simulate that.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            sock.withCString { src in
                strlcpy(dst.baseAddress!.assumingMemoryBound(to: CChar.self), src, dst.count)
            }
        }
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        close(fd)

        let second = try XCTUnwrap(LocalBridge(path: sock) { _ in #"{"ok":true}"# })
        defer { second.stop() }
        XCTAssertEqual(connectAndSend(sock, "x\n")?.trimmingCharacters(in: .whitespacesAndNewlines),
                       #"{"ok":true}"#)
    }

    func testDoesNotTakeOverLiveSocket() throws {
        let sock = NSTemporaryDirectory() + "bridge-\(UUID().uuidString.prefix(8)).sock"
        let first = try XCTUnwrap(LocalBridge(path: sock) { _ in #"{"ok":true,"who":"first"}"# })
        defer { first.stop() }
        XCTAssertNil(LocalBridge(path: sock) { _ in "second" })
        XCTAssertEqual(LocalBridge.request(path: sock, line: "ping"), #"{"ok":true,"who":"first"}"#)
    }

    func testRequestReadsLargeReplyInFull() throws {
        let sock = NSTemporaryDirectory() + "bridge-\(UUID().uuidString.prefix(8)).sock"
        let big = String(repeating: "x", count: 200_000)
        let bridge = try XCTUnwrap(LocalBridge(path: sock) { _ in big })
        defer { bridge.stop() }
        XCTAssertEqual(LocalBridge.request(path: sock, line: "state")?.count, big.count)
    }

    func testPeerHandlerReceivesCallerPID() throws {
        let sock = NSTemporaryDirectory() + "bridge-\(UUID().uuidString.prefix(8)).sock"
        let bridge = try XCTUnwrap(LocalBridge(path: sock, peerHandler: { _, pid in "\(pid)" }))
        defer { bridge.stop() }
        XCTAssertEqual(LocalBridge.request(path: sock, line: "who"), "\(getpid())")
        XCTAssertNotNil(LocalBridge.executablePath(pid: getpid()))
    }

    func testRejectsOverlongPath() {
        let long = NSTemporaryDirectory() + String(repeating: "a", count: 200) + ".sock"
        XCTAssertNil(LocalBridge(path: long) { _ in "" })
    }

    func testStopIsIdempotentAndRemovesSocket() throws {
        let sock = NSTemporaryDirectory() + "bridge-\(UUID().uuidString.prefix(8)).sock"
        let bridge = try XCTUnwrap(LocalBridge(path: sock) { _ in "ok" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: sock))
        bridge.stop()
        bridge.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sock))
        XCTAssertNil(connectAndSend(sock, "ping\n"))
    }
}
