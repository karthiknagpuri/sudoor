import XCTest
import AgentbarCore

final class NetSpeedTests: XCTestCase {
    func testRate() {
        XCTAssertEqual(NetSpeed.rate(previous: 1_000, current: 3_048, over: 2), 1_024)
    }

    func testRateCounterWentBackwardsReportsZero() {
        // 32-bit wrap or an interface detaching mid-sum — never a phantom spike.
        XCTAssertEqual(NetSpeed.rate(previous: UInt64(UInt32.max), current: 10, over: 2), 0)
    }

    func testRateZeroElapsedReportsZero() {
        XCTAssertEqual(NetSpeed.rate(previous: 0, current: 4_096, over: 0), 0)
    }

    func testCompactIdleStaysInKilobytes() {
        XCTAssertEqual(NetSpeed.compact(0), "0.0KB")
        XCTAssertEqual(NetSpeed.compact(300), "0.3KB")
    }

    func testCompactDropsDecimalAtTwoDigits() {
        XCTAssertEqual(NetSpeed.compact(5.2 * 1024), "5.2KB")
        XCTAssertEqual(NetSpeed.compact(48 * 1024), "48KB")
    }

    func testCompactMegabytesAndGigabytes() {
        XCTAssertEqual(NetSpeed.compact(1.2 * 1024 * 1024), "1.2MB")
        XCTAssertEqual(NetSpeed.compact(560 * 1024 * 1024), "560MB")
        XCTAssertEqual(NetSpeed.compact(1.1 * 1024 * 1024 * 1024), "1.1GB")
    }

    func testCompactRoundsUpAcrossUnitBoundary() {
        // 999.6K would render as "1000K" — it must promote to "1.0MB" instead.
        XCTAssertEqual(NetSpeed.compact(999.6 * 1024), "1.0MB")
    }

    func testCompactNegativeClampsToZero() {
        XCTAssertEqual(NetSpeed.compact(-42), "0.0KB")
    }

    func testTotalCompactUnits() {
        XCTAssertEqual(NetSpeed.totalCompact(0), "0.0 KB")
        XCTAssertEqual(NetSpeed.totalCompact(890 * 1024), "890 KB")
        XCTAssertEqual(NetSpeed.totalCompact(UInt64(4.2 * 1024 * 1024)), "4.2 MB")
        XCTAssertEqual(NetSpeed.totalCompact(UInt64(1.3 * 1024 * 1024 * 1024)), "1.3 GB")
        XCTAssertEqual(NetSpeed.totalCompact(UInt64(2.1 * 1024 * 1024 * 1024 * 1024)), "2.1 TB")
    }

    func testTotalCompactPromotesAcrossUnitBoundary() {
        XCTAssertEqual(NetSpeed.totalCompact(UInt64(999.6 * 1024 * 1024)), "1.0 GB")
    }
}
