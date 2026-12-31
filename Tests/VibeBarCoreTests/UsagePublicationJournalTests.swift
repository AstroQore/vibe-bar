import Foundation
import XCTest
@testable import VibeBarCore

final class UsagePublicationJournalTests: XCTestCase {
    let workspace = "10000000-0000-4000-8000-000000000001"
    let device = "20000000-0000-4000-8000-000000000001"
    let empty = UsagePublicationOwnerMirror(verifiedHead: 0, verifiedHash: nil, records: [])

    private func digest(_ seed: UInt8) -> String { SyncCrypto.b64(Data(repeating: seed, count: 32)) }

    private func run(_ term: UInt8 = 1) -> UsageProjectorRunKey {
        .init(workspace: workspace, device: device, claimDigest: digest(term))
    }

    private func fixtureStore() async throws -> SyncStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        try await store.setMetadata("configuration", .object(["workspace": .string(workspace), "device": .string(device)]))
        return store
    }

    private func plan(timestamp: Int64 = 100, term: UInt8 = 1, mirror: UsagePublicationOwnerMirror? = nil) throws -> UsagePublicationPlan {
        let days = ["2026-01-01", "2026-01-02", "2026-01-03"].map {
            UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: $0, micros: 3, tokens: 10,
                            sources: ["full_snapshot"]).payload
        }
        let state = UsageSummaryState(subject: device, requestDetail: "full").payload
        let manifest: SyncJSON = .object(["schema": .int(1), "id": .string("manifest"),
            "kind": .string("usage_summary_manifest"), "authority_claim": .string(digest(term)),
            "projection_version": .int(1), "pricing_revision": .string("fixture"), "pricing_digest": .string(digest(2)),
            "inputs": .array([]), "unrecoverable_through": .null, "generated_at": .int(timestamp),
            "day_count": .int(3), "state_count": .int(1),
            "summary_digest": .string(try SyncUsageSummary.summaryDigest(days: days, states: [state]))])
        let evidence = UsagePublicationEvidence(createdAt: 101, snapshotNow: 100, inputBases: [:],
            requiredFloorDigest: digest(3), referenceManifestDigest: nil, configurationDigest: digest(4),
            consentGenerations: [:], handoffDigest: digest(5), pricingGeneration: 12, priceConfirmationReference: nil)
        return try .init(key: .init(run: run(term)), evidence: evidence, manifest: manifest, days: days,
                         states: [state], mirror: mirror ?? empty)
    }

    private func fingerprints(_ plan: UsagePublicationPlan) -> UsagePublicationFingerprints {
        .init(targetManifestDigest: plan.manifestDigest, fingerprints: [:], scopeSnapshots: ["scope": [device]])
    }

    private func loaded(_ store: SyncStore, term: UInt8 = 1) async throws -> (UsagePublicationRun, UsagePublicationPlan) {
        switch try await store.usagePublicationJournal(for: run(term)) {
        case let .active(run, plan): return (run, plan)
        default: throw UsagePublicationRecovery.missingPlan
        }
    }

    func testPlanInstallationIsAtomicAndRestartsWithoutRecomputingTargets() async throws {
        let store = try await fixtureStore()
        let plan = try plan()
        let db = try await store.db()
        try db.exec("""
            CREATE TRIGGER fail_install BEFORE INSERT ON usage_publication_journal
            WHEN NEW.category='run' BEGIN SELECT RAISE(ABORT, 'crash'); END;
            """)
        do {
            try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
            XCTFail("Expected interruption")
        } catch {}
        let count = try db.all("SELECT COUNT(*) FROM usage_publication_journal").first?.first?.int
        XCTAssertEqual(count, 0)
        try db.exec("DROP TRIGGER fail_install")
        await store.close()
        if case .idle = try await store.usagePublicationJournal(for: run()) {} else { XCTFail("Expected idle") }
        try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
        await store.close()
        let (state, restored) = try await loaded(store)
        XCTAssertEqual(state.phase, .planned)
        XCTAssertEqual(restored, plan)
        let artifact = try await store.usagePublicationFingerprints(for: restored.key)
        XCTAssertEqual(artifact, fingerprints(plan))
        let reference = try await store.usageProjectorRunState(for: run())
        XCTAssertNil(reference)
    }

    func testResplittingPreservesExactTargetAndDiffUsesCrossTermOwnerMirror() async throws {
        let store = try await fixtureStore()
        let old = try plan()
        let obsolete = UsagePublicationMirrorEntry(id: "day/g/-/codex/2025-01-01", digest: digest(6), head: 4)
        let mirror = UsagePublicationOwnerMirror(verifiedHead: 4, verifiedHash: digest(7),
            records: old.target.map { .init(id: $0.id, digest: $0.digest, head: 4) } + [obsolete])
        try await store.replaceUsagePublicationOwnerMirror(mirror, for: old.key)
        let nextKey = UsagePublicationKey(run: run(2))
        let recovered = try await store.usagePublicationOwnerMirror(for: nextKey)
        XCTAssertEqual(recovered, mirror)
        let repeated = try old.resplit(mirror: mirror, budget: 6500)
        XCTAssertNotEqual(repeated.key.planID, old.key.planID)
        XCTAssertEqual(repeated.manifest, old.manifest)
        XCTAssertEqual(repeated.target, old.target)
        XCTAssertEqual(repeated.evidence, old.evidence)
        XCTAssertEqual(repeated.batches.flatMap { $0 }.map(\.id), [obsolete.id])
        let split = try old.resplit(mirror: empty, budget: 6500)
        XCTAssertGreaterThan(split.batches.count, old.batches.count)
        XCTAssertEqual(split.target, old.target)
        XCTAssertEqual(split.manifestDigest, old.manifestDigest)
        let control = UsagePublicationOwnerMirror(verifiedHead: 1, verifiedHash: digest(7),
            records: [.init(id: "authority/1/\(device)", digest: digest(7), head: 1)])
        let protected = try old.resplit(mirror: control, budget: UsagePublicationPlan.batchLimit)
        XCTAssertEqual(protected.batches, old.batches)
    }

    func testRestartRetainsOutboxAttemptAndReceiptTransactionIsAtomic() async throws {
        let store = try await fixtureStore()
        let plan = try plan()
        try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
        let (before, _) = try await loaded(store)
        var writing = before
        writing.phase = .writingRecords
        try await store.saveUsagePublicationRun(writing, replacing: before)
        // Simulate D2's boundaries with sentinel bytes. D1 never creates a
        // business envelope or runs the 4C sender.
        await store.close()
        let unsigned = try await store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(unsigned.isEmpty)
        let payload = Data([1, 2, 3])
        for attempted in [false, true] {
            let metadata = try SyncJSON.object(["transport_attempted": .bool(attempted)]).encoded()
            try await store.save(.init(collection: SyncCollection.usageSummary, body: payload, plaintext: metadata))
            await store.close()
            let replay = try await store.pending(SyncCollection.usageSummary)
            XCTAssertEqual(replay.first?.body, payload)
            XCTAssertEqual(replay.first?.plaintext, metadata)
        }
        let record = UsagePublicationBatchReceipt(plan: plan.key, batchIndex: 0, operation: .records,
            targetManifestDigest: plan.manifestDigest, confirmedHead: 1, confirmedHash: digest(11))
        var premature = writing
        premature.phase = .manifestPending
        do {
            try await store.saveUsagePublicationRun(premature, replacing: writing)
            XCTFail("Relay acceptance alone is not confirmation")
        } catch UsagePublicationJournalError.invalidTransition {}
        let db = try await store.db()
        XCTAssertThrowsError(try db.transaction {
            try SyncStore.recordUsagePublicationReceipt(record, in: db)
            try db.run("DELETE FROM outbox WHERE collection=?", [.text(SyncCollection.usageSummary)])
            throw UsagePublicationJournalError.invalidTransition
        })
        await store.close()
        let rolledBack = try await store.usagePublicationReceipt(for: plan.key, batch: 0)
        let pending = try await store.pending(SyncCollection.usageSummary)
        XCTAssertNil(rolledBack)
        XCTAssertEqual(pending.first?.body, payload)
        let reopened = try await store.db()
        try reopened.transaction {
            try SyncStore.recordUsagePublicationReceipt(record, in: reopened)
            try reopened.run("DELETE FROM outbox WHERE collection=?", [.text(SyncCollection.usageSummary)])
        }
        await store.close()
        let confirmed = try await store.usagePublicationReceipt(for: plan.key, batch: 0)
        let (unchanged, _) = try await loaded(store)
        XCTAssertEqual(confirmed, record)
        XCTAssertEqual(unchanged.phase, .writingRecords)
        let clearedOutbox = try await store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(clearedOutbox.isEmpty)
        XCTAssertEqual(UsagePublicationAction.select(phase: unchanged.phase, transport: .clear,
            eligibility: .eligible, triggered: true, nextBatchConfirmed: confirmed != nil), .advanceConfirmed)
    }

    func testManifestConfirmationAndAdoptionSurviveSeparateCrashes() async throws {
        let store = try await fixtureStore()
        let plan = try plan()
        try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
        let (original, _) = try await loaded(store)
        let db = try await store.db()
        for index in 0..<plan.batches.count {
            let receipt = UsagePublicationBatchReceipt(plan: plan.key, batchIndex: index, operation: .records,
                targetManifestDigest: plan.manifestDigest, confirmedHead: Int64(index + 1), confirmedHash: digest(10))
            try db.transaction { try SyncStore.recordUsagePublicationReceipt(receipt, in: db) }
        }
        var waitingManifest = original
        waitingManifest.phase = .manifestPending
        try await store.saveUsagePublicationRun(waitingManifest, replacing: original)
        let manifestReceipt = UsagePublicationBatchReceipt(plan: plan.key, batchIndex: plan.batches.count, operation: .manifest,
            targetManifestDigest: plan.manifestDigest, confirmedHead: Int64(plan.batches.count + 1), confirmedHash: digest(11))
        try db.transaction { try SyncStore.recordUsagePublicationReceipt(manifestReceipt, in: db) }
        await store.close()
        let (resumed, _) = try await loaded(store)
        XCTAssertEqual(resumed.phase, .manifestPending)
        let confirmedManifest = try await store.usagePublicationReceipt(for: plan.key, batch: plan.batches.count)
        XCTAssertEqual(UsagePublicationAction.select(phase: resumed.phase, transport: .clear,
            eligibility: .eligible, triggered: true, nextBatchConfirmed: confirmedManifest != nil), .advanceConfirmed)
        var verifying = resumed
        verifying.phase = .verifying
        try await store.saveUsagePublicationRun(verifying, replacing: resumed)
        let payload = try SyncJSON.object(["owner": .string(device), "manifest": SyncJSON.parse(plan.manifest),
            "days": .array(plan.target.filter { $0.id.hasPrefix("day/") }.map { try SyncJSON.parse($0.payload) }),
            "states": .array(plan.target.filter { $0.id.hasPrefix("state/") }.map { try SyncJSON.parse($0.payload) })]).encoded()
        let reloaded = try await store.db()
        XCTAssertThrowsError(try reloaded.transaction {
            try reloaded.run("INSERT INTO usage_summary_accepted VALUES (?,?)", [.text(workspace), .bytes(payload)])
            throw UsagePublicationJournalError.invalidTransition
        })
        var adopted = verifying
        adopted.phase = .adopted
        do {
            try await store.saveUsagePublicationRun(adopted, replacing: verifying)
            XCTFail("A rolled back adoption must not advance the phase")
        } catch UsagePublicationJournalError.invalidTransition {}
        try reloaded.run("INSERT INTO usage_summary_accepted VALUES (?,?)", [.text(workspace), .bytes(payload)])
        await store.close()
        let (afterCrash, _) = try await loaded(store)
        XCTAssertEqual(afterCrash.phase, .verifying)
        try await store.saveUsagePublicationRun(adopted, replacing: afterCrash)
        let (final, _) = try await loaded(store)
        XCTAssertEqual(final.phase, .adopted)

        let refresh = try self.plan(timestamp: 101)
        try await store.installUsagePublicationPlan(refresh, fingerprints: fingerprints(refresh))
        let (pending, _) = try await loaded(store)
        var retired = pending
        retired.phase = .retired
        try await store.saveUsagePublicationRun(retired, replacing: pending)
        await store.close()
        let saved = try await store.referenceFingerprints(for: retired.plan, manifest: plan.manifestDigest)
        XCTAssertEqual(saved, fingerprints(plan))
    }

    func testMissingDamagedAndUnknownVersionPlansRequireRecovery() async throws {
        for expected in [UsagePublicationRecovery.missingPlan, .damagedJournal, .unsupportedVersion(99)] {
            let store = try await fixtureStore()
            let plan = try plan()
            try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
            let db = try await store.db()
            switch expected {
            case .missingPlan:
                try db.run("DELETE FROM usage_publication_journal WHERE category='plan'")
            case .damagedJournal:
                try db.run("UPDATE usage_publication_journal SET body=X'00' WHERE category='plan'")
            case .unsupportedVersion:
                let bytes = Data(#"{"journalVersion":99}"#.utf8)
                let checksum = SyncCrypto.b64(SyncCrypto.sha(bytes))
                try db.run("UPDATE usage_publication_journal SET body=?,digest=? WHERE category='plan'",
                           [.bytes(bytes), .text(checksum)])
            case .wrongIdentity: XCTFail("Test setup")
            }
            await store.close()
            guard case let .recovery(reason) = try await store.usagePublicationJournal(for: run()) else {
                return XCTFail("Expected recovery for \(expected)")
            }
            XCTAssertEqual(reason, expected)
            let replacement = try self.plan()
            do {
                try await store.installUsagePublicationPlan(replacement, fingerprints: fingerprints(replacement))
                XCTFail("Existing evidence must not be overwritten")
            } catch let reason as UsagePublicationRecovery { XCTAssertEqual(reason, expected) }
        }
    }
}

