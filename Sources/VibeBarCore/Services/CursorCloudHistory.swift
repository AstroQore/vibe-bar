import Foundation
import VibeBarLocalKit

struct CursorCloudEvent: Sendable, Equatable {
    let key, product: String
    let date: Date
    let model: String
    let input, read, write, output: Int64

    init?(_ row: CursorBillingItemsPage.Item, account: String, range: Range<Date>,
          clock: CursorBillingStatisticsAccumulator) {
        guard let product = row.product?.text, ["cursor", "grok-bot", "grok-chat"].contains(product),
              row.chargeCategory == nil || row.chargeCategory?.text == "usage",
              let id = row.billingItemId, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              id.utf8.count <= 4096, let date = clock.time(row.eventTime).1, range.contains(date),
              let usage = row.usage else { return nil }
        var parts: [Int64] = []
        for (wire, alias, _) in CursorBillingItemsPage.Item.meters {
            let a = usage[wire]?.value, b = usage[alias]?.value
            guard a == nil || b == nil || a == b, let value = Int32(exactly: a ?? b ?? 0) else { return nil }
            parts.append(Int64(value))
        }
        let total = parts.reduce(0, +)
        guard total > 0, row.totalTokens.map({ $0.value == total }) ?? true else { return nil }
        key = PrivacyPreservingHash.fileComponent(prefix: "cursor-cloud-v1", rawValue: account + "\0" + id)
        self.product = product
        self.date = date
        let name = row.displayExtras?.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        model = name.isEmpty || name.utf8.count > 256 || name.contains("\0") ? "cursor-unknown" : name
        (input, read, write, output) = (parts[0], parts[1], parts[2], parts[3])
    }
}

struct CursorCloudWindow: Sendable {
    let account: String
    let ranges: [Range<Date>]
    let lower, upper: Int64
    let generation: UInt64

    // Resume backward from the oldest complete window. Refresh the leading
    // edge with overlap for delayed billing. Never advance across a gap.
    init(account: String, now: Date, retentionDays: Int, saved: String?, generation: UInt64, span: Int64) {
        self.account = account
        self.generation = generation
        let end = Int64(now.timeIntervalSince1970)
        let calendar = Calendar.current
        let start = retentionDays > 0
            ? calendar.date(byAdding: .day, value: 1 - retentionDays, to: calendar.startOfDay(for: now))!
            : Date(timeIntervalSince1970: 0)
        let floor = Int64(start.timeIntervalSince1970)
        let pair = saved?.split(separator: ",").compactMap { Int64($0) } ?? []
        let valid = pair.count == 2 && pair[0] <= pair[1] && pair[1] <= end && pair[1] >= floor
        let oldest = valid ? max(floor, pair[0]) : end
        let newest = valid ? pair[1] : end
        upper = min(end, newest + span)
        lower = upper < end ? oldest : max(floor, oldest - span)
        func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: Double(seconds)) }
        var windows: [Range<Date>] = []
        if oldest > lower { windows.append(date(lower)..<date(oldest)) }
        if valid {
            let refresh = max(oldest, newest - min(86400, span / 2))
            if refresh < upper { windows.append(date(refresh)..<date(upper)) }
        }
        ranges = windows
    }
}
