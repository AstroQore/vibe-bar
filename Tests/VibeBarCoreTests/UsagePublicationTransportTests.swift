import Synchronization
import Foundation
import SQLite3
import XCTest
@testable import VibeBarCore
@testable import VibeBarSyncKit

final class UsagePublicationTransportTests: XCTestCase {
    private typealias Model = UsagePublicationReferenceModel
    private let now: Int64 = 1_798_000_000

    func testRestartAfterLostReceiptDoesNotResubmit() async throws {
        try await exercise(.loseReceipt, expected: .settleAndMayRetry, modelEvent: .timeoutAfterAcceptance)
    }

    func testRestartAfterStorageRefusalKeepsStopAndOtherCollectionsProgress() async throws {
        try await exercise(.storage, expected: .waitForStorageResume, modelEvent: .definite507)
    }

    func testRestartAfterUnauthorizedRetriesIdenticalEnvelope() async throws {
        try await exercise(.unauthorized, expected: .settleAndMayRetry, modelEvent: .timeoutBeforeAcceptance)
    }

    func testRestartAfterVerifiedHeadConflictRetiresDisplacedPlan() async throws {
        try await exercise(.conflict, expected: .retire, modelEvent: .displaced)
    }

    func testRestartAfterNetworkFailureRetriesIdenticalEnvelope() async throws {
        try await exercise(.network, expected: .settleAndMayRetry, modelEvent: .timeoutBeforeAcceptance)
    }

    func testRelayDuplicateReceiptAcknowledgesOnlyOnce() async throws {
        try await exercise(.duplicate, expected: .advanceConfirmed, modelEvent: .relayAccept)
    }

    private func exercise(_ fault: Fault, expected: UsagePublicationAction, modelEvent: Model.Event) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer {
            relay.kill()
            try? FileManager.default.removeItem(at: root)
        }
        let transport = FaultTransport()
        let vault = DeviceSyncTestVault()
        let directory = root.appendingPathComponent("publisher")
        let engine = makeEngine(directory, vault: vault, transport: transport)
        let draft = try await engine.prepareBootstrap()
        try await engine.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        try await engine.debugEnableLegacyUsage()
        guard case let .ready(claim) = try await engine.prepareUsageClaim(now: now) else {
            return XCTFail("Expected an initial claim")
        }
        let key = try await engine.commitUsageClaim(claim)
        let usageScope = SyncScope(workspace: key.workspace, collection: SyncCollection.usage, owner: key.device)
        var inputs: [SyncHead] = []
        if fault == .network {
            try await engine.submit(collection: SyncCollection.usage, changes: [nativeUsage()])
            let native = try await engine.store.head(usageScope, phase: .writer)
            inputs = [try XCTUnwrap(native)]
        }
        let mirror = try await engine.rebuildUsagePublicationOwnerMirror(key)
        let plan = try makePlan(key, mirror: mirror, inputs: inputs)
        XCTAssertTrue(mirror.records.isEmpty)
        try await engine.store.installUsagePublicationPlan(plan, fingerprints: .init(
            targetManifestDigest: plan.manifestDigest, fingerprints: [:], scopeSnapshots: [:]))
        let prepare = try await engine.stepUsagePublication(key)
        XCTAssertEqual(prepare, .prepareRecords)

        let context = try await engine.member()
        let scope = SyncScope(workspace: key.workspace, collection: SyncCollection.usageSummary, owner: key.device)
        let base = try await engine.store.head(scope, phase: .writer)?.number ?? 0

        var competitor: Data?
        if fault == .conflict {
            let day = dayPayload("2026-01-02")
            let work = DeviceSyncEngine.plaintext([.init(identifier: try XCTUnwrap(day["id"]?.text), payload: day)],
                                                 reset: false, complete: true)
            competitor = try await engine.makeCommit(SyncCollection.usageSummary, work: work,
                authorizeUsageAuthority: .projector(key)).body
        }
        if fault == .storage { try constrainRelay(root, workspace: context.workspace, stopped: true) }
        await transport.arm(fault, competitor: competitor)
        do {
            let action = try await engine.stepUsagePublication(key)
            XCTAssertEqual(fault, .duplicate)
            XCTAssertEqual(action, .writeRecords)
        } catch SyncRelayError.storagePressure {
            XCTAssertEqual(fault, .storage)
        } catch SyncRelayError.unauthorized {
            XCTAssertEqual(fault, .unauthorized)
        } catch SyncRelayError.unavailable {
            XCTAssertEqual(fault, .network)
        } catch is CancellationError {
            XCTAssertEqual(fault, .loseReceipt)
        } catch let error as SyncProtocolError where error.code == "usage_claim_restart_required" {
            XCTAssertEqual(fault, .conflict)
        }
        if fault == .storage { try constrainRelay(root, workspace: context.workspace, stopped: false) }
        let preRestart = try await engine.store.pending(SyncCollection.usageSummary).first
        let initialRequest = await transport.sent.first
        let initialBody = try XCTUnwrap(initialRequest)
        if let preRestart { XCTAssertEqual(preRestart.body, initialBody) }
        if fault == .network {
            let edit = nativeUsage(tokens: 4)
            try await engine.submit(collection: SyncCollection.usage, changes: [edit])
            try await engine.catchUp()
            let usage = try await engine.store.visible(owner: key.device, collection: SyncCollection.usage)
            XCTAssertEqual(usage, [try XCTUnwrap(edit.payload)])
            let visible = try await engine.store.head(usageScope, phase: .visible)
            XCTAssertEqual(visible?.number, 2)
            let stillPending = try await engine.store.pending(SyncCollection.usageSummary)
            XCTAssertEqual(stillPending.first?.body, initialBody)
        }
        await engine.stop()

