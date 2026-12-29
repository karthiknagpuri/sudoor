import Foundation

public enum BillingCadence: String, Codable, CaseIterable, Sendable {
    case monthly
    case yearly
}

public enum SubscriptionValidationError: LocalizedError, Equatable {
    case emptyName, invalidAmount, invalidRenewal, invalidReminderDays, invalidBillingURL

    public var errorDescription: String? {
        switch self {
        case .emptyName: return "Name is required."
        case .invalidAmount: return "Price must be greater than zero."
        case .invalidRenewal: return "Renewal date must be today or later."
        case .invalidReminderDays: return "Reminder must be between 0 and 90 days."
        case .invalidBillingURL: return "Billing URL must use HTTPS."
        }
    }
}

public struct Subscription: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var amountCents: Int
    public var cadence: BillingCadence
    public var nextRenewal: Date
    public var category: String?
    public var billingURL: URL?
    public var reminderDays: Int
    public var isActive: Bool

    public init(
        id: UUID = UUID(), name: String, amountCents: Int,
        cadence: BillingCadence, nextRenewal: Date, category: String?,
        billingURL: URL?, reminderDays: Int = 3, isActive: Bool = true
    ) {
        self.id = id
        self.name = name
        self.amountCents = amountCents
        self.cadence = cadence
        self.nextRenewal = nextRenewal
        self.category = category
        self.billingURL = billingURL
        self.reminderDays = reminderDays
        self.isActive = isActive
    }

    public static func validate(
        name: String, amountCents: Int, nextRenewal: Date,
        reminderDays: Int, billingURL: URL?, now: Date = Date(),
        calendar: Calendar = .current
    ) throws {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw SubscriptionValidationError.emptyName
        }
        if amountCents <= 0 { throw SubscriptionValidationError.invalidAmount }
        if calendar.startOfDay(for: nextRenewal) < calendar.startOfDay(for: now) {
            throw SubscriptionValidationError.invalidRenewal
        }
        if !(0...90).contains(reminderDays) {
            throw SubscriptionValidationError.invalidReminderDays
        }
        if let billingURL, billingURL.scheme?.lowercased() != "https" {
            throw SubscriptionValidationError.invalidBillingURL
        }
    }
}

public enum SubscriptionMath {
    /// Largest accepted price: $1,000,000.00.
    public static let maxAmountCents = 100_000_000

    /// Parses a typed price into cents. Accepts an optional leading `$`,
    /// a `.` or `,` decimal mark with up to two digits ("9.99", "9,99"), and
    /// grouped thousands in either style ("1,299.00", "1.299,00"). Anything
    /// else, including amounts over `maxAmountCents`, is rejected rather than
    /// silently truncated (a POSIX Decimal parse turned "9,99" into 9).
    public static func parseCents(_ text: String) -> Int? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("$") { t = String(t.dropFirst()).trimmingCharacters(in: .whitespaces) }
        let patterns: [(String, Character?, Character?)] = [
            (#"^\d+([.]\d{1,2})?$"#, nil, "."),
            (#"^\d+(,\d{1,2})?$"#, nil, ","),
            (#"^\d{1,3}(,\d{3})+([.]\d{1,2})?$"#, ",", "."),
            (#"^\d{1,3}([.]\d{3})+,\d{1,2}$"#, ".", ","),   // bare "9.999" is ambiguous: rejected
        ]
        for (pattern, group, decimal) in patterns where t.range(of: pattern, options: .regularExpression) != nil {
            var digits = t
            if let group { digits.removeAll { $0 == group } }
            let parts = digits.split(separator: decimal ?? ".", omittingEmptySubsequences: false)
            guard let whole = parts.first, whole.count <= 9, let dollars = Int(whole) else { return nil }
            var cents = 0
            if parts.count == 2 {
                let frac = parts[1].count == 1 ? parts[1] + "0" : parts[1]
                guard let c = Int(frac) else { return nil }
                cents = c
            }
            let total = dollars * 100 + cents
            return (1...maxAmountCents).contains(total) ? total : nil
        }
        return nil
    }

    public static func normalized(
        _ item: Subscription, after now: Date = Date(),
        calendar: Calendar = .current
    ) -> Subscription {
        var result = item
        let today = calendar.startOfDay(for: now)
        let anchor = calendar.dateComponents(
            [.year, .month, .day], from: item.nextRenewal
        )
        guard let anchorPeriod = calendar.date(from: DateComponents(
            year: anchor.year, month: anchor.month, day: 1
        )) else { return item }
        var periods = 0
        while calendar.startOfDay(for: result.nextRenewal) < today {
            periods += 1
            let component: Calendar.Component = item.cadence == .monthly ? .month : .year
            guard let destination = calendar.date(
                byAdding: component, value: periods, to: anchorPeriod
            ) else { return item }
            let destinationParts = calendar.dateComponents(
                [.year, .month], from: destination
            )
            guard let validDays = calendar.range(of: .day, in: .month, for: destination),
                  let anchorDay = anchor.day
            else { return item }
            let clampedDay = min(
                max(anchorDay, validDays.lowerBound),
                validDays.upperBound - 1
            )
            let target = DateComponents(
                year: destinationParts.year,
                month: destinationParts.month,
                day: clampedDay
            )
            guard let renewal = calendar.date(from: target) else { return item }
            result.nextRenewal = renewal
        }
        return result
    }

    public static func editorRenewalDate(
        selectedDate: Date,
        displayedNormalizedDate: Date,
        storedRenewalAnchor: Date?,
        calendar: Calendar = .current
    ) -> Date {
        let selectedDay = calendar.startOfDay(for: selectedDate)
        let displayedDay = calendar.startOfDay(for: displayedNormalizedDate)
        if selectedDay == displayedDay, let storedRenewalAnchor {
            return storedRenewalAnchor
        }
        return selectedDate
    }

    public static func monthlyEquivalentCents(_ items: [Subscription]) -> Decimal {
        items.filter(\.isActive).reduce(Decimal.zero) { total, item in
            total + (item.cadence == .monthly
                ? Decimal(item.amountCents)
                : Decimal(item.amountCents) / Decimal(12))
        }
    }

    public static func annualizedCents(_ items: [Subscription]) -> Int {
        items.filter(\.isActive).reduce(0) { total, item in
            total + (item.cadence == .monthly ? item.amountCents * 12 : item.amountCents)
        }
    }

    public static func calendarMonthStart(
        containing date: Date, calendar: Calendar = .current
    ) -> Date {
        calendar.date(from: calendar.dateComponents([.year, .month], from: date))!
    }

    public static func upcoming(
        _ items: [Subscription], after now: Date = Date(), limit: Int,
        calendar: Calendar = .current
    ) -> [Subscription] {
        Array(items.filter(\.isActive)
            .map { normalized($0, after: now, calendar: calendar) }
            .sorted { $0.nextRenewal < $1.nextRenewal }
            .prefix(limit))
    }

    public static func shouldNotify(
        _ item: Subscription, on now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        guard item.isActive else { return false }
        let today = calendar.startOfDay(for: now)
        let renewal = calendar.startOfDay(for: item.nextRenewal)
        guard let days = calendar.dateComponents([.day], from: today, to: renewal).day else {
            return false
        }
        return (0...item.reminderDays).contains(days)
    }

    public static func notificationKey(
        _ item: Subscription, calendar: Calendar = .current
    ) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: item.nextRenewal)
        return "\(item.id.uuidString)|\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }
}
