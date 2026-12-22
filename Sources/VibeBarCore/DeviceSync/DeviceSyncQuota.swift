import CryptoKit
import Foundation

public struct DeviceSyncOrigin: Codable, Hashable, Sendable {
    public let deviceID: String
    public let deviceName: String?
    public let isRemote: Bool

    public init(deviceID: String, deviceName: String? = nil, isRemote: Bool) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.isRemote = isRemote
    }

    init(_ device: SyncDeviceInfo) {
        self.init(deviceID: device.id, deviceName: device.name, isRemote: !device.isLocal)
    }
}

public struct DeviceSyncQuotaBucket: Equatable, Sendable {
    public let id: String
    public let title: String
    public let shortLabel: String
    public let groupTitle: String?
    public let usedPercent: Double?
    public let resetAt: Date?
    public let grantExpiresAt: Date?
    public let windowSeconds: Int?
    public let notStarted: Bool
    public let hasRollingReset: Bool

    public init(id: String, title: String, shortLabel: String, groupTitle: String? = nil, usedPercent: Double?,
                resetAt: Date? = nil, windowSeconds: Int? = nil, notStarted: Bool = false, hasRollingReset: Bool = false,
                grantExpiresAt: Date? = nil) {
        self.id = id
        self.title = title
        self.shortLabel = shortLabel
        self.groupTitle = groupTitle
        self.usedPercent = usedPercent
        self.resetAt = resetAt
        self.grantExpiresAt = grantExpiresAt
        self.windowSeconds = windowSeconds
        self.notStarted = notStarted
        self.hasRollingReset = hasRollingReset
    }
}

public struct DeviceSyncQuotaSnapshot: Equatable, Sendable {
    public let accountHash: String
    public let tool: ToolType
    public let plan: String?
    public let buckets: [DeviceSyncQuotaBucket]
    public let fetchedAt: Date
    public let source: DeviceSyncOrigin

    public init(accountHash: String, tool: ToolType, plan: String?, buckets: [DeviceSyncQuotaBucket],
                fetchedAt: Date, source: DeviceSyncOrigin) {
        self.accountHash = accountHash
        self.tool = tool
        self.plan = plan
        self.buckets = buckets
        self.fetchedAt = fetchedAt
        self.source = source
    }

    /// Preserve local account metadata while drawing the selected wire buckets.
    public func overlay(on local: AccountQuota?, accountID: String) -> AccountQuota {
        var quota = local ?? AccountQuota(accountId: accountID, tool: tool, buckets: [])
        let localBuckets = Dictionary(quota.buckets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        quota.queriedAt = fetchedAt
        quota.plan = plan ?? quota.plan
        quota.buckets = buckets.map { remote in
            var bucket = localBuckets[remote.id] ?? QuotaBucket(
                id: remote.id, title: remote.title, shortLabel: remote.shortLabel, usedPercent: 0,
                groupTitle: remote.groupTitle
            )
            if tool == .claude, remote.id == "duet_daily" || remote.id == "duet_weekly" {
                bucket.grantExpiresAt = remote.grantExpiresAt ?? bucket.grantExpiresAt
            }
            // Carry a measured percentage only within the same cycle. Timing
            // and window state always follow the selected observation.
            let keepMeasurement = remote.usedPercent == nil && localBuckets[remote.id]?.hasPercentage == true
                && bucket.resetAt.flatMap(SyncQuota.seconds) == remote.resetAt.flatMap(SyncQuota.seconds)
                && bucket.notStarted == remote.notStarted && bucket.hasRollingReset == remote.hasRollingReset
            if !keepMeasurement { bucket.usedPercent = remote.usedPercent ?? 0 }
            bucket.resetAt = remote.resetAt
            bucket.rawWindowSeconds = remote.windowSeconds
            bucket.notStarted = remote.notStarted
            bucket.hasRollingReset = remote.hasRollingReset
            if keepMeasurement { return bucket }
            let quantity = bucket.quantity
            if source.isRemote || quantity?.usedPercent.map({ abs($0 - bucket.usedPercent) > 0.00005 }) == true {
                bucket.shares = nil
                bucket.quantity = nil
            }
            if remote.usedPercent == nil {
                bucket.quantity = bucket.quantity.flatMap { $0.usedPercent == nil ? $0 : nil }
                    ?? QuotaQuantity(coverageComplete: false)
            } else if bucket.quantity?.usedPercent == nil {
                bucket.quantity = nil
            }
            return bucket
        }
        // Older peers do not publish Duet. Keep this Mac's active pair
        // together until a peer reports the group, without mixing cycles.
        if tool == .claude, source.isRemote, let local,
           !buckets.contains(where: { $0.id == "duet_weekly" || $0.id == "duet_daily" }) {
            quota.buckets += local.buckets.filter { $0.id == "duet_weekly" || $0.id == "duet_daily" }
        }
        return quota
    }

}

/// Read-side overlay for the existing local quota cache. Known local accounts
/// keep their identity and refresh status. A caller can inject this whole value.
public struct DeviceSyncQuotaSelection: Equatable, Sendable {
    public let localDevice: DeviceSyncOrigin?
    public let preferredRemoteByLocalAccountID: [String: DeviceSyncQuotaSnapshot]
    public let remoteOnly: [DeviceSyncQuotaSnapshot]
    public let sharedSnapshots: [String: DeviceSyncQuotaSnapshot]
    public let forecastEvidence: [SubscriptionHistoryKey: DeviceSyncQuotaEvidence]

