import Foundation

package enum UsagePublicationJournalError: Error, Equatable, Sendable {
    case invalidTarget, invalidTransition, batchTooSmall, capacity
}

package enum UsagePublicationRecovery: Error, Equatable, Sendable {
    case missingPlan, damagedJournal, unsupportedVersion(Int), wrongIdentity
}

/// Mutable local scheduling state, independently stored from the immutable
/// plan. Neither this record nor a receipt is evidence of reader adoption.
package struct UsagePublicationRun: Codable, Equatable, Sendable {
    package let journalVersion: Int
    package let plan: UsagePublicationKey
    package var phase: UsagePublicationPhase
    package var storageStop: UsagePublicationStorageStop?
    package var invalidationReason: String?
    package var dirtyAfterPlan: Set<String>

    init(plan: UsagePublicationKey) {
        journalVersion = UsagePublicationPlan.version
        self.plan = plan
        phase = .planned
        dirtyAfterPlan = []
    }
}

package enum UsagePublicationJournalRead: Sendable {
    case idle
    case active(UsagePublicationRun, UsagePublicationPlan)
    case recovery(UsagePublicationRecovery)
}

package struct UsagePublicationBatchReceipt: Codable, Equatable, Sendable {
    package let journalVersion: Int
    package let plan: UsagePublicationKey
    package let batchIndex: Int
    package let operation: UsagePublicationOperation
    package let targetManifestDigest: String
    package let confirmedHead: Int64
    package let confirmedHash: String

    package init(plan: UsagePublicationKey, batchIndex: Int, operation: UsagePublicationOperation,
                 targetManifestDigest: String, confirmedHead: Int64, confirmedHash: String) {
        journalVersion = UsagePublicationPlan.version
        self.plan = plan
        self.batchIndex = batchIndex
        self.operation = operation
        self.targetManifestDigest = targetManifestDigest
        self.confirmedHead = confirmedHead
        self.confirmedHash = confirmedHash
    }
}

package struct UsagePublicationFingerprints: Codable, Equatable, Sendable {
    package let journalVersion: Int
    package let targetManifestDigest: String
    package let fingerprints: [String: UsageSummaryFingerprint]
    package let scopeSnapshots: [String: [String]]

    package init(targetManifestDigest: String, fingerprints: [String: UsageSummaryFingerprint],
                 scopeSnapshots: [String: [String]]) {
        journalVersion = UsagePublicationPlan.version
        self.targetManifestDigest = targetManifestDigest
        self.fingerprints = fingerprints
        self.scopeSnapshots = scopeSnapshots
    }
}

extension SyncStore {
    // Additive schema on open, like the earlier projector tables. Versioned
    // rows fail closed without changing the shared database's base schema.
    static let usagePublicationJournalSchema = """
        CREATE TABLE IF NOT EXISTS usage_publication_journal (
            category TEXT NOT NULL, id TEXT NOT NULL, body BLOB NOT NULL, digest TEXT NOT NULL,
            PRIMARY KEY(category, id)
        ) WITHOUT ROWID;
        """

    /// Logical bytes for plans (headers and targets), fingerprints and mirrors.
    /// Progress evidence is exempt, so a full journal cannot block settlement.
    /// Resplitting needs room for a new target. Capacity failure rolls back the
    /// installation and leaves the old terminal evidence available for recovery.
    static let usagePublicationJournalLimit: Int64 = 256 * 1024 * 1024

    private struct PublicationJournalVersion: Decodable { let journalVersion: Int }

    private struct PublicationClaim: Codable {
        let journalVersion: Int
        let digest: String
    }

    private struct PublicationTarget: Codable {
        let journalVersion: Int
        let records: [UsagePublicationRecord]
    }

    private static let bulkPublicationCategories = ["plan", "target", "fingerprints", "mirror"]

