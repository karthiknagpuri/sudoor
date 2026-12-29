import XCTest
import AgentbarCore

final class TranscriptUsageTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func line(_ id: String?, ts: String, out: Int) -> String {
        let idPart = id.map { "\"id\":\"\($0)\"," } ?? ""
        return #"{"cwd":"/Users/me/proj","timestamp":"\#(ts)","requestId":"r","message":{\#(idPart)"model":"x","usage":{"input_tokens":10,"output_tokens":\#(out)}}}"#
    }
    private func info(_ url: URL) -> (size: UInt64, mtime: TimeInterval) {
        let a = try! FileManager.default.attributesOfItem(atPath: url.path)
        return ((a[.size] as! NSNumber).uint64Value, (a[.modificationDate] as! Date).timeIntervalSince1970)
    }

    func testIncrementalAppendAndPartialLine() throws {
        let f = dir.appendingPathComponent("a.jsonl")
        let idx = TranscriptUsageIndex { u, _ in Double((u["output_tokens"] as! NSNumber).intValue) }
        try (line("m1", ts: "2026-11-08T10:00:00.000Z", out: 5) + "\n"
             + #"{"type":"user","timestamp":"2026-11-08T09:59:00.000Z"}"# + "\n").write(to: f, atomically: false, encoding: .utf8)
        idx.sync([f.path: info(f)])
        XCTAssertEqual(idx.files[f.path]?.entries.map(\.cost), [5])
        XCTAssertEqual(idx.files[f.path]?.firstTs, "2026-11-08T09:59:00.000Z")
        XCTAssertEqual(idx.files[f.path]?.cwdName, "proj")

        // Append a full line plus a half-written one: only the full one counts.
        let h = try FileHandle(forWritingTo: f); h.seekToEndOfFile()
        h.write(Data((line("m2", ts: "2026-11-08T11:00:00.000Z", out: 7) + "\n" + #"{"timest"#).utf8)); try h.close()
        idx.sync([f.path: info(f)])
        XCTAssertEqual(idx.files[f.path]?.entries.map(\.cost), [5, 7])
        XCTAssertEqual(idx.files[f.path]?.lastTs, "2026-11-08T11:00:00.000Z")
        XCTAssertNotNil(idx.files[f.path]?.entries[1].ts)
    }

    func testTruncationRereadsAndMissingFilesDrop() throws {
        let f = dir.appendingPathComponent("b.jsonl")
        let idx = TranscriptUsageIndex { _, _ in 1 }
        try (line("a", ts: "2026-11-08T10:00:00Z", out: 1) + "\n" + line("b", ts: "2026-11-08T10:01:00Z", out: 1) + "\n")
            .write(to: f, atomically: false, encoding: .utf8)
        idx.sync([f.path: info(f)])
        XCTAssertEqual(idx.files[f.path]?.entries.count, 2)
        XCTAssertNotNil(idx.files[f.path]?.entries[0].ts, "timestamps without fractions parse")
        try (line(nil, ts: "2026-11-08T12:00:00Z", out: 1) + "\n").write(to: f, atomically: false, encoding: .utf8)
        idx.sync([f.path: info(f)])
        XCTAssertEqual(idx.files[f.path]?.entries.count, 1)
        XCTAssertNil(idx.files[f.path]?.entries[0].key)
        idx.sync([:])
        XCTAssertTrue(idx.files.isEmpty)
    }
}