    public init(localDevice: DeviceSyncOrigin? = nil,
                preferredRemoteByLocalAccountID: [String: DeviceSyncQuotaSnapshot] = [:],
                remoteOnly: [DeviceSyncQuotaSnapshot] = [],
                sharedSnapshots: [String: DeviceSyncQuotaSnapshot] = [:],
                forecastEvidence: [SubscriptionHistoryKey: DeviceSyncQuotaEvidence] = [:]) {
        self.localDevice = localDevice
        self.preferredRemoteByLocalAccountID = preferredRemoteByLocalAccountID
        self.remoteOnly = remoteOnly
        self.sharedSnapshots = sharedSnapshots
        self.forecastEvidence = forecastEvidence
    }
}

public struct DeviceSyncLocalQuota: Equatable, Sendable {
    public let identity: AccountIdentity
    public let snapshot: AccountQuota?
    public let evidence: [String: DeviceSyncQuotaEvidence]

    public init(identity: AccountIdentity, snapshot: AccountQuota?, evidence: [String: DeviceSyncQuotaEvidence] = [:]) {
        self.identity = identity
        self.snapshot = snapshot
        self.evidence = evidence
    }
}

enum SyncQuota {
    static let collection = "quota"
    static let identifier = "quota"
    static let limit = SyncCollection.quotaPayloadLimit
    static let maximumAccounts = 256
    static let maximumBuckets = 128
    static let minimumInterval: Int64 = 60

    struct Key: Hashable {
        let tool: ToolType
        let accountHash: String
    }

    struct Entry: Sendable, Equatable {
        let tool: ToolType
        let accountHash: String
        let fetchedAt: Int64
        let plan: String?
        let buckets: [DeviceSyncQuotaBucket]

        var key: Key { .init(tool: tool, accountHash: accountHash) }

        func snapshot(source: DeviceSyncOrigin) -> DeviceSyncQuotaSnapshot {
            .init(accountHash: accountHash, tool: tool, plan: plan, buckets: buckets,
                  fetchedAt: Date(timeIntervalSince1970: TimeInterval(fetchedAt)), source: source)
        }

        var wire: SyncJSON {
            .object(["provider": .string(tool.rawValue), "account": .string(accountHash), "fetched_at": .int(fetchedAt),
                "plan": plan.map(SyncJSON.string) ?? .null, "buckets": .array(buckets.map(SyncQuota.bucketWire))])
        }
    }

