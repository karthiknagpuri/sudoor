import XCTest
import AgentbarCore

final class DirWatcherTests: XCTestCase {
    func testFiresWhenFileAddedToDirectory() throws {
        let dir = NSTemporaryDirectory() + "dirwatcher-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let fired = expectation(description: "onChange fired")
        fired.assertForOverFulfill = false
        let watcher = DirWatcher(path: dir) { fired.fulfill() }
        XCTAssertTrue(watcher.isWatching)

        FileManager.default.createFile(atPath: dir + "/req.json", contents: Data("{}".utf8))
        wait(for: [fired], timeout: 2)
        watcher.stop()
    }

    func testMissingPathIsInertUntilRefresh() throws {
        let dir = NSTemporaryDirectory() + "dirwatcher-test-\(UUID().uuidString)"
        let watcher = DirWatcher(path: dir) {}
        XCTAssertFalse(watcher.isWatching)

        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        watcher.refresh()
        XCTAssertTrue(watcher.isWatching)
        watcher.stop()
        XCTAssertFalse(watcher.isWatching)
    }
}