    private static func journalRead<T: Decodable>(_ db: SyncDatabase, category: String, id: String,
                                                  as type: T.Type) throws -> T? {
        guard let row = try db.all("SELECT body,digest FROM usage_publication_journal WHERE category=? AND id=?",
                                   [.text(category), .text(id)]).first else { return nil }
        guard let body = row[0].bytes, row[1].text == UsagePublicationPlan.digest(body) else {
            throw UsagePublicationRecovery.damagedJournal
        }
        let decoder = JSONDecoder()
        guard let version = try? decoder.decode(PublicationJournalVersion.self, from: body) else {
            throw UsagePublicationRecovery.damagedJournal
        }
        guard version.journalVersion == UsagePublicationPlan.version else {
            throw UsagePublicationRecovery.unsupportedVersion(version.journalVersion)
        }
        guard let value = try? decoder.decode(type, from: body) else { throw UsagePublicationRecovery.damagedJournal }
        return value
    }

    private static func journalWrite<T: Encodable>(_ db: SyncDatabase, category: String, id: String,
                                                    value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let body = try encoder.encode(value)
        if bulkPublicationCategories.contains(category) {
            let used = try db.all("""
                SELECT COALESCE(SUM(LENGTH(body)),0) FROM usage_publication_journal
                WHERE category IN ('plan','target','fingerprints','mirror') AND (category<>? OR id<>?)
                """, [.text(category), .text(id)]).first?.first?.int ?? 0
            guard used + Int64(body.count) <= Self.usagePublicationJournalLimit else {
                throw UsagePublicationJournalError.capacity
            }
        }
        try db.run("INSERT OR REPLACE INTO usage_publication_journal VALUES (?,?,?,?)",
                   [.text(category), .text(id), .bytes(body), .text(UsagePublicationPlan.digest(body))])
    }

    private func checkPublicationIdentity(_ key: UsagePublicationKey) throws {
        let config = try metadata("configuration")
        guard config?["workspace"]?.text == key.workspace, config?["device"]?.text == key.device,
              UsageSummaryInput.isUUID(key.workspace), UsageSummaryInput.isUUID(key.device),
              UsageSummaryInput.isDigest(key.claimDigest) else { throw UsagePublicationRecovery.wrongIdentity }
    }

    private static func journalHeader(_ db: SyncDatabase, key: UsagePublicationKey) throws -> UsagePublicationPlan.Header {
        guard let header = try journalRead(db, category: "plan", id: key.storageID, as: UsagePublicationPlan.Header.self) else {
            throw UsagePublicationRecovery.missingPlan
        }
        guard header.key == key else { throw UsagePublicationRecovery.damagedJournal }
        return header
    }

    private static func journalPlan(_ db: SyncDatabase, key: UsagePublicationKey) throws -> UsagePublicationPlan {
        let header = try journalHeader(db, key: key)
        guard let target = try journalRead(db, category: "target", id: key.storageID, as: PublicationTarget.self) else {
            throw UsagePublicationRecovery.missingPlan
        }
        return UsagePublicationPlan(header: header, target: target.records)
    }

    private static func requireReceipts(_ db: SyncDatabase, header: UsagePublicationPlan.Header,
                                        phase: UsagePublicationPhase, missing: any Error) throws {
        let count: Int
        switch phase {
        case .manifestPending: count = header.batches.count
        case .verifying, .adopted: count = header.batches.count + 1
        default: return
        }
        var previous: Int64 = 0
        for index in 0..<count {
            guard let receipt = try journalReceipt(db, key: header.key, batch: index) else { throw missing }
            guard receipt.plan == header.key, receipt.batchIndex == index,
                  receipt.operation == (index == header.batches.count ? .manifest : .records),
                  receipt.targetManifestDigest == header.manifestDigest,
                  receipt.confirmedHead > previous, UsageSummaryInput.isDigest(receipt.confirmedHash)
            else { throw UsagePublicationRecovery.damagedJournal }
            previous = receipt.confirmedHead
        }
    }

    private static func ownerPublicationRuns(_ db: SyncDatabase, key: UsagePublicationKey) throws -> [UsagePublicationRun] {
        let owner = "\(key.workspace)/\(key.device)"
        return try db.all("""
            SELECT id FROM usage_publication_journal WHERE category='run' AND id>=? AND id<?
            """, [.text(owner + "/"), .text(owner + "0")]).map { row in
                guard let id = row[0].text,
                      let run = try journalRead(db, category: "run", id: id, as: UsagePublicationRun.self),
                      run.plan.runID == id else { throw UsagePublicationRecovery.damagedJournal }
                return run
            }
    }