extension UsagePublicationJournalTests {
    func testExistingSyncSchemaOpensAdditivelyAndRetiredPlanNeverRestarts() async throws {
        let store = try await fixtureStore()
        let inherited = UsageProjectorRunState(inheritance: .inherited)
        try await store.saveUsageProjectorRunState(inherited, for: run())
        let db = try await store.db()
        try db.exec("DROP TABLE usage_publication_journal")
        await store.close()
        if case .idle = try await store.usagePublicationJournal(for: run()) {} else { XCTFail("Expected additive upgrade") }
        let restored = try await store.usageProjectorRunState(for: run())
        XCTAssertEqual(restored, inherited)
        let plan = try plan()
        try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
        let (current, _) = try await loaded(store)
        var retired = current
        retired.phase = .retired
        retired.storageStop = .init(plan: plan.key, batchIndex: 0, operation: .records, refusedHead: 1, reason: "507")
        try await store.saveUsagePublicationRun(retired, replacing: current)
        await store.close()
        let (saved, _) = try await loaded(store)
        XCTAssertEqual(saved.storageStop, retired.storageStop)
        XCTAssertEqual(UsagePublicationTransport.derive(pending: (.control, .records), stop: saved.storageStop),
                       .unresolved(.control, .records))
        do {
            try await store.saveUsagePublicationRun(current, replacing: saved, explicitlyResumingStorage: true)
            XCTFail("A retired plan is terminal")
        } catch UsagePublicationJournalError.invalidTransition {}
        var resumed = saved
        resumed.storageStop = nil
        do {
            try await store.saveUsagePublicationRun(resumed, replacing: saved)
            XCTFail("A storage stop needs explicit resume")
        } catch UsagePublicationJournalError.invalidTransition {}
        try await store.saveUsagePublicationRun(resumed, replacing: saved, explicitlyResumingStorage: true)
        let replacement = try plan.resplit(mirror: empty, budget: 6500)
        try await store.installUsagePublicationPlan(replacement, fingerprints: fingerprints(replacement))
        let terminal = try await store.terminalUsagePublicationRun(for: plan.key)
        XCTAssertEqual(terminal?.phase, .retired)
    }
}