    struct Record: Sendable {
        let publishedAt: Int64
        let entries: [Entry]

        var wire: SyncJSON {
            .object(["kind": .string("quota_snapshot"), "schema": .int(1), "published_at": .int(publishedAt),
                     "accounts": .array(entries.map(\.wire))])
        }

        init(publishedAt: Int64, entries: [Entry]) {
            self.publishedAt = publishedAt
            self.entries = entries
        }

        init?(_ wire: SyncJSON, now: Int64) {
            guard wire["kind"] == .string("quota_snapshot"), wire["schema"] == .int(1),
                  let publishedAt = wire["published_at"]?.number, (1...max(1, now + 300)).contains(publishedAt),
                  let accounts = wire["accounts"]?.items, accounts.count <= maximumAccounts,
                  let bytes = try? wire.encoded().count, bytes <= limit else { return nil }
            var seen: Set<Key> = []
            self.publishedAt = publishedAt
            entries = accounts.compactMap {
                guard let entry = SyncQuota.decodeEntry($0, now: now), seen.insert(entry.key).inserted else { return nil }
                return entry
            }
        }
    }

    static func portableAccountFields(_ local: DeviceSyncLocalQuota) -> [SyncCrypto.Field]? {
        if let providerID = local.identity.accountId, !providerID.isEmpty {
            return [.text("provider-id"), .text(providerID)]
        }
        let email = (local.snapshot?.email ?? local.identity.email)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let email, email.contains("@") { return [.text("email"), .text(email)] }
        return nil
    }

    static func accountHash(_ local: DeviceSyncLocalQuota, scalar: Data, device: String) -> String {
        let material = portableAccountFields(local) ?? [.text("device-local"), .text(device), .text(local.identity.id)]
        let label: [SyncCrypto.Field] = [.text("vibebar/v2/quota-account"), .text(local.identity.tool.rawValue)]
        let tag = HMAC<SHA256>.authenticationCode(for: SyncCrypto.fields(label + material), using: SymmetricKey(data: scalar))
        return SyncCrypto.b64(Data(tag))
    }

    static func entry(_ local: DeviceSyncLocalQuota, scalar: Data, device: String, now: Int64) -> Entry? {
        guard let quota = local.snapshot, quota.tool == local.identity.tool,
              let fetchedAt = seconds(quota.queriedAt), fetchedAt <= now + 300 else { return nil }
        var seen: Set<String> = []
        let buckets = quota.buckets.prefix(maximumBuckets).compactMap { bucket -> DeviceSyncQuotaBucket? in
            guard let id = safeLabel(bucket.id, limit: 160), seen.insert(id).inserted,
                  let title = safeLabel(bucket.title, limit: 160),
                  let shortLabel = safeLabel(bucket.shortLabel, limit: 80) else { return nil }
            let percent = bucket.hasPercentage && bucket.usedPercent.isFinite
                ? (min(100, max(0, bucket.usedPercent)) * 10_000).rounded() / 10_000 : nil
            return .init(id: id, title: title, shortLabel: shortLabel, groupTitle: safeLabel(bucket.groupTitle, limit: 160),
                         usedPercent: percent, resetAt: bucket.resetAt.flatMap(seconds).map { Date(timeIntervalSince1970: Double($0)) },
                         windowSeconds: bucket.rawWindowSeconds.flatMap { (1...63_072_000).contains($0) ? $0 : nil },
                         notStarted: bucket.notStarted, hasRollingReset: bucket.hasRollingReset,
                         grantExpiresAt: bucket.grantExpiresAt)
        }
        return Entry(tool: quota.tool, accountHash: accountHash(local, scalar: scalar, device: device),
                     fetchedAt: fetchedAt, plan: safeLabel(quota.plan ?? local.identity.plan, limit: 96), buckets: buckets)
    }

