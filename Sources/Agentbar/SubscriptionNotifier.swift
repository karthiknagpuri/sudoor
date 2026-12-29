import AppKit
import Foundation
import AgentbarCore
import UserNotifications

final class SubscriptionNotifier: NSObject, UNUserNotificationCenterDelegate {
    private let center: UNUserNotificationCenter

    private static let renewalCategoryID = "sudoor.subscription-renewal"
    private static let openBillingActionID = "sudoor.subscription-renewal.open-billing"
    private static let billingURLUserInfoKey = "billingURL"

    private static let stateLock = NSLock()
    private static var deniedFlag = false

    /// True once the user has denied notification authorization; the
    /// subscription panel surfaces this so reminders don't die silently.
    static var notificationsDenied: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return deniedFlag
    }

    private static func setNotificationsDenied(_ denied: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        deniedFlag = denied
    }

    private static let formatterLock = NSLock()
    private static let usdFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.locale = Locale(identifier: "en_US")
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter
    }()
    private static let renewalFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.locale = .autoupdatingCurrent
        formatter.calendar = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        return formatter
    }()

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
        super.init()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.renewalCategoryID,
                actions: [
                    UNNotificationAction(
                        identifier: Self.openBillingActionID,
                        title: "Open Billing",
                        options: []
                    )
                ],
                intentIdentifiers: [],
                options: []
            )
        ])
    }

    func check(
        subscriptions: [Subscription],
        deliveredKeys: Set<String>,
        now: Date = Date(),
        calendar: Calendar = .current,
        completion: @escaping (Set<String>) -> Void
    ) {
        let finish = CompletionGate(completion: completion)
        let normalized = subscriptions.map {
            SubscriptionMath.normalized($0, after: now, calendar: calendar)
        }
        let validKeys = Set(normalized.map {
            SubscriptionMath.notificationKey($0, calendar: calendar)
        })
        let retainedKeys = deliveredKeys.intersection(validKeys)
        let due = normalized.filter {
            SubscriptionMath.shouldNotify($0, on: now, calendar: calendar)
        }.filter {
            !retainedKeys.contains(SubscriptionMath.notificationKey($0, calendar: calendar))
        }
        // Request authorization as soon as any reminder is scheduled — not at
        // fire time — so a denial surfaces before reminders are silently lost.
        guard normalized.contains(where: \.isActive) else {
            finish.call(with: retainedKeys)
            return
        }

        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            if error == nil {
                Self.setNotificationsDenied(!granted)
            }
            guard error == nil, granted, let self, !due.isEmpty else {
                finish.call(with: retainedKeys)
                return
            }

            var updated = retainedKeys
            let updateQueue = DispatchQueue(label: "sudoor.subscription-notifier.updated-keys")
            let group = DispatchGroup()

            for item in due {
                let key = SubscriptionMath.notificationKey(item, calendar: calendar)
                let content = UNMutableNotificationContent()
                content.title = "\(item.name) renews soon"
                content.body = "\(Self.usd(item.amountCents)) on \(Self.localDate(item.nextRenewal))"
                content.sound = .default
                if let billingURL = item.billingURL {
                    content.categoryIdentifier = Self.renewalCategoryID
                    content.userInfo = [Self.billingURLUserInfoKey: billingURL.absoluteString]
                }

                group.enter()
                self.center.add(
                    UNNotificationRequest(
                        identifier: key,
                        content: content,
                        trigger: nil
                    )
                ) { addError in
                    if addError == nil {
                        updateQueue.sync {
                            _ = updated.insert(key)
                        }
                    }
                    group.leave()
                }
            }

            group.notify(queue: .main) {
                let finalKeys = updateQueue.sync { updated }
                finish.call(with: finalKeys)
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        defer { completionHandler() }
        if StudioNotify.handle(response.notification.request.content.userInfo) { return }
        switch response.actionIdentifier {
        case Self.openBillingActionID, UNNotificationDefaultActionIdentifier:
            let userInfo = response.notification.request.content.userInfo
            guard let urlString = userInfo[Self.billingURLUserInfoKey] as? String,
                  let url = URL(string: urlString) else { return }
            DispatchQueue.main.async {
                NSWorkspace.shared.open(url)
            }
        default:
            break
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    private static func usd(_ cents: Int) -> String {
        let value = NSDecimalNumber(decimal: Decimal(cents) / Decimal(100))
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return usdFormatter.string(from: value) ?? "$0.00"
    }

    private static func localDate(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return renewalFormatter.string(from: date)
    }
}

private final class CompletionGate {
    private let completion: (Set<String>) -> Void
    private let queue = DispatchQueue(label: "sudoor.subscription-notifier.completion")
    private var finished = false

    init(completion: @escaping (Set<String>) -> Void) {
        self.completion = completion
    }

    func call(with keys: Set<String>) {
        let shouldRun: Bool = queue.sync {
            guard !finished else { return false }
            finished = true
            return true
        }
        guard shouldRun else { return }
        DispatchQueue.main.async {
            self.completion(keys)
        }
    }
}
