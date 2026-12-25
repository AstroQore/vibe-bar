import Foundation

/// Only the provider and opaque account tags are kept after a record is
/// superseded. An empty tag means the provider was present but ambiguous.
package struct SyncQuotaReceipt: Equatable, Sendable {
    package let receivedAt: Int64
    package let accounts: [String: String]

    package init(receivedAt: Int64, accounts: [String: String]) {
        self.receivedAt = receivedAt
        self.accounts = accounts
    }

    package static func accountTags(_ record: SyncJSON) -> [String: String]? {
        guard record["kind"] == .string("quota_snapshot"), record["schema"] == .int(1),
              let publishedAt = record["published_at"]?.number, (1...32_503_680_000).contains(publishedAt),
              let accounts = record["accounts"]?.items, accounts.count <= 256 else { return nil }
        let marked = record["presentation"] != nil
        var result: [String: String] = [:]
        for account in accounts {
            guard let provider = account["provider"]?.text, let tool = ToolType(rawValue: provider),
                  !RetiredQuotaProviders.contains(tool) else { continue }
            let flag = account["device_local"]
            if result[provider] != nil || !marked || (flag != nil && flag != .bool(false))
                || (try? SyncCrypto.binary(account["account"], 32)) == nil
                || account["fetched_at"]?.number.map({ (1...32_503_680_000).contains($0) }) != true
                || account["buckets"]?.items.map({ $0.count <= 128 }) != true {
                result[provider] = ""
            } else {
                result[provider] = account["account"]?.text
            }
        }
        return result
    }
}
