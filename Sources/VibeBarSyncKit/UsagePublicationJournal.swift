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
    package let plan: UsagePublicationKey
    package let batchIndex: Int
    package let operation: UsagePublicationOperation
    package let targetManifestDigest: String
    package let confirmedHead: Int64
    package let confirmedHash: String

    package init(plan: UsagePublicationKey, batchIndex: Int, operation: UsagePublicationOperation,
                 targetManifestDigest: String, confirmedHead: Int64, confirmedHash: String) {
        self.plan = plan
        self.batchIndex = batchIndex
        self.operation = operation
        self.targetManifestDigest = targetManifestDigest
        self.confirmedHead = confirmedHead
        self.confirmedHash = confirmedHash
    }
}

package struct UsagePublicationFingerprints: Codable, Equatable, Sendable {
    package let targetManifestDigest: String
    package let fingerprints: [String: UsageSummaryFingerprint]
    package let scopeSnapshots: [String: [String]]

    package init(targetManifestDigest: String, fingerprints: [String: UsageSummaryFingerprint],
                 scopeSnapshots: [String: [String]]) {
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

    /// Logical bytes across all D1 rows in this database, excluding SQLite
    /// overhead and WAL. The writer refuses new rows at the limit. Evidence
    /// reclamation, including outbox and accepted-reference checks, is D2/D3.
    static let usagePublicationJournalLimit: Int64 = 256 * 1024 * 1024

    private struct PublicationJournalVersion: Decodable { let journalVersion: Int }

    private static func journalRead<T: Decodable>(_ db: SyncDatabase, category: String, id: String,
                                                  as type: T.Type) throws -> T? {
        guard let row = try db.all("SELECT body,digest FROM usage_publication_journal WHERE category=? AND id=?",
                                   [.text(category), .text(id)]).first else { return nil }
        guard let body = row[0].bytes, row[1].text == UsagePublicationPlan.digest(body) else {
            throw UsagePublicationRecovery.damagedJournal
        }
        let decoder = JSONDecoder()
        if category == "run" || category == "plan" {
            guard let version = try? decoder.decode(PublicationJournalVersion.self, from: body) else {
                throw UsagePublicationRecovery.damagedJournal
            }
            guard version.journalVersion == UsagePublicationPlan.version else {
                throw UsagePublicationRecovery.unsupportedVersion(version.journalVersion)
            }
        }
        guard let value = try? decoder.decode(type, from: body) else { throw UsagePublicationRecovery.damagedJournal }
        return value
    }

    private static func journalWrite<T: Encodable>(_ db: SyncDatabase, category: String, id: String,
                                                    value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let body = try encoder.encode(value)
        let used = try db.all("SELECT COALESCE(SUM(LENGTH(body)),0) FROM usage_publication_journal WHERE category<>? OR id<>?",
                              [.text(category), .text(id)]).first?.first?.int ?? 0
        guard used + Int64(body.count) <= Self.usagePublicationJournalLimit else {
            throw UsagePublicationJournalError.capacity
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

    private static func journalPlan(_ db: SyncDatabase, key: UsagePublicationKey) throws -> UsagePublicationPlan {
        guard let plan = try journalRead(db, category: "plan", id: key.storageID, as: UsagePublicationPlan.self) else {
            throw UsagePublicationRecovery.missingPlan
        }
        guard plan.key == key else { throw UsagePublicationRecovery.damagedJournal }
        return plan
    }

    private static func requireNoOrphanPublicationPlan(_ db: SyncDatabase, runID: String) throws {
        let prefix = runID + "/"
        guard try db.all("""
            SELECT 1 FROM usage_publication_journal WHERE category='plan' AND id>=? AND id<? LIMIT 1
            """, [.text(prefix), .text(runID + "0")]).isEmpty else {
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
                try Self.requireNoOrphanPublicationPlan(db, runID: probe.runID)
                return .idle
            }
            guard state.plan.runID == probe.runID else { throw UsagePublicationRecovery.damagedJournal }
            let plan = try Self.journalPlan(db, key: state.plan)
            guard let fingerprints = try Self.journalRead(db, category: "fingerprints", id: plan.key.storageID,
                                                          as: UsagePublicationFingerprints.self),
                  fingerprints.targetManifestDigest == plan.manifestDigest else { throw UsagePublicationRecovery.damagedJournal }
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
            if let run = try Self.journalRead(db, category: "run", id: plan.key.runID, as: UsagePublicationRun.self) {
                guard run.plan.runID == plan.key.runID else { throw UsagePublicationRecovery.damagedJournal }
                let old = try Self.journalPlan(db, key: run.plan)
                if run.plan == plan.key, old == plan {
                    guard try Self.journalRead(db, category: "fingerprints", id: plan.key.storageID,
                                               as: UsagePublicationFingerprints.self) == fingerprints else {
                        throw UsagePublicationRecovery.damagedJournal
                    }
                    return
                }
                guard run.phase == .retired || run.phase == .adopted, run.storageStop == nil else {
                    throw UsagePublicationJournalError.invalidTransition
                }
                guard try db.all("SELECT 1 FROM outbox WHERE collection=?", [.text(SyncCollection.usageSummary)]).isEmpty
                else { throw UsagePublicationJournalError.invalidTransition }
                try Self.journalWrite(db, category: "terminal", id: run.plan.storageID, value: run)
            } else {
                try Self.requireNoOrphanPublicationPlan(db, runID: plan.key.runID)
            }
            guard try Self.journalRead(db, category: "plan", id: plan.key.storageID, as: UsagePublicationPlan.self) == nil else {
                throw UsagePublicationJournalError.invalidTransition
            }
            try Self.journalWrite(db, category: "plan", id: plan.key.storageID, value: plan)
            try Self.journalWrite(db, category: "fingerprints", id: plan.key.storageID, value: fingerprints)
            try Self.journalWrite(db, category: "run", id: plan.key.runID, value: UsagePublicationRun(plan: plan.key))
        }
    }

    /// Local CAS for the active phase. D2 validates transport and eligibility,
    /// and D3 obtains adoption evidence through the shared reader.
    package func saveUsagePublicationRun(_ updated: UsagePublicationRun, replacing previous: UsagePublicationRun,
                                         explicitlyResumingStorage: Bool = false) throws {
        try checkPublicationIdentity(updated.plan)
        let db = try db()
        try db.transaction {
            let plan = try Self.journalPlan(db, key: updated.plan)
            guard updated.plan == previous.plan, updated.journalVersion == UsagePublicationPlan.version,
                  updated.storageStop.map({ $0.plan == updated.plan }) != false,
                  previous.storageStop == nil || updated.storageStop == previous.storageStop || (explicitlyResumingStorage && updated.storageStop == nil),
                  try Self.journalRead(db, category: "run", id: updated.plan.runID, as: UsagePublicationRun.self) == previous
            else { throw UsagePublicationJournalError.invalidTransition }
            if updated.phase != previous.phase {
                switch (previous.phase, updated.phase) {
                case (.planned, .writingRecords), (.planned, .manifestPending),
                     (.writingRecords, .manifestPending), (.manifestPending, .verifying),
                     (.verifying, .adopted), (.planned, .retired), (.writingRecords, .retired),
                     (.manifestPending, .retired), (.verifying, .retired): break
                default: throw UsagePublicationJournalError.invalidTransition
                }
                if updated.phase == .manifestPending {
                    for batch in plan.batches.indices {
                        guard try Self.journalReceipt(db, key: plan.key, batch: batch) != nil else {
                            throw UsagePublicationJournalError.invalidTransition
                        }
                    }
                }
                if updated.phase == .verifying {
                    guard try Self.journalReceipt(db, key: plan.key, batch: plan.batches.count)?.operation == .manifest else {
                        throw UsagePublicationJournalError.invalidTransition
                    }
                }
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
        let plan = try journalPlan(db, key: receipt.plan)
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

    private static func mirrorID(_ key: UsagePublicationKey) -> String { "\(key.workspace)/\(key.device)/usage-summary" }

    package func usagePublicationOwnerMirror(for key: UsagePublicationKey) throws -> UsagePublicationOwnerMirror? {
        try checkPublicationIdentity(key)
        return try Self.journalRead(db(), category: "mirror", id: Self.mirrorID(key), as: UsagePublicationOwnerMirror.self)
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
        try db.transaction { try Self.journalWrite(db, category: "mirror", id: Self.mirrorID(key), value: mirror) }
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
