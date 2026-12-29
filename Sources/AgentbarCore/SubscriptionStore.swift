import Foundation

public struct SubscriptionRegistry: Codable, Equatable, Sendable {
    public var version: Int
    public var subscriptions: [Subscription]

    public init(version: Int = 1, subscriptions: [Subscription]) {
        self.version = version
        self.subscriptions = subscriptions
    }
}

public struct SubscriptionStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() throws -> SubscriptionRegistry {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return SubscriptionRegistry(subscriptions: [])
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SubscriptionRegistry.self, from: Data(contentsOf: url))
    }

    public func save(_ registry: SubscriptionRegistry) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(registry)
        try data.write(to: url, options: .atomic)
    }
}
