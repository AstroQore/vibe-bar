import Foundation

/// The host supplies the current persisted choice. The default is percentage-only.
public struct SyncQuotaPublicationPolicy: Equatable, Sendable {
    public let quotaEnabled: Bool
    public let includesAmounts: Bool

    public init(quotaEnabled: Bool = true, includesAmounts: Bool = false) {
        self.quotaEnabled = quotaEnabled
        self.includesAmounts = quotaEnabled && includesAmounts
    }
}

enum SyncQuotaPublication {
    static let collection = "quota"
    static let intentKey = "quota_amounts_intent"
    static let candidateKey = "quota_withdrawal_candidate"
    static let fallbackKey = "quota_amounts_fallback"

    static func containsAmounts(_ work: SyncJSON) -> Bool {
        work["changes"]?.items?.contains { change in
            guard let payload = change["payload"] else { return false }
            return SyncQuotaFitting.stripAmounts(payload) != payload
        } ?? false
    }

    static func needsWithdrawal(_ payload: SyncJSON) -> Bool {
        payload == .null || SyncQuotaFitting.stripAmounts(payload) != payload
    }

    static func withdrawalWork(_ candidate: SyncJSON?, enabled: Bool, at: Int64) throws -> SyncJSON {
        let payload = try candidate.flatMap { candidate in
            guard enabled, candidate["kind"] == .string("quota_snapshot"), candidate["schema"] == .int(1),
                  let accounts = candidate["accounts"]?.items, accounts.count <= 256 else { return nil as SyncJSON? }
            let retained = accounts.filter { account in
                guard let fetched = SyncQuotaWire.observed(account["fetched_at"], now: at) else { return false }
                return at - fetched <= 30 * 86_400
            }
            let current = candidate.setting("published_at", .int(at)).setting("accounts", .array(retained))
            var clean = SyncQuotaPublicationLabels.clean(SyncQuotaFitting.stripAmounts(current))
            if retained.count != accounts.count { clean = clean.setting("shared_pool", nil) }
            return try SyncQuotaFitting.fit(clean).snapshot
        }
        return DeviceSyncEngine.plaintext([.init(identifier: "quota", payload: payload)], reset: false, complete: true)
            .setting("transport_attempted", .bool(false)).setting("quota_withdrawal", .bool(true))
    }
}

extension DeviceSyncEngine {
    /// Runs under the same exclusive operation as flush and send. No network
    /// retry of a different collection can run ahead of a failed withdrawal.
    func settleQuotaWithdrawal(force: Bool = false) async throws {
        guard !settlingQuotaWithdrawal else { return }
        let intent = try await store.metadata(SyncQuotaPublication.intentKey)?.text
        guard force || intent == "withdrawing" || !quotaPublicationPolicy().includesAmounts else { return }
        guard let current = try await restore(), current.configuration.phase == .member,
              current.pin?.latest?.devices[current.device]?.writes(SyncQuotaPublication.collection) == true
        else { return }
        let collection = SyncQuotaPublication.collection
        let queued = try await store.pending(collection).first
        let work = try queued.map { try SyncJSON.parse($0.plaintext) }
        let queuedPayload = work?["changes"]?.items?.first?["payload"]
        let queuedNeedsWithdrawal = queuedPayload.map(SyncQuotaPublication.needsWithdrawal) ?? false
        var published: SyncJSON?
        if intent == nil && !queuedNeedsWithdrawal && !force {
            guard !checkedLegacyQuota else { return }
            published = try await publishedQuota(current)
            if published.map(SyncQuotaPublication.needsWithdrawal) != true {
                checkedLegacyQuota = true
                return
            }
        }
        if intent != "withdrawing", intent != nil || queued != nil || published != nil {
            try await store.setMetadata(SyncQuotaPublication.intentKey, .string("withdrawing"))
        }
        let savedCandidate = try await store.metadata(SyncQuotaPublication.candidateKey)
        if published == nil { published = try await publishedQuota(current) }
        let fallback = try await store.metadata(SyncQuotaPublication.fallbackKey)
        let candidate = savedCandidate ?? work?["quota_fallback"] ?? queuedPayload ?? fallback ?? published
        if force, intent == nil, queued == nil, published == nil { return }
        // Keep the clean candidate even if the first envelope is refused and
        // the process exits before a replacement can enter the outbox.
        let clean = try SyncQuotaPublication.withdrawalWork(candidate, enabled: quotaPublicationPolicy().quotaEnabled,
                                                           at: timing.wallSeconds())
        let cleanPayload = clean["changes"]?.items?.first.flatMap { change in
            change["deleted"] == .bool(true) ? nil : change["payload"]
        } ?? .null
        try await store.setMetadata([(SyncQuotaPublication.intentKey, .string("withdrawing")),
                                     (SyncQuotaPublication.candidateKey, cleanPayload)])
        settlingQuotaWithdrawal = true
        defer { settlingQuotaWithdrawal = false }
        if let queued {
            if work?["transport_attempted"] == .bool(false) {
                let replacement = try await makeCommit(collection, work: clean)
                try await store.replaceUnattemptedQuota(queued, with: replacement)
                try await sendTransport(replacement)
                return
            }
            do {
                try await sendTransport(queued)
                if work?["quota_withdrawal"] == .bool(true) {
                    if quotaPublicationPolicy().quotaEnabled || work?["changes"]?.items?.first?["deleted"] == .bool(true) {
                        return
                    }
                }
            } catch let error as SyncRelayError where error == .staleGeneration || error == .rosterConflict || error == .storagePressure {
                if work?["quota_withdrawal"] == .bool(true) { throw error }
                // The Relay confirmed the exact envelope was refused. An
                // ambiguous response, cancellation or identity conflict throws.
            }
        }
        let replacement = try await makeCommit(collection, work: SyncQuotaPublication.withdrawalWork(
            candidate, enabled: quotaPublicationPolicy().quotaEnabled, at: timing.wallSeconds()))
        try await store.save(replacement)
        try await sendTransport(replacement)
    }

    private func publishedQuota(_ current: Context) async throws -> SyncJSON? {
        let rows = try await store.writerRecords(collection: SyncQuotaPublication.collection, owner: current.device)
        let key = try SyncCrypto.binary(.string(SyncCrypto.recordKey(current.identity.recordSecret, "quota")), 32)
        guard let record = rows.first(where: { $0.key == key && !$0.deleted }) else { return nil }
        // An unreadable acknowledged snapshot still has a known logical key.
        // A deletion can withdraw it without decrypting the old generation.
        return (try? current.identity.decrypt(record)) ?? .null
    }
}
