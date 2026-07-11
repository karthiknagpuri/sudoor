import XCTest
import SudoorCore

final class SubscriptionTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private func subscription(
        id: UUID = UUID(),
        amount: Int = 1_000,
        cadence: BillingCadence = .monthly,
        renewal: Date,
        reminderDays: Int = 3,
        active: Bool = true
    ) -> Subscription {
        Subscription(
            id: id, name: "Test", amountCents: amount, cadence: cadence,
            nextRenewal: renewal, category: nil, billingURL: nil,
            reminderDays: reminderDays, isActive: active
        )
    }

    func testTotalsExcludePausedEntries() {
        let items = [
            subscription(amount: 1_000, renewal: date(2026, 8, 1)),
            subscription(amount: 12_000, cadence: .yearly, renewal: date(2027, 1, 1)),
            subscription(amount: 9_999, renewal: date(2026, 8, 1), active: false)
        ]
        XCTAssertEqual(SubscriptionMath.monthlyEquivalentCents(items), Decimal(2_000))
        XCTAssertEqual(SubscriptionMath.annualizedCents(items), 24_000)
    }

    func testCalendarMonthStartUsesProvidedTimeZone() {
        XCTAssertEqual(
            SubscriptionMath.calendarMonthStart(containing: date(2026, 7, 11), calendar: utc),
            date(2026, 7, 1)
        )
    }

    func testMonthlyRenewalClampsToShortMonth() {
        let item = subscription(renewal: date(2026, 1, 31))
        let result = SubscriptionMath.normalized(item, after: date(2026, 2, 1), calendar: utc)
        XCTAssertEqual(result.nextRenewal, date(2026, 2, 28))
    }

    func testYearlyLeapDayClampsToNonLeapFebruary() {
        let item = subscription(cadence: .yearly, renewal: date(2024, 2, 29))
        let result = SubscriptionMath.normalized(item, after: date(2025, 2, 1), calendar: utc)
        XCTAssertEqual(result.nextRenewal, date(2025, 2, 28))
    }

    func testStaleMonthlyRenewalPreservesAnchorAcrossShortMonth() {
        let item = subscription(renewal: date(2026, 1, 31))
        let result = SubscriptionMath.normalized(item, after: date(2026, 3, 1), calendar: utc)
        XCTAssertEqual(result.nextRenewal, date(2026, 3, 31))
    }

    func testStaleRenewalAdvancesUntilFuture() {
        let item = subscription(renewal: date(2026, 1, 15))
        let result = SubscriptionMath.normalized(item, after: date(2026, 4, 20), calendar: utc)
        XCTAssertEqual(result.nextRenewal, date(2026, 5, 15))
    }

    func testReminderWindowIncludesLeadDayAndRenewalDay() {
        let item = subscription(renewal: date(2026, 7, 14), reminderDays: 3)
        XCTAssertTrue(SubscriptionMath.shouldNotify(item, on: date(2026, 7, 11), calendar: utc))
        XCTAssertTrue(SubscriptionMath.shouldNotify(item, on: date(2026, 7, 14), calendar: utc))
        XCTAssertFalse(SubscriptionMath.shouldNotify(item, on: date(2026, 7, 10), calendar: utc))
        XCTAssertFalse(SubscriptionMath.shouldNotify(item, on: date(2026, 7, 15), calendar: utc))
    }

    func testNotificationKeyChangesWithRenewalDate() {
        let id = UUID()
        let first = subscription(id: id, renewal: date(2026, 7, 14))
        let second = subscription(id: id, renewal: date(2026, 8, 14))
        XCTAssertNotEqual(
            SubscriptionMath.notificationKey(first, calendar: utc),
            SubscriptionMath.notificationKey(second, calendar: utc)
        )
    }

    func testUpcomingNormalizesSortsAndLimits() {
        let items = [
            subscription(renewal: date(2026, 7, 20)),
            subscription(renewal: date(2026, 7, 12)),
            subscription(renewal: date(2026, 7, 15)),
            subscription(renewal: date(2026, 7, 13), active: false)
        ]
        let result = SubscriptionMath.upcoming(items, after: date(2026, 7, 11), limit: 2, calendar: utc)
        XCTAssertEqual(result.map(\.nextRenewal), [date(2026, 7, 12), date(2026, 7, 15)])
    }

    func testValidationRejectsInvalidFields() {
        XCTAssertThrowsError(try Subscription.validate(
            name: " ", amountCents: 0, nextRenewal: date(2026, 7, 10),
            reminderDays: 91, billingURL: URL(string: "http://example.com"),
            now: date(2026, 7, 11), calendar: utc
        ))
    }
}