    private static func isCurrentPublicationClaim(_ db: SyncDatabase, run: UsagePublicationRun) throws -> Bool {
        let key = run.plan
        if let claim = try journalRead(db, category: "current-claim", id: ownerPublicationStreamID(key), as: PublicationClaim.self) {
            return claim.digest == key.claimDigest
        }
        // A journal written before the claim marker can identify its current
        // run only if there is one run or this run is still unfinished.
        if run.phase != .adopted && run.phase != .retired { return true }
        return try ownerPublicationRuns(db, key: key).count == 1
    }

    /// Storage pressure belongs to the owner stream even across claim changes.
    package func usagePublicationStorageStop(for key: UsagePublicationKey) throws -> UsagePublicationStorageStop? {
        try checkPublicationIdentity(key)
        let stops = try Self.ownerPublicationRuns(db(), key: key).compactMap(\.storageStop)
        guard stops.count <= 1 else { throw UsagePublicationRecovery.damagedJournal }
        return stops.first
    }

    private static func requireNoOrphanPublicationEvidence(_ db: SyncDatabase, key: UsagePublicationKey) throws {
        let owner = "\(key.workspace)/\(key.device)"
        // An owner mirror can exist before the first plan. Plan-scoped
        // evidence must still have its claim's run.
        guard try db.all("""
            SELECT 1 FROM usage_publication_journal AS evidence
            WHERE evidence.category IN ('plan','target','receipt','fingerprints','terminal')
                AND evidence.id>=? AND evidence.id<?
                AND NOT EXISTS (
                    SELECT 1 FROM usage_publication_journal AS run
                    WHERE run.category='run' AND run.id=substr(evidence.id,1,?)
                )
            LIMIT 1
            """, [.text(owner + "/"), .text(owner + "0"), .int(Int64(key.runID.utf8.count))]).isEmpty else {
            throw UsagePublicationRecovery.damagedJournal
        }
    }

    package func usagePublicationJournal(for run: UsageProjectorRunKey) throws -> UsagePublicationJournalRead {
        let probe = UsagePublicationKey(run: run)
        do {
            try checkPublicationIdentity(probe)
            let db = try db()
            guard let state = try Self.journalRead(db, category: "run", id: probe.runID, as: UsagePublicationRun.self)
            else {
                try Self.requireNoOrphanPublicationEvidence(db, key: probe)
                return .idle
            }
            guard state.plan.runID == probe.runID else { throw UsagePublicationRecovery.damagedJournal }
            let plan = try Self.journalPlan(db, key: state.plan)
            guard let fingerprints = try Self.journalRead(db, category: "fingerprints", id: plan.key.storageID,
                                                          as: UsagePublicationFingerprints.self),
                  fingerprints.targetManifestDigest == plan.manifestDigest else { throw UsagePublicationRecovery.damagedJournal }
            try Self.requireReceipts(db, header: plan.header, phase: state.phase, missing: UsagePublicationRecovery.damagedJournal)
            return .active(state, plan)
        } catch let recovery as UsagePublicationRecovery { return .recovery(recovery) }
    }