extension UsagePublicationJournalTests {
    func testDamagedAndUnsupportedCurrentClaimRequireRecoveryButKeepRetirementAndResume() async throws {
        for version in [1, 2] {
            let store = try await fixtureStore()
            let plan = try plan()
            try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
            let (run, _) = try await loaded(store)
            var stopped = run
            stopped.storageStop = .init(plan: plan.key, batchIndex: 0, operation: .records, refusedHead: 1, reason: "507")
            try await store.saveUsagePublicationRun(stopped, replacing: run)
            let db = try await store.db()
            let body = Data("{\"journalVersion\":\(version),\"digest\":\"invalid\"}".utf8)
            try db.run("UPDATE usage_publication_journal SET body=?,digest=? WHERE category='current-claim'",
                       [.bytes(body), .text(SyncCrypto.b64(SyncCrypto.sha(body)))])
            guard case let .recovery(error) = try await store.usagePublicationJournal(for: self.run()) else {
                return XCTFail("The current-claim marker must be checked during recovery")
            }
            XCTAssertEqual(error, version == 1 ? .damagedJournal : .unsupportedVersion(version))
            var retired = stopped
            retired.phase = .retired
            try await store.saveUsagePublicationRun(retired, replacing: stopped)
            var resumed = retired
            resumed.storageStop = nil
            try await store.saveUsagePublicationRun(resumed, replacing: retired, explicitlyResumingStorage: true)
            let stop = try await store.usagePublicationStorageStop(for: plan.key)
            XCTAssertNil(stop)
        }
    }