        let restarted = makeEngine(directory, vault: vault, transport: transport)
        try await restarted.debugEnableLegacyUsage()
        let selected = try await restarted.stepUsagePublication(key, execute: false)
        var reference = Model.State()
        let events: [Model.Event] = [.plan, .advance, .prepareBatch, .persistSigned, .markAttempted, modelEvent]
            + (fault == .duplicate ? [.ack] : []) + [.crash, .restart, .pull]
        for event in events { reference = Model.step(reference, event) }
        // Displacement in the protocol is recorded immediately. The run's
        // phase transitions to retired at its next explicit scheduler step.
        let modeled: UsagePublicationAction = reference.stopped ? .waitForStorageResume
            : reference.plan?.phase == .retired ? .retire
            : reference.pending != nil ? .settleAndMayRetry : .advanceConfirmed
        XCTAssertEqual(selected, modeled)
        XCTAssertEqual(selected, expected)

        if fault == .storage || fault == .conflict {
            if fault == .conflict {
                let action = try await restarted.stepUsagePublication(key)
                XCTAssertEqual(action, .retire)
            }
            try await restarted.submit(collection: SyncCollection.usage, changes: [nativeUsage()])
            try await restarted.sendHeartbeat(.object(["name": .string("Fixture"), "platform": .string("macos"),
                "app_version": .string("2"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)]))
            let heads = try await restarted.store.writerHeads()
            XCTAssertEqual(heads[SyncCollection.usage], 1)
            XCTAssertNotNil(heads[SyncCollection.device])
            let receipt = try await restarted.store.usagePublicationReceipt(for: plan.key, batch: 0)
            XCTAssertNil(receipt)
            let stop = try await restarted.store.usagePublicationStorageStop(for: plan.key)
            XCTAssertEqual(stop?.refusedHead, fault == .storage ? base + 1 : nil)
            try await restarted.catchUp()
            let verified = try await restarted.store.head(scope, phase: .visible)
            XCTAssertEqual(verified?.number, fault == .conflict ? base + 1 : base)
            let usage = try await restarted.store.visible(owner: key.device, collection: SyncCollection.usage)
            XCTAssertEqual(usage, [try XCTUnwrap(nativeUsage().payload)])
            let pending = try await restarted.store.pending(SyncCollection.usageSummary)
            XCTAssertTrue(pending.isEmpty)
            if fault == .conflict {
                await restarted.stop()
                let replacement = makeEngine(directory, vault: vault, transport: transport)
                try await replacement.debugEnableLegacyUsage()
                let recovered = try await replacement.rebuildUsagePublicationOwnerMirror(key)
                XCTAssertEqual(recovered.verifiedHead, base + 1)
                XCTAssertEqual(recovered.records.map(\.id), [try XCTUnwrap(dayPayload("2026-01-02")["id"]?.text)])
                let input = try await replacement.store.head(usageScope, phase: .visible)
                let nextPlan = try makePlan(key, mirror: recovered, inputs: [XCTUnwrap(input)])
                try await install(nextPlan, on: replacement)
                try await step(.prepareRecords, replacement, key)
                try await step(.writeRecords, replacement, key)
                let nextReceipt = try await replacement.store.usagePublicationReceipt(for: nextPlan.key, batch: 0)
                XCTAssertEqual(nextReceipt?.confirmedHead, base + 2)
                await replacement.stop()
                return
            }
        } else {
            if fault == .loseReceipt {
                let db = try await restarted.store.db()
                try db.exec("""
                    CREATE TRIGGER fail_receipt BEFORE INSERT ON usage_publication_journal
                    WHEN NEW.category='receipt' BEGIN SELECT RAISE(ABORT, 'fixture'); END;
                    """)
                do {
                    try await restarted.stepUsagePublication(key)
                    XCTFail("A failed receipt insert must roll back acknowledgement")
                } catch let error as SyncStoreError {
                    guard case .sqlite = error else { throw error }
                }
                let retained = try await restarted.store.pending(SyncCollection.usageSummary).first
                let writer = try await restarted.store.head(scope, phase: .writer)
                XCTAssertEqual(retained?.body, initialBody)
                XCTAssertEqual(writer?.number, base)
                try db.exec("DROP TRIGGER fail_receipt")
            }
            if selected == .settleAndMayRetry {
                let action = try await restarted.stepUsagePublication(key)
                XCTAssertEqual(action, .settleAndMayRetry)
            }
            let receipt = try await restarted.store.usagePublicationReceipt(for: plan.key, batch: 0)
            XCTAssertEqual(receipt?.confirmedHead, base + 1)
            let head = try SyncHead(XCTUnwrap(SyncJSON.parse(initialBody)["head"]))
            XCTAssertEqual(receipt?.confirmedHash, head.checkpoint.hash)
            let pending = try await restarted.store.pending(SyncCollection.usageSummary)
            XCTAssertTrue(pending.isEmpty)
            let sent = await transport.sent
            XCTAssertEqual(sent, fault == .loseReceipt ? [initialBody] : [initialBody, initialBody])
            let advance = try await restarted.stepUsagePublication(key)
            XCTAssertEqual(advance, .advanceConfirmed)
            let manifest = try await restarted.stepUsagePublication(key)
            XCTAssertEqual(manifest, .verifyTargetAndWriteManifest)
            let advanceManifest = try await restarted.stepUsagePublication(key)
            XCTAssertEqual(advanceManifest, .advanceConfirmed)
            let next = try await restarted.stepUsagePublication(key)
            XCTAssertEqual(next, .verifyAdoption)
            let accepted = try await restarted.store.acceptedUsageSummary(workspace: key.workspace)
            XCTAssertNil(accepted)
            let manifestReceipt = try await restarted.store.usagePublicationReceipt(for: plan.key, batch: 1)
            XCTAssertEqual(manifestReceipt?.confirmedHead, base + 2)
            let writer = try await restarted.store.head(scope, phase: .writer)
            XCTAssertEqual(writer?.number, base + 2)
        }
        await restarted.stop()
    }

    func testFrozenManifestRechecksA8AfterEmptyResetAndRosterOnlyRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer {
            relay.kill()
            try? FileManager.default.removeItem(at: root)
        }
        let transport = FaultTransport()
        let publisher = makeEngine(root.appendingPathComponent("publisher"), vault: DeviceSyncTestVault(), transport: transport)
        let source = makeEngine(root.appendingPathComponent("source"), vault: DeviceSyncTestVault(), transport: FaultTransport())
        let draft = try await publisher.prepareBootstrap()
        try await publisher.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        try await publisher.debugEnableLegacyUsage()
        let code = try await publisher.announcePairing()
        let check = try await source.join(code: code, name: "Source fixture")
        _ = try await publisher.approvePairing(code: code, matchingCheck: check)
        try await source.completeJoin()
        guard case let .ready(claim) = try await publisher.prepareUsageClaim(now: now) else {
            return XCTFail("Expected an initial claim")
        }
        let key = try await publisher.commitUsageClaim(claim)
        try await source.submit(collection: SyncCollection.usage, changes: [nativeUsage()], reset: true)
        let sourceContext = try await source.member()
        let scope = SyncScope(workspace: key.workspace, collection: SyncCollection.usage, owner: sourceContext.device)
        let initial = try await source.store.head(scope, phase: .writer)
        let input = try XCTUnwrap(initial)
        let mirror = try await publisher.rebuildUsagePublicationOwnerMirror(key)
        let plan = try makePlan(key, mirror: mirror, inputs: [input])
        try await publisher.store.installUsagePublicationPlan(plan, fingerprints: .init(
            targetManifestDigest: plan.manifestDigest, fingerprints: [:], scopeSnapshots: [:]))
        for expected in [UsagePublicationAction.prepareRecords, .writeRecords, .advanceConfirmed] {
            let action = try await publisher.stepUsagePublication(key)
            XCTAssertEqual(action, expected)
        }
        await transport.arm(.network, competitor: nil)
        do {
            try await publisher.stepUsagePublication(key)
            XCTFail("Expected the manifest request to fail")
        } catch SyncRelayError.unavailable {}
        let pending = try await publisher.store.pending(SyncCollection.usageSummary).first
        let signedManifest = try XCTUnwrap(pending)
        let before = try await publisher.store.summaryRetryWitness(workspace: key.workspace, owner: key.device)
        try await source.submit(collection: SyncCollection.usage, changes: [], reset: true)
        try await publisher.revoke(device: sourceContext.device)
        let action = try await publisher.stepUsagePublication(key, execute: false)
        XCTAssertEqual(action, .settleAndMayRetry)
        let after = try await publisher.store.summaryRetryWitness(workspace: key.workspace, owner: key.device)
        XCTAssertNotEqual(after, before)
        let latest = try await publisher.store.head(scope, phase: .visible)
        let resetHead = try XCTUnwrap(latest)
        XCTAssertGreaterThan(resetHead.base, input.base)
        let retained = try await publisher.store.pending(SyncCollection.usageSummary).first
        XCTAssertEqual(retained?.body, signedManifest.body)
        let restored = try await publisher.store.usagePublicationProgress(for: key)?.header
        XCTAssertEqual(restored?.manifest, plan.manifest)
        XCTAssertEqual(restored?.evidence.inputBases, [sourceContext.device: input.base])
        do {
            try await publisher.stepUsagePublication(key)
        } catch SyncRelayError.rosterConflict {
            // The Relay can refuse an old generation. Its response cannot
            // settle the earlier uncertain attempt.
        } catch SyncRelayError.staleGeneration {}
        let sent = await transport.sent
        XCTAssertEqual(sent, [signedManifest.body, signedManifest.body])
        await source.stop()
        await publisher.stop()
    }

    func testReaderAdoptionSurvivesRestartWhileVerifying() async throws {
        try await exerciseReaderAdoption(loseManifestReceipt: false)
    }

    func testReaderAdoptsBeforeLostManifestReceiptIsReconciled() async throws {
        try await exerciseReaderAdoption(loseManifestReceipt: true)
    }

    private func exerciseReaderAdoption(loseManifestReceipt: Bool) async throws {
        let f = try await publicationFixture()
        defer { f.cleanUp() }
        try await writeRecords(f)
        if loseManifestReceipt {
            await f.transport.arm(.loseReceipt, competitor: nil)
            do {
                try await f.engine.stepUsagePublication(f.key)
                XCTFail("Expected the manifest receipt to be lost")
            } catch is CancellationError {}
        } else {
            try await step(.verifyTargetAndWriteManifest, f.engine, f.key)
            try await step(.advanceConfirmed, f.engine, f.key)
        }
        try await f.engine.catchUp()
        let read = try await SyncViewer(engine: f.engine).debugUsageSummary()
        XCTAssertEqual(read?.accepted?.manifest.digest, f.plan.manifestDigest)
        let before = try await f.engine.store.usagePublicationProgress(for: f.key)?.run.phase
        XCTAssertEqual(before, loseManifestReceipt ? .manifestPending : .verifying)
        await f.engine.stop()

        let restarted = try await restart(f)
        if loseManifestReceipt {
            try await step(.settleAndMayRetry, restarted, f.key)
            try await step(.advanceConfirmed, restarted, f.key)
            let sent = await f.transport.sent
            XCTAssertEqual(sent.count, 1)
        }
        try await step(.verifyAdoption, restarted, f.key)
        let progress = try await restarted.store.usagePublicationProgress(for: f.key)
        let verifying = try XCTUnwrap(progress?.run)
        var adopted = verifying
        adopted.phase = .adopted
        try await restarted.store.saveUsagePublicationRun(adopted, replacing: verifying)
        try await step(.reclaimAdopted, restarted, f.key)
        await restarted.stop()
    }

    func testRecoveredUnattemptedEnvelopeSettlesFirst507() async throws {
        let f = try await publicationFixture()
        defer { f.cleanUp() }
        let (envelope, mark) = try await signedFirstBatch(f)
        try await f.engine.store.saveUsagePublicationEnvelope(envelope, key: f.plan.key, mark: mark)
        await f.engine.stop()
        try constrainRelay(f.root, workspace: f.key.workspace, stopped: true)
        await f.transport.arm(.storage, competitor: nil)
        let restarted = try await restart(f)
        do {
            try await restarted.stepUsagePublication(f.key)
            XCTFail("Expected the first transport to receive a real 507")
        } catch SyncRelayError.storagePressure {}
        let sent = await f.transport.sent
        XCTAssertEqual(sent, [envelope.body])
        let pending = try await restarted.store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(pending.isEmpty)
        let stop = try await restarted.store.usagePublicationStorageStop(for: f.plan.key)
        XCTAssertEqual(stop?.batchIndex, 0)
        XCTAssertEqual(stop?.reason, "storage_pressure")
        try await step(.waitForStorageResume, restarted, f.key)
        await restarted.stop()
    }

    func testWithdrawalLatchBlocksEnqueueAndFirstAttempt() async throws {
        for enqueued in [false, true] {
            let f = try await publicationFixture(grant: true)
            defer { f.cleanUp() }
            let (envelope, mark) = try await signedFirstBatch(f)
            if enqueued {
                try await f.engine.store.saveUsagePublicationEnvelope(envelope, key: f.plan.key, mark: mark)
                let verdict = try await replayVerdict(f, publicationLink(envelope, key: f.key))
                XCTAssertEqual(verdict, .valid)
            }
            let subject = UsageSummaryInput.subjectID(workspace: f.key.workspace, producer: UPF.producer)
            let digest = UPF.claimA
            let wire: SyncJSON = .object(["schema": .int(1), "kind": .string("usage_summary_consent"),
                "id": .string("withdraw/\(subject)/\(digest)"), "subject": .string(subject),
                "root": .string(digest), "grant": .string(digest), "action": .string("withdraw")])
            try await f.engine.store.latchLocalUsageWithdrawal(workspace: f.key.workspace, device: f.key.device, wire: wire,
                                                                operation: "fixture")
            await assertSendGate(f, envelope: envelope, mark: mark, enqueued: enqueued)
            try await step(enqueued ? .retireAndSettle : .retire, f.engine, f.key)
            let pending = try await f.engine.store.pending(SyncCollection.usageSummary)
            XCTAssertTrue(pending.isEmpty)
            await f.engine.stop()
        }
    }

    func testAdoptedReferenceChangeBlocksEnqueueAndFirstAttempt() async throws {
        for enqueued in [false, true] {
            let f = try await publicationFixture()
            defer { f.cleanUp() }
            let (envelope, mark) = try await signedFirstBatch(f)
            if enqueued {
                try await f.engine.store.saveUsagePublicationEnvelope(envelope, key: f.plan.key, mark: mark)
                let verdict = try await replayVerdict(f, publicationLink(envelope, key: f.key))
                XCTAssertEqual(verdict, .valid)
            }
            // Adoption writes its own tables and leaves the stream read mark unchanged.
            let manifest = try SyncUsageSummary.Manifest(SyncJSON.parse(f.plan.manifest)
                .setting("generated_at", .int(now - 1)))
            let adopted = SyncUsageSummary.PublishedResult(owner: f.key.device, manifest: manifest,
                                                           days: [dayPayload("2026-01-01")], states: [])
            let db = try await f.engine.store.db()
            try db.run("INSERT INTO usage_summary_accepted VALUES (?,?)",
                       [.text(f.key.workspace), .bytes(adopted.payload.encoded())])
            await assertSendGate(f, envelope: envelope, mark: mark, enqueued: enqueued)
            await f.engine.stop()
        }
    }

    private func assertSendGate(_ f: PublicationFixture, envelope: SyncStore.Pending,
                                mark: SyncStore.UsageSummaryReadMark, enqueued: Bool) async {
        do {
            await f.transport.arm(.network, competitor: nil)
            if enqueued {
                try await f.engine.send(envelope, publicationMark: mark)
            } else {
                try await f.engine.store.saveUsagePublicationEnvelope(envelope, key: f.plan.key, mark: mark)
            }
            XCTFail("A changed authorization witness must stop the operation")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "usage_projector_evidence_changed")
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        do {
            let sent = await f.transport.sent
            XCTAssertTrue(sent.isEmpty)
            let pending = try await f.engine.store.pending(SyncCollection.usageSummary)
            XCTAssertEqual(pending.count, enqueued ? 1 : 0)
            if let saved = pending.first {
                XCTAssertNil(try SyncJSON.parse(saved.plaintext)["transport_attempted"])
            }
        } catch {
            XCTFail("Could not inspect the outbox \(error)")
        }
    }

    func testFlushInvalidationPersistsAfterEvidenceReturnsAndRetiresPendingRun() async throws {
        let f = try await publicationFixture()
        defer { f.cleanUp() }
        let (envelope, mark) = try await signedFirstBatch(f)
        try await f.engine.store.saveUsagePublicationEnvelope(envelope, key: f.plan.key, mark: mark)
        await f.transport.arm(.network, competitor: nil)
        do { try await f.engine.send(envelope, publicationMark: mark); XCTFail("Expected a timeout") }
        catch SyncRelayError.unavailable {}

        let db = try await f.engine.store.db()
        let manifest = try SyncUsageSummary.Manifest(SyncJSON.parse(f.plan.manifest))
        let result = SyncUsageSummary.PublishedResult(owner: f.key.device, manifest: manifest,
                                                       days: [dayPayload("2026-01-01")], states: [])
        try db.run("INSERT INTO usage_summary_accepted VALUES (?,?)",
                   [.text(f.key.workspace), .bytes(result.payload.encoded())])
        do { try await f.engine.flush(SyncCollection.usageSummary); XCTFail("Expected invalidation") }
        catch SyncStore.UsageSettlementError.retryInvalidated {}
        try db.run("DELETE FROM usage_summary_accepted WHERE workspace=?", [.text(f.key.workspace)])
        let progress = try await f.engine.store.usagePublicationProgress(for: f.key)
        XCTAssertEqual(progress?.run.invalidationReason, "retry_invalidated")
        try await step(.retireAndSettle, f.engine, f.key)
        try await step(.settlePassively, f.engine, f.key)
        let sent = await f.transport.sent
        XCTAssertEqual(sent, [envelope.body])
        let stillPending = try await f.engine.store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(stillPending.first?.body, envelope.body)
        await f.engine.stop()
    }

    func testUnverifiedTargetRetiresInsteadOfRepeatedlyThrowing() async throws {
        let f = try await publicationFixture()
        defer { f.cleanUp() }
        try await writeRecords(f)
        try await publishFixture(dayPayload("2026-01-02"), on: f.engine)
        try await step(.retire, f.engine, f.key)
        let run = try await f.engine.store.usagePublicationProgress(for: f.key)?.run
        XCTAssertEqual(run?.invalidationReason, "usage_publication_target_unverified")
        try await step(.reconcileRetired, f.engine, f.key)
        await f.engine.stop()
    }

    func testFrozenManifestWaitsAfterUsageHeadVerificationFails() async throws {
        let f = try await publicationFixture(withUsage: true)
        defer { f.cleanUp() }
        try await writeRecords(f)
        let link = try await signedManifest(f)
        let before = try await replayVerdict(f, link)
        XCTAssertEqual(before, .valid)
        let current = try await f.engine.member()
        let pin = try XCTUnwrap(current.pin)
        let scope = SyncScope(workspace: f.key.workspace, collection: SyncCollection.usage, owner: f.key.device)
        let stored = try await f.engine.store.head(scope, phase: .visible)
        let old = try XCTUnwrap(stored)
        let edit = DeviceSyncEngine.plaintext([nativeUsage(tokens: 19)], reset: false, complete: true)
        let missingRecord = try await f.engine.makeCommit(SyncCollection.usage, work: edit)
        let next = try XCTUnwrap(SyncJSON.parse(missingRecord.body)["head"])
        let fork = old.wire.setting("complete", .bool(false)).setting("signature", nil)
        let signedFork = try fork.setting("signature", SyncCrypto.sign(current.identity.signing, label: SyncHead.label, object: fork))
        let candidates: [(SyncJSON, String)] = [(next, "incomplete"), (signedFork, "conflict")]
        for (head, state) in candidates {
            let cursor = try await f.engine.store.cursor()
            let feed = try SyncFeedPage(.object(["changes": .array([.object([
                "type": .string("head"), "sequence": .int(1), "ordinal": .int(0), "object": head
            ])]), "next_after": .string(cursor), "drained": .bool(true)]))
            _ = try await f.engine.store.apply(feed, workspace: f.key.workspace, device: f.key.device, pin: pin, floors: [:]) { _ in
                XCTFail("The failed fixture head should not decode records")
                return nil
            }
            let mark = try await f.engine.store.usageSummaryReadMark()
            XCTAssertEqual(mark.usageStates[f.key.device], state)
            XCTAssertEqual(mark.usage[f.key.device], mark.visibleUsage[f.key.device])
            XCTAssertFalse(mark.pendingUsageOwners.contains(f.key.device))
            let verdict = try await replayVerdict(f, link)
            XCTAssertEqual(verdict, .waitingEvidence)
        }
        await f.engine.stop()
    }

    func testNewVerifiedHandoffInvalidatesFrozenManifest() async throws {
        let f = try await publicationFixture()
        defer { f.cleanUp() }
        try await writeRecords(f)
        let link = try await signedManifest(f)
        let before = try await replayVerdict(f, link)
        XCTAssertEqual(before, .valid)
        let via = UPF.producer
        let writer = UPF.w1
        let hour = "2026-01-01T00:00:00Z"
        let handoff: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_handoff"),
            "id": .string("handoff/\(via)/\(writer)/1"), "authority_claim": .string(f.key.claimDigest),
            "via": .string(via), "subject": .string(UsageSummaryInput.subjectID(workspace: f.key.workspace, producer: via)),
            "writer": .string(writer), "binding": .string("bind"), "hour": .string(hour), "start": .string(hour),
            "sequence": .int(1), "previous_writer": .null, "decision": .int(1), "resolves": .array([]),
            "marker_head": .int(1), "marker_hash": .string(UPF.markerHash), "recorded_at": .int(now)
        ])
        try await publishFixture(handoff, on: f.engine)
        let changed = try await replayVerdict(f, link)
        XCTAssertEqual(changed, .invalid)
        try await step(.retire, f.engine, f.key)
        await f.engine.stop()
    }

    func testA8WaitsForCheckpointAndRejectsMissingInputOwner() async throws {
        let f = try await publicationFixture()
        defer { f.cleanUp() }
        let claimWire = try await f.engine.store.visible(owner: f.key.device, collection: SyncCollection.usageSummary)
        let initial = try XCTUnwrap(claimWire.first { $0["kind"] == .string("usage_summary_authority") })
        let owner = f.key.device
        let claim = try SyncUsageSummary.Claim(initial, owner: owner)
        let restart = try SyncUsageSummary.Claim(initial.setting("reason", .string("restart"))
            .setting("predecessor_manifest", .string(UPF.claimA)), owner: owner)
        let mirror = try await f.engine.rebuildUsagePublicationOwnerMirror(f.key)
        let checkpointPlan = try makePlan(.init(workspace: f.key.workspace, device: owner, claimDigest: restart.digest), mirror: mirror)
        let missingCheckpoint = UsagePublicationReplayEvidence(
            authority: .init(chain: [restart], validClaims: [:], checkpoints: [:], orphaned: []),
            previous: nil, omittable: [], heads: [:], missing: [], closed: [], stable: true,
            handoffDigest: checkpointPlan.evidence.handoffDigest, inputOwners: [:])
        XCTAssertEqual(try missingCheckpoint.verdict(for: checkpointPlan.header.envelope(index: 1),
                                                     against: checkpointPlan.header), .waitingEvidence)
        let missingOwner = UsagePublicationReplayEvidence(
            authority: .init(chain: [claim], validClaims: [:], checkpoints: [:], orphaned: []),
            previous: nil, omittable: [], heads: [:], missing: [], closed: [], stable: true,
            handoffDigest: f.plan.evidence.handoffDigest,
            inputOwners: [owner: .init(revoked: false, verified: true, complete: true, contributes: true)])
        XCTAssertEqual(try missingOwner.verdict(for: f.plan.header.envelope(index: 1), against: f.plan.header), .invalid)
        await f.engine.stop()
    }

    private struct PublicationFixture {
        let root: URL
        let relay: LocalDeviceSyncRelay
        let directory: URL
        let vault: DeviceSyncTestVault
        let transport: FaultTransport
        let engine: DeviceSyncEngine
        let key: UsageProjectorRunKey
        let plan: UsagePublicationPlan

        func cleanUp() {
            relay.kill()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func publicationFixture(withUsage: Bool = false, grant: Bool = false) async throws -> PublicationFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let relay = try LocalDeviceSyncRelay(root: root)
        do {
            try relay.start()
            let directory = root.appendingPathComponent("publisher")
            let vault = DeviceSyncTestVault()
            let transport = FaultTransport()
            let engine = makeEngine(directory, vault: vault, transport: transport)
            let draft = try await engine.prepareBootstrap()
            try await engine.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
            try await engine.debugEnableLegacyUsage()
            guard case let .ready(claim) = try await engine.prepareUsageClaim(now: now) else {
                throw SyncProtocolError("fixture_initial_claim")
            }
            let key = try await engine.commitUsageClaim(claim)
            var inputs: [SyncHead] = []
            if withUsage {
                try await engine.submit(collection: SyncCollection.usage, changes: [nativeUsage()])
                let head = try await engine.store.head(.init(workspace: key.workspace, collection: SyncCollection.usage,
                                                            owner: key.device), phase: .writer)
                inputs = [try XCTUnwrap(head)]
            }
            let mirror = try await engine.rebuildUsagePublicationOwnerMirror(key)
            let subject = UsageSummaryInput.subjectID(workspace: key.workspace, producer: UPF.producer)
            let plan = try makePlan(key, mirror: mirror, inputs: inputs, consentGenerations: grant ? [subject: UPF.claimA] : [:])
            try await install(plan, on: engine)
            return .init(root: root, relay: relay, directory: directory, vault: vault, transport: transport,
                         engine: engine, key: key, plan: plan)
        } catch {
            relay.kill()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private func restart(_ f: PublicationFixture) async throws -> DeviceSyncEngine {
        let engine = makeEngine(f.directory, vault: f.vault, transport: f.transport)
        try await engine.debugEnableLegacyUsage()
        return engine
    }

    private func install(_ plan: UsagePublicationPlan, on engine: DeviceSyncEngine) async throws {
        try await engine.store.installUsagePublicationPlan(plan, fingerprints: .init(
            targetManifestDigest: plan.manifestDigest, fingerprints: [:], scopeSnapshots: [:]))
    }

    private func step(_ expected: UsagePublicationAction, _ engine: DeviceSyncEngine, _ key: UsageProjectorRunKey,
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        let action = try await engine.stepUsagePublication(key)
        XCTAssertEqual(action, expected, file: file, line: line)
    }

    private func writeRecords(_ f: PublicationFixture) async throws {
        for action in [UsagePublicationAction.prepareRecords, .writeRecords, .advanceConfirmed] {
            try await step(action, f.engine, f.key)
        }
    }

    private func signedFirstBatch(_ f: PublicationFixture) async throws -> (SyncStore.Pending, SyncStore.UsageSummaryReadMark) {
        try await step(.prepareRecords, f.engine, f.key)
        let mark = try await f.engine.store.usageSummaryReadMark()
        let batch = try await f.engine.store.usagePublicationBatch(f.plan.header, index: 0)
        let envelope = try await f.engine.makeCommit(SyncCollection.usageSummary,
            work: DeviceSyncEngine.plaintext(batch, reset: false, complete: true),
            authorizeUsageAuthority: .projector(f.key), projectionEnvelope: f.plan.header.envelope(index: 0), publicationMark: mark)
        return (envelope, mark)
    }

    private func signedManifest(_ f: PublicationFixture) async throws -> SyncStore.PublicationEnvelope {
        let mark = try await f.engine.store.usageSummaryReadMark()
        let batch: [SyncMutation] = [.init(identifier: "manifest", payload: try SyncJSON.parse(f.plan.manifest))]
        let envelope = try await f.engine.makeCommit(SyncCollection.usageSummary,
            work: DeviceSyncEngine.plaintext(batch, reset: false, complete: true),
            authorizeUsageAuthority: .projector(f.key),
            projectionEnvelope: f.plan.header.envelope(index: f.plan.batches.count), publicationMark: mark)
        return try publicationLink(envelope, key: f.key)
    }

    private func publicationLink(_ envelope: SyncStore.Pending, key: UsageProjectorRunKey) throws -> SyncStore.PublicationEnvelope {
        let scope = SyncScope(workspace: key.workspace, collection: SyncCollection.usageSummary, owner: key.device)
        return try XCTUnwrap(SyncStore.PublicationEnvelope(SyncJSON.parse(envelope.plaintext), scope: scope))
    }

    private func replayVerdict(_ f: PublicationFixture, _ link: SyncStore.PublicationEnvelope) async throws -> UsagePublicationReplayVerdict {
        let current = try await f.engine.member()
        let mark = try await f.engine.store.usageSummaryReadMark()
        return try await f.engine.usagePublicationReplayVerdict(link, current: current, mark: mark)
    }

    private func publishFixture(_ payload: SyncJSON, on engine: DeviceSyncEngine) async throws {
        let change = SyncMutation(identifier: try XCTUnwrap(payload["id"]?.text), payload: payload)
        let pending = try await engine.makeCommit(SyncCollection.usageSummary,
            work: DeviceSyncEngine.plaintext([change], reset: false, complete: true), authorizeUsageAuthority: .loopbackFixture)
        try await engine.store.save(pending)
        try await engine.send(pending)
        try await engine.catchUp()
    }

    private func nativeUsage(tokens: Int64 = 3) -> SyncMutation {
        let id = "-/codex/2026-01-01T00/0"
        return .init(identifier: id, payload: .object([
            "schema": .int(1), "kind": .string("usage_hour"), "id": .string(id), "harness": .string("codex"),
            "hour": .string("2026-01-01T00:00:00Z"), "parser": .int(1), "via": .null,
            "events": .array([.object(["id": .null, "t": .int(1_767_225_600), "m": .string("fixture-model"),
                "s": .string("fixture-session"), "in": .int(tokens), "out": .int(2), "cr": .int(0),
                "cw": .int(0), "cw1h": .int(0)])])
        ]))
    }

    private func makeEngine(_ directory: URL, vault: DeviceSyncTestVault, transport: FaultTransport) -> DeviceSyncEngine {
        DeviceSyncEngine(store: SyncStore(homeDirectory: directory.path), vault: SyncIdentityStore(backend: vault.backend),
                         allowLoopback: true, attempts: 1, transport: { try await transport.send($0) })
    }

    private func dayPayload(_ date: String) -> SyncJSON {
        UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: date, micros: 3, tokens: 10,
                        sources: ["full_snapshot"]).payload
    }

    private func makePlan(_ key: UsageProjectorRunKey, mirror: UsagePublicationOwnerMirror,
                          inputs: [SyncHead] = [], consentGenerations: [String: String] = [:]) throws -> UsagePublicationPlan {
        let days = [dayPayload("2026-01-01")]
        let digest = SyncCrypto.b64(Data(repeating: 1, count: 32))
        let manifest: SyncJSON = .object(["schema": .int(1), "id": .string("manifest"),
            "kind": .string("usage_summary_manifest"), "authority_claim": .string(key.claimDigest),
            "projection_version": .int(1), "pricing_revision": .string("fixture"), "pricing_digest": .string(digest),
            "inputs": .array(inputs.map { head in
                .object(["owner": .string(head.scope.owner), "head": .int(head.number),
                         "head_hash": .string(head.checkpoint.hash), "observed_through": .null])
            }), "unrecoverable_through": .null, "generated_at": .int(now),
            "day_count": .int(1), "state_count": .int(0),
            "summary_digest": .string(try SyncUsageSummary.summaryDigest(days: days, states: []))])
        let evidence = UsagePublicationEvidence(createdAt: now, snapshotNow: now,
            inputBases: Dictionary(uniqueKeysWithValues: inputs.map { ($0.scope.owner, $0.base) }),
            requiredFloorDigest: digest, referenceManifestDigest: nil, configurationDigest: digest,
            consentGenerations: consentGenerations, handoffDigest: try SyncViewer.UsageSummaryControls.handoffDigest([]), pricingGeneration: nil, priceConfirmationReference: nil)
        return try .init(key: .init(run: key), evidence: evidence, manifest: manifest, days: days, states: [], mirror: mirror)
    }

    private func constrainRelay(_ root: URL, workspace: String, stopped: Bool) throws {
        let database = try SyncDatabase(url: root.appendingPathComponent("relay/relay.sqlite3"), flags: SQLITE_OPEN_READWRITE)
        if stopped {
            try database.run("UPDATE v2_workspaces SET max_bytes=stored_bytes WHERE id=?", [.text(workspace)])
        } else {
            try database.run("UPDATE v2_workspaces SET max_bytes=? WHERE id=?", [.int(1_000_000_000), .text(workspace)])
        }
    }

    private enum Fault: Equatable { case loseReceipt, storage, unauthorized, conflict, network, duplicate }

    private actor FaultTransport {
        var fault: Fault?
        var competitor: Data?
        var recording = false
        private(set) var sent: [Data] = []

        func arm(_ fault: Fault, competitor: Data?) {
            self.fault = fault
            self.competitor = competitor
            recording = true
        }

        func send(_ request: URLRequest) async throws -> SyncRelayClient.Response {
            guard recording, request.url?.lastPathComponent == "commits", let bytes = request.httpBody,
                  try SyncJSON.parse(bytes)["head"]?["collection"] == .string(SyncCollection.usageSummary) else {
                return try await forward(request)
            }
            sent.append(bytes)
            let injection = fault
            fault = nil
            switch injection {
            case .network:
                throw URLError(.timedOut)
            case .unauthorized:
                var unauthorized = request
                unauthorized.setValue("Bearer synthetic-invalid", forHTTPHeaderField: "Authorization")
                return try await forward(unauthorized)
            case .conflict:
                var competing = request
                competing.httpBody = try XCTUnwrap(competitor)
                let acceptance = try await forward(competing)
                XCTAssertEqual(acceptance.status, 200)
            default: break
            }
            let response = try await forward(request)
            if injection == .loseReceipt {
                XCTAssertEqual(response.status, 200)
                throw CancellationError()
            }
            if injection == .duplicate {
                XCTAssertEqual(response.status, 200)
                sent.append(bytes)
                let duplicate = try await forward(request)
                XCTAssertEqual(try SyncJSON.parse(duplicate.body)["duplicate"], .bool(true))
                return duplicate
            }
            return response
        }

        private func forward(_ request: URLRequest) async throws -> SyncRelayClient.Response {
            let (bytes, response) = try await URLSession.shared.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            return .init(status: http.statusCode, body: bytes, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
    }
}

extension UsagePublicationTransportTests {
    func testPumpResumesOnlyNamedRefusalAndKeepsOriginalManifest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer {
            relay.kill()
            try? FileManager.default.removeItem(at: root)
        }
        let engine = makeEngine(root.appendingPathComponent("publisher"), vault: DeviceSyncTestVault(), transport: FaultTransport())
        let draft = try await engine.prepareBootstrap()
        try await engine.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        try await engine.debugEnableLegacyUsage()
        guard case let .ready(claim) = try await engine.prepareUsageClaim(now: now) else {
            return XCTFail("Expected first claim")
        }
        let key = try await engine.commitUsageClaim(claim)
        let mirror = try await engine.rebuildUsagePublicationOwnerMirror(key)
        let plan = try makePlan(key, mirror: mirror)
        try await engine.store.installUsagePublicationPlan(plan, fingerprints: .init(
            targetManifestDigest: plan.manifestDigest, fingerprints: [:], scopeSnapshots: [:]))
        let written = try await engine.publishUsage(key, now: now, steps: 3)
        XCTAssertEqual(written, .advanceConfirmed)
        try constrainRelay(root, workspace: key.workspace, stopped: true)
        let paused = try await engine.publishUsage(key, now: now)
        XCTAssertEqual(paused, .waitForStorageResume)
        let refused = try await engine.store.usagePublicationStorageStop(for: plan.key)
        let stop = try XCTUnwrap(refused)
        XCTAssertEqual(stop.operation, .manifest)
        try constrainRelay(root, workspace: key.workspace, stopped: false)
        let stillPaused = try await engine.publishUsage(key, now: now + 1)
        XCTAssertEqual(stillPaused, .waitForStorageResume)
        let resumed = try await engine.publishUsage(key, now: now + 2, resume: stop)
        XCTAssertEqual(resumed, .reclaimAdopted)
        let accepted = try await engine.store.acceptedUsageSummary(workspace: key.workspace)
        XCTAssertEqual(accepted?.manifest.digest, plan.manifestDigest)

        // The decoded totals are kept between reads, yet what another
        // connection writes to the row is what the next read answers with.
        let again = try await engine.store.acceptedUsageSummary(workspace: key.workspace)
        XCTAssertEqual(try again?.payload.encoded(), try accepted?.payload.encoded())
        let file = await engine.store.databaseURL.path
        try write("UPDATE usage_summary_accepted SET body=CAST(replace(CAST(body AS TEXT),'\"days\"','\"lost\"') AS BLOB)", to: file)
        do {
            _ = try await engine.store.acceptedUsageSummary(workspace: key.workspace)
            XCTFail("A changed row must be checked again")
        } catch {}
        try write("UPDATE usage_summary_accepted SET body=CAST(replace(CAST(body AS TEXT),'\"lost\"','\"days\"') AS BLOB)", to: file)
        let restored = try await engine.store.acceptedUsageSummary(workspace: key.workspace)
        XCTAssertEqual(restored?.manifest.digest, plan.manifestDigest)
        try write("DELETE FROM usage_summary_accepted", to: file)
        let gone = try await engine.store.acceptedUsageSummary(workspace: key.workspace)
        XCTAssertNil(gone)
    }

    private func write(_ sql: String, to path: String) throws {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        sqlite3_busy_timeout(database, 5_000)
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(database)))
        XCTAssertGreaterThan(sqlite3_changes(database), 0, sql)
    }
}

