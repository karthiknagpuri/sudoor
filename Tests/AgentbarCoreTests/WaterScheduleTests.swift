import XCTest
import AgentbarCore

final class WaterScheduleTests: XCTestCase {
    var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        return c
    }()

    func at(_ h: Int, _ m: Int, day: Int = 2) -> Date {
        cal.date(from: DateComponents(year: 2026, month: 10, day: day, hour: h, minute: m))!
    }

    func testAllDayIsIntervalLater() {
        let s = WaterSchedule(intervalMinutes: 30)
        XCTAssertEqual(s.nextDue(after: at(14, 10), calendar: cal), at(14, 40))
    }

    func testDueInsideActiveHoursStays() {
        let s = WaterSchedule(intervalMinutes: 45, activeHours: ActiveHours(start: 9 * 60, end: 21 * 60))
        XCTAssertEqual(s.nextDue(after: at(10, 0), calendar: cal), at(10, 45))
    }

    func testDueAfterEndMovesToNextMorning() {
        let s = WaterSchedule(intervalMinutes: 60, activeHours: ActiveHours(start: 9 * 60, end: 21 * 60))
        XCTAssertEqual(s.nextDue(after: at(20, 30), calendar: cal), at(9, 0, day: 3))
    }

    func testDueBeforeStartMovesToSameMorning() {
        let s = WaterSchedule(intervalMinutes: 30, activeHours: ActiveHours(start: 9 * 60, end: 21 * 60))
        XCTAssertEqual(s.nextDue(after: at(6, 0), calendar: cal), at(9, 0))
    }

    func testOvernightWindow() {
        let s = WaterSchedule(intervalMinutes: 30, activeHours: ActiveHours(start: 22 * 60, end: 2 * 60))
        XCTAssertTrue(s.isActive(at(23, 0), calendar: cal))
        XCTAssertTrue(s.isActive(at(1, 0), calendar: cal))
        XCTAssertFalse(s.isActive(at(12, 0), calendar: cal))
        XCTAssertEqual(s.clampedIntoActiveHours(at(12, 0), calendar: cal), at(22, 0))
    }

    func testEndIsExclusive() {
        let s = WaterSchedule(intervalMinutes: 30, activeHours: ActiveHours(start: 9 * 60, end: 21 * 60))
        XCTAssertFalse(s.isActive(at(21, 0), calendar: cal))
        XCTAssertTrue(s.isActive(at(20, 59), calendar: cal))
    }

    func testLogCountsPerDayAndPrunes() {
        var log: [String: Int] = ["2026-08-01": 5]
        log = WaterLog.logging(log, on: at(10, 0), calendar: cal)
        log = WaterLog.logging(log, on: at(11, 0), calendar: cal)
        XCTAssertEqual(log["2026-10-02"], 2)
        XCTAssertNil(log["2026-08-01"])
    }
}