    func testMissingRunPointerWithPersistedPlanRequiresRecovery() async throws {
        let store = try await fixtureStore()
        let plan = try plan()
        try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
        let db = try await store.db()
        try db.run("DELETE FROM usage_publication_journal WHERE category='run'")
        await store.close()
        guard case .recovery(.damagedJournal) = try await store.usagePublicationJournal(for: run()) else {
            return XCTFail("An orphaned plan is evidence of journal loss")
        }
        let newTarget = try self.plan()
        do {
            try await store.installUsagePublicationPlan(newTarget, fingerprints: fingerprints(newTarget))
            XCTFail("Expected orphan plan recovery")
        } catch UsagePublicationRecovery.damagedJournal {}
    }
}

extension UsagePublicationJournalTests {
    private func receipt(_ plan: UsagePublicationPlan, _ index: Int) -> UsagePublicationBatchReceipt {
        .init(plan: plan.key, batchIndex: index, operation: index == plan.batches.count ? .manifest : .records,
              targetManifestDigest: plan.manifestDigest, confirmedHead: Int64(index + 1), confirmedHash: digest(9))
    }

    func testJournalCapacityDoesNotBlockSettlementAndRejectsResplitAtomically() async throws {
        let store = try await fixtureStore()
        let plan = try plan()
        try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
        let (initial, _) = try await loaded(store)
        let db = try await store.db()
        // Shadow only this connection's journal so the exact capacity
        // fixture does not write hundreds of MiB to disk or WAL.
        try db.exec("""
            PRAGMA temp_store=MEMORY;
            CREATE TEMP TABLE usage_publication_journal (
                category TEXT NOT NULL, id TEXT NOT NULL, body BLOB NOT NULL, digest TEXT NOT NULL,
                PRIMARY KEY(category, id)
            ) WITHOUT ROWID;
            INSERT INTO temp.usage_publication_journal SELECT * FROM main.usage_publication_journal;
            """)
        let used = try XCTUnwrap(db.all("""
            SELECT SUM(LENGTH(body)) FROM usage_publication_journal
            WHERE category IN ('plan','target','fingerprints','mirror')
            """).first?.first?.int)
        try db.run("INSERT INTO usage_publication_journal VALUES ('target','capacity-fixture',zeroblob(?),'fixture')",
                   [.int(256 * 1024 * 1024 - used)])
        var writing = initial
        writing.phase = .writingRecords
        try await store.saveUsagePublicationRun(writing, replacing: initial)
        try db.transaction { try SyncStore.recordUsagePublicationReceipt(receipt(plan, 0), in: db) }
        var stopped = writing
        stopped.storageStop = .init(plan: plan.key, batchIndex: 0, operation: .records, refusedHead: 2, reason: "507")
        try await store.saveUsagePublicationRun(stopped, replacing: writing)
        var retired = stopped
        retired.phase = .retired
        try await store.saveUsagePublicationRun(retired, replacing: stopped)
        var resumed = retired
        resumed.storageStop = nil
        try await store.saveUsagePublicationRun(resumed, replacing: retired, explicitlyResumingStorage: true)
        let copy = try plan.resplit(mirror: empty, budget: 6500)
        do {
            try await store.installUsagePublicationPlan(copy, fingerprints: fingerprints(copy))
            XCTFail("A second target must fit the journal cap")
        } catch UsagePublicationJournalError.capacity {}
        let (restored, original) = try await loaded(store)
        XCTAssertEqual(restored, resumed)
        XCTAssertEqual(original, plan)
        let recorded = try await store.usagePublicationReceipt(for: plan.key, batch: 0)
        XCTAssertEqual(recorded, receipt(plan, 0))
        let orphan = try db.all("SELECT 1 FROM usage_publication_journal WHERE category='plan' AND id=?", [.text(planID(copy.key))])
        XCTAssertTrue(orphan.isEmpty)
    }

    private func planID(_ key: UsagePublicationKey) -> String {
        "\(key.workspace)/\(key.device)/\(key.claimDigest)/\(key.planID.uuidString.lowercased())"
    }

    func testTargetAndPayloadByteBoundaries() throws {
        XCTAssertNoThrow(try UsagePublicationPlan.validateTargetByteCount(128 * 1024 * 1024))
        XCTAssertThrowsError(try UsagePublicationPlan.validateTargetByteCount(128 * 1024 * 1024 + 1))
        let state = UsageSummaryState(subject: device, requestDetail: "full").payload.setting("fixture", .string(""))
        let padding = 32 * 1024 - (try state.encoded().count)
        let exact = state.setting("fixture", .string(String(repeating: "a", count: padding)))
        XCTAssertEqual(try UsagePublicationRecord(exact).payload.count, 32 * 1024)
        let excessive = state.setting("fixture", .string(String(repeating: "a", count: padding + 1)))
        XCTAssertThrowsError(try UsagePublicationRecord(excessive))
    }

