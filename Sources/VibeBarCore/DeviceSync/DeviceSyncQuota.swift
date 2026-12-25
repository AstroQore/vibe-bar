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
    /// The used part split by product, from the same reading as
    /// `usedPercent`, in the wire's closed vocabulary (`SyncQuotaShares`).
    /// Nil when the reading had no split or no percentage.
    public let shares: [QuotaBucketShare]?
    public let money: SyncQuotaMoney?

    public init(id: String, title: String, shortLabel: String, groupTitle: String? = nil, usedPercent: Double?,
                resetAt: Date? = nil, windowSeconds: Int? = nil, notStarted: Bool = false, hasRollingReset: Bool = false,
                grantExpiresAt: Date? = nil, shares: [QuotaBucketShare]? = nil, money: SyncQuotaMoney? = nil) {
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
        self.shares = shares.flatMap { $0.isEmpty ? nil : $0 }
        self.money = money
    }

    /// The same bucket without its product split.
    var withoutShares: DeviceSyncQuotaBucket {
        .init(id: id, title: title, shortLabel: shortLabel, groupTitle: groupTitle, usedPercent: usedPercent,
              resetAt: resetAt, windowSeconds: windowSeconds, notStarted: notStarted, hasRollingReset: hasRollingReset,
              grantExpiresAt: grantExpiresAt, money: money)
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
    ///
    /// A product split always travels with the percentage it splits. When the
    /// drawn percentage comes from the selected observation and that
    /// observation is another device's, the bucket shows that observation's
    /// shares (none if it published none). When this Mac's own measurement is
    /// kept — the observation had no percentage for the same cycle — the
    /// bucket keeps this Mac's shares and never takes the peer's.
    public func overlay(on local: AccountQuota?, accountID: String) -> AccountQuota {
        var quota = local ?? AccountQuota(accountId: accountID, tool: tool, buckets: [])
        let localBuckets = Dictionary(quota.buckets.map { (SyncJSONKey($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        quota.queriedAt = fetchedAt
        quota.plan = plan ?? quota.plan
        quota.buckets = buckets.map { remote in
            let measured = localBuckets[SyncJSONKey(remote.id)]
            var bucket = measured ?? QuotaBucket(
                id: remote.id, title: remote.title, shortLabel: remote.shortLabel, usedPercent: 0,
                groupTitle: remote.groupTitle
            )
            if tool == .claude, remote.id == "duet_daily" || remote.id == "duet_weekly" {
                bucket.grantExpiresAt = remote.grantExpiresAt ?? bucket.grantExpiresAt
            }
            // Carry a measured percentage only within the same cycle. Timing
            // and window state always follow the selected observation.
            let keepMeasurement = remote.usedPercent == nil && measured?.hasPercentage == true
                && bucket.resetAt.flatMap(SyncQuota.seconds) == remote.resetAt.flatMap(SyncQuota.seconds)
                && bucket.notStarted == remote.notStarted && bucket.hasRollingReset == remote.hasRollingReset
            if !keepMeasurement { bucket.usedPercent = remote.usedPercent ?? 0 }
            bucket.resetAt = remote.resetAt
            bucket.rawWindowSeconds = remote.windowSeconds
            bucket.notStarted = remote.notStarted
            bucket.hasRollingReset = remote.hasRollingReset
            if keepMeasurement { return bucket }
            if source.isRemote {
                bucket.dropLocalFigures(publishedGroupTitle: remote.groupTitle)
            } else if let measured {
                bucket.reconcileAmount(with: measured)
            }
            let quantity = bucket.quantity
            if source.isRemote || quantity?.usedPercent.map({ abs($0 - bucket.usedPercent) > 0.00005 }) == true {
                bucket.shares = nil
                bucket.quantity = nil
            }
            if source.isRemote, remote.usedPercent != nil { bucket.shares = remote.shares }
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
    // A selection prepared before a new subject-bound reading cannot overlay it.
    private(set) var boundReadingIDs: [String: UUID] = [:]

    func bindingReadings(_ ids: [String: UUID]) -> Self {
        var selection = self
        selection.boundReadingIDs = ids
        return selection
    }

    private var capacityByAccount: [String: QuotaCapacitySources] = [:]

    func bindingCapacitySources(_ sources: [String: QuotaCapacitySources]) -> Self {
        var copy = self
        copy.capacityByAccount = sources
        return copy
    }

    public func capacitySources(for quota: AccountQuota) -> QuotaCapacitySources? {
        guard let sources = capacityByAccount[quota.accountId],
              sources.reading == QuotaCapacityReading(quota) else { return nil }
        return sources
    }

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
    var untrimmedBuckets: [QuotaBucket]?
    public let evidence: [String: DeviceSyncQuotaEvidence]
    public let portableEmail: String?
    private(set) var suppressEmailIdentity = false
    private(set) var trustedIntervals: [ClosedRange<Date>]?
    // Only for attributing an older published tag. Never used as the identity
    // of the current reading.
    private(set) var lastTrustedEmail: String?
    /// The plan badge this Mac draws for the account, published as
    /// `plan_label` so a viewer shows the same one.
    public let planLabel: String?
    /// The account's refresh state as this Mac's card would describe it.
    public let state: SyncQuotaAccountState?
    /// When this Mac last tried to refresh the account.
    public let lastAttemptAt: Date?
    /// Local selection only. Even ineligible accounts remain matchable.
    private(set) var isPublishableAccount: Bool

    public init(identity: AccountIdentity, snapshot: AccountQuota?, evidence: [String: DeviceSyncQuotaEvidence] = [:],
                planLabel: String? = nil, state: SyncQuotaAccountState? = nil, lastAttemptAt: Date? = nil,
                isPublishableAccount: Bool = true, portableEmail: String? = nil) {
        self.identity = identity
        self.snapshot = snapshot
        self.evidence = evidence
        self.portableEmail = portableEmail
        self.planLabel = planLabel
        self.state = state
        self.lastAttemptAt = lastAttemptAt
        self.isPublishableAccount = isPublishableAccount
    }

    init(identity: AccountIdentity, snapshot: AccountQuota?, evidence: [String: DeviceSyncQuotaEvidence],
         planLabel: String? = nil, state: SyncQuotaAccountState? = nil, lastAttemptAt: Date? = nil,
         portableEmail: String?, trustedIntervals: [ClosedRange<Date>]?, lastTrustedEmail: String?,
         suppressEmailIdentity: Bool = false, untrimmedBuckets: [QuotaBucket]? = nil) {
        self.init(identity: identity, snapshot: snapshot, evidence: evidence, planLabel: planLabel, state: state,
                  lastAttemptAt: lastAttemptAt, portableEmail: portableEmail)
        self.trustedIntervals = trustedIntervals
        self.lastTrustedEmail = lastTrustedEmail
        self.suppressEmailIdentity = suppressEmailIdentity
        self.untrimmedBuckets = untrimmedBuckets
    }

    public func withPublicationEligibility(_ eligible: Bool) -> Self {
        var local = self
        local.isPublishableAccount = eligible
        return local
    }

    /// Called by the sync actor, after matching the account, never on the UI
    /// path that assembles the input from the in-memory stores.
    func trustedEvidence(for bucket: String, since cutoff: Int64? = nil) -> DeviceSyncQuotaEvidence? {
        guard var evidence = evidence[bucket] else { return nil }
        evidence = .init(observations: evidence.observations,
                         cycles: evidence.cycles.filter { !$0.isCompleted || $0.isStableCycle })
        if let cutoff, cutoff > 0 {
            let boundary = Date(timeIntervalSince1970: Double(cutoff))
            evidence = .init(observations: evidence.observations.filter { $0.sampledAt >= boundary },
                             cycles: evidence.cycles.filter { $0.firstSeenAt >= boundary })
        }
        guard let intervals = trustedIntervals else { return evidence }
        guard !intervals.isEmpty else { return nil }
        return .init(
            observations: evidence.observations.filter { point in intervals.contains { $0.contains(point.sampledAt) } },
            cycles: evidence.cycles.filter { cycle in
                intervals.contains { interval in
                    // The cycle, transition and confirmation must all
                    // belong to one continuous trusted reading interval.
                    interval.contains(cycle.firstSeenAt) && interval.contains(cycle.lastSeenAt)
                        && (cycle.completedAt.map { interval.contains($0) } ?? true)
                        && (cycle.resetDetails.map { interval.contains($0.observedBefore) } ?? true)
                        && (cycle.resetConfirmedAt.map { interval.contains($0) } ?? true)
                }
            }
        )
    }
}

enum SyncQuota {
    static let collection = "quota"
    static let identifier = "quota"
    static let limit = SyncCollection.quotaPayloadLimit
    static let maximumAccounts = 256
    static let maximumBuckets = 128
    static let minimumInterval: Int64 = 60
    static let longestPublishedAge: Int64 = 30 * 86_400

    static func isRecent(_ fetchedAt: Int64, now: Int64) -> Bool {
        now - fetchedAt <= longestPublishedAge
    }

    /// The boundary is inclusive. Return the first wire second outside it.
    static func expiresAt(_ fetchedAt: Int64) -> Int64 {
        fetchedAt + longestPublishedAge + 1
    }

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
        /// Optional additions (plan badge, refresh state, per-device tag);
        /// omitted from the wire when absent.
        var extras: SyncQuotaAccountExtras = .none
        var resetCredits: SyncQuotaResetCredits?
        var credits: [SyncQuotaWallet]?

        var key: Key { .init(tool: tool, accountHash: accountHash) }

        func snapshot(source: DeviceSyncOrigin) -> DeviceSyncQuotaSnapshot {
            .init(accountHash: accountHash, tool: tool, plan: plan, buckets: buckets,
                  fetchedAt: Date(timeIntervalSince1970: TimeInterval(fetchedAt)), source: source)
        }

        func wire(now: Int64) -> SyncJSON {
            let base = SyncJSON.object(["provider": .string(tool.rawValue), "account": .string(accountHash),
                "fetched_at": .int(fetchedAt), "plan": plan.map(SyncJSON.string) ?? .null,
                "buckets": .array(buckets.map { SyncQuota.bucketWire($0, now: now) })])
            return extras.applied(to: base)
                .setting("reset_credits", resetCredits?.wire(bucketIDs: buckets.map(\.id), now: now))
                .setting("credits", credits.map { .array($0.map(\.wire)) })
        }

        /// Whether the two differ in anything but `last_attempt_at`. The
        /// attempt time alone never makes a commit: it moves on every failed
        /// refresh, and it is written only beside a change worth publishing.
        func differs(from other: Entry) -> Bool {
            var left = self, right = other
            left.extras.lastAttemptAt = nil
            right.extras.lastAttemptAt = nil
            return left != right
        }
    }

    struct Record: Sendable {
        let publishedAt: Int64?
        private let validationTime: Int64
        private let hasPresentation: Bool
        let entries: [Entry]
        /// How this Mac arranges its quota surfaces, for viewers.
        let presentation: SyncQuotaPresentation?
        /// Which of `entries` this Mac draws as one shared pool, for viewers.
        let sharedPool: SyncQuotaSharedPool?

        var wire: SyncJSON {
            .object(["kind": .string("quota_snapshot"), "schema": .int(1),
                     "accounts": .array(entries.map { $0.wire(now: validationTime) })])
                .setting("published_at", publishedAt.map(SyncJSON.int))
                .setting("presentation", hasPresentation ? presentation?.wire ?? .object([:]) : nil)
                .setting("shared_pool", sharedPool?.wire)
        }

        init(publishedAt: Int64, entries: [Entry], presentation: SyncQuotaPresentation? = nil,
             sharedPool: SyncQuotaSharedPool? = nil) {
            self.publishedAt = publishedAt
            validationTime = publishedAt
            hasPresentation = true
            self.entries = entries
            self.presentation = presentation
            self.sharedPool = sharedPool
        }

        func fittedWire(limit: Int = SyncQuota.limit, withoutAmounts: Bool = false) throws -> SyncJSON? {
            guard entries.count <= maximumAccounts else { return nil }
            let candidate = SyncQuotaPublicationLabels.clean(wire)
            return try SyncQuotaFitting.fit(withoutAmounts ? SyncQuotaFitting.stripAmounts(candidate) : candidate,
                                           limit: limit).snapshot
        }

        init?(_ wire: SyncJSON, now: Int64) {
            guard wire["kind"] == .string("quota_snapshot"), wire["schema"] == .int(1),
                  let accounts = wire["accounts"]?.items,
                  let bytes = try? wire.encoded().count, bytes <= limit else { return nil }
            var seen: Set<Key> = []
            let publishedAt = SyncQuotaWire.observed(wire["published_at"], now: now)
            self.publishedAt = publishedAt
            validationTime = now
            hasPresentation = wire["presentation"] != nil
            presentation = publishedAt.flatMap { _ in SyncQuotaPresentation(wire: wire["presentation"]) }
            entries = accounts.prefix(maximumAccounts).compactMap {
                guard let entry = SyncQuota.decodeEntry($0, now: now), seen.insert(entry.key).inserted else { return nil }
                return entry
            }
            sharedPool = SyncQuotaSharedPool(wire: wire["shared_pool"], bucketKeysByAccount: Dictionary(entries.map {
                ($0.tool.rawValue + "/" + $0.accountHash, Set($0.buckets.map { SyncJSONKey($0.id) }))
            }, uniquingKeysWith: { $0.union($1) }))
        }
    }

    /// The selection cache must expire when a reading rejected as too far
    /// in the future becomes admissible, even if its record head is unchanged.
    static func nextObservationAdmission(in payload: SyncJSON, now: Int64) -> Int64 {
        var next = Int64.max
        func consider(_ value: SyncJSON?) {
            guard let stamp = value?.number, (1...SyncJSON.limit).contains(stamp),
                  stamp - 300 > now else { return }
            next = min(next, stamp - 300)
        }
        for account in (payload["accounts"]?.items ?? []).prefix(maximumAccounts) {
            consider(account["fetched_at"])
            consider(account["reset_credits"]?["observed_at"])
            for wallet in (account["credits"]?.items ?? []).prefix(8) {
                consider(wallet["observed_at"])
                consider(wallet["spend"]?["observed_at"])
            }
            for bucket in (account["buckets"]?.items ?? []).prefix(maximumBuckets) {
                consider(bucket["money"]?["observed_at"])
            }
        }
        return next
    }

    static func protocolMailbox(_ value: String?) -> String? {
        guard let value else { return nil }
        let scalars = value.unicodeScalars
        guard let start = scalars.firstIndex(where: { !$0.properties.isWhitespace }),
              let end = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else { return nil }
        let email = String(scalars[start...end]).lowercased(with: Locale(identifier: "und"))
        return email.contains("@") ? email : nil
    }

    static func portableAccountFields(_ local: DeviceSyncLocalQuota) -> [SyncCrypto.Field]? {
        if local.identity.tool != .claude, let providerID = local.identity.accountId, !providerID.isEmpty {
            return [.text("provider-id"), .text(providerID)]
        }
        guard !local.suppressEmailIdentity, local.snapshot?.emailCoversAllBuckets != false else { return nil }
        let loginEmail = local.snapshot?.requiresBindingForEmailTag == true ? nil : local.identity.email
        if let email = protocolMailbox(local.portableEmail) ?? protocolMailbox(loginEmail) {
            return [.text("email"), .text(email)]
        }
        return nil
    }

    static func accountHash(_ local: DeviceSyncLocalQuota, scalar: Data, device: String) -> String {
        resolveTag(local, scalar: scalar, device: device).hash
    }

    static func deviceLocalAccountHash(_ local: DeviceSyncLocalQuota, scalar: Data, device: String) -> String {
        accountHash(tool: local.identity.tool, fields: [.text("device-local"), .text(device), .text(local.identity.id)],
                    scalar: scalar)
    }

    static func accountHash(tool: ToolType, fields: [SyncCrypto.Field], scalar: Data) -> String {
        let label: [SyncCrypto.Field] = [.text("vibebar/v2/quota-account"), .text(tool.rawValue)]
        let tag = HMAC<SHA256>.authenticationCode(for: SyncCrypto.fields(label + fields), using: SymmetricKey(data: scalar))
        return SyncCrypto.b64(Data(tag))
    }

    /// `decision` in the record's terms: each local account id becomes the
    /// provider and hash of the entry the record carries for it. Nil when the
    /// pool's row, or the bucket it names, is not in the record; a
    /// `percentFrom` or member whose account is not is left out.
    struct ResolvedTag {
        let hash: String
        let portable: Bool
        let permitsAmounts: Bool
        let providerScope: String?
    }

    // Organization tag support for protocol conformance and a future
    // migration once all Claude reading sources can provide the organization.
    static func claudeOrganizationTag(_ local: DeviceSyncLocalQuota, scalar: Data,
                                      cachedProviderTag: String? = nil) -> ResolvedTag? {
        if local.identity.tool == .claude, let scope = local.snapshot?.amountProviderScope {
            let providerTag = local.snapshot?.amountProviderID.map {
                accountHash(tool: .claude, fields: [.text("provider-id"), .text($0)], scalar: scalar)
            } ?? cachedProviderTag
            if let providerTag {
                return .init(hash: providerTag, portable: true, permitsAmounts: true, providerScope: scope)
            }
        }
        return nil
    }

    static func resolveTag(_ local: DeviceSyncLocalQuota, scalar: Data, device: String) -> ResolvedTag {
        let scope = local.snapshot?.amountProviderScope
        let fields = portableAccountFields(local)
        let permitted: Bool
        if local.identity.tool == .codex {
            permitted = local.identity.accountId.map {
                scope == AccountQuota.amountScope(for: $0)
            } ?? false
        } else if local.identity.tool == .claude {
            permitted = scope == nil || fields != nil
        } else {
            permitted = scope == nil
        }
        let hash = fields.map { accountHash(tool: local.identity.tool, fields: $0, scalar: scalar) }
            ?? deviceLocalAccountHash(local, scalar: scalar, device: device)
        return .init(hash: hash, portable: fields != nil, permitsAmounts: permitted, providerScope: local.identity.tool == .claude ? scope : nil)
    }

    static func sharedPool(_ decision: DeviceSyncQuotaSharedPool?, local: [DeviceSyncLocalQuota], entries: [Key: Entry],
                           scalar: Data, device: String,
                           tags: [String: ResolvedTag] = [:]) -> SyncQuotaSharedPool? {
        guard let decision else { return nil }
        let identities = Dictionary(local.map { ($0.identity.id, $0) }, uniquingKeysWith: { first, _ in first })
        func row(_ row: DeviceSyncQuotaSharedPool.Row) -> SyncQuotaSharedPool.Row? {
            guard let account = identities[row.accountID] else { return nil }
            let tag = tags[row.accountID] ?? resolveTag(account, scalar: scalar, device: device)
            let key = Key(tool: account.identity.tool, accountHash: tag.hash)
            guard let entry = entries[key], row.bucket.map({ id in entry.buckets.contains { $0.id.utf8.elementsEqual(id.utf8) } }) ?? true
            else { return nil }
            return .init(tool: key.tool, account: key.accountHash, bucket: row.bucket)
        }
        guard let stand = row(decision.row) else { return nil }
        return SyncQuotaSharedPool(name: decision.name, row: stand, percentFrom: decision.percentFrom.flatMap(row),
                                   members: decision.members.compactMap(row))
    }

    /// Keep the newest distinct accounts, with ascending provider and tag
    /// breaking ties. The publisher sorts the selected entries again for wire order.
    static func cappedPublicationEntries(_ entries: [Key: Entry]) -> [Key: Entry] {
        guard entries.count > maximumAccounts else { return entries }
        let newest = entries.values.sorted {
            if $0.fetchedAt != $1.fetchedAt { return $0.fetchedAt > $1.fetchedAt }
            return ($0.tool.rawValue, $0.accountHash) < ($1.tool.rawValue, $1.accountHash)
        }.prefix(maximumAccounts)
        return Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0) })
    }

    static func publishableEntry(_ local: DeviceSyncLocalQuota, scalar: Data, device: String, now: Int64,
                                 includeAmounts: Bool = false, amountsAfter: Int64 = 0,
                                 tag: ResolvedTag? = nil) -> Entry? {
        // Phase one has account-level observation time only. replaceBucket
        // advances queriedAt for the whole snapshot, including untouched buckets.
        guard !RetiredQuotaProviders.contains(local.identity.tool), local.isPublishableAccount,
              let quota = local.snapshot,
              let entry = entry(local, scalar: scalar, device: device, now: now,
                                includeAmounts: includeAmounts, amountsAfter: amountsAfter, tag: tag),
              isRecent(entry.fetchedAt, now: now) else { return nil }
        // Keep the pre-amount publication shape when no wallet can go out.
        if quota.buckets.isEmpty, quota.providerExtras?.tool == quota.tool,
           quota.providerExtras?.apiCredits?.wallets.isEmpty == false, entry.credits?.isEmpty != false {
            return nil
        }
        return entry
    }

    static func entry(_ local: DeviceSyncLocalQuota, scalar: Data, device: String, now: Int64,
                      includeAmounts: Bool = false, amountsAfter: Int64 = 0, tag: ResolvedTag? = nil,
                      publicationLabels: Bool = true) -> Entry? {
        guard let quota = local.snapshot, quota.tool == local.identity.tool,
              let fetchedAt = seconds(quota.queriedAt), fetchedAt <= now + 300 else { return nil }
        var seen: Set<SyncJSONKey> = []
        let tag = tag ?? resolveTag(local, scalar: scalar, device: device)
        let canIncludeAmounts = includeAmounts && tag.permitsAmounts
        let measured = canIncludeAmounts ? local.untrimmedBuckets ?? quota.buckets : quota.buckets
        let buckets = measured.prefix(maximumBuckets).compactMap { bucket -> DeviceSyncQuotaBucket? in
            guard let id = safeLabel(bucket.id, limit: 160), seen.insert(SyncJSONKey(id)).inserted,
                  let title = safeLabel(bucket.title, limit: 160),
                  let shortLabel = safeLabel(bucket.shortLabel, limit: 80) else { return nil }
            let groupTitle = safeLabel(bucket.groupTitle, limit: 160)
            let labels = publicationLabels
                ? SyncQuotaPublicationLabels.bucketLabels(provider: quota.tool.rawValue, id: id, title: title,
                    shortLabel: shortLabel, groupTitle: groupTitle, windowSeconds: bucket.rawWindowSeconds)
                : (title: title, shortLabel: shortLabel, groupTitle: groupTitle)
            let percent = bucket.hasPercentage && bucket.usedPercent.isFinite
                ? (min(100, max(0, bucket.usedPercent)) * 10_000).rounded() / 10_000 : nil
            return .init(id: id, title: labels.title, shortLabel: labels.shortLabel, groupTitle: labels.groupTitle,
                         usedPercent: percent, resetAt: bucket.resetAt.flatMap(seconds).map { Date(timeIntervalSince1970: Double($0)) },
                         windowSeconds: bucket.rawWindowSeconds.flatMap { (1...63_072_000).contains($0) ? $0 : nil },
                         notStarted: bucket.notStarted, hasRollingReset: bucket.hasRollingReset,
                         grantExpiresAt: bucket.grantExpiresAt,
                         shares: SyncQuotaShares.publishable(bucket.shares, bucketPPM: percent.map(ppm)),
                         money: canIncludeAmounts ? money(bucket.amount, usedPPM: percent.map(ppm), now: now) : nil)
        }
        let rawPlan = quota.plan ?? local.identity.plan
        let plan = publicationLabels ? SyncQuotaPublicationLabels.plan(rawPlan, provider: quota.tool.rawValue) : rawPlan
        let planLabel = publicationLabels
            ? SyncQuotaPublicationLabels.plan(local.planLabel, provider: quota.tool.rawValue) : local.planLabel
        var entry = Entry(tool: quota.tool, accountHash: tag.hash,
                     fetchedAt: fetchedAt,
                     plan: safeLabel(plan, limit: 96), buckets: buckets,
                     extras: SyncQuotaAccountExtras(planLabel: planLabel, state: local.state,
                                                    lastAttemptAt: local.lastAttemptAt,
                                                    deviceLocal: !tag.portable))
        if canIncludeAmounts {
            entry.resetCredits = resetInventory(quota.resetCredits, bucketIDs: buckets.map(\.id), now: now)
            if quota.providerExtras?.tool == quota.tool {
                entry.credits = wallets(quota.providerExtras, now: now)
            }
            if amountsAfter > 0 {
                return decodeEntry(SyncQuotaFitting.freshAmounts(in: entry.wire(now: now), now: now, after: amountsAfter), now: now)
            }
        }
        return entry
    }

    static func decodeEntry(_ wire: SyncJSON, now: Int64) -> Entry? {
        guard let tool = wire["provider"]?.text.flatMap(ToolType.init(rawValue:)),
              let hash = wire["account"]?.text, hash.utf8.count == 43,
              (try? SyncCrypto.binary(wire["account"], 32)) != nil,
              let fetchedAt = wire["fetched_at"]?.number, (1...max(1, now + 300)).contains(fetchedAt),
              let buckets = wire["buckets"]?.items else { return nil }
        var seen: Set<SyncJSONKey> = []
        let decoded = buckets.prefix(maximumBuckets).compactMap { item -> DeviceSyncQuotaBucket? in
            guard let bucket = decodeBucket(item, now: now), seen.insert(SyncJSONKey(bucket.id)).inserted else { return nil }
            return bucket
        }
        return Entry(tool: tool, accountHash: hash, fetchedAt: fetchedAt, plan: safeLabel(wire["plan"]?.text, limit: 96),
                     buckets: decoded, extras: SyncQuotaAccountExtras(wire: wire, now: now),
                     resetCredits: SyncQuotaResetCredits(wire: wire["reset_credits"], bucketIDs: decoded.map(\.id), now: now),
                     credits: SyncQuotaWallet.decode(wire["credits"], now: now))
    }

    static func ppm(_ percent: Double) -> Int64 { Int64((percent * 10_000).rounded()) }

    private static func bucketWire(_ bucket: DeviceSyncQuotaBucket, now: Int64) -> SyncJSON {
        let usedPPM = bucket.usedPercent.map(ppm)
        var wire = SyncJSON.object(["id": .string(bucket.id), "title": .string(bucket.title), "short_label": .string(bucket.shortLabel),
                 "group_title": bucket.groupTitle.map(SyncJSON.string) ?? .null,
                 "used_ppm": usedPPM.map(SyncJSON.int) ?? .null,
                 "reset_at": bucket.resetAt.flatMap(seconds).map(SyncJSON.int) ?? .null,
                 "window_seconds": bucket.windowSeconds.map { .int(Int64($0)) } ?? .null,
                 "not_started": .bool(bucket.notStarted), "rolling_reset": .bool(bucket.hasRollingReset)])
        // Optional and omitted when absent: an older reader ignores the key.
        if bucket.usedPercent != nil, let shares = bucket.shares, !shares.isEmpty {
            wire = wire.setting("shares", SyncQuotaShares.wire(shares))
        }
        return wire.setting("grant_expires_at", bucket.grantExpiresAt.flatMap(seconds).map(SyncJSON.int))
            .setting("money", bucket.money?.wire(usedPPM: usedPPM, now: now))
    }

    private static func decodeBucket(_ wire: SyncJSON, now: Int64) -> DeviceSyncQuotaBucket? {
        guard let id = SyncQuotaWire.label(wire["id"]?.text, limit: 160),
              let title = safeLabel(wire["title"]?.text, limit: 160),
              let shortLabel = safeLabel(wire["short_label"]?.text, limit: 80),
              let notStarted = wire["not_started"]?.boolean else { return nil }
        let ppm = wire["used_ppm"]?.number
        let reset = wire["reset_at"]?.number
        let expires = wire["grant_expires_at"]?.number
        guard wire["grant_expires_at"] == nil || expires.map((1...32_503_680_000).contains) == true else { return nil }
        let window = wire["window_seconds"]?.number
        guard ppm.map((0...1_000_000).contains) ?? ((wire["used_ppm"] ?? .null) == .null),
              reset.map((1...32_503_680_000).contains) ?? ((wire["reset_at"] ?? .null) == .null),
              window.map((1...63_072_000).contains) ?? ((wire["window_seconds"] ?? .null) == .null) else { return nil }
        return .init(id: id, title: title, shortLabel: shortLabel, groupTitle: safeLabel(wire["group_title"]?.text, limit: 160),
                     usedPercent: ppm.map { Double($0) / 10_000 }, resetAt: reset.map { Date(timeIntervalSince1970: Double($0)) },
                     windowSeconds: window.map(Int.init), notStarted: notStarted, hasRollingReset: wire["rolling_reset"]?.boolean ?? false,
                     grantExpiresAt: expires.map { Date(timeIntervalSince1970: Double($0)) },
                     // Unlike `grant_expires_at`, malformed shares drop only the shares.
                     shares: SyncQuotaShares.decode(wire["shares"], bucketPPM: ppm),
                     money: SyncQuotaMoney(wire: wire["money"], usedPPM: ppm, now: now))
    }

    static func safeLabel(_ raw: String?, limit: Int) -> String? {
        SyncQuotaWire.safeLabel(raw, limit: limit)
    }

    static func seconds(_ date: Date) -> Int64? { SyncQuotaWire.seconds(date) }
}
