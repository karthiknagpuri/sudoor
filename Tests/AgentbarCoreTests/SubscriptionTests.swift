import XCTest
import AgentbarCore

final class SubscriptionTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private func date(
        _ year: Int, _ month: Int, _ day: Int, hour: Int, minute: Int = 0
    ) -> Date {
        utc.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute
        ))!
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

    private func assertValidationError(
        _ expected: SubscriptionValidationError,
        name: String = "Test",
        amountCents: Int = 1_000,
        nextRenewal: Date = Date(timeIntervalSinceReferenceDate: 0),
        reminderDays: Int = 3,
        billingURL: URL? = URL(string: "https://example.com"),
        now: Date = Date(timeIntervalSinceReferenceDate: 0)
    ) {
        XCTAssertThrowsError(try Subscription.validate(
            name: name,
            amountCents: amountCents,
            nextRenewal: nextRenewal,
            reminderDays: reminderDays,
            billingURL: billingURL,
            now: now,
            calendar: utc
        )) { error in
            guard let validationError = error as? SubscriptionValidationError else {
                XCTFail("Expected SubscriptionValidationError, got \(error)")
                return
            }
            XCTAssertEqual(validationError, expected)
        }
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

    func testMonthlyEquivalentPreservesFractionalCentsForYearlyPlans() {
        let items = [
            subscription(amount: 1_000, cadence: .yearly, renewal: date(2026, 8, 1))
        ]
        let result = SubscriptionMath.monthlyEquivalentCents(items)
        XCTAssertEqual(result, Decimal(1_000) / Decimal(12))
        XCTAssertNotEqual(result, Decimal(83))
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

    func testEditorRenewalDateKeepsStoredAnchorWhenVisibleDateUnchanged() {
        let storedAnchor = date(2026, 7, 15, hour: 12)
        let result = SubscriptionMath.editorRenewalDate(
            selectedDate: date(2026, 7, 15),
            displayedNormalizedDate: date(2026, 7, 15),
            storedRenewalAnchor: storedAnchor,
            calendar: utc
        )
        XCTAssertEqual(result, storedAnchor)
    }

    func testEditorRenewalDateReturnsSelectedDateWhenChanged() {
        let result = SubscriptionMath.editorRenewalDate(
            selectedDate: date(2026, 3, 1),
            displayedNormalizedDate: date(2026, 2, 28),
            storedRenewalAnchor: date(2026, 1, 31),
            calendar: utc
        )
        XCTAssertEqual(result, date(2026, 3, 1))
    }

    func testEditorRenewalDateKeepsJan31AnchorWhenDisplayedAsFeb28() {
        let result = SubscriptionMath.editorRenewalDate(
            selectedDate: date(2026, 2, 28),
            displayedNormalizedDate: date(2026, 2, 28),
            storedRenewalAnchor: date(2026, 1, 31),
            calendar: utc
        )
        XCTAssertEqual(result, date(2026, 1, 31))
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

    func testValidationRejectsEmptyName() {
        assertValidationError(
            .emptyName,
            name: " ",
            nextRenewal: date(2026, 7, 12),
            now: date(2026, 7, 11)
        )
    }

    func testValidationRejectsInvalidAmount() {
        assertValidationError(
            .invalidAmount,
            amountCents: 0,
            nextRenewal: date(2026, 7, 12),
            now: date(2026, 7, 11)
        )
    }

    func testValidationRejectsPastRenewal() {
        assertValidationError(
            .invalidRenewal,
            nextRenewal: date(2026, 7, 10),
            now: date(2026, 7, 11)
        )
    }

    func testValidationRejectsReminderOutsideRange() {
        assertValidationError(
            .invalidReminderDays,
            nextRenewal: date(2026, 7, 12),
            reminderDays: 91,
            now: date(2026, 7, 11)
        )
    }

    func testValidationRejectsNonHTTPSBillingURL() {
        assertValidationError(
            .invalidBillingURL,
            nextRenewal: date(2026, 7, 12),
            billingURL: URL(string: "http://example.com"),
            now: date(2026, 7, 11)
        )
    }

    func testParseCentsAcceptsCommonFormats() {
        XCTAssertEqual(SubscriptionMath.parseCents("9.99"), 999)
        XCTAssertEqual(SubscriptionMath.parseCents("9,99"), 999)
        XCTAssertEqual(SubscriptionMath.parseCents("$20"), 2000)
        XCTAssertEqual(SubscriptionMath.parseCents(" 9.5 "), 950)
        XCTAssertEqual(SubscriptionMath.parseCents("1,299.00"), 129_900)
        XCTAssertEqual(SubscriptionMath.parseCents("1.299,00"), 129_900)
        XCTAssertEqual(SubscriptionMath.parseCents("1,299"), 129_900)
    }

    func testParseCentsRejectsAmbiguousOrOutOfRange() {
        XCTAssertNil(SubscriptionMath.parseCents(""))
        XCTAssertNil(SubscriptionMath.parseCents("0"))
        XCTAssertNil(SubscriptionMath.parseCents("-5"))
        XCTAssertNil(SubscriptionMath.parseCents("9.999"))
        XCTAssertNil(SubscriptionMath.parseCents("abc"))
        XCTAssertNil(SubscriptionMath.parseCents("1e30"))
        XCTAssertNil(SubscriptionMath.parseCents("1000000000000"))
        XCTAssertNil(SubscriptionMath.parseCents("1,000,000.01"))
    }
}