    func testRecoveryRejectsBrokenRunFingerprintAndRequiredReceiptRows() async throws {
        for category in ["run", "fingerprints", "missingRecords", "brokenManifest", "missingManifest"] {
            let store = try await fixtureStore()
            let plan = try plan()
            try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
            let (original, _) = try await loaded(store)
            let db = try await store.db()
            for index in plan.batches.indices {
                try db.transaction { try SyncStore.recordUsagePublicationReceipt(receipt(plan, index), in: db) }
            }
            var manifest = original
            manifest.phase = .manifestPending
            try await store.saveUsagePublicationRun(manifest, replacing: original)
            if category == "brokenManifest" || category == "missingManifest" {
                try db.transaction { try SyncStore.recordUsagePublicationReceipt(receipt(plan, plan.batches.count), in: db) }
                var verifying = manifest
                verifying.phase = .verifying
                try await store.saveUsagePublicationRun(verifying, replacing: manifest)
                let id = planID(plan.key) + "/\(plan.batches.count)"
                let sql = category == "brokenManifest"
                    ? "UPDATE usage_publication_journal SET body=X'00' WHERE category='receipt' AND id=?"
                    : "DELETE FROM usage_publication_journal WHERE category='receipt' AND id=?"
                try db.run(sql, [.text(id)])
            } else if category == "run" {
                try db.run("UPDATE usage_publication_journal SET body=X'00' WHERE category='run'")
            } else {
                let deleted = category == "missingRecords" ? "receipt" : category
                try db.run("DELETE FROM usage_publication_journal WHERE category=?", [.text(deleted)])
            }
            await store.close()
            guard case .recovery(.damagedJournal) = try await store.usagePublicationJournal(for: run()) else {
                return XCTFail("Expected recovery for \(category)")
            }
        }
    }