    /// The target and active pointer appear together. An existing damaged
    /// pointer or plan must be recovered before installing a replacement.
    package func installUsagePublicationPlan(_ plan: UsagePublicationPlan,
                                             fingerprints: UsagePublicationFingerprints) throws {
        try checkPublicationIdentity(plan.key)
        guard fingerprints.targetManifestDigest == plan.manifestDigest else { throw UsagePublicationJournalError.invalidTarget }
        let db = try db()
        try db.transaction {
            guard try Self.journalRead(db, category: "terminal", id: plan.key.storageID,
                                       as: UsagePublicationRun.self) == nil else {
                throw UsagePublicationJournalError.invalidTransition
            }
            let runs = try Self.ownerPublicationRuns(db, key: plan.key)
            let current = runs.first { $0.plan.runID == plan.key.runID }
            if let current, try !Self.isCurrentPublicationClaim(db, run: current) {
                throw UsagePublicationJournalError.invalidTransition
            }
            if let current, current.plan == plan.key {
                guard current.phase != .retired, current.phase != .adopted,
                      try Self.journalPlan(db, key: current.plan) == plan,
                      try Self.journalRead(db, category: "fingerprints", id: plan.key.storageID,
                                           as: UsagePublicationFingerprints.self) == fingerprints else {
                    throw UsagePublicationJournalError.invalidTransition
                }
                return
            }
            try Self.requireNoOrphanPublicationEvidence(db, key: plan.key)
            for prior in runs { _ = try Self.journalHeader(db, key: prior.plan) }
            guard try db.all("SELECT 1 FROM outbox WHERE collection=?", [.text(SyncCollection.usageSummary)]).isEmpty,
                  runs.allSatisfy({ ($0.phase == .retired || $0.phase == .adopted) && $0.storageStop == nil })
            else { throw UsagePublicationJournalError.invalidTransition }
            if let current {
                // A damaged prior target is not a recoverable empty run.
                _ = try Self.journalPlan(db, key: current.plan)
                try Self.journalWrite(db, category: "terminal", id: current.plan.storageID, value: current)
            }
            guard try Self.journalRead(db, category: "plan", id: plan.key.storageID, as: UsagePublicationPlan.Header.self) == nil
            else { throw UsagePublicationJournalError.invalidTransition }
            try Self.journalWrite(db, category: "plan", id: plan.key.storageID, value: plan.header)
            try Self.journalWrite(db, category: "target", id: plan.key.storageID,
                                  value: PublicationTarget(journalVersion: plan.journalVersion, records: plan.target))
            try Self.journalWrite(db, category: "fingerprints", id: plan.key.storageID, value: fingerprints)
            try Self.journalWrite(db, category: "run", id: plan.key.runID, value: UsagePublicationRun(plan: plan.key))
            try Self.journalWrite(db, category: "current-claim", id: Self.ownerPublicationStreamID(plan.key),
                                  value: PublicationClaim(journalVersion: plan.journalVersion, digest: plan.key.claimDigest))
        }
    }

    /// Local CAS for the active phase. D2 validates transport and eligibility,
    /// and D3 obtains adoption evidence through the shared reader.
    package func saveUsagePublicationRun(_ updated: UsagePublicationRun, replacing previous: UsagePublicationRun,
                                         explicitlyResumingStorage: Bool = false) throws {
        try checkPublicationIdentity(updated.plan)
        let db = try db()
        try db.transaction {
            let plan = try Self.journalHeader(db, key: updated.plan)
            guard updated.plan == previous.plan, updated.journalVersion == UsagePublicationPlan.version,
                  updated.storageStop.map({ $0.plan == updated.plan }) != false,
                  previous.storageStop == nil || updated.storageStop == previous.storageStop || (explicitlyResumingStorage && updated.storageStop == nil),
                  try Self.journalRead(db, category: "run", id: updated.plan.runID, as: UsagePublicationRun.self) == previous
            else { throw UsagePublicationJournalError.invalidTransition }
            if try !Self.isCurrentPublicationClaim(db, run: previous) {
                guard previous.phase != .retired, updated.phase == .retired, updated.storageStop == previous.storageStop
                else { throw UsagePublicationJournalError.invalidTransition }
            }
            if updated.phase != previous.phase {
                switch (previous.phase, updated.phase) {
                case (.planned, .writingRecords), (.planned, .manifestPending),
                     (.writingRecords, .manifestPending), (.manifestPending, .verifying),
                     (.verifying, .adopted), (.planned, .retired), (.writingRecords, .retired),
                     (.manifestPending, .retired), (.verifying, .retired): break
                default: throw UsagePublicationJournalError.invalidTransition
                }
                try Self.requireReceipts(db, header: plan, phase: updated.phase,
                                         missing: UsagePublicationJournalError.invalidTransition)
                if updated.phase == .adopted {
                    guard try acceptedUsageSummary(workspace: plan.key.workspace)?.manifest.digest == plan.manifestDigest else {
                        throw UsagePublicationJournalError.invalidTransition
                    }
                }
            }
            try Self.journalWrite(db, category: "run", id: updated.plan.runID, value: updated)
        }
    }

    private static func journalReceipt(_ db: SyncDatabase, key: UsagePublicationKey, batch: Int)
        throws -> UsagePublicationBatchReceipt? {
        try journalRead(db, category: "receipt", id: "\(key.storageID)/\(batch)", as: UsagePublicationBatchReceipt.self)
    }

