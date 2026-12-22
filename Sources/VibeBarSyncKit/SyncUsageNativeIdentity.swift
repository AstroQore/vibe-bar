import Foundation

/// Unhashed fields for the sync protocol. The harness namespaces the tuple
/// and the sync layer owns its encoding and hash.
public struct UsageNativeIdentity: Codable, Equatable, Sendable {
    public let kind: String
    public let ids: [String]

    public init?(_ kind: String, _ ids: String?...) {
        let recorded = ids.compactMap { $0 }
        guard !recorded.isEmpty, recorded.count == ids.count,
              recorded.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return nil }
        self.kind = kind
        self.ids = recorded
    }
}
