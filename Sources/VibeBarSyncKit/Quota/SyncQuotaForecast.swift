import CryptoKit
import Foundation

public struct DeviceSyncQuotaEvidence: Equatable, Sendable {
    public let observations: [FillTimelinePoint]
    public let cycles: [SubscriptionWindowSample]

    public init(observations: [FillTimelinePoint] = [], cycles: [SubscriptionWindowSample] = []) {
        self.observations = observations
        self.cycles = cycles
    }

    package static let empty = Self()
}

/// A bounded forecast lane. The wire carries the inputs the estimator reads
/// and omits local account IDs, titles, credit receipts and reset metadata.
///
/// In `VibeBarSyncKit` so the Mac's reader and publisher and a viewer decode,
/// normalise and merge lanes with one implementation (`package` access: the
/// Mac's `DeviceSyncQuotaService` is in another module of this package).
package enum SyncQuotaForecast {
    package static let collection = SyncCollection.quotaForecast
    package static let maximumLanes = 256
    package static let maximumPoints = 577
    package static let maximumCycles = 64
    package static let maximumBytes = 48 * 1024
    package static let batchSize = 8
    package static let day: Int64 = 86_400
    package static let maximumWindow: Int64 = 63_072_000

    package static func laneID(tool: ToolType, account: String, bucket: String) -> String {
        let material = SyncCrypto.fields([.text(tool.rawValue), .text(account), .text(bucket)])
        return SyncCrypto.b64(Data(SHA256.hash(data: material)))
    }

    package struct Lane: Equatable, Sendable {
        package let tool: ToolType
        package let account: String
        package let bucket: String
        package let points: [[Int64]]
        package let cycles: [[Int64]]

        package var id: String { laneID(tool: tool, account: account, bucket: bucket) }

        package var wire: SyncJSON {
            .object(["kind": .string("quota_forecast_lane"), "schema": .int(1),
                     "provider": .string(tool.rawValue), "account": .string(account), "bucket": .string(bucket),
                     "points": .array(points.map { .array($0.map(SyncJSON.int)) }),
                     "cycles": .array(cycles.map { .array($0.map(SyncJSON.int)) })])
        }

        package init(tool: ToolType, account: String, bucket: String, evidence: DeviceSyncQuotaEvidence, now: Int64) {
            self.tool = tool
            self.account = account
            self.bucket = bucket
            let points = evidence.observations.compactMap { point -> [Int64]? in
                guard point.tool == tool, point.bucketId == bucket,
                      let sampled = SyncQuotaWire.seconds(point.sampledAt), let used = percent(point.usedPercent) else { return nil }
                return [sampled, used, point.resetAt.flatMap(SyncQuotaWire.seconds) ?? 0, Int64(point.rawWindowSeconds ?? 0)]
            }
            let cycles = evidence.cycles.compactMap { cycle -> [Int64]? in
                guard cycle.isStableCycle, cycle.tool == tool, cycle.bucketId == bucket,
                      let completed = cycle.completedAt.flatMap(SyncQuotaWire.seconds),
                      let first = SyncQuotaWire.seconds(cycle.firstSeenAt), let last = SyncQuotaWire.seconds(cycle.lastSeenAt),
                      let end = SyncQuotaWire.seconds(cycle.windowEnd), let peak = percent(cycle.peakUsedPercent) else { return nil }
                let length = Int64(cycle.rawWindowSeconds ?? 0)
                let start = cycle.windowStart.flatMap(SyncQuotaWire.seconds) ?? 0
                let scheduled = cycle.resetDetails?.previousResetAt.flatMap(SyncQuotaWire.seconds)
                    ?? (start > 0 && (1...maximumWindow).contains(length) ? start + length : end)
                return [end, start, first, last, completed, peak, length, scheduled]
            }
            self.points = normalizePoints(points, now: now)
            self.cycles = normalizeCycles(cycles, now: now)
        }

        package init?(_ wire: SyncJSON, now: Int64, allowExpired: Bool = false) {
            guard wire["kind"] == .string("quota_forecast_lane"), wire["schema"] == .int(1),
                  let tool = wire["provider"]?.text.flatMap(ToolType.init(rawValue:)),
                  let account = wire["account"]?.text, account.utf8.count == 43,
                  (try? SyncCrypto.binary(wire["account"], 32)) != nil,
                  let bucket = SyncQuotaWire.safeLabel(wire["bucket"]?.text, limit: 160),
                  let points = wire["points"]?.items, points.count <= maximumPoints,
                  let cycles = wire["cycles"]?.items, cycles.count <= maximumCycles,
                  let size = try? wire.encoded().count, size <= maximumBytes else { return nil }
            self.tool = tool
            self.account = account
            self.bucket = bucket
            self.points = normalizePoints(points.compactMap(numbers), now: now)
            self.cycles = normalizeCycles(cycles.compactMap(numbers), now: now)
            guard allowExpired || !self.points.isEmpty || !self.cycles.isEmpty else { return nil }
        }

        package static func merged(_ lanes: [Lane], accountID: String, now: Int64) -> DeviceSyncQuotaEvidence {
            guard let lane = lanes.first else { return .empty }
            let points = normalizePoints(lanes.flatMap(\.points), now: now).map { values in
                let sampledAt = date(values[0])
                let window = values[3] == 0 ? nil : Int(values[3])
                return FillTimelinePoint(accountId: accountID, tool: lane.tool, bucketId: lane.bucket,
                    slotStart: UsageTimelineSlotPolicy.slotStart(for: sampledAt, windowSeconds: window),
                    usedPercent: Double(values[1]) / 10_000, sampledAt: sampledAt,
                    resetAt: values[2] == 0 ? nil : date(values[2]), rawWindowSeconds: window)
            }
            let cycles = normalizeCycles(lanes.flatMap(\.cycles), now: now).map { values in
                SubscriptionWindowSample(accountId: accountID, tool: lane.tool, bucketId: lane.bucket,
                    windowEnd: date(values[0]), windowStart: values[1] == 0 ? nil : date(values[1]),
                    rawWindowSeconds: values[6] == 0 ? nil : Int(values[6]),
                    peakUsedPercent: Double(values[5]) / 10_000, lastUsedPercent: Double(values[5]) / 10_000,
                    firstSeenAt: date(values[2]), lastSeenAt: date(values[3]), completedAt: date(values[4]))
            }
            return .init(observations: points, cycles: cycles)
        }
    }

    private static func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: Double(seconds)) }

    private static func numbers(_ wire: SyncJSON) -> [Int64]? {
        guard let values = wire.items, values.count <= 8 else { return nil }
        let numbers = values.compactMap(\.number)
        return numbers.count == values.count ? numbers : nil
    }

    private static func percent(_ value: Double) -> Int64? {
        guard (0...100).contains(value) else { return nil }
        return Int64((value * 10_000).rounded())
    }

    private static func normalizePoints(_ rows: [[Int64]], now: Int64) -> [[Int64]] {
        let midnight = (now / day) * day
        var times: [Int64: (slot: Int64, row: [Int64])] = [:]
        for row in rows {
            guard row.count == 4, (0...1_000_000).contains(row[1]), (0...maximumWindow).contains(row[3]) else { continue }
            let time = row[0]
            let reset = row[2]
            let window = row[3] == 0 ? nil : Int(row[3])
            let slot = Int64(UsageTimelineSlotPolicy.slotSeconds(windowSeconds: window))
            let horizon: Int64 = switch slot {
            case 300: 2 * day
            case 3_600: 21 * day
            case 21_600: 90 * day
            default: 112 * day
            }
            guard time > 0, time >= midnight - horizon, time <= now,
                  reset == 0 || (max(1, time - maximumWindow)...(time + maximumWindow)).contains(reset) else { continue }
            if let old = times[time], !old.row.lexicographicallyPrecedes(row) { continue }
            times[time] = ((time / slot) * slot, row)
        }
        var slots: [Int64: [Int64]] = [:]
        for (key, row) in times.values {
            // Latest sample per slot. Equal timestamps resolve identically on
            // all devices, regardless of feed order or local ownership.
            if let old = slots[key], !old.lexicographicallyPrecedes(row) { continue }
            slots[key] = row
        }
        return Array(slots.values.sorted { $0.lexicographicallyPrecedes($1) }.suffix(maximumPoints))
    }

    private static func normalizeCycles(_ rows: [[Int64]], now: Int64) -> [[Int64]] {
        let midnight = (now / day) * day
        let valid = rows.filter { row in
            guard row.count == 8, (0...1_000_000).contains(row[5]), (0...maximumWindow).contains(row[6]) else {
                return false
            }
            let end = row[0], start = row[1], first = row[2], last = row[3], completed = row[4], scheduled = row[7]
            guard first > 0, first <= last, last <= completed, completed <= now, completed >= midnight - 112 * day,
                  first >= completed - maximumWindow,
                  (max(1, first - maximumWindow)...(completed + maximumWindow)).contains(end),
                  (max(1, first - maximumWindow)...(completed + maximumWindow)).contains(scheduled) else { return false }
            return start == 0 || (max(1, first - maximumWindow)...min(end, last)).contains(start)
        }.sorted(by: cyclePrecedes)

        var windows: [Int64: [CycleMatch]] = [:]
        for row in valid {
            let scheduled = row[7]
            let reportedSlot = scheduled / 300
            let completion = row[4]
            let skew = max(300, min(43_200, row[6] / 8))
            if let index = windows[reportedSlot]?.indices.last,
               let match = windows[reportedSlot]?[index],
               completion - match.firstCompletion <= skew,
               row[2] <= match.firstCompletion,
               row[3] <= match.firstCompletion || abs(completion - scheduled) <= 300 {
                if cycleRank(match.row, precedes: row) {
                    windows[reportedSlot]?[index].row = row
                }
            } else {
                windows[reportedSlot, default: []].append(CycleMatch(firstCompletion: completion, row: row))
            }
        }
        return Array(windows.values.flatMap { $0.map(\.row) }.sorted(by: cyclePrecedes).suffix(maximumCycles))
    }

    private struct CycleMatch {
        let firstCompletion: Int64
        var row: [Int64]
    }

    private static func cyclePrecedes(_ lhs: [Int64], _ rhs: [Int64]) -> Bool {
        lhs[4] == rhs[4] ? lhs.lexicographicallyPrecedes(rhs) : lhs[4] < rhs[4]
    }

    private static func cycleRank(_ lhs: [Int64], precedes rhs: [Int64]) -> Bool {
        let lhsRank = (lhs[3] - lhs[2], lhs[5])
        let rhsRank = (rhs[3] - rhs[2], rhs[5])
        return lhsRank == rhsRank ? lhs.lexicographicallyPrecedes(rhs) : lhsRank < rhsRank
    }
}
