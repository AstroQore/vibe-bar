import Foundation

public enum SyncQuotaHiddenAmountClass: String, Sendable, Equatable {
    case subscriptionCredits = "subscription_credits"
    case apiCredits = "api_credits"
    case resetCredits = "reset_credits"
    case extraUsage = "extra_usage"
}

public struct SyncQuotaHiddenAmount: Sendable, Equatable {
    public let provider: String
    public let amountClass: SyncQuotaHiddenAmountClass

    public init(provider: String, amountClass: SyncQuotaHiddenAmountClass) {
        self.provider = provider
        self.amountClass = amountClass
    }

    package var wire: SyncJSON {
        .object(["provider": .string(provider), "class": .string(amountClass.rawValue)])
    }
}

public struct SyncQuotaHiddenBucket: Sendable, Equatable {
    public enum Target: Sendable, Equatable {
        case bucket(String)
        case group(String)
    }

    public let provider: String
    public let target: Target

    public init(provider: String, target: Target) {
        self.provider = provider
        self.target = target
    }

    package var wire: SyncJSON {
        let fields: (SyncJSONKey, String)
        switch target {
        case let .bucket(id): fields = ("bucket", id)
        case let .group(title): fields = ("group", title)
        }
        return .object(["provider": .string(provider), fields.0: .string(fields.1)])
    }
}

package enum SyncQuotaHiddenList {
    case buckets
    case amounts

    var limit: Int { self == .buckets ? 64 : 32 }

    private struct Key: Comparable {
        let provider: Data
        let kind: Int
        let label: Data

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.provider != rhs.provider { return lhs.provider.lexicographicallyPrecedes(rhs.provider) }
            if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
            return lhs.label.lexicographicallyPrecedes(rhs.label)
        }
    }

    private func key(_ item: SyncJSON) -> Key? {
        guard item.dictionary?.count == 2, let provider = item["provider"]?.text,
              SyncQuotaWire.isProvider(provider) else { return nil }
        let field: String
        switch self {
        case .amounts: field = "class"
        case .buckets: field = item["bucket"] == nil ? "group" : "bucket"
        }
        guard let label = SyncQuotaWire.label(item[field]?.text, limit: 160) else { return nil }
        return Key(provider: Data(provider.utf8), kind: field == "group" ? 1 : 0, label: Data(label.utf8))
    }

    func encode(_ items: [SyncJSON]) -> SyncJSON? {
        let ordered = items.compactMap { item in key(item).map { ($0, item) } }.sorted { $0.0 < $1.0 }
        var previous: Key?
        var result: [SyncJSON] = []
        for (key, item) in ordered where key != previous {
            result.append(item)
            previous = key
            if result.count == limit { break }
        }
        return result.isEmpty ? nil : .array(result)
    }

    /// Validate the entire list before skipping any unknown entries.
    func decode(_ wire: SyncJSON?, knownProviders: Set<String>?) -> [SyncJSON]? {
        guard let items = wire?.items, items.count <= limit else { return nil }
        var previous: Key?
        var result: [SyncJSON] = []
        for item in items {
            guard let key = key(item), previous.map({ $0 < key }) ?? true else { return nil }
            previous = key
            if let knownProviders, let provider = item["provider"]?.text, !knownProviders.contains(provider) { continue }
            if self == .amounts, item["class"]?.text.flatMap(SyncQuotaHiddenAmountClass.init(rawValue:)) == nil { continue }
            result.append(item)
        }
        return result.isEmpty ? nil : result
    }
}