    private static func decodeEntry(_ wire: SyncJSON, now: Int64) -> Entry? {
        guard let tool = wire["provider"]?.text.flatMap(ToolType.init(rawValue:)),
              let hash = wire["account"]?.text, hash.utf8.count == 43,
              (try? SyncCrypto.binary(wire["account"], 32)) != nil,
              let fetchedAt = wire["fetched_at"]?.number, (1...max(1, now + 300)).contains(fetchedAt),
              let buckets = wire["buckets"]?.items, buckets.count <= maximumBuckets else { return nil }
        var seen: Set<String> = []
        return Entry(tool: tool, accountHash: hash, fetchedAt: fetchedAt, plan: safeLabel(wire["plan"]?.text, limit: 96),
                     buckets: buckets.compactMap {
            guard let bucket = decodeBucket($0), seen.insert(bucket.id).inserted else { return nil }
            return bucket
        })
    }

    private static func bucketWire(_ bucket: DeviceSyncQuotaBucket) -> SyncJSON {
        let wire = SyncJSON.object(["id": .string(bucket.id), "title": .string(bucket.title), "short_label": .string(bucket.shortLabel),
                 "group_title": bucket.groupTitle.map(SyncJSON.string) ?? .null,
                 "used_ppm": bucket.usedPercent.map { .int(Int64(($0 * 10_000).rounded())) } ?? .null,
                 "reset_at": bucket.resetAt.flatMap(seconds).map(SyncJSON.int) ?? .null,
                 "window_seconds": bucket.windowSeconds.map { .int(Int64($0)) } ?? .null,
                 "not_started": .bool(bucket.notStarted), "rolling_reset": .bool(bucket.hasRollingReset)])
        guard let deadline = bucket.grantExpiresAt.flatMap(seconds) else { return wire }
        return wire.setting("grant_expires_at", .int(deadline))
    }

    private static func decodeBucket(_ wire: SyncJSON) -> DeviceSyncQuotaBucket? {
        guard let id = safeLabel(wire["id"]?.text, limit: 160),
              let title = safeLabel(wire["title"]?.text, limit: 160),
              let shortLabel = safeLabel(wire["short_label"]?.text, limit: 80),
              let notStarted = wire["not_started"]?.boolean else { return nil }
        let ppm = wire["used_ppm"]?.number
        let reset = wire["reset_at"]?.number
        let expires = wire["grant_expires_at"]?.number
        guard wire["grant_expires_at"] == nil || expires.map((1...32_503_680_000).contains) == true else { return nil }
        let window = wire["window_seconds"]?.number
        guard ppm.map((0...1_000_000).contains) ?? (wire["used_ppm"] == .null),
              reset.map((1...32_503_680_000).contains) ?? (wire["reset_at"] == .null),
              window.map((1...63_072_000).contains) ?? (wire["window_seconds"] == .null) else { return nil }
        return .init(id: id, title: title, shortLabel: shortLabel, groupTitle: safeLabel(wire["group_title"]?.text, limit: 160),
                     usedPercent: ppm.map { Double($0) / 10_000 }, resetAt: reset.map { Date(timeIntervalSince1970: Double($0)) },
                     windowSeconds: window.map(Int.init), notStarted: notStarted, hasRollingReset: wire["rolling_reset"]?.boolean ?? false,
                     grantExpiresAt: expires.map { Date(timeIntervalSince1970: Double($0)) })
    }

    private static let uuid = try! NSRegularExpression(pattern: #"(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#)

    static func safeLabel(_ raw: String?, limit: Int) -> String? {
        guard let raw, raw.utf8.count <= limit, !raw.contains("@"),
              !raw.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
              }),
              uuid.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) == nil else { return nil }
        return VisibleSecretRedactor.dropIfSensitive(raw)
    }

    static func seconds(_ date: Date) -> Int64? {
        let seconds = date.timeIntervalSince1970
        guard (1...32_503_680_000).contains(seconds) else { return nil }
        return Int64(seconds)
    }
}