    func testUnknownAuxiliaryVersionsAndOrphanedEvidenceAreRejected() async throws {
        let store = try await fixtureStore()
        let plan = try plan()
        try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
        let db = try await store.db()
        let bytes = Data(#"{"journalVersion":99}"#.utf8)
        let checksum = SyncCrypto.b64(SyncCrypto.sha(bytes))
        for (category, id) in [("receipt", planID(plan.key) + "/0"),
                               ("mirror", workspace + "/" + device + "/usage-summary"),
                               ("terminal", planID(plan.key)), ("fingerprints", planID(plan.key))] {
            try db.run("INSERT OR REPLACE INTO usage_publication_journal VALUES (?,?,?,?)",
                       [.text(category), .text(id), .bytes(bytes), .text(checksum)])
            do {
                switch category {
                case "receipt": _ = try await store.usagePublicationReceipt(for: plan.key, batch: 0)
                case "mirror": _ = try await store.usagePublicationOwnerMirror(for: plan.key)
                case "terminal": _ = try await store.terminalUsagePublicationRun(for: plan.key)
                default: _ = try await store.usagePublicationFingerprints(for: plan.key)
                }
                XCTFail("Expected version error for \(category)")
            } catch UsagePublicationRecovery.unsupportedVersion(99) {}
        }
        try db.run("DELETE FROM usage_publication_journal WHERE category IN ('run','plan','target')")
        guard case .recovery(.damagedJournal) = try await store.usagePublicationJournal(for: run()) else {
            return XCTFail("Remaining receipts and fingerprints must prevent idle")
        }
    }

    func testCrossClaimInstallRequiresSettledOldRunAndStorageResume() async throws {
        let store = try await fixtureStore()
        let old = try plan()
        let next = try plan(term: 2)
        try await store.installUsagePublicationPlan(old, fingerprints: fingerprints(old))
        let db = try await store.db()
        try db.run("DELETE FROM usage_publication_journal WHERE category='current-claim'")
        func rejectInstall() async throws {
            do {
                try await store.installUsagePublicationPlan(next, fingerprints: fingerprints(next))
                XCTFail("The owner has unresolved publication state")
            } catch UsagePublicationJournalError.invalidTransition {}
        }
        try await rejectInstall()
        let (current, _) = try await loaded(store)
        var retired = current
        retired.phase = .retired
        retired.storageStop = .init(plan: old.key, batchIndex: 0, operation: .records, refusedHead: 1, reason: "507")
        try await store.saveUsagePublicationRun(retired, replacing: current)
        let stop = try await store.usagePublicationStorageStop(for: next.key)
        XCTAssertEqual(stop, retired.storageStop)
        try await rejectInstall()
        var resumed = retired
        resumed.storageStop = nil
        try await store.saveUsagePublicationRun(resumed, replacing: retired, explicitlyResumingStorage: true)
        try await store.save(.init(collection: SyncCollection.usageSummary, body: Data([1]), plaintext: Data([2])))
        try await rejectInstall()
        try db.run("DELETE FROM outbox")
        try await store.installUsagePublicationPlan(next, fingerprints: fingerprints(next))
        do {
            try await store.installUsagePublicationPlan(old, fingerprints: fingerprints(old))
            XCTFail("A retired plan cannot be reinstalled")
        } catch UsagePublicationJournalError.invalidTransition {}
    }

    func testNewClaimCannotBypassOrphanedEvidenceFromOldClaim() async throws {
        let store = try await fixtureStore()
        let old = try plan()
        let next = try plan(term: 2)
        try await store.installUsagePublicationPlan(old, fingerprints: fingerprints(old))
        let db = try await store.db()
        try db.run("DELETE FROM usage_publication_journal WHERE category IN ('run','plan','target')")
        guard case .recovery(.damagedJournal) = try await store.usagePublicationJournal(for: run(2)) else {
            return XCTFail("A new claim must detect orphaned evidence from the same owner")
        }
        do {
            try await store.installUsagePublicationPlan(next, fingerprints: fingerprints(next))
            XCTFail("Orphaned evidence must be recovered before installation")
        } catch UsagePublicationRecovery.damagedJournal {}
    }

    func testSupersededClaimCannotSetStorageStop() async throws {
        let store = try await fixtureStore()
        let old = try plan()
        let next = try plan(term: 2)
        try await store.installUsagePublicationPlan(old, fingerprints: fingerprints(old))
        let (planned, _) = try await loaded(store)
        var retired = planned
        retired.phase = .retired
        try await store.saveUsagePublicationRun(retired, replacing: planned)
        try await store.installUsagePublicationPlan(next, fingerprints: fingerprints(next))
        await store.close()

        var stopped = retired
        stopped.storageStop = .init(plan: old.key, batchIndex: 0, operation: .records, refusedHead: 1, reason: "507")
        do {
            try await store.saveUsagePublicationRun(stopped, replacing: retired)
            XCTFail("A superseded claim must not stop the owner stream")
        } catch UsagePublicationJournalError.invalidTransition {}
        let stop = try await store.usagePublicationStorageStop(for: next.key)
        XCTAssertNil(stop)
        let (saved, _) = try await loaded(store)
        XCTAssertEqual(saved, retired)

        let (current, _) = try await loaded(store, term: 2)
        var currentStopped = current
        currentStopped.phase = .retired
        currentStopped.storageStop = .init(plan: next.key, batchIndex: 0, operation: .records, refusedHead: 2, reason: "507")
        try await store.saveUsagePublicationRun(currentStopped, replacing: current)
        let currentStop = try await store.usagePublicationStorageStop(for: next.key)
        XCTAssertEqual(currentStop, currentStopped.storageStop)
        var resumed = currentStopped
        resumed.storageStop = nil
        try await store.saveUsagePublicationRun(resumed, replacing: currentStopped, explicitlyResumingStorage: true)

        let oldReplacement = try old.resplit(mirror: empty, budget: 6500)
        do {
            try await store.installUsagePublicationPlan(oldReplacement, fingerprints: fingerprints(oldReplacement))
            XCTFail("A replacement plan must not reactivate a superseded claim")
        } catch UsagePublicationJournalError.invalidTransition {}
    }

    func testSupersededClaimCanOnlyRetireAndPreservesStorageStop() async throws {
        let store = try await fixtureStore()
        let old = try plan()
        let next = try plan(term: 2)
        try await store.installUsagePublicationPlan(old, fingerprints: fingerprints(old))
        let (planned, _) = try await loaded(store)
        var retired = planned
        retired.phase = .retired
        try await store.saveUsagePublicationRun(retired, replacing: planned)
        try await store.installUsagePublicationPlan(next, fingerprints: fingerprints(next))

        // Installation normally requires a settled old run. Seed an unfinished
        // historical row to exercise retirement directly at the journal boundary.
        var unfinished = planned
        unfinished.storageStop = .init(plan: old.key, batchIndex: 0, operation: .records, refusedHead: 1, reason: "507")
        let body = try JSONEncoder().encode(unfinished)
        let db = try await store.db()
        try db.run("UPDATE usage_publication_journal SET body=?,digest=? WHERE category='run' AND id=?",
                   [.bytes(body), .text(SyncCrypto.b64(SyncCrypto.sha(body))), .text("\(workspace)/\(device)/\(old.key.claimDigest)")])

        var advanced = unfinished
        advanced.phase = .writingRecords
        do {
            try await store.saveUsagePublicationRun(advanced, replacing: unfinished)
            XCTFail("A superseded run must not advance publication")
        } catch UsagePublicationJournalError.invalidTransition {}
        do {
            try await store.saveUsagePublicationRun(retired, replacing: unfinished, explicitlyResumingStorage: true)
            XCTFail("Retirement must preserve the superseded run's storage stop")
        } catch UsagePublicationJournalError.invalidTransition {}

        retired.storageStop = unfinished.storageStop
        try await store.saveUsagePublicationRun(retired, replacing: unfinished)
        let (saved, _) = try await loaded(store)
        XCTAssertEqual(saved, retired)
    }

    func testFirstInstallChecksOutboxAndTerminalPreventsReinstallAfterReclamation() async throws {
        let store = try await fixtureStore()
        let first = try plan()
        try await store.save(.init(collection: SyncCollection.usageSummary, body: Data([1]), plaintext: Data([2])))
        do {
            try await store.installUsagePublicationPlan(first, fingerprints: fingerprints(first))
            XCTFail("First install must honor the outbox")
        } catch UsagePublicationJournalError.invalidTransition {}
        let db = try await store.db()
        try db.run("DELETE FROM outbox")
        try await store.installUsagePublicationPlan(first, fingerprints: fingerprints(first))
        let (initial, _) = try await loaded(store)
        var retired = initial
        retired.phase = .retired
        try await store.saveUsagePublicationRun(retired, replacing: initial)
        do {
            try await store.installUsagePublicationPlan(first, fingerprints: fingerprints(first))
            XCTFail("Retired is not a successful idempotent install")
        } catch UsagePublicationJournalError.invalidTransition {}
        let replacement = try first.resplit(mirror: empty, budget: 6500)
        try await store.installUsagePublicationPlan(replacement, fingerprints: fingerprints(replacement))
        let (active, _) = try await loaded(store)
        var ended = active
        ended.phase = .retired
        try await store.saveUsagePublicationRun(ended, replacing: active)
        try db.run("DELETE FROM usage_publication_journal WHERE category='plan' AND id=?", [.text(planID(first.key))])
        do {
            try await store.installUsagePublicationPlan(first, fingerprints: fingerprints(first))
            XCTFail("The terminal index prevents reinstallation after plan reclamation")
        } catch UsagePublicationJournalError.invalidTransition {}
    }

    func testMirrorWatermarkAndPlanEvidence() async throws {
        let store = try await fixtureStore()
        let original = try plan()
        let mirror = UsagePublicationOwnerMirror(verifiedHead: 5, verifiedHash: digest(8),
            records: original.target.map { .init(id: $0.id, digest: $0.digest, head: 4) })
        try await store.replaceUsagePublicationOwnerMirror(mirror, for: original.key)
        let replacement = try original.resplit(mirror: mirror, budget: 6500)
        XCTAssertEqual(replacement.header.mirrorVerifiedHead, 5)
        XCTAssertEqual(replacement.header.mirrorVerifiedHash, digest(8))
        XCTAssertEqual(replacement.header.mirrorDigest, try mirror.evidenceDigest())
        let reordered = UsagePublicationOwnerMirror(verifiedHead: 5, verifiedHash: digest(8), records: Array(mirror.records.reversed()))
        XCTAssertEqual(try reordered.evidenceDigest(), try mirror.evidenceDigest())
        do {
            try await store.replaceUsagePublicationOwnerMirror(empty, for: original.key)
            XCTFail("A verified owner head may never move backwards")
        } catch UsagePublicationJournalError.invalidTarget {}
    }

    func testReadingOneBatchDoesNotLoadAnotherBatchPayload() async throws {
        let store = try await fixtureStore()
        let original = try plan()
        let plan = try original.resplit(mirror: empty, budget: 6500)
        XCTAssertGreaterThan(plan.batches.count, 1)
        try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
        let laterID = try XCTUnwrap(plan.batches.last?.first?.id)
        let db = try await store.db()
        try db.run("UPDATE usage_publication_journal SET body=X'00' WHERE category='target-record' AND id LIKE ?",
                   [.text("%/" + laterID)])
        let first = try await store.usagePublicationBatch(plan.header, index: 0)
        XCTAssertEqual(first.map(\.identifier), plan.batches[0].map(\.id))
        do {
            _ = try await store.usagePublicationBatch(plan.header, index: plan.batches.count - 1)
            XCTFail("The damaged batch must require recovery before signing")
        } catch UsagePublicationRecovery.damagedJournal {}
    }

    func testReceiptAndPhaseCASDoNotLoadTargetAndRecoveredReceiptOnlyAdvances() async throws {
        let store = try await fixtureStore()
        let plan = try plan()
        try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
        let (initial, _) = try await loaded(store)
        let db = try await store.db()
        try db.run("UPDATE usage_publication_journal SET body=X'00' WHERE category='target'")
        for index in plan.batches.indices {
            try db.transaction { try SyncStore.recordUsagePublicationReceipt(receipt(plan, index), in: db) }
        }
        var manifest = initial
        manifest.phase = .manifestPending
        try await store.saveUsagePublicationRun(manifest, replacing: initial)
        try db.transaction { try SyncStore.recordUsagePublicationReceipt(receipt(plan, plan.batches.count), in: db) }
        await store.close()
        let receiptAfterRestart = try await store.usagePublicationReceipt(for: plan.key, batch: plan.batches.count)
        XCTAssertNotNil(receiptAfterRestart)
        XCTAssertEqual(UsagePublicationAction.select(phase: .manifestPending, transport: .clear,
            eligibility: .eligible, triggered: true, nextBatchConfirmed: receiptAfterRestart != nil), .advanceConfirmed)
        guard case .recovery(.damagedJournal) = try await store.usagePublicationJournal(for: run()) else {
            return XCTFail("Full restoration, unlike the receipt hot path, validates the target")
        }
    }
}

extension UsagePublicationJournalTests {
    /// Installs a plan and leaves it finished, as adopted when `accepted`.
    private func publish(_ plan: UsagePublicationPlan, in store: SyncStore, accepted: Bool = true) async throws {
        try await store.reclaimFinishedUsagePublications(for: plan.key)
        try await store.installUsagePublicationPlan(plan, fingerprints: fingerprints(plan))
        var (run, _) = try await loaded(store)
        func advance(_ phase: UsagePublicationPhase) async throws {
            var next = run
            next.phase = phase
            try await store.saveUsagePublicationRun(next, replacing: run)
            run = next
        }
        guard accepted else { return try await advance(.retired) }
        let db = try await store.db()
        for index in 0...plan.batches.count {
            let receipt = UsagePublicationBatchReceipt(plan: plan.key, batchIndex: index,
                operation: index == plan.batches.count ? .manifest : .records, targetManifestDigest: plan.manifestDigest,
                confirmedHead: Int64(index + 1), confirmedHash: digest(10))
            if index == plan.batches.count { try await advance(.manifestPending) }
            try db.transaction { try SyncStore.recordUsagePublicationReceipt(receipt, in: db) }
        }
        try await advance(.verifying)
        let payload = try SyncJSON.object(["owner": .string(device), "manifest": SyncJSON.parse(plan.manifest),
            "days": .array(plan.target.filter { $0.id.hasPrefix("day/") }.map { try SyncJSON.parse($0.payload) }),
            "states": .array(plan.target.filter { $0.id.hasPrefix("state/") }.map { try SyncJSON.parse($0.payload) })]).encoded()
        try db.run("INSERT OR REPLACE INTO usage_summary_accepted VALUES (?,?)", [.text(workspace), .bytes(payload)])
        try await advance(.adopted)
    }

