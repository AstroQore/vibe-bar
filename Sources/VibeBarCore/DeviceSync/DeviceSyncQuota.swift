import CryptoKit
import Foundation

public struct DeviceSyncOrigin: Codable, Equatable, Sendable {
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
    public let windowSeconds: Int?
    public let notStarted: Bool

    public init(id: String, title: String, shortLabel: String, groupTitle: String? = nil, usedPercent: Double?,
                resetAt: Date? = nil, windowSeconds: Int? = nil, notStarted: Bool = false) {
        self.id = id
        self.title = title
        self.shortLabel = shortLabel
        self.groupTitle = groupTitle
        self.usedPercent = usedPercent
        self.resetAt = resetAt
        self.windowSeconds = windowSeconds
        self.notStarted = notStarted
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
}

/// Read-side overlay for the existing local quota cache. Known local accounts
/// keep their identity and refresh status. A caller can inject this whole value.
public struct DeviceSyncQuotaSelection: Equatable, Sendable {
    public let localDevice: DeviceSyncOrigin?
    public let preferredRemoteByLocalAccountID: [String: DeviceSyncQuotaSnapshot]
    public let remoteOnly: [DeviceSyncQuotaSnapshot]

    public init(localDevice: DeviceSyncOrigin? = nil,
                preferredRemoteByLocalAccountID: [String: DeviceSyncQuotaSnapshot] = [:],
                remoteOnly: [DeviceSyncQuotaSnapshot] = []) {
        self.localDevice = localDevice
        self.preferredRemoteByLocalAccountID = preferredRemoteByLocalAccountID
        self.remoteOnly = remoteOnly
    }
}

public struct DeviceSyncLocalQuota: Equatable, Sendable {
    public let identity: AccountIdentity
    public let snapshot: AccountQuota?

    public init(identity: AccountIdentity, snapshot: AccountQuota?) {
        self.identity = identity
        self.snapshot = snapshot
    }
}

enum SyncQuota {
    static let collection = "quota"
    static let identifier = "quota"
    static let limit = 400 * 1024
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

        func sameValues(as other: Self) -> Bool {
            plan == other.plan && buckets == other.buckets
        }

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

    static func accountHash(_ local: DeviceSyncLocalQuota, scalar: Data, device: String) -> String {
        let identity = local.identity
        let providerID = identity.accountId.flatMap { $0.isEmpty ? nil : $0 }
        let email = (local.snapshot?.email ?? identity.email)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let material: [SyncCrypto.Field]
        if let providerID {
            material = [.text("provider-id"), .text(providerID)]
        } else if let email, email.contains("@") {
            material = [.text("email"), .text(email)]
        } else {
            material = [.text("device-local"), .text(device), .text(identity.id)]
        }
        let label: [SyncCrypto.Field] = [.text("vibebar/v2/quota-account"), .text(identity.tool.rawValue)]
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
                         notStarted: bucket.notStarted)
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
        .object(["id": .string(bucket.id), "title": .string(bucket.title), "short_label": .string(bucket.shortLabel),
                 "group_title": bucket.groupTitle.map(SyncJSON.string) ?? .null,
                 "used_ppm": bucket.usedPercent.map { .int(Int64(($0 * 10_000).rounded())) } ?? .null,
                 "reset_at": bucket.resetAt.flatMap(seconds).map(SyncJSON.int) ?? .null,
                 "window_seconds": bucket.windowSeconds.map { .int(Int64($0)) } ?? .null,
                 "not_started": .bool(bucket.notStarted)])
    }

    private static func decodeBucket(_ wire: SyncJSON) -> DeviceSyncQuotaBucket? {
        guard let id = safeLabel(wire["id"]?.text, limit: 160),
              let title = safeLabel(wire["title"]?.text, limit: 160),
              let shortLabel = safeLabel(wire["short_label"]?.text, limit: 80),
              let notStarted = wire["not_started"]?.boolean else { return nil }
        let ppm = wire["used_ppm"]?.number
        let reset = wire["reset_at"]?.number
        let window = wire["window_seconds"]?.number
        guard ppm.map((0...1_000_000).contains) ?? (wire["used_ppm"] == .null),
              reset.map((1...32_503_680_000).contains) ?? (wire["reset_at"] == .null),
              window.map((1...63_072_000).contains) ?? (wire["window_seconds"] == .null) else { return nil }
        return .init(id: id, title: title, shortLabel: shortLabel, groupTitle: safeLabel(wire["group_title"]?.text, limit: 160),
                     usedPercent: ppm.map { Double($0) / 10_000 }, resetAt: reset.map { Date(timeIntervalSince1970: Double($0)) },
                     windowSeconds: window.map(Int.init), notStarted: notStarted)
    }

    private static let uuid = try! NSRegularExpression(pattern: #"(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#)

    private static func safeLabel(_ raw: String?, limit: Int) -> String? {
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
