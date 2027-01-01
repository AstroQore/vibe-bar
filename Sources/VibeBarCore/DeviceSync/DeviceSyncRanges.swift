import Foundation

/// A stable identifier other device-sync features can register without
/// adding a case to a closed enumeration.
public struct DeviceSyncRange: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let usage = Self(rawValue: "usage")
    public static let quota = Self(rawValue: "quota")
    public static let sessions = Self(rawValue: "session")
    public static let transcripts = Self(rawValue: "transcript")
    public static let skills = Self(rawValue: "skills")
    public static let instructions = Self(rawValue: "instructions")
    public static let settings = Self(rawValue: "settings")
    public static let library: [Self] = [.skills, .instructions, .settings]
    public static let builtIn: [Self] = [.usage, .quota, .sessions, .transcripts] + library
}

public struct DeviceSyncRangeStatus: Equatable, Sendable {
    public var enabled: Bool
    public var lastPublishedAt: Date?
    public var lastReceivedAt: Date?
    public var records: Int
    public var bytes: Int64
    public var pendingCount: Int
    public var hasPendingPublication: Bool
    public var interval: Duration?
    public var lastError: DeviceSyncFailure?

    public init(enabled: Bool, lastPublishedAt: Date? = nil, lastReceivedAt: Date? = nil, records: Int = 0,
                bytes: Int64 = 0, pendingCount: Int = 0, hasPendingPublication: Bool = false, interval: Duration? = nil,
                lastError: DeviceSyncFailure? = nil) {
        self.enabled = enabled
        self.lastPublishedAt = lastPublishedAt
        self.lastReceivedAt = lastReceivedAt
        self.records = records
        self.bytes = bytes
        self.pendingCount = pendingCount
        self.hasPendingPublication = hasPendingPublication
        self.interval = interval
        self.lastError = lastError
    }
}

public struct DeviceSyncCostOverview: Equatable, Sendable {
    public let total: CostTotals
    public let byDevice: [String: CostTotals]
    /// Hide the group and these cards until the next verified publication.
    public var waitingForRepublication: Set<String> = []
    public var unrecoverableThrough: String?
    public internal(set) var unavailablePeriods: Set<CostTimeframe> = []

    static func unavailablePeriods(through limit: String, today: Date, calendar: Calendar) -> Set<CostTimeframe> {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        var periods: Set<CostTimeframe> = [.all]
        let offsets: [CostTimeframe: Int] = [.today: 0, .yesterday: -1, .week: -6, .month: -29]
        for (period, offset) in offsets {
            let start = calendar.date(byAdding: .day, value: offset, to: today) ?? today
            if formatter.string(from: start) <= limit { periods.insert(period) }
        }
        return periods
    }
    public var unavailableStatus: SyncUsageSummary.ReadResult.Status?
    public var linkedWriters: [String: [String]] = [:]
    public var expiredDays: [String] = []
    public var expiredDeviceDays: [String: [String]] = [:]
    public var groupWaitingForRepublication: Bool { !waitingForRepublication.isEmpty }
    public let legacyProbes: CostTotals
    public let local: CostTotals?

    public init(total: CostTotals, byDevice: [String: CostTotals], legacyProbes: CostTotals = .empty, local: CostTotals? = nil) {
        self.total = total
        self.byDevice = byDevice
        self.legacyProbes = legacyProbes
        self.local = local
    }
}

extension SyncStore {
    func rangeStatus(_ ranges: Set<DeviceSyncRange>, local: String,
                     preferences: DeviceSyncPreferences) throws -> [DeviceSyncRange: DeviceSyncRangeStatus] {
        let db = try db()
        let times = try db.all("SELECT collection,published,received FROM sync_range_times")
        let pending = Set(try db.all("SELECT collection FROM outbox").compactMap { $0.first?.text })
        // An empty record is `{}`. The length comes from the row's header, so
        // only a payload that short is read: comparing the bytes of every one
        // would read all the large ones from disk.
        let sizes = try db.all("""
            SELECT collection,COUNT(*),COALESCE(SUM(LENGTH(payload)),0)
            FROM records WHERE phase=? AND owner<>? AND payload IS NOT NULL AND (LENGTH(payload)<>2 OR payload<>X'7B7D') GROUP BY collection
            """, [.int(Phase.visible.rawValue), .text(local)])
        return Dictionary(uniqueKeysWithValues: ranges.map { range in
            let enabled = preferences.isEnabled(range)
            let collections = range == .quota ? [range.rawValue, SyncQuotaForecast.collection] : [range.rawValue]
            let stamps = times.filter { row in collections.contains { $0 == row[0].text } }
            let size = enabled ? sizes.filter { row in collections.contains { $0 == row[0].text } } : []
            let pendingRequest = range == .transcripts && pending.contains("request")
            return (range, DeviceSyncRangeStatus(enabled: enabled,
                lastPublishedAt: stamps.compactMap { $0[1].int }.max().map { Date(timeIntervalSince1970: Double($0)) },
                lastReceivedAt: stamps.compactMap { $0[2].int }.max().map { Date(timeIntervalSince1970: Double($0)) },
                records: size.reduce(0) { $0 + Int($1[1].int ?? 0) },
                bytes: size.reduce(0) { $0 + ($1[2].int ?? 0) },
                hasPendingPublication: pendingRequest || collections.contains(where: pending.contains),
                interval: DeviceSyncRange.builtIn.contains(range) ? .seconds(range == .transcripts ? 2 : 60) : nil))
        })
    }
}

extension DeviceSyncEngine {
    public func rangeStatus(preferences: DeviceSyncPreferences,
                            registered: Set<DeviceSyncRange> = []) async throws -> [DeviceSyncRange: DeviceSyncRangeStatus] {
        let ranges = registered.union(DeviceSyncRange.builtIn)
        guard let current = context, current.configuration.phase == .member else {
            return Dictionary(uniqueKeysWithValues: ranges.map { ($0, .init(enabled: preferences.isEnabled($0))) })
        }
        return try await store.rangeStatus(ranges, local: current.device, preferences: preferences)
    }

    func clearPublishedCollection(_ name: String) async throws {
        let needsReset = try await exclusive {
            do { try await flush(name) }
            catch SyncRelayError.storagePressure where name == "usage" {
                guard try await store.hasLegacyUsageJournal(), try await store.pending(name).isEmpty else {
                    throw SyncRelayError.storagePressure
                }
            }
            let current = try await member(writing: true)
            let scope = SyncScope(workspace: current.workspace, collection: name, owner: current.device)
            guard let head = try await store.head(scope, phase: .writer) else { return false }
            return head.count > 0 || !head.complete
        }
        // A reset removes the writer's live records and all previous tombstones.
        if needsReset { try await submit(collection: name, changes: [], reset: true) }
    }
}

public extension DeviceSyncLibraryScope {
    var range: DeviceSyncRange {
        switch self {
        case .skills: .skills
        case .instructions: .instructions
        case .settings: .settings
        }
    }
}