extension UsagePublicationTransportTests {
    func testSharedUsageAutomaticRecoveryAfterStoragePressure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill(); try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("publisher")
        let engine = makeEngine(home, vault: DeviceSyncTestVault(), transport: FaultTransport())
        let draft = try await engine.prepareBootstrap()
        try await engine.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        try await engine.setSummaryEnabled(true, availability: .testing)
        let (workspace, _) = try await engine.summaryIdentity()
        let ledger = try UsageEventLedger(url: home.appendingPathComponent("local.sqlite3"))
        let clock = Mutex(Date(timeIntervalSince1970: Double(now)))
        let service = try XCTUnwrap(DeviceSyncUsageService(ledger: ledger, engine: engine, homeDirectory: home.path,
            availability: .testing, clock: { clock.withLock { $0 } }).summary)
        try constrainRelay(root, workspace: workspace, stopped: true)
        let first = await service.enable()
        XCTAssertEqual(first, .failed("storage_pressure"))
        let blocked = await service.state
        XCTAssertEqual(blocked.notice?.action, .retry)
        XCTAssertEqual(blocked.nextRetry, clock.withLock { $0.addingTimeInterval(30) })
        try constrainRelay(root, workspace: workspace, stopped: false)
        clock.withLock { $0.addTimeInterval(31) }
        await service.signal()
        for _ in 0..<100 {
            if await service.state.generatedAt != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let recovered = await service.state
        XCTAssertNotNil(recovered.generatedAt)
        XCTAssertNil(recovered.nextRetry)
        await service.suspend()
    }
}