    package func usagePublicationReceipt(for key: UsagePublicationKey, batch: Int) throws -> UsagePublicationBatchReceipt? {
        try checkPublicationIdentity(key)
        return try Self.journalReceipt(db(), key: key, batch: batch)
    }

    /// D2 must call inside the existing writer-head/outbox acknowledgement
    /// transaction with verified evidence. This never starts a transaction or
    /// sends a commit. A retry cannot overwrite an earlier receipt.
    package static func recordUsagePublicationReceipt(_ receipt: UsagePublicationBatchReceipt, in db: SyncDatabase) throws {
        let plan = try journalHeader(db, key: receipt.plan)
        let index = receipt.batchIndex
        guard index >= 0, index <= plan.batches.count,
              (index == plan.batches.count) == (receipt.operation == .manifest),
              receipt.targetManifestDigest == plan.manifestDigest,
              receipt.confirmedHead > 0, UsageSummaryInput.isDigest(receipt.confirmedHash)
        else { throw UsagePublicationJournalError.invalidTransition }
        if let old = try journalReceipt(db, key: plan.key, batch: index) {
            guard receipt == old else { throw UsagePublicationJournalError.invalidTransition }
            return
        }
        if index > 0 {
            guard let previous = try journalReceipt(db, key: plan.key, batch: index - 1),
                  previous.confirmedHead < receipt.confirmedHead else { throw UsagePublicationJournalError.invalidTransition }
        }
        try journalWrite(db, category: "receipt", id: "\(plan.key.storageID)/\(index)", value: receipt)
    }

    private static func ownerPublicationStreamID(_ key: UsagePublicationKey) -> String {
        "\(key.workspace)/\(key.device)/usage-summary"
    }

    package func usagePublicationOwnerMirror(for key: UsagePublicationKey) throws -> UsagePublicationOwnerMirror? {
        try checkPublicationIdentity(key)
        return try Self.journalRead(db(), category: "mirror", id: Self.ownerPublicationStreamID(key), as: UsagePublicationOwnerMirror.self)
    }

    /// D2 supplies the complete day/state mirror rebuilt from the verified
    /// owner stream before the first publication of a claim.
    package func replaceUsagePublicationOwnerMirror(_ mirror: UsagePublicationOwnerMirror, for key: UsagePublicationKey) throws {
        try checkPublicationIdentity(key)
        guard Set(mirror.records.map(\.id)).count == mirror.records.count, mirror.verifiedHead >= 0,
              mirror.records.allSatisfy({ UsagePublicationRecord.isBusinessID($0.id) && $0.head > 0 &&
                  $0.head <= mirror.verifiedHead && ($0.digest.map(UsageSummaryInput.isDigest) ?? true) }),
              mirror.verifiedHead == 0 ? mirror.verifiedHash == nil : mirror.verifiedHash.map(UsageSummaryInput.isDigest) == true
        else { throw UsagePublicationJournalError.invalidTarget }
        let db = try db()
        try db.transaction {
            if let prior = try Self.journalRead(db, category: "mirror", id: Self.ownerPublicationStreamID(key),
                                                as: UsagePublicationOwnerMirror.self) {
                guard mirror.verifiedHead >= prior.verifiedHead,
                      mirror.verifiedHead != prior.verifiedHead || mirror.verifiedHash == prior.verifiedHash
                else { throw UsagePublicationJournalError.invalidTarget }
            }
            try Self.journalWrite(db, category: "mirror", id: Self.ownerPublicationStreamID(key), value: mirror)
        }
    }

    package func terminalUsagePublicationRun(for key: UsagePublicationKey) throws -> UsagePublicationRun? {
        try checkPublicationIdentity(key)
        return try Self.journalRead(db(), category: "terminal", id: key.storageID, as: UsagePublicationRun.self)
    }

    /// Kept apart from UsageProjectorRunState.fingerprints. D3 may promote
    /// only the candidate named by the officially adopted manifest.
    package func usagePublicationFingerprints(for key: UsagePublicationKey) throws -> UsagePublicationFingerprints? {
        try checkPublicationIdentity(key)
        return try Self.journalRead(db(), category: "fingerprints", id: key.storageID, as: UsagePublicationFingerprints.self)
    }
}