    private func rows(_ category: String, in store: SyncStore) async throws -> Int64 {
        try await store.db().all("SELECT COUNT(*) FROM usage_publication_journal WHERE category=?", [.text(category)])
            .first?.first?.int ?? 0
    }

    func testFinishedPublicationsKeepOnlyWhatTheNextRefreshReads() async throws {
        let store = try await fixtureStore()
        var plans: [UsagePublicationPlan] = []
        for step in 0..<6 {
            let next = try plan(timestamp: Int64(100 + step))
            // The fifth is given up, so the fourth stays the accepted one.
            try await publish(next, in: store, accepted: step != 4)
            plans.append(next)
            let targets = try await rows("target", in: store)
            let records = try await rows("target-record", in: store)
            let headers = try await rows("plan", in: store)
            let saved = try await rows("fingerprints", in: store)
            let terminal = try await rows("terminal", in: store)
            // The plan just replaced waits for the next round.
            XCTAssertLessThanOrEqual(targets, 2)
            XCTAssertLessThanOrEqual(records, Int64(2 * next.target.count))
            XCTAssertLessThanOrEqual(headers, 3)
            XCTAssertEqual(saved, headers)
            XCTAssertEqual(terminal, Int64(step))
            if step == 4 {
                let reference = try await store.referenceFingerprints(for: next.key, manifest: plans[3].manifestDigest)
                XCTAssertEqual(reference, fingerprints(plans[3]))
            }
        }
        let forgotten = try await store.referenceFingerprints(for: plans[5].key, manifest: plans[0].manifestDigest)
        XCTAssertNil(forgotten)
        let owner = try await store.publicationOwner(plans[0].key, current: plans[5].key)
        XCTAssertEqual(owner, .retiredPlan)
        do {
            try await store.installUsagePublicationPlan(plans[0], fingerprints: fingerprints(plans[0]))
            XCTFail("A reclaimed plan must not install again")
        } catch UsagePublicationJournalError.invalidTransition {}
        let (run, current) = try await loaded(store)
        XCTAssertEqual(run.phase, .adopted)
        XCTAssertEqual(current, plans[5])
    }

