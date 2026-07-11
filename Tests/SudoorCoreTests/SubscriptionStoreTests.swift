import XCTest
import SudoorCore

final class SubscriptionStoreTests: XCTestCase {
    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("subscriptions-\(UUID().uuidString).json")
    }

    func testMissingFileLoadsEmptyRegistry() throws {
        let registry = try SubscriptionStore(url: temporaryURL()).load()
        XCTAssertEqual(registry.version, 1)
        XCTAssertTrue(registry.subscriptions.isEmpty)
    }

    func testRoundTripUsesISO8601Dates() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let item = Subscription(
            name: "Claude", amountCents: 2_000, cadence: .monthly,
            nextRenewal: Date(timeIntervalSince1970: 1_784_073_600),
            category: "AI", billingURL: URL(string: "https://claude.ai/settings/billing"),
            reminderDays: 3
        )
        let store = SubscriptionStore(url: url)
        try store.save(SubscriptionRegistry(subscriptions: [item]))
        XCTAssertEqual(try store.load().subscriptions, [item])
        let text = try String(contentsOf: url)
        XCTAssertTrue(text.contains("T"))
    }

    func testMalformedFileThrowsAndRemainsUntouched() throws {
        let url = temporaryURL()
        let original = Data("{broken".utf8)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = SubscriptionStore(url: url)
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}
