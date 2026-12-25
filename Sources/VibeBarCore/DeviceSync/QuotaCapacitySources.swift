import Foundation

/// Uses the same reading that supplies the portable tag, including for a patch
/// that changes a snapshot's timestamp while keeping its reading ID.
struct QuotaCapacityReading: Equatable, Sendable {
    let id: UUID?
    let at: Date

    init(_ quota: AccountQuota) {
        id = quota.readingID
        at = quota.queriedAt
    }
}

public struct QuotaCapacitySources: Equatable, Sendable {
    let reading: QuotaCapacityReading
    let provider: String
    let tag: String
    let fullDevices: Set<String>
    let receipts: [String: [SyncQuotaReceipt]]
    let writerDevices: Set<String>
    let writersMatchCurrentAccounts: Bool

    /// A single unattributed contributor forces the whole estimate back to
    /// this device. A device with no usage in the counted interval has no say.
    func selection(for firstUsage: [String: Int64], countedFrom: Date)
        -> (devices: UsageDeviceSelection, writers: Set<String>) {
        var includedWriters = Set<String>()
        for (device, first) in firstUsage {
            if writerDevices.contains(device), writersMatchCurrentAccounts {
                includedWriters.insert(device)
                continue
            }
            let versions = receipts[device] ?? []
            let matching: (SyncQuotaReceipt) -> Bool = { $0.accounts[provider] == tag }
            let start = Int64(countedFrom.timeIntervalSince1970.rounded(.down))
            let held = versions.last { $0.receivedAt <= start || $0.receivedAt < first }
            guard fullDevices.contains(device), let held, matching(held),
                  versions.filter({ $0.receivedAt >= start }).allSatisfy(matching)
            else { return (.local, []) }
        }
        return (firstUsage.isEmpty ? .local : .devices(Set(firstUsage.keys)), includedWriters)
    }
}