    func testFullJournalRecoversOverRetriesAndMakesRoomForTheMirror() async throws {
        let store = try await fixtureStore()
        let current = try plan()
        try await publish(current, in: store)
        let db = try await store.db()
        try db.exec("""
            PRAGMA temp_store=MEMORY;
            CREATE TEMP TABLE usage_publication_journal (
                category TEXT NOT NULL, id TEXT NOT NULL, body BLOB NOT NULL, digest TEXT NOT NULL,
                PRIMARY KEY(category, id)
            ) WITHOUT ROWID;
            INSERT INTO temp.usage_publication_journal SELECT * FROM main.usage_publication_journal;
            """)
        // Builds before the cleanup kept every finished plan in full. Twenty of
        // them need three rounds. The accepted one is among the finished.
        let next = try plan(timestamp: 101)
        try await store.installUsagePublicationPlan(next, fingerprints: fingerprints(next))
        let (pending, _) = try await loaded(store)
        var retired = pending
        retired.phase = .retired
        try await store.saveUsagePublicationRun(retired, replacing: pending)
        func bulk() throws -> Int64 {
            try db.all("""
                SELECT SUM(LENGTH(body)) FROM usage_publication_journal
                WHERE category IN ('plan','target','target-record','fingerprints','mirror')
                """).first?.first?.int ?? 0
        }
        let header = try JSONEncoder().encode(next.header)
        let retiredRun = try JSONEncoder().encode(retired)
        func hash(_ body: Data) -> String { SyncCrypto.b64(SyncCrypto.sha(body)) }
        let share = try (256 * 1024 * 1024 - bulk()) / 20 - Int64(header.count)
        for step in 0..<20 {
            let old = try plan(timestamp: 102)
            let id = planID(old.key)
            let terminal = Data(String(decoding: retiredRun, as: UTF8.self)
                .replacingOccurrences(of: next.key.planID.uuidString, with: old.key.planID.uuidString).utf8)
            try db.run("INSERT INTO usage_publication_journal VALUES ('terminal',?,?,?)",
                       [.text(id), .bytes(terminal), .text(hash(terminal))])
            // One damaged header must not stop the cleanup, and is not deleted.
            try db.run("INSERT INTO usage_publication_journal VALUES ('plan',?,?,?)",
                       [.text(id), .bytes(header), .text(step == 0 ? "damaged" : hash(header))])
            try db.run("INSERT INTO usage_publication_journal VALUES ('target-record',?,zeroblob(?),'old')",
                       [.text(id + "/day/old"), .int(share)])
        }
        let mirror = UsagePublicationOwnerMirror(verifiedHead: 9, verifiedHash: digest(9),
            records: [.init(id: next.target[0].id, digest: digest(8), head: 9)])
        do {
            try await store.replaceUsagePublicationOwnerMirror(mirror, for: next.key)
            XCTFail("The journal is full")
        } catch UsagePublicationJournalError.capacity {}
        var left: [Int64] = []
        for _ in 0..<3 {
            try await store.reclaimFinishedUsagePublications(for: next.key)
            left.append(try bulk())
            try await store.replaceUsagePublicationOwnerMirror(mirror, for: next.key)
        }
        XCTAssertGreaterThan(left[0], left[1])
        XCTAssertGreaterThan(left[1], left[2])
        XCTAssertLessThan(left[2], 1024 * 1024)
        let damaged = try db.all("SELECT id FROM usage_publication_journal WHERE category='plan' AND digest='damaged'")
        XCTAssertEqual(damaged.count, 1)
        try db.run("DELETE FROM usage_publication_journal WHERE digest='damaged'")
        let kept = try await store.referenceFingerprints(for: next.key, manifest: current.manifestDigest)
        XCTAssertEqual(kept, fingerprints(current))
        let last = try plan(timestamp: 103)
        try await store.installUsagePublicationPlan(last, fingerprints: fingerprints(last))
        let (run, _) = try await loaded(store)
        XCTAssertEqual(run.phase, .planned)
    }
}
