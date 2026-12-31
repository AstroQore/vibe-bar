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
    package var confirmedRecords: Int?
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

package struct UsagePublicationProgress: Sendable {
    package let run: UsagePublicationRun
    package let header: UsagePublicationPlan.Header
    package let receivedRecords: Int
    package let manifestConfirmed: Bool

    package var hasUnappliedReceipt: Bool {
        switch run.phase {
        case .writingRecords: return receivedRecords > (run.confirmedRecords ?? 0)
        case .manifestPending: return manifestConfirmed
        default: return false
        }
    }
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
        let count: Int?
        // D1 stored a single blob. Full journal inspection can still read it.
        let records: [UsagePublicationRecord]?
    }

    private static let bulkPublicationCategories = ["plan", "target", "target-record", "fingerprints", "mirror"]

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
        let body = try journalEncode(value)
        if bulkPublicationCategories.contains(category) {
            let used = try db.all("""
                SELECT COALESCE(SUM(LENGTH(body)),0) FROM usage_publication_journal
                WHERE category IN ('plan','target','target-record','fingerprints','mirror') AND (category<>? OR id<>?)
                """, [.text(category), .text(id)]).first?.first?.int ?? 0
            guard used + Int64(body.count) <= Self.usagePublicationJournalLimit else {
                throw UsagePublicationJournalError.capacity
            }
        }
        try journalWriteBytes(db, category: category, id: id, body: body)
    }

    private static func journalEncode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }

    private static func journalWriteBytes(_ db: SyncDatabase, category: String, id: String, body: Data) throws {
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
        if let records = target.records { return UsagePublicationPlan(header: header, target: records) }
        let records = try targetRecordIDs(db, key: key).map { try targetRecord(db, key: key, id: $0) }
        guard records.count == target.count else { throw UsagePublicationRecovery.damagedJournal }
        return UsagePublicationPlan(header: header, target: records)
    }

    private static func targetRecordIDs(_ db: SyncDatabase, key: UsagePublicationKey) throws -> [String] {
        let prefix = key.storageID + "/"
        return try db.all("""
            SELECT id FROM usage_publication_journal WHERE category='target-record' AND id>=? AND id<? ORDER BY id
            """, [.text(prefix), .text(key.storageID + "0")]).compactMap { $0[0].text.map { String($0.dropFirst(prefix.count)) } }
    }

    private static func targetRecord(_ db: SyncDatabase, key: UsagePublicationKey, id: String) throws -> UsagePublicationRecord {
        guard let record = try journalRead(db, category: "target-record", id: key.storageID + "/" + id,
                                           as: PublicationTargetRecord.self)?.record,
              record.id == id, record.digest == UsagePublicationPlan.digest(record.payload) else {
            throw UsagePublicationRecovery.damagedJournal
        }
        return record
    }

    private struct PublicationTargetRecord: Codable {
        let journalVersion: Int
        let record: UsagePublicationRecord
    }

    /// The transport reads only a batch. An old, monolithic D1 target must
    /// pass explicit journal recovery before it can be sent.
    package func usagePublicationBatch(_ header: UsagePublicationPlan.Header, index: Int) throws -> [SyncMutation] {
        let db = try db()
        guard try Self.journalHeader(db, key: header.key) == header, header.batches.indices.contains(index) else {
            throw UsagePublicationJournalError.invalidTransition
        }
        return try header.batches[index].map { mutation in
            guard let digest = mutation.digest else { return .init(identifier: mutation.id, payload: nil) }
            let record = try Self.targetRecord(db, key: header.key, id: mutation.id)
            guard record.digest == digest else { throw UsagePublicationRecovery.damagedJournal }
            return .init(identifier: mutation.id, payload: try SyncJSON.parse(record.payload))
        }
    }

    package func usagePublicationTargetMatches(_ header: UsagePublicationPlan.Header,
                                               mirror: UsagePublicationOwnerMirror) throws -> Bool {
        let db = try db()
        guard try Self.journalHeader(db, key: header.key) == header else {
            throw UsagePublicationRecovery.damagedJournal
        }
        let ids = try Self.targetRecordIDs(db, key: header.key)
        let manifest = try SyncUsageSummary.Manifest(SyncJSON.parse(header.manifest))
        let actual = Dictionary(uniqueKeysWithValues: mirror.records.compactMap { entry in
            entry.digest.map { (entry.id, $0) }
        })
        guard ids.count == manifest.dayCount + manifest.stateCount else { throw UsagePublicationRecovery.damagedJournal }
        guard ids.count == actual.count else { return false }
        for id in ids {
            let record = try Self.targetRecord(db, key: header.key, id: id)
            if record.digest != actual[id] { return false }
        }
        return true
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

    private static func publicationClaim(_ db: SyncDatabase, key: UsagePublicationKey) throws -> PublicationClaim? {
        guard let claim = try journalRead(db, category: "current-claim", id: ownerPublicationStreamID(key),
                                          as: PublicationClaim.self) else { return nil }
        guard UsageSummaryInput.isDigest(claim.digest),
              try journalRead(db, category: "run", id: "\(key.workspace)/\(key.device)/\(claim.digest)",
                              as: UsagePublicationRun.self)?.plan.claimDigest == claim.digest else {
            throw UsagePublicationRecovery.damagedJournal
        }
        return claim
    }

    private static func isCurrentPublicationClaim(_ db: SyncDatabase, run: UsagePublicationRun) throws -> Bool {
        let key = run.plan
        if let claim = try publicationClaim(db, key: key) {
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
            WHERE evidence.category IN ('plan','target','target-record','receipt','fingerprints','terminal')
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
            _ = try Self.publicationClaim(db, key: probe)
            try Self.requireNoOrphanPublicationEvidence(db, key: probe)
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
            _ = try Self.publicationClaim(db, key: plan.key)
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
            try Self.writePublicationTarget(plan, in: db)
            try Self.journalWrite(db, category: "fingerprints", id: plan.key.storageID, value: fingerprints)
            try Self.journalWrite(db, category: "run", id: plan.key.runID, value: UsagePublicationRun(plan: plan.key))
            try Self.journalWrite(db, category: "current-claim", id: Self.ownerPublicationStreamID(plan.key),
                                  value: PublicationClaim(journalVersion: plan.journalVersion, digest: plan.key.claimDigest))
        }
    }

    /// A finished plan has nothing left to send, so only its terminal row has
    /// to stay: it stops a late reinstall. The plan behind the accepted summary
    /// also keeps its header and fingerprints, which the next refresh reads.
    /// Without this every publication would keep a full copy of the summary
    /// and the journal would reach its limit for good.
    ///
    /// Runs in its own transaction before anything else is written, so a full
    /// journal makes progress even if the publication then fails. A few plans at
    /// a time: a journal from before this cleanup can hold over a hundred.
    package func reclaimFinishedUsagePublications(for key: UsagePublicationKey) throws {
        try checkPublicationIdentity(key)
        let owner = "\(key.workspace)/\(key.device)"
        let db = try db()
        try db.transaction {
            let finished = try db.all("""
                SELECT id FROM usage_publication_journal AS terminal
                WHERE category='terminal' AND id>=? AND id<? AND EXISTS (
                    SELECT 1 FROM usage_publication_journal AS plan WHERE plan.category='plan' AND plan.id=terminal.id
                )
                """, [.text(owner + "/"), .text(owner + "0")]).compactMap { $0[0].text }
            guard !finished.isEmpty else { return }
            let accepted = try acceptedUsageSummary(workspace: key.workspace)?.manifest.digest
            var removed = 0
            for id in finished {
                try db.run("DELETE FROM usage_publication_journal WHERE category='target' AND id=?", [.text(id)])
                try db.run("DELETE FROM usage_publication_journal WHERE category='target-record' AND id>=? AND id<?",
                           [.text(id + "/"), .text(id + "0")])
                let header: UsagePublicationPlan.Header?
                do {
                    header = try Self.journalRead(db, category: "plan", id: id, as: UsagePublicationPlan.Header.self)
                } catch is UsagePublicationRecovery {
                    // It may be the accepted one, so what little is left stays.
                    continue
                }
                if let accepted, header?.manifestDigest == accepted { continue }
                try db.run("DELETE FROM usage_publication_journal WHERE category IN ('plan','fingerprints') AND id=?", [.text(id)])
                try db.run("DELETE FROM usage_publication_journal WHERE category='receipt' AND id>=? AND id<?",
                           [.text(id + "/"), .text(id + "0")])
                removed += 1
                if removed == 8 { break }
            }
        }
    }

    private static func writePublicationTarget(_ plan: UsagePublicationPlan, in db: SyncDatabase) throws {
        try journalWrite(db, category: "target", id: plan.key.storageID,
                         value: PublicationTarget(journalVersion: plan.journalVersion, count: plan.target.count, records: nil))
        var used = try db.all("""
            SELECT COALESCE(SUM(LENGTH(body)),0) FROM usage_publication_journal
            WHERE category IN ('plan','target','target-record','fingerprints','mirror')
            """).first?.first?.int ?? 0
        for record in plan.target {
            let body = try journalEncode(PublicationTargetRecord(journalVersion: plan.journalVersion, record: record))
            used += Int64(body.count)
            guard used <= usagePublicationJournalLimit else { throw UsagePublicationJournalError.capacity }
            try journalWriteBytes(db, category: "target-record", id: plan.key.storageID + "/" + record.id, body: body)
        }
    }

    /// Explicit compatibility recovery for a D1 target. Replay and phase
    /// advancement never open the old monolithic payload.
    package func indexLegacyUsagePublicationTarget(for key: UsagePublicationKey) throws {
        try checkPublicationIdentity(key)
        let db = try db()
        try db.transaction {
            let id = key.storageID
            guard let target = try Self.journalRead(db, category: "target", id: id, as: PublicationTarget.self) else {
                throw UsagePublicationRecovery.missingPlan
            }
            guard let records = target.records else { return }
            let header = try Self.journalHeader(db, key: key)
            try Self.writePublicationTarget(.init(header: header, target: records), in: db)
        }
    }

    package func usagePublicationProgress(for run: UsageProjectorRunKey) throws -> UsagePublicationProgress? {
        let probe = UsagePublicationKey(run: run)
        try checkPublicationIdentity(probe)
        let db = try db()
        let marker = try Self.publicationClaim(db, key: probe)
        try Self.requireNoOrphanPublicationEvidence(db, key: probe)
        guard let state = try Self.journalRead(db, category: "run", id: probe.runID, as: UsagePublicationRun.self) else {
            return nil
        }
        guard state.plan.runID == probe.runID else { throw UsagePublicationRecovery.damagedJournal }
        if state.phase != .retired, state.phase != .adopted, let marker, marker.digest != state.plan.claimDigest {
            throw UsagePublicationRecovery.damagedJournal
        }
        let header = try Self.journalHeader(db, key: state.plan)
        // Inspect the row shape without loading a legacy target or decoding
        // target records. The actual batch is checked before it is signed.
        guard let count = try db.all("""
            SELECT COUNT(*) FROM usage_publication_journal WHERE category='target-record' AND id>=? AND id<?
            """, [.text(header.key.storageID + "/"), .text(header.key.storageID + "0")]).first?.first?.int,
              let metadataSize = try db.all("""
            SELECT LENGTH(body) FROM usage_publication_journal WHERE category='target' AND id=?
            """, [.text(header.key.storageID)]).first?.first?.int,
              metadataSize < 128,
              let metadata = try Self.journalRead(db, category: "target", id: header.key.storageID, as: PublicationTarget.self),
              let expected = metadata.count, count == expected else {
            throw UsagePublicationRecovery.damagedJournal
        }
        try Self.requireReceipts(db, header: header, phase: state.phase, missing: UsagePublicationRecovery.damagedJournal)
        var index = 0
        while index < header.batches.count,
              let receipt = try Self.journalReceipt(db, key: header.key, batch: index) {
            do { try Self.validateReceipt(receipt, against: header, index: index) }
            catch { throw UsagePublicationRecovery.damagedJournal }
            index += 1
        }
        if let progressed = state.confirmedRecords {
            guard progressed >= 0, progressed <= index,
                  state.phase != .writingRecords || index - progressed <= 1 else {
                throw UsagePublicationRecovery.damagedJournal
            }
        }
        let manifest = try Self.journalReceipt(db, key: header.key, batch: header.batches.count)
        if let manifest {
            guard index == header.batches.count else { throw UsagePublicationRecovery.damagedJournal }
            do { try Self.validateReceipt(manifest, against: header, index: index) }
            catch { throw UsagePublicationRecovery.damagedJournal }
        }
        return .init(run: state, header: header, receivedRecords: index, manifestConfirmed: manifest != nil)
    }

    static func recordUsagePublicationStorageStop(_ stop: UsagePublicationStorageStop, in db: SyncDatabase) throws {
        let header = try journalHeader(db, key: stop.plan)
        guard stop.batchIndex >= 0, stop.batchIndex <= header.batches.count,
              (stop.batchIndex == header.batches.count) == (stop.operation == .manifest),
              let prior = try journalRead(db, category: "run", id: stop.plan.runID, as: UsagePublicationRun.self),
              prior.plan == stop.plan, prior.storageStop == nil || prior.storageStop == stop else {
            throw UsagePublicationRecovery.damagedJournal
        }
        var updated = prior
        updated.storageStop = stop
        try journalWrite(db, category: "run", id: stop.plan.runID, value: updated)
    }

    func usagePublicationSendHeader(_ link: PublicationEnvelope) throws -> UsagePublicationPlan.Header {
        let db = try db()
        guard let run = try Self.journalRead(db, category: "run", id: link.key.runID, as: UsagePublicationRun.self),
              run.plan == link.key, run.invalidationReason == nil, run.storageStop == nil,
              run.phase == (link.operation == .manifest ? .manifestPending : .writingRecords),
              try Self.isCurrentPublicationClaim(db, run: run) else {
            throw UsageSettlementError.retryInvalidated
        }
        return try Self.journalHeader(db, key: link.key)
    }

    static func invalidatePublication(_ key: UsagePublicationKey, reason: String, in db: SyncDatabase) throws {
        guard var run = try journalRead(db, category: "run", id: key.runID, as: UsagePublicationRun.self),
              run.plan == key else { throw UsagePublicationRecovery.damagedJournal }
        if run.phase == .retired { return }
        run.invalidationReason = run.invalidationReason ?? reason
        try journalWrite(db, category: "run", id: key.runID, value: run)
    }

    package func publicationOwner(_ key: UsagePublicationKey, current: UsagePublicationKey?) throws -> UsagePublicationOwner {
        let db = try db()
        let state = try Self.journalRead(db, category: "run", id: key.runID, as: UsagePublicationRun.self)
        if state?.plan == key {
            if state?.phase == .retired || state?.phase == .adopted { return .retiredPlan }
            return key == current ? .currentPlan : .unknown
        }
        return try terminalUsagePublicationRun(for: key) == nil ? .unknown : .retiredPlan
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
            let retiring = previous.phase != .retired && updated.phase == .retired
                && updated.storageStop == previous.storageStop
            var resumed = previous
            resumed.storageStop = nil
            let resuming = explicitlyResumingStorage && previous.storageStop != nil && updated == resumed
            if !retiring && !resuming {
                guard try Self.isCurrentPublicationClaim(db, run: previous) else {
                    throw UsagePublicationJournalError.invalidTransition
                }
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
        try validateReceipt(receipt, against: plan, index: index)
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

    private static func validateReceipt(_ receipt: UsagePublicationBatchReceipt, against plan: UsagePublicationPlan.Header,
                                        index: Int) throws {
        guard receipt.plan == plan.key, receipt.batchIndex == index, index >= 0, index <= plan.batches.count,
              (index == plan.batches.count) == (receipt.operation == .manifest),
              receipt.targetManifestDigest == plan.manifestDigest,
              receipt.confirmedHead > 0, UsageSummaryInput.isDigest(receipt.confirmedHash)
        else { throw UsagePublicationJournalError.invalidTransition }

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

    // A refresh can retire before adoption. The reader still references the
    // prior manifest, whose plan has moved to the same claim's terminal rows.
    package func referenceFingerprints(for key: UsagePublicationKey, manifest: String) throws -> UsagePublicationFingerprints? {
        if let current = try usagePublicationFingerprints(for: key), current.targetManifestDigest == manifest {
            return current
        }
        let db = try db()
        let ids = try db.all("""
            SELECT id FROM usage_publication_journal WHERE category='terminal' AND id>=? AND id<?
            """, [.text(key.runID + "/"), .text(key.runID + "0")])
        for row in ids {
            guard let id = row[0].text,
                  let run = try Self.journalRead(db, category: "terminal", id: id, as: UsagePublicationRun.self),
                  run.plan.storageID == id else { throw UsagePublicationRecovery.damagedJournal }
            // An older plan keeps only this row.
            guard run.phase == .adopted, let header = try Self.journalRead(db, category: "plan", id: id,
                                                                           as: UsagePublicationPlan.Header.self),
                  header.manifestDigest == manifest else { continue }
            guard let saved = try usagePublicationFingerprints(for: run.plan), saved.targetManifestDigest == manifest else {
                throw UsagePublicationRecovery.damagedJournal
            }
            return saved
        }
        return nil
    }

    /// Kept apart from UsageProjectorRunState.fingerprints. D3 may promote
    /// only the candidate named by the officially adopted manifest.
    package func usagePublicationFingerprints(for key: UsagePublicationKey) throws -> UsagePublicationFingerprints? {
        try checkPublicationIdentity(key)
        return try Self.journalRead(db(), category: "fingerprints", id: key.storageID, as: UsagePublicationFingerprints.self)
    }
}
