import Foundation
import Synchronization
import XCTest
@testable import VibeBarCore

final class UsageAuthorityClaimTests: XCTestCase {
    private let price = UsageSummaryInput.Pricing(revision: "test-a", digest: String(repeating: "A", count: 43))
    private let now: Int64 = 1_798_000_000

    private func group(_ count: Int = 2, secondTransport: SyncRelayClient.Transport? = nil, attempts: Int = 1, enabled: Bool = true, timing: SyncPollTiming = .live(), privacy: @escaping @Sendable () -> Bool = { false }) async throws -> (LocalDeviceSyncRelay, [DeviceSyncEngine]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let relay = try LocalDeviceSyncRelay(root: root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try relay.start()
        let engines = (0..<count).map { index in
            DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("mac-\(index)").path),
                vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true, attempts: attempts, transport: index == 1 ? secondTransport : nil, timing: timing, privacyPaused: privacy)
        }
        let first = engines[0]
        let draft = try await first.prepareBootstrap()
        try await first.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        if enabled { try await first.debugEnableLegacyUsage() }
        for next in engines.dropFirst() {
            let code = try await first.announcePairing()
            let check = try await next.join(code: code, name: "Next")
            _ = try await first.approvePairing(code: code, matchingCheck: check)
            try await next.completeJoin()
            if enabled { try await next.debugEnableLegacyUsage() }
        }
        return (relay, engines)
    }

    func testLossInMonthPreservesShortDeviceWindows() async throws {
        let (relay, engines) = try await group()
        defer { relay.kill() }
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("RecentWindow")
        defer { try? FileManager.default.removeItem(at: root) }
        try await engines[0].pull()
        let store = await engines[0].store
        let db = try await store.db()
        try SyncStore.prepareUsageIndex(db)
        let local = try await owner(engines[0])
        let peer = try await owner(engines[1])
        let row = UsageSummaryDay(scope: "device", subject: peer, tool: .codex, day: UPF.day,
                                  micros: 8, tokens: 7, ledgerTokens: 7)
        let adopted = AdoptedUsage(digest: "window", days: [row], states: [], unrecoverableThrough: "2026-12-09")
        try await ledger.attachSyncedUsage(SyncUsageAttachment(url: await store.databaseURL, localDevice: local,
            devices: [peer], adopted: adopted, published: true, authoritative: true))
        let service = DeviceSyncUsageService(ledger: ledger, engine: engines[0], homeDirectory: root.path,
            clock: { Date(timeIntervalSince1970: Double(UPF.now)) })
        let totals = try await service.deviceTotals()
        XCTAssertEqual(totals[peer]?.last7Days.realTotalTokens, 7)
        XCTAssertEqual(totals[peer]?.unavailablePeriods, [.month])
    }

    private func preview(_ engine: DeviceSyncEngine,
                         pricing: UsageSummaryInput.Pricing? = nil) async throws -> UsageAuthorityClaimDecision {
        try await engine.prepareUsageClaim(now: now, pricing: pricing ?? price) { _, _ in
            // These fixtures publish an empty predecessor with no usage.
            .init(fullSnapshots: 0, writerRepricing: 0, legacyRepricing: 0,
                  newOrCorrectedFacts: 0, deduplicationAndAttribution: 0)
        }
    }

    private func plan(_ engine: DeviceSyncEngine) async throws -> UsageAuthorityClaimPlan {
        guard case let .ready(plan) = try await preview(engine) else { throw SyncProtocolError("test_claim_not_ready") }
        return plan
    }

    @discardableResult
    private func claim(_ engine: DeviceSyncEngine) async throws -> UsageProjectorRunKey {
        try await engine.commitUsageClaim(plan(engine), currentPricing: { [price] in price })
    }

    private func owner(_ engine: DeviceSyncEngine) async throws -> String {
        let membership = await engine.membership()
        return try XCTUnwrap(membership?.device)
    }

    private func publish(_ engine: DeviceSyncEngine, key: UsageProjectorRunKey,
                         inputs: [SyncUsageSummary.InputHead] = [], dayCount: Int64 = 0,
                         pricing: UsageSummaryInput.Pricing? = nil, states: [SyncJSON] = []) async throws {
        let pricing = pricing ?? price
        let wire: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_manifest"), "id": .string("manifest"),
            "authority_claim": .string(key.claimDigest), "projection_version": .int(1),
            "pricing_revision": .string(pricing.revision), "pricing_digest": .string(pricing.digest),
            "inputs": .array(inputs.map {
                .object(["owner": .string($0.owner), "head": .int($0.number), "head_hash": .string($0.hash),
                         "observed_through": .null])
            }), "unrecoverable_through": .null, "generated_at": .int(now),
            "day_count": .int(dayCount), "state_count": .int(Int64(states.count)),
            "summary_digest": .string(try SyncUsageSummary.summaryDigest(days: [], states: states))
        ])
        try await engine.exclusive {
            let stateChanges = try states.map { payload in
                SyncMutation(identifier: try XCTUnwrap(payload["id"]?.text), payload: payload)
            }
            let work = DeviceSyncEngine.plaintext(stateChanges + [.init(identifier: "manifest", payload: wire)], reset: false, complete: true)
            let pending = try await engine.makeCommit(SyncCollection.usageSummary, work: work, authorizeUsageAuthority: .projector(key))
            try await engine.store.save(pending)
            try await engine.send(pending)
            try await engine.catchUp()
        }
    }

    func testInitialClaimBecomesFirstProjector() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        guard case let .ready(initial) = try await nodes[0].prepareUsageClaim(now: now) else {
            return XCTFail("Expected an initial claim from the resolved table")
        }
        let key = try await nodes[0].commitUsageClaim(initial)
        try await nodes[1].pull()
        let result = try await SyncViewer(engine: nodes[1]).debugUsageSummary()
        XCTAssertEqual(result?.authority?.digest, key.claimDigest)
        XCTAssertEqual(result?.authority?.reason, "initial")
        XCTAssertNil(result?.accepted)
    }

    func testTakeoverCommitsClaimAndCheckpointTogether() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let b = try await claim(nodes[1])
        try await nodes[0].pull()
        let rows = try await nodes[0].store.visible(owner: b.device, collection: SyncCollection.usageSummary)
        XCTAssertEqual(Set(rows.compactMap { $0["kind"]?.text }),
                       ["usage_summary_authority", "usage_summary_checkpoint"])
        let bytes = try await nodes[0].store.visibleHeads(collection: SyncCollection.usageSummary)
        let head = try SyncHead(SyncJSON.parse(XCTUnwrap(bytes[b.device])))
        XCTAssertTrue(head.complete)
        XCTAssertEqual(head.number, 1)
        XCTAssertEqual(head.count, 2)
        let result = try await SyncViewer(engine: nodes[0]).debugUsageSummary()
        XCTAssertEqual(result?.authority?.previous, a.claimDigest)
        XCTAssertEqual(result?.authority?.digest, b.claimDigest)
    }

    func testReturnToFormerProjectorStartsFreshRun() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await nodes[0].store.saveUsageProjectorRunState(.init(inheritance: .inherited), for: a)
        try await publish(nodes[0], key: a)
        let b = try await claim(nodes[1])
        try await publish(nodes[1], key: b)
        let next = try await claim(nodes[0])
        let nextState = try await nodes[0].store.usageProjectorRunState(for: next)
        XCTAssertNotEqual(a, next)
        XCTAssertNil(nextState)
        let before = try await nodes[0].canRetireUsageRun(a)
        XCTAssertFalse(before)
        try await publish(nodes[0], key: next)
        _ = try await SyncViewer(engine: nodes[0]).debugUsageSummary()
        let after = try await nodes[0].canRetireUsageRun(a)
        XCTAssertTrue(after)
    }

    func testNewPublicationTermDiffRebuildsVerifiedOwnerBusinessRecords() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let first = try await claim(nodes[0])
        let initial = try await nodes[0].rebuildUsagePublicationOwnerMirror(first)
        XCTAssertEqual(initial.records.count, 0)
        let state = UsageSummaryState(subject: first.device, requestDetail: "full").payload
        try await publish(nodes[0], key: first, states: [state])
        let second = try await claim(nodes[1])
        try await publish(nodes[1], key: second)
        let next = try await claim(nodes[0])
        let stale = try await nodes[0].store.usagePublicationOwnerMirror(for: .init(run: next))
        XCTAssertEqual(stale, initial)
        let restored = try await nodes[0].rebuildUsagePublicationOwnerMirror(next)
        XCTAssertGreaterThan(restored.verifiedHead, initial.verifiedHead)
        let businessID = try XCTUnwrap(state["id"]?.text)
        XCTAssertEqual(restored.records.map(\.id), [businessID])
        let manifest: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_manifest"), "id": .string("manifest"),
            "authority_claim": .string(next.claimDigest), "projection_version": .int(1),
            "pricing_revision": .string(price.revision), "pricing_digest": .string(price.digest),
            "inputs": .array([]), "unrecoverable_through": .null, "generated_at": .int(now),
            "day_count": .int(0), "state_count": .int(0),
            "summary_digest": .string(try SyncUsageSummary.summaryDigest(days: [], states: []))
        ])
        let evidence = UsagePublicationEvidence(createdAt: now, snapshotNow: now, inputBases: [:],
            requiredFloorDigest: price.digest, referenceManifestDigest: nil, configurationDigest: price.digest,
            consentGenerations: [:], handoffDigest: price.digest, pricingGeneration: nil, priceConfirmationReference: nil)
        let plan = try UsagePublicationPlan(key: .init(run: next), evidence: evidence, manifest: manifest,
                                            days: [], states: [], mirror: restored)
        XCTAssertEqual(plan.batches.flatMap { $0 }.map(\.id), [businessID])
        XCTAssertNil(plan.batches.first?.first?.digest)
        let persisted = try await nodes[0].store.usagePublicationOwnerMirror(for: plan.key)
        XCTAssertEqual(persisted, restored)
    }

    func testUnpublishedPredecessorNeedsRecoveryConfirmation() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        guard case let .needsRecovery(recovery) = try await preview(nodes[1]) else {
            return XCTFail("Expected a recovery decision")
        }
        XCTAssertEqual(recovery.parentClaim, a.claimDigest)
        let proposal = try XCTUnwrap(recovery.takeover)
        XCTAssertNotNil(recovery.finalResultsUnverifiableThrough)
        do {
            _ = try await nodes[1].commitUsageClaim(proposal, currentPricing: { [price] in price })
            XCTFail("Missing predecessor requires explicit loss confirmation")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "usage_claim_confirmation")
        }
        let id = try await owner(nodes[1])
        let rows = try await nodes[1].store.visible(owner: id, collection: SyncCollection.usageSummary)
        XCTAssertTrue(rows.isEmpty)
    }

    func testTakeoverWaitsForRequiredUsageHead() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let old = SyncUsageSummary.InputHead(owner: a.device, checkpoint: .init(number: 2, hash: price.digest))
        try await publish(nodes[0], key: a, inputs: [old])
        guard case let .catchingUp(inputs) = try await preview(nodes[1]) else {
            return XCTFail("Expected a missing input")
        }
        XCTAssertEqual(inputs, [old])
    }

    func testChangedPriceNeedsFreshConfirmation() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let updated = UsageSummaryInput.Pricing(revision: "test-b", digest: String(repeating: "B", count: 43))
        guard case let .confirmPrice(plan) = try await preview(nodes[1], pricing: updated) else {
            return XCTFail("Expected a price confirmation")
        }
        do {
            _ = try await nodes[1].commitUsageClaim(plan, confirmPrice: true, currentPricing: { [price] in price })
            XCTFail("Used an outdated price confirmation")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "usage_claim_changed")
        }
        _ = try await nodes[1].commitUsageClaim(plan, confirmPrice: true, currentPricing: { updated })
    }
}


extension UsageAuthorityClaimTests {
    private func expectProtocolError(_ code: String, _ body: () async throws -> Void) async throws {
        do {
            try await body()
            XCTFail("Expected \(code)")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, code)
        }
    }

    private func expectInvalidatedRetry(_ body: () async throws -> Void) async throws {
        do {
            try await body()
            XCTFail("Expected an invalidated retry with unresolved delivery")
        } catch let error as SyncStore.UsageSettlementError {
            XCTAssertEqual(error, .retryInvalidated)
            XCTAssertEqual(error.nextAction, "wait_for_relay_or_recover")
        }
    }

    private func assertNoClaim(_ engine: DeviceSyncEngine, observer: DeviceSyncEngine) async throws {
        try await observer.pull()
        let id = try await owner(engine)
        let rows = try await observer.store.visible(owner: id, collection: SyncCollection.usageSummary)
        XCTAssertTrue(rows.isEmpty)
        let pending = try await engine.store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(pending.isEmpty)
    }

    func testCheckpointEncodingFailureLeavesNeitherRecord() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let proposal = try await plan(nodes[1])
        try await expectProtocolError("injected_checkpoint_failure") {
            _ = try await nodes[1].commitUsageClaim(proposal, currentPricing: { [price] in price },
                stageRecord: { id in
                    if id == "checkpoint/2" { throw SyncProtocolError("injected_checkpoint_failure") }
                })
        }
        try await assertNoClaim(nodes[1], observer: nodes[0])
    }

    func testRevocationAppliedBeforeSigningLeavesNoClaim() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let proposal = try await plan(nodes[1])
        let id = try await owner(nodes[1])
        try await expectProtocolError("revoked") {
            _ = try await nodes[1].commitUsageClaim(proposal, currentPricing: { [price] in price },
                beforeSigning: {
                    try await nodes[0].revoke(device: id)
                    let owner = try await nodes[0].member()
                    let target = try await nodes[1].member()
                    let signed = try XCTUnwrap(owner.pin?.latest)
                    // Revocation invalidates the target bearer immediately.
                    // Deliver the Relay-acknowledged control record at apply.
                    try await nodes[1].confirmRoster(signed, current: target)
                })
        }
        try await assertNoClaim(nodes[1], observer: nodes[0])
    }

    func testHigherClaimAppliedBeforeSigningLeavesNoClaim() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let b = try await plan(nodes[1])
        let c = try await plan(nodes[2])
        try await expectProtocolError("usage_claim_changed") {
            _ = try await nodes[1].commitUsageClaim(b, currentPricing: { [price] in price },
                beforeSigning: { [price] in
                    _ = try await nodes[2].commitUsageClaim(c, currentPricing: { price })
                    try await nodes[1].catchUp()
                })
        }
        try await assertNoClaim(nodes[1], observer: nodes[0])
    }

    func testPartitionedSiblingClaimsConvergeAndLoserStops() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let b = try await plan(nodes[1])
        let c = try await plan(nodes[2])
        let bID = try await owner(nodes[1])
        let cID = try await owner(nodes[2])
        let winner = min(bID, cID)
        let second = winner == bID ? nodes[1] : nodes[2]
        let first = winner == bID ? nodes[2] : nodes[1]
        let secondPlan = winner == bID ? b : c
        let firstPlan = winner == bID ? c : b

        // The second partition already drained the common parent, then
        // misses the first partition's entire commit until after its signature.
        let partitionReader = SyncViewer(engine: nodes[0])
        let key = try await second.commitUsageClaim(secondPlan, currentPricing: { [price] in price },
            beforeSigning: { [price] in
                let losing = try await first.commitUsageClaim(firstPlan, currentPricing: { price })
                try await self.publish(first, key: losing)
                try await nodes[0].pull()
                let adopted = try await partitionReader.debugUsageSummary()?.accepted
                XCTAssertEqual(adopted?.manifest.claim, losing.claimDigest)
            })
        try await nodes[0].pull()
        let converging = try await partitionReader.debugUsageSummary()
        XCTAssertEqual(converging?.authority?.digest, key.claimDigest)
        XCTAssertEqual(converging?.accepted?.manifest.claim, firstPlan.key.claimDigest)
        try await first.pull()
        let loser = try await first.usageClaimStatus(firstPlan.key)
        XCTAssertEqual(loser, .superseded(winner: key))
        try await expectProtocolError("usage_projector_superseded") {
            try await publish(first, key: firstPlan.key)
        }
        let winnerStatus = try await second.usageClaimStatus(key)
        XCTAssertEqual(winnerStatus, .current)
        let bRows = try await second.store.visible(owner: bID, collection: SyncCollection.usageSummary)
        let cRows = try await second.store.visible(owner: cID, collection: SyncCollection.usageSummary)
        XCTAssertEqual(bRows.count, bID == winner ? 2 : 3)
        XCTAssertEqual(cRows.count, cID == winner ? 2 : 3)
    }

    func testRestartWithAndWithoutCheckpoint() async throws {
        for accepted in [false, true] {
            let (relay, nodes) = try await group()
            defer { relay.kill() }
            let a = try await claim(nodes[0])
            try await publish(nodes[0], key: a)
            try await nodes[1].pull()
            if accepted {
                let result = try await SyncViewer(engine: nodes[1]).debugUsageSummary()
                XCTAssertEqual(result?.accepted?.manifest.claim, a.claimDigest)
            }
            // A deliberately faulty old publisher left an incomplete last
            // head, then was revoked. Drained peers cannot use its records.
            try await publishLegacyIncompleteSummary(nodes[0])
            try await nodes[1].revoke(device: a.device)
            guard case let .needsRecovery(recovery) = try await preview(nodes[1]),
                  let restart = recovery.restart else { return XCTFail("Expected restart confirmation") }
            try await expectProtocolError("usage_claim_confirmation") {
                _ = try await nodes[1].commitUsageClaim(restart, currentPricing: { [price] in price })
            }
            let key = try await nodes[1].commitUsageClaim(restart, confirmRestart: true, currentPricing: { [price] in price })
            let rows = try await nodes[1].store.visible(owner: key.device, collection: SyncCollection.usageSummary)
            XCTAssertEqual(rows.count, accepted ? 2 : 1)
            let result = try await SyncViewer(engine: nodes[1]).debugUsageSummary()
            XCTAssertEqual(result?.authority?.reason, "restart")
            XCTAssertEqual(result?.authority?.predecessorManifest != nil, accepted)
        }
    }
}


extension UsageAuthorityClaimTests {
    private func advanceUsage(_ engine: DeviceSyncEngine) async throws -> SyncUsageSummary.InputHead {
        try await engine.submit(collection: SyncCollection.usage, changes: [])
        let current = try await engine.member()
        let written = try await engine.store.head(.init(workspace: current.workspace, collection: "usage", owner: current.device),
                                                  phase: .writer)
        let head = try XCTUnwrap(written)
        return .init(owner: current.device, checkpoint: head.checkpoint)
    }

    func testLocallyAcceptedNewerInputRaisesCheckpointFloor() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let older = try await advanceUsage(nodes[0])
        let newer = try await advanceUsage(nodes[0])
        try await publish(nodes[0], key: a, inputs: [newer])
        try await nodes[1].pull()
        let accepted = try await SyncViewer(engine: nodes[1]).debugUsageSummary()
        XCTAssertEqual(accepted?.accepted?.manifest.inputs, [newer])
        try await publish(nodes[0], key: a, inputs: [older])
        let b = try await claim(nodes[1])
        let rows = try await nodes[1].store.visible(owner: b.device, collection: SyncCollection.usageSummary)
        let row = try XCTUnwrap(rows.first { $0["id"]?.text == "checkpoint/2" })
        let checkpoint = try SyncUsageSummary.Checkpoint(row)
        XCTAssertEqual(checkpoint.predecessorInputs, [older])
        XCTAssertEqual(checkpoint.requiredInputs, [newer])

        guard case let .needsRecovery(unpublished) = try await preview(nodes[2]) else {
            return XCTFail("Expected recovery when the parent has never published")
        }
        XCTAssertEqual(unpublished.requiredInputs, [newer])

        // The higher epoch cannot pass A8 even on a reader with no watermark.
        try await publish(nodes[1], key: b, inputs: [older])
        try await nodes[2].pull()
        let cold = try await SyncViewer(engine: nodes[2]).debugUsageSummary()
        XCTAssertEqual(cold?.status, .behind)
        XCTAssertNil(cold?.accepted)

        // Recovery diagnostics carry the floor of the unpublished parent.
        try await publish(nodes[1], key: b, inputs: [])
        guard case let .needsRecovery(recovery) = try await preview(nodes[2]) else {
            return XCTFail("Expected recovery for a predecessor below its checkpoint")
        }
        XCTAssertEqual(recovery.requiredInputs, [newer])
    }

    func testEqualHeadDifferentHashStopsTakeover() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let head = try await advanceUsage(nodes[0])
        try await publish(nodes[0], key: a, inputs: [head])
        try await nodes[1].pull()
        _ = try await SyncViewer(engine: nodes[1]).debugUsageSummary()
        let conflicting = SyncUsageSummary.InputHead(owner: a.device,
            checkpoint: .init(number: head.number, hash: String(repeating: "g", count: 43)))
        try await publish(nodes[0], key: a, inputs: [conflicting], dayCount: 1)
        guard case let .inputConflict(input) = try await preview(nodes[1]) else {
            return XCTFail("Expected a conflicting hash")
        }
        XCTAssertEqual(input.owner, a.device)
        XCTAssertEqual(input.head, head.number)
        try await assertNoClaim(nodes[1], observer: nodes[0])
    }

    func testDataChangesInvalidatePriceConfirmationBeforeSigning() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let updated = UsageSummaryInput.Pricing(revision: "test-b", digest: String(repeating: "B", count: 43))
        guard case let .confirmPrice(plan) = try await preview(nodes[1], pricing: updated) else {
            return XCTFail("Expected a price confirmation")
        }
        try await expectProtocolError("usage_claim_changed") {
            _ = try await nodes[1].commitUsageClaim(plan, confirmPrice: true, currentPricing: { updated },
                beforeSigning: {
                    try await nodes[0].submit(collection: SyncCollection.usage, changes: [])
                    try await nodes[1].catchUp()
                })
        }
        try await assertNoClaim(nodes[1], observer: nodes[0])
    }
}


extension UsageAuthorityClaimTests {
    func testPriceConfirmationRequiresDifferenceReport() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let updated = UsageSummaryInput.Pricing(revision: price.revision, digest: String(repeating: "B", count: 43))
        guard case let .confirmPrice(plan) = try await nodes[1].prepareUsageClaim(now: now, pricing: updated) else {
            return XCTFail("Expected confirmation even when only the digest changed")
        }
        try await expectProtocolError("usage_claim_confirmation") {
            _ = try await nodes[1].commitUsageClaim(plan, confirmPrice: true, currentPricing: { updated })
        }
        try await assertNoClaim(nodes[1], observer: nodes[0])
    }
}


extension UsageAuthorityClaimTests {
    func testGenericSubmitCannotBypassUsageAuthoritySigningGate() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let id = try await owner(nodes[0])
        try await expectProtocolError("usage_claim_requires_authorization") {
            try await nodes[0].submit(collection: SyncCollection.usageSummary,
                changes: [.init(identifier: "authority/1/\(id)", payload: nil)])
        }
        try await expectProtocolError("usage_claim_requires_authorization") {
            try await nodes[0].submit(collection: SyncCollection.usageSummary,
                changes: [.init(identifier: "manifest", payload: nil)])
        }
        try await assertNoClaim(nodes[0], observer: nodes[1])
    }
}

extension UsageAuthorityClaimTests {
    private func publishLegacyIncompleteSummary(_ engine: DeviceSyncEngine) async throws {
        try await engine.exclusive {
            let work = DeviceSyncEngine.plaintext([], reset: false, complete: false)
            let pending = try await engine.makeCommit(SyncCollection.usageSummary, work: work)
            try await engine.store.save(pending)
            try await engine.send(pending)
        }
    }

    func testFirstIncompleteSummaryHeadBlocksInitialClaim() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        try await publishLegacyIncompleteSummary(nodes[0])
        let result = try await preview(nodes[1])
        guard case let .waitingForSummary(owner) = result else {
            return XCTFail("Expected a summary stream wait")
        }
        let source = try await self.owner(nodes[0])
        XCTAssertEqual(owner, source)
    }

    func testGenericSummarySubmissionRejectsIncompleteHead() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        try await expectProtocolError("usage_summary_incomplete_commit") {
            try await nodes[0].submit(collection: SyncCollection.usageSummary, changes: [], complete: false)
        }
    }

    func testTakeoverFallbackRejectsAdoptedManifestMissingVisibleInputOwner() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let parent = try await claim(nodes[0])
        try await publish(nodes[0], key: parent)
        try await nodes[1].pull()
        let initial = try await SyncViewer(engine: nodes[1]).debugUsageSummary()
        let accepted = try XCTUnwrap(initial?.accepted)
        XCTAssertTrue(accepted.manifest.inputs.isEmpty)

        // An empty reset is still a verified usage input. The candidate and
        // saved fallback are the same manifest, which omits that owner.
        try await nodes[0].submit(collection: "usage", changes: [], reset: true)
        guard case let .needsRecovery(recovery) = try await preview(nodes[1]) else {
            return XCTFail("Expected A8 to disqualify both copies of the manifest")
        }
        XCTAssertEqual(recovery.parentClaim, parent.claimDigest)
    }

    func testClosedGrantSurvivesRevocationPullThatClearsIncompleteSummary() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let (subject, _) = try await createSharedSubject(nodes[0])
        try await nodes[1].pull()
        let withdrawal = try await nodes[1].prepareUsageDecision(.withdraw(subject: subject), now: now)
        _ = try await nodes[1].commitUsageDecision(withdrawal)
        let grant = try XCTUnwrap(withdrawal.payload["grant"]?.text)
        let publisher = try await owner(nodes[1])
        let collection = SyncCollection.usageSummary
        let scope = SyncScope(workspace: relay.workspace, collection: collection, owner: publisher)

        try await nodes[2].pull()
        let closedBefore = try await nodes[2].store.closedUsageGrants(workspace: relay.workspace)
        XCTAssertTrue(closedBefore.contains(grant))
        try await publishLegacyIncompleteSummary(nodes[1])
        try await nodes[2].pull()
        let verified = try await nodes[2].store.head(scope, phase: .staged)
        let visibleBefore = try await nodes[2].store.head(scope, phase: .visible)
        XCTAssertEqual(verified?.complete, false)
        XCTAssertNotNil(visibleBefore)

        try await nodes[0].revoke(device: publisher)
        try await nodes[2].pull()
        let visibleAfter = try await nodes[2].store.head(scope, phase: .visible)
        let closedAfter = try await nodes[2].store.closedUsageGrants(workspace: relay.workspace)
        XCTAssertNil(visibleAfter)
        XCTAssertEqual(closedAfter, closedBefore)
    }

    func testTakeoverUsesAdoptedParentWhilePublicationIsUpdating() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        try await nodes[1].pull()
        let accepted = try await SyncViewer(engine: nodes[1]).debugUsageSummary()?.accepted
        let predecessor = try XCTUnwrap(accepted)
        try await publish(nodes[0], key: a, dayCount: 1)
        let takeover = try await plan(nodes[1])
        XCTAssertEqual(takeover.predecessor?.manifest.digest, predecessor.manifest.digest)
    }
}

extension UsageAuthorityClaimTests {
    func testRetentionChangeInvalidatesConfirmationAtEqualHeads() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let updated = UsageSummaryInput.Pricing(revision: "test-b", digest: String(repeating: "g", count: 43))
        guard case let .confirmPrice(plan) = try await preview(nodes[1], pricing: updated) else {
            return XCTFail("Expected price confirmation")
        }
        _ = try await nodes[1].prepareUsageClaim(now: now + 86_400, pricing: updated)
        try await expectProtocolError("usage_claim_changed") {
            _ = try await nodes[1].commitUsageClaim(plan, confirmPrice: true, currentPricing: { updated })
        }
    }

    func testClaimReplaySettlesInsteadOfPublishingWhenFeatureIsOff() async throws {
        try await exerciseReplay(landed: false)
    }

    func testClaimWithLostReceiptSettlesFromVerifiedHead() async throws {
        try await exerciseReplay(landed: true)
    }

    func testRevokedOutboxSettlesAgainstSignedRosterLast() async throws {
        try await exerciseReplay(landed: false, revoked: true)
        try await exerciseReplay(landed: true, revoked: true)
    }

    private func exerciseReplay(landed: Bool, revoked: Bool = false) async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let id = try await owner(nodes[0])
        let current = try await nodes[0].member()
        let recordID = "authority/1/\(id)"
        let wire: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_authority"), "id": .string(recordID),
            "epoch": .int(1), "publisher": .string(id), "previous_claim": .null,
            "predecessor_manifest": .null, "roster_version": .int(try XCTUnwrap(current.pin?.latest).version),
            "reason": .string("initial"), "created_at": .int(now)
        ])
        let work = DeviceSyncEngine.plaintext([.init(identifier: recordID, payload: wire)], reset: false, complete: true)
        let pending = try await nodes[0].makeCommit(SyncCollection.usageSummary, work: work, authorizeUsageAuthority: .loopbackFixture)
        try await nodes[0].store.save(pending)
        if landed {
            _ = try await current.relay.commits(current.workspace, token: current.identity.token, bytes: pending.body)
        }
        if revoked {
            try await nodes[1].revoke(device: id)
            let roster = try await nodes[1].member().pin?.latest
            try await nodes[0].confirmRoster(XCTUnwrap(roster), current: current)
            if landed {
                try await nodes[0].flush(SyncCollection.usageSummary)
            } else {
                try await expectInvalidatedRetry {
                    try await nodes[0].flush(SyncCollection.usageSummary)
                }
            }
        } else if landed {
            try await nodes[0].pull()
        } else {
            await nodes[0].stop()
            _ = try await nodes[0].restoreFromDisk()
            try await expectProtocolError("usage_authority_outcome_pending") {
                try await nodes[0].flush(SyncCollection.usageSummary)
            }
        }
        if landed {
            let head = try await nodes[0].store.head(.init(workspace: current.workspace,
                collection: SyncCollection.usageSummary, owner: id), phase: .writer)
            XCTAssertEqual(head?.number, 1)
            let remaining = try await nodes[0].store.pending(SyncCollection.usageSummary)
            XCTAssertTrue(remaining.isEmpty)
        } else {
            let remaining = try await nodes[0].store.pending(SyncCollection.usageSummary)
            XCTAssertEqual(remaining.first?.body, pending.body)
        }
    }
}

extension UsageAuthorityClaimTests {
    func testInvalidRestartClaimBlocksInitial() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let current = try await nodes[0].member()
        let id = "authority/1/\(current.device)"
        let wire: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_authority"), "id": .string(id),
            "epoch": .int(1), "publisher": .string(current.device), "previous_claim": .null,
            "predecessor_manifest": .string(price.digest), "roster_version": .int(try XCTUnwrap(current.pin?.latest).version),
            "reason": .string("restart"), "created_at": .int(now)
        ])
        let work = DeviceSyncEngine.plaintext([.init(identifier: id, payload: wire)], reset: false, complete: true)
        let pending = try await nodes[0].makeCommit(SyncCollection.usageSummary, work: work,
                                                    authorizeUsageAuthority: .loopbackFixture)
        try await nodes[0].send(pending)
        guard case let .needsRecovery(recovery) = try await preview(nodes[1]) else {
            return XCTFail("An invalid restart is not an empty group")
        }
        XCTAssertNil(recovery.restart)
    }

    func testProjectorSigningRejectsManifestForAnotherClaim() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let key = try await claim(nodes[0])
        let wire: SyncJSON = .object(["id": .string("manifest"), "kind": .string("usage_summary_manifest"),
                                     "authority_claim": .string(price.digest)])
        let work = DeviceSyncEngine.plaintext([.init(identifier: "manifest", payload: wire)], reset: false, complete: true)
        try await expectProtocolError("usage_authority_scope") {
            _ = try await nodes[0].makeCommit(SyncCollection.usageSummary, work: work,
                                              authorizeUsageAuthority: .projector(key))
        }
    }
}

extension UsageAuthorityClaimTests {
    func testAuthorityPriceIdentitySortsAndRoundsResolvedRows() throws {
        let rows: [EffectiveModelPricingRow] = [
            .init(provider: .codex, model: " Z ", inputPerMillion: 0.000_002_5, outputPerMillion: 0.000_003_5),
            .init(provider: .claude, model: "a", inputPerMillion: 1, outputPerMillion: 2)
        ]
        let expected = try SyncJSON.decode(Data("""
            {"revision":"fixture","rows":[["claude","a",1000000,2000000,null,null,null,null,null,null,null,null,null],
            ["codex","z",2,4,null,null,null,null,null,null,null,null,null]]}
            """.utf8))
        let actual = try UsageAuthorityPricing.identity(revision: "fixture", rows: rows)
        XCTAssertEqual(actual.digest, try SyncUsageSummary.pricingDigest(expected))
    }
}

private actor ClaimReviewTransport {
    private var refusal: (Int, String, SyncJSON?, (@Sendable () async throws -> Void)?)?
    private var drop = false
    private var timeoutInsteadOfCancellation = false
    private var delayed: URLRequest?
    private var failFeed = false
    private(set) var intercepted = 0
    func arm(status: Int, code: String, head: SyncJSON? = nil, beforeResponse: (@Sendable () async throws -> Void)? = nil) {
        refusal = (status, code, head, beforeResponse)
    }
    func dropNextCommit(timingOut: Bool = false) {
        drop = true
        timeoutInsteadOfCancellation = timingOut
    }
    func failNextFeed() { failFeed = true }

    func deliverDelayedCommit() async throws {
        let request = try XCTUnwrap(delayed)
        delayed = nil
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    func send(_ request: URLRequest) async throws -> SyncRelayClient.Response {
        if failFeed && request.url?.lastPathComponent == "changes" {
            failFeed = false
            return .init(status: 503, body: Data(), retryAfter: nil)
        }
        if request.url?.lastPathComponent == "commits",
           let bytes = request.httpBody,
           (try? SyncJSON.parse(bytes)["head"]?["collection"]?.text) == SyncCollection.usageSummary {
            intercepted += 1
            if drop {
                drop = false
                delayed = request
                if timeoutInsteadOfCancellation { throw URLError(.timedOut) }
                throw CancellationError()
            }
            if let failure = refusal {
                refusal = nil
                try await failure.3?()
                let body = try SyncJSON.object(["error": .string(failure.1)]).setting("head", failure.2).encoded()
                return .init(status: failure.0, body: body, retryAfter: nil)
            }
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        return .init(status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }
}

extension UsageAuthorityClaimTests {
    func testClaimRefusalNeverResignsOrLeavesPartOfPair() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        for (status, code, expected) in [(507, "storage_pressure", SyncRelayError.storagePressure),
                                         (409, "roster_conflict", .rosterConflict),
                                         (409, "stale_generation", .staleGeneration)] {
            let proposal = try await plan(nodes[1])
            let before = await transport.intercepted
            await transport.arm(status: status, code: code)
            do {
                _ = try await nodes[1].commitUsageClaim(proposal, currentPricing: { [price] in price })
                XCTFail("Expected refusal")
            } catch let error as SyncRelayError {
                XCTAssertEqual(error, expected)
            }
            let after = await transport.intercepted
            XCTAssertEqual(after, before + 1)
            try await assertNoClaim(nodes[1], observer: nodes[0])
        }
    }

    func testLiveUnchangedClaimRetriesTheSameSignedEnvelope() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let b = try await plan(nodes[1])
        await transport.dropNextCommit()
        do {
            _ = try await nodes[1].commitUsageClaim(b, currentPricing: { [price] in price })
            XCTFail("Expected an unknown delivery outcome")
        } catch {}
        let before = try await nodes[1].store.pending(SyncCollection.usageSummary)
        let signed = try SyncHead(XCTUnwrap(SyncJSON.parse(XCTUnwrap(before.first).body)["head"]))
        try await nodes[1].pull()
        let writer = try await nodes[1].store.head(signed.scope, phase: .writer)
        XCTAssertEqual(writer?.checkpoint, signed.checkpoint)
        let accepted = try await SyncViewer(engine: nodes[1]).debugUsageSummary()?.authority
        XCTAssertEqual(accepted?.digest, b.key.claimDigest)
    }

    func testUndeliveredSiblingDoesNotPublishAfterAnotherMacTakesOver() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(3, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let b = try await plan(nodes[1])
        await transport.dropNextCommit()
        do {
            _ = try await nodes[1].commitUsageClaim(b, currentPricing: { [price] in price })
            XCTFail("Expected an unknown delivery outcome")
        } catch {}
        let pending = try await nodes[1].store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(pending.count, 1)
        let c = try await claim(nodes[2])
        let attempts = await transport.intercepted
        try await expectInvalidatedRetry { try await nodes[1].flush(SyncCollection.usageSummary) }
        let after = await transport.intercepted
        XCTAssertEqual(after, attempts)
        let retained = try await nodes[1].store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(retained.first?.body, pending.first?.body)
        let selected = try await SyncViewer(engine: nodes[1]).debugUsageSummary()?.authority
        XCTAssertEqual(selected?.digest, c.claimDigest)
    }

    func testUsageCatchUpAllowsFreshTakeover() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let work = DeviceSyncEngine.plaintext([], reset: false, complete: true)
        let future = try await nodes[0].makeCommit(SyncCollection.usage, work: work)
        let head = try SyncHead(XCTUnwrap(SyncJSON.parse(future.body)["head"]))
        let floor = SyncUsageSummary.InputHead(owner: a.device, checkpoint: head.checkpoint)
        try await publish(nodes[0], key: a, inputs: [floor])
        guard case let .catchingUp(waiting) = try await preview(nodes[1]), waiting == [floor] else {
            return XCTFail("Expected the future head to block takeover")
        }
        try await nodes[0].send(future)
        let b = try await claim(nodes[1])
        let selected = try await SyncViewer(engine: nodes[1]).debugUsageSummary()?.authority
        XCTAssertEqual(selected?.digest, b.claimDigest)
    }
}

extension UsageAuthorityClaimTests {
    func testHeartbeatVersionAloneDoesNotInvalidateConfirmation() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let heartbeat: SyncJSON = .object([
            "name": .string("Mac A"), "platform": .string("macos"), "app_version": .string("1"),
            "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)
        ])
        try await nodes[0].sendHeartbeat(heartbeat)
        try await publish(nodes[0], key: a)
        let price = UsageSummaryInput.Pricing(revision: "fixture-b", digest: String(repeating: "g", count: 43))
        guard case let .confirmPrice(plan) = try await preview(nodes[1], pricing: price) else {
            return XCTFail("Expected a price confirmation")
        }
        try await nodes[0].sendHeartbeat(heartbeat.setting("app_version", .string("2")))
        _ = try await nodes[1].commitUsageClaim(plan, confirmPrice: true, currentPricing: { price })
    }

    func testRuntimePriceReportUsesVerifiedOldTableAndRejectsReloadRoundTrip() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let original = PricingResolver.active
        let alternate = PricingDataSet(schemaVersion: original.schemaVersion, updatedAt: original.updatedAt,
            calculationVersion: original.calculationVersion + 1, providers: original.providers)
        let old = try UsageAuthorityPricing.identity(revision: PricingResolver.revision(of: original),
                                                    rows: original.effectiveModelPrices)
        try await publish(nodes[0], key: a, pricing: old)
        let database = await nodes[1].store.databaseURL
        let base = database.deletingLastPathComponent().deletingLastPathComponent()
        let root = base.deletingLastPathComponent()
        let cache = PricingResolver.cacheFileURL(homeDirectory: root.path)
        defer { PricingResolver.forgetCachedStateForTests() }
        func reload(_ value: PricingDataSet) throws {
            try JSONEncoder().encode(value).write(to: cache, options: .atomic)
            _ = PricingResolver.reloadIfChanged(homeDirectory: root.path)
        }

        try reload(alternate)
        guard case let .ready(missing) = try await nodes[1].prepareUsageClaim(now: now) else {
            return XCTFail("Expected a result-only report")
        }
        XCTAssertEqual(missing.priceChange?.difference?.comparison?.attribution, .resultOnly)
        XCTAssertEqual(missing.priceChange?.difference?.comparison?.unattributedMicros, 0)
        try UsageAuthorityPriceHistory.remember(original, identity: old, at: VibeBarLocalStore.usageAuthorityPriceHistory(in: base))
        guard case let .ready(verified) = try await nodes[1].prepareUsageClaim(now: now) else {
            return XCTFail("Expected repricing with the verified old table")
        }
        XCTAssertEqual(verified.priceChange?.difference?.comparison?.attribution, .complete)
        XCTAssertEqual(verified.priceChange?.difference?.comparison?.priceEffect, 0)
        try reload(original)
        try reload(alternate)
        try await expectProtocolError("usage_claim_changed") {
            _ = try await nodes[1].commitUsageClaim(verified, confirmPrice: true)
        }
    }
}

extension UsageAuthorityClaimTests {
    private func publishOrphan(_ engine: DeviceSyncEngine, parent: String? = nil) async throws {
        let current = try await engine.member()
        let id = "authority/2/\(current.device)"
        let wire: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_authority"), "id": .string(id),
            "epoch": .int(2), "publisher": .string(current.device), "previous_claim": .string(parent ?? price.digest),
            "predecessor_manifest": .null, "roster_version": .int(try XCTUnwrap(current.pin?.latest).version),
            "reason": .string("takeover"), "created_at": .int(now)
        ])
        let claim = try SyncUsageSummary.Claim(wire)
        let checkpoint: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_checkpoint"), "id": .string("checkpoint/2"),
            "authority_claim": .string(claim.digest), "predecessor_claim": .string(parent ?? price.digest),
            "predecessor_manifest": .null, "required_inputs": .array([]), "predecessor_inputs": .array([]),
            "projection_version": .null, "pricing_revision": .null, "pricing_digest": .null,
            "summary_digest": .null, "day_count": .null, "state_count": .null, "created_at": .int(now)
        ])
        let work = DeviceSyncEngine.plaintext([.init(identifier: id, payload: wire),
            .init(identifier: "checkpoint/2", payload: checkpoint)], reset: false, complete: true)
        let pending = try await engine.makeCommit(SyncCollection.usageSummary, work: work,
                                                  authorizeUsageAuthority: .loopbackFixture)
        try await engine.send(pending)
    }

    func testOrphanOffersExplicitRestartWithLossBoundaryAfterDrain() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        try await publishOrphan(nodes[0])
        guard case let .needsRecovery(recovery) = try await preview(nodes[1]),
              let restart = recovery.restart else { return XCTFail("Expected a drained restart option") }
        XCTAssertEqual(recovery.missingParents, [price.digest])
        XCTAssertNotNil(recovery.finalResultsUnverifiableThrough)
        try await expectProtocolError("usage_claim_confirmation") {
            _ = try await nodes[1].commitUsageClaim(restart, currentPricing: { [price] in price })
        }
    }

    func testUsedEpochRequiresAnotherMacToTakeOver() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        try await publishOrphan(nodes[1])
        guard case .epochOccupied(2) = try await preview(nodes[1]) else {
            return XCTFail("Expected the immutable epoch to require a different claimant")
        }
    }
}

extension UsageAuthorityClaimTests {
    func testOldOrphanChainReturningSuspendsRestartedAuthority() async throws {
        let (relay, enrolled) = try await group(3)
        // The restart must win the root UUID tie when history is absent.
        let first = try await owner(enrolled[1])
        let second = try await owner(enrolled[2])
        let nodes = first < second ? enrolled : [enrolled[0], enrolled[2], enrolled[1]]
        defer { relay.kill() }
        let source = try await nodes[2].member()
        let id = "authority/1/\(source.device)"
        let parent: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_authority"), "id": .string(id),
            "epoch": .int(1), "publisher": .string(source.device), "previous_claim": .null,
            "predecessor_manifest": .null, "roster_version": .int(try XCTUnwrap(source.pin?.latest).version),
            "reason": .string("initial"), "created_at": .int(now)
        ])
        let work = DeviceSyncEngine.plaintext([.init(identifier: id, payload: parent)], reset: false, complete: true)
        let oldClaim = try SyncUsageSummary.Claim(parent)
        let delayed = try await nodes[2].makeCommit(SyncCollection.usageSummary, work: work,
                                                    authorizeUsageAuthority: .loopbackFixture)
        try await publishOrphan(nodes[0], parent: oldClaim.digest)
        guard case let .needsRecovery(recovery) = try await preview(nodes[1]), let restart = recovery.restart else {
            return XCTFail("Expected an explicit restart")
        }
        let restarted = try await nodes[1].commitUsageClaim(restart, confirmRestart: true, currentPricing: { [price] in price })
        try await publish(nodes[1], key: restarted)
        let reader = SyncViewer(engine: nodes[1])
        let adopted = try await reader.debugUsageSummary()?.accepted
        XCTAssertEqual(adopted?.manifest.claim, restarted.claimDigest)
        try await nodes[2].send(delayed)
        try await nodes[1].pull()
        let bareRoot = try await reader.debugUsageSummary()
        XCTAssertNotEqual(bareRoot?.status, .authorityConflict)
        let oldResult: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_manifest"), "id": .string("manifest"),
            "authority_claim": .string(oldClaim.digest), "projection_version": .int(1),
            "pricing_revision": .string(price.revision), "pricing_digest": .string(price.digest),
            "inputs": .array([]), "unrecoverable_through": .null, "generated_at": .int(now),
            "day_count": .int(0), "state_count": .int(0),
            "summary_digest": .string(try SyncUsageSummary.summaryDigest(days: [], states: []))
        ])
        let recoveredWork = DeviceSyncEngine.plaintext([.init(identifier: "manifest", payload: oldResult)], reset: false, complete: true)
        let recovered = try await nodes[2].makeCommit(SyncCollection.usageSummary, work: recoveredWork,
                                                      authorizeUsageAuthority: .loopbackFixture)
        try await nodes[2].send(recovered)
        try await nodes[1].pull()
        let conflict = try await reader.debugUsageSummary()
        XCTAssertEqual(conflict?.status, .authorityConflict)
        XCTAssertEqual(conflict?.accepted?.manifest.claim, restarted.claimDigest)
        try await nodes[0].pull()
        let independent = try await SyncViewer(engine: nodes[0]).debugUsageSummary()
        XCTAssertEqual(independent?.status, .authorityConflict)
        try await expectProtocolError("usage_authority_conflict") { try await publish(nodes[1], key: restarted) }
        // Retain a verified old result while the old publisher's manifest
        // disappears. The controls still prove conflict for this reader.
        let current = try await nodes[1].member()
        let mark = try await nodes[1].store.usageSummaryReadMark(includeDevice: true)
        let oldAuthority = SyncUsageSummary.Authority(chain: [oldClaim], validClaims: [:], checkpoints: [:], orphaned: [])
        let historical = try await reader.usageSummaryCandidate(authority: oldAuthority)
        let oldAccepted = try XCTUnwrap(historical)
        let saved = try await nodes[1].store.acceptUsageSummary(oldAccepted, mark: mark,
            workspace: current.workspace, previous: adopted?.manifest.digest)
        XCTAssertTrue(saved)
        let eraseWork = DeviceSyncEngine.plaintext([.init(identifier: "manifest", payload: nil)], reset: false, complete: true)
        let erase = try await nodes[2].makeCommit(SyncCollection.usageSummary, work: eraseWork,
                                                  authorizeUsageAuthority: .loopbackFixture)
        try await nodes[2].send(erase)
        try await nodes[1].pull()
        let retainedConflict = try await reader.debugUsageSummary()
        XCTAssertEqual(retainedConflict?.status, .authorityConflict)
        let fresh = try await nodes[1].member()
        let freshMark = try await nodes[1].store.usageSummaryReadMark()
        let withoutHistory = try await reader.usageSummaryControls(pin: XCTUnwrap(fresh.pin), mark: freshMark, previous: nil)
        XCTAssertEqual(withoutHistory?.authority.current?.digest, restarted.claimDigest)
        try await expectProtocolError("usage_authority_conflict") { try await publish(nodes[1], key: restarted) }

    }
}

extension UsageAuthorityClaimTests {
    func testIncompleteAndConflictStreamStatesInDrainedFeedBlockInitial() async throws {
        for state in ["incomplete", "conflict"] {
            let (relay, nodes) = try await group()
            defer { relay.kill() }
            let id = try await owner(nodes[0])
            try await nodes[1].store.seedClaimStream(owner: id, state: state)
            guard case let .waitingForSummary(owner) = try await preview(nodes[1]) else {
                return XCTFail("Expected a wait for the \(state) stream")
            }
            XCTAssertEqual(owner, id)
        }
    }

    func testRebuildingIndexAtSameUsageHeadInvalidatesConfirmation() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let usage = try await advanceUsage(nodes[0])
        try await publish(nodes[0], key: a, inputs: [usage])
        let changed = UsageSummaryInput.Pricing(revision: "test-b", digest: String(repeating: "g", count: 43))
        guard case let .confirmPrice(plan) = try await preview(nodes[1], pricing: changed) else {
            return XCTFail("Expected a price confirmation")
        }
        try await nodes[1].store.resetClaimIndexForTesting()
        await nodes[1].store.close()
        try await nodes[1].store.open()
        _ = try await preview(nodes[1], pricing: changed)
        try await expectProtocolError("usage_claim_changed") {
            _ = try await nodes[1].commitUsageClaim(plan, confirmPrice: true, currentPricing: { changed })
        }
    }
}

private extension SyncStore {
    func forgetUsageForClaimTest(owner: String) throws {
        try db().run("DELETE FROM streams WHERE collection=? AND owner=?", [.text(SyncCollection.usage), .text(owner)])
    }

    func seedClaimStream(owner: String, state: String, collection: String = SyncCollection.usageSummary) throws {
        try db().run("INSERT INTO streams(collection,owner,state) VALUES (?,?,?)",
                     [.text(collection), .text(owner), .text(state)])
    }

    func resetClaimIndexForTesting() throws {
        try db().exec("DELETE FROM usage_index_format")
    }
}

extension UsageAuthorityClaimTests {
    func testLateRetentionChangeCannotPassSigningGate() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let changed = UsageSummaryInput.Pricing(revision: "test-late", digest: String(repeating: "g", count: 43))
        guard case let .confirmPrice(proposal) = try await preview(nodes[1], pricing: changed) else {
            return XCTFail("Expected a price confirmation")
        }
        try await expectProtocolError("usage_claim_changed") {
            _ = try await nodes[1].commitUsageClaim(proposal, confirmPrice: true, currentPricing: { changed },
                afterPreviewCheck: {
                    let retention = try await nodes[1].store.metadata("usage_index_retention_start")?.number
                    try await nodes[1].store.setMetadata("usage_index_retention_start", .int(XCTUnwrap(retention) + 3600))
                })
        }
        try await assertNoClaim(nodes[1], observer: nodes[0])
    }

    func testCorruptPriceCacheAllowsInitialAndResultOnlyTakeover() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        func history(_ engine: DeviceSyncEngine) async -> URL {
            let db = await engine.store.databaseURL
            return VibeBarLocalStore.usageAuthorityPriceHistory(in: db.deletingLastPathComponent().deletingLastPathComponent())
        }
        let first = await history(nodes[0])
        try Data("broken".utf8).write(to: first)
        guard case let .ready(initial) = try await nodes[0].prepareUsageClaim(now: now) else {
            return XCTFail("Expected initial despite corrupt history")
        }
        let a = try await nodes[0].commitUsageClaim(initial)
        try await publish(nodes[0], key: a)
        let second = await history(nodes[1])
        try Data("broken".utf8).write(to: second)
        guard case let .ready(proposal) = try await nodes[1].prepareUsageClaim(now: now) else {
            return XCTFail("Equal totals should not require confirmation")
        }
        XCTAssertEqual(proposal.priceChange?.difference?.comparison?.attribution, .resultOnly)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.appendingPathExtension("bad").path))
    }

    func testPriceReportWaitsForUnverifiedFirstUsageHead() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let id = try await owner(nodes[2])
        try await nodes[1].store.seedClaimStream(owner: id, state: "incomplete", collection: SyncCollection.usage)
        guard case let .waitingForPriceInput(owner) = try await nodes[1].prepareUsageClaim(now: now) else {
            return XCTFail("Incomplete first usage head must block price consent")
        }
        XCTAssertEqual(owner, id)
        let controller = try await service(nodes[1])
        let result = await controller.takeOver()
        guard case .confirmPrice(let token, let price) = result else {
            return XCTFail("Expected partial takeover confirmation, got \(result)")
        }
        XCTAssertTrue(price.partial)
        XCTAssertNil(price.priceEffect)
        let state = await controller.state
        XCTAssertEqual(state.waitingForPriceInput, id)
        let accepted = await controller.confirm(token)
        XCTAssertEqual(accepted, .completed)
        await controller.suspend()
    }

    func testConcurrentRestartsConvergeWithoutReturnedHistory() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        try await publishOrphan(nodes[0])
        guard case let .needsRecovery(b) = try await preview(nodes[1]), let first = b.restart,
              case let .needsRecovery(c) = try await preview(nodes[2]), let second = c.restart else {
            return XCTFail("Expected restart plans in both partitions")
        }
        _ = try await nodes[2].commitUsageClaim(second, confirmRestart: true, currentPricing: { [price] in price },
            beforeSigning: { [price] in
                _ = try await nodes[1].commitUsageClaim(first, confirmRestart: true, currentPricing: { price })
            })
        try await nodes[0].pull()
        let result = try await SyncViewer(engine: nodes[0]).debugUsageSummary()
        XCTAssertNotEqual(result?.status, .authorityConflict)
        XCTAssertEqual(result?.authority?.publisher, min(first.key.device, second.key.device))
    }
}

extension UsageAuthorityClaimTests {
    func testUnknownClaimIsKeptUntilDelayedPostBecomesVisible() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let pending = try await fixtureInitialEnvelope(nodes[1])
        try await nodes[1].store.save(pending)
        await transport.dropNextCommit()
        do {
            try await nodes[1].send(pending)
            XCTFail("Expected the original POST to be delayed")
        } catch is CancellationError {}
        try await expectInvalidatedRetry { try await nodes[1].flush(SyncCollection.usageSummary) }
        let unknown = try await nodes[1].store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(unknown.first?.body, pending.body)
        try await transport.deliverDelayedCommit()
        try await nodes[1].pull()
        let cleared = try await nodes[1].store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(cleared.isEmpty)
    }

    private func fixtureInitialEnvelope(_ engine: DeviceSyncEngine, date: Int64? = nil) async throws -> SyncStore.Pending {
        let current = try await engine.member()
        let id = "authority/1/\(current.device)"
        let wire: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_authority"), "id": .string(id),
            "epoch": .int(1), "publisher": .string(current.device), "previous_claim": .null,
            "predecessor_manifest": .null, "roster_version": .int(try XCTUnwrap(current.pin?.latest).version),
            "reason": .string("initial"), "created_at": .int(date ?? now)
        ])
        return try await engine.makeCommit(SyncCollection.usageSummary,
            work: DeviceSyncEngine.plaintext([.init(identifier: id, payload: wire)], reset: false, complete: true),
            authorizeUsageAuthority: .loopbackFixture)
    }

    func testCompetingHashAtSameSequenceConclusivelyClosesEnvelope() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let pending = try await fixtureInitialEnvelope(nodes[0])
        let other = try await fixtureInitialEnvelope(nodes[0], date: now + 1)
        try await nodes[0].store.save(pending)
        let current = try await nodes[0].member()
        _ = try await current.relay.commits(current.workspace, token: current.identity.token, bytes: other.body)
        try await expectProtocolError("usage_claim_restart_required") { try await nodes[0].flush(SyncCollection.usageSummary) }
        let cleared = try await nodes[0].store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(cleared.isEmpty)
    }

    func testRestartReplaysStillAuthorizedEnvelope() async throws {
        try await exerciseColdClaimRetry(invalidate: false)
    }

    func testRestartRetainsInvalidatedUnknownEnvelopeAndReportsTerminalPlan() async throws {
        try await exerciseColdClaimRetry(invalidate: true)
    }

    private func exerciseColdClaimRetry(invalidate: Bool) async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a, pricing: UsageAuthorityPricing.current())
        guard case let .ready(plan) = try await nodes[1].prepareUsageClaim(now: now) else {
            return XCTFail("Expected an authorized takeover")
        }
        await transport.dropNextCommit()
        do {
            _ = try await nodes[1].commitUsageClaim(plan)
            XCTFail("Expected lost delivery")
        } catch is CancellationError {}
        let entries = try await nodes[1].store.pending(SyncCollection.usageSummary)
        let pending = try XCTUnwrap(entries.first)
        if invalidate { _ = try await advanceUsage(nodes[0]) }
        await nodes[1].stop()
        let restarted = await DeviceSyncEngine(store: nodes[1].store, vault: nodes[1].vault, allowLoopback: true, attempts: 1)
        _ = try await restarted.restoreFromDisk()
        try await restarted.debugEnableLegacyUsage()
        if invalidate {
            try await expectInvalidatedRetry { try await restarted.flush(SyncCollection.usageSummary) }
            let stillPending = try await restarted.store.pending(SyncCollection.usageSummary)
            XCTAssertEqual(stillPending.first?.body, pending.body)
        } else {
            try await restarted.pull()
            let result = try await SyncViewer(engine: restarted).debugUsageSummary()
            XCTAssertEqual(result?.authority?.digest, plan.key.claimDigest)
            let cleared = try await restarted.store.pending(SyncCollection.usageSummary)
            XCTAssertTrue(cleared.isEmpty)
        }
    }

    func testColdReaderIgnoresUnrelatedUnverifiedRevokedUsage() async throws {
        try await exerciseRevokedUsageRelevance(related: false)
    }

    func testColdReaderWaitsForRevokedUsageNamedByCandidate() async throws {
        try await exerciseRevokedUsageRelevance(related: true)
    }

    private func exerciseRevokedUsageRelevance(related: Bool) async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let source = try await advanceUsage(nodes[1])
        if related { try await publish(nodes[0], key: a, inputs: [source]) }
        try await nodes[2].pull()
        // Leave the authority's summary visible while simulating an unread
        // usage stream on the cold reader.
        try await nodes[2].store.forgetUsageForClaimTest(owner: source.owner)
        let observer = try await nodes[2].member()
        try await nodes[0].revoke(device: source.owner)
        let latest = try await nodes[0].member().pin?.latest
        try await nodes[2].confirmRoster(XCTUnwrap(latest), current: observer)
        let seen = try await SyncViewer(engine: nodes[2]).debugUsageSummary()
        if related {
            XCTAssertEqual(seen?.status, .waitingForEvidence)
            XCTAssertEqual(seen?.missingEvidence.first?.owner, source.owner)
            XCTAssertEqual(seen?.missingEvidence.first?.collection, SyncCollection.usage)
            XCTAssertNil(seen?.accepted)
        } else {
            XCTAssertEqual(seen?.accepted?.manifest.claim, a.claimDigest)
        }
    }

    func testColdReaderWaitsForRevokedSuccessorThenReportsMissingEvidence() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        try await nodes[2].pull()
        let observer = try await nodes[2].member()
        let b = try await claim(nodes[1])
        try await nodes[0].revoke(device: b.device)
        let latest = try await nodes[0].member().pin?.latest
        let roster = try XCTUnwrap(latest)
        try await nodes[2].confirmRoster(roster, current: observer)
        let reader = SyncViewer(engine: nodes[2])
        let waiting = try await reader.debugUsageSummary()
        XCTAssertEqual(waiting?.status, .waitingForEvidence)
        XCTAssertEqual(waiting?.missingEvidence.first?.owner, b.device)
        XCTAssertEqual(waiting?.missingEvidence.first?.collection, SyncCollection.usageSummary)
        XCTAssertNil(waiting?.accepted)
        try await nodes[2].store.recordUsageSummaryDrain(roster: roster)
        let missing = try await reader.debugUsageSummary()
        XCTAssertEqual(missing?.status, .recoveryRequired)
        XCTAssertNil(missing?.accepted)
    }
}

extension UsageAuthorityClaimTests {
    private func createSharedSubject(_ engine: DeviceSyncEngine, producer: UUID = UUID()) async throws -> (String, UUID) {
        let workspace = UUID()
        let plan = try await engine.prepareUsageDecision(
            .legacyRoot(workspace: workspace, producer: producer, name: "Build host", timeZone: "UTC"), now: now)
        _ = try await engine.commitUsageDecision(plan)
        return (UsageSummaryInput.subjectID(workspace: workspace.uuidString.lowercased(),
                                           producer: producer.uuidString.lowercased()), producer)
    }

    func testSubjectRenameIsReadByPeerAndStaleConfirmationCannotSign() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        _ = try await claim(nodes[0])
        let (subject, _) = try await createSharedSubject(nodes[0])
        let stale = try await nodes[0].prepareUsageDecision(.rename(subject: subject, name: "Stale"), now: now)
        let rename = try await nodes[0].prepareUsageDecision(.rename(subject: subject, name: "New name"), now: now)
        _ = try await nodes[0].commitUsageDecision(rename)
        try await expectProtocolError("usage_decision_changed") {
            _ = try await nodes[0].commitUsageDecision(stale)
        }
        try await nodes[1].pull()
        let read = try await nodes[1].usageDecisions(now: now)
        XCTAssertEqual(read.subjects.selected[subject]?.name, "New name")
    }

    func testLocalWithdrawalSurvivesRefusalAndRequiresNamedRestore() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let importer = nodes[1]
        try await importer.debugEnableLegacyUsage()
        let (subject, producer) = try await createSharedSubject(importer)
        let withdraw = try await importer.prepareUsageDecision(.withdraw(subject: subject), now: now)
        await transport.arm(status: 507, code: "storage_pressure")
        do {
            _ = try await importer.commitUsageDecision(withdraw)
            XCTFail("Expected remote refusal")
        } catch SyncRelayError.storagePressure {}
        let view = try await importer.legacyForwardingControls(now: now)
        XCTAssertFalse(view.subjects[subject]?.sharing ?? true)
        let local = try await importer.usageDecisions(now: now)
        XCTAssertEqual(local.subjects.grants[subject]?.status, .waiting)
        let workspace = try XCTUnwrap(view.subjects[subject]?.legacyWorkspace.flatMap(UUID.init))
        try await expectProtocolError("usage_sharing_paused") {
            try await importer.shareLegacyHistory(workspace: workspace, producer: producer, name: "Linux",
                timeZone: "UTC", enabled: true, now: self.now)
        }
        let via = producer.uuidString.lowercased()
        let writer = try await importer.legacyForwardingWriter(now: now)
        let recordID = "v1cov/\(subject)"
        let payload: SyncJSON = .object(["id": .string(recordID), "kind": .string("usage_legacy_coverage"),
                                        "subject": .string(subject), "via": .string(via)])
        try await expectProtocolError("legacy_sharing_changed") {
            try await importer.submitLegacyUsage([.init(identifier: recordID, payload: payload)],
                boundTo: writer.binding, expectedHead: writer.head ?? 0, complete: true)
        }
        try await nodes[0].pull()
        let remote = try await nodes[0].usageDecisions(now: now)
        XCTAssertEqual(remote.subjects.selected[subject]?.sharing, true)
        await importer.stop()
        try await importer.restoreFromDisk()
        try await importer.debugEnableLegacyUsage()
        let reopened = try await importer.legacyForwardingControls(now: now)
        XCTAssertFalse(reopened.subjects[subject]?.sharing ?? true)
        try await expectProtocolError("usage_decision_withdrawal") {
            _ = try await importer.prepareUsageDecision(.restore(subject: subject, withdrawal: self.price.digest), now: self.now)
        }
        let retry = try await importer.prepareUsageDecision(.withdraw(subject: subject), now: now + 1)
        XCTAssertEqual(retry.payload, withdraw.payload)
        let digest = try await importer.commitUsageDecision(retry)
        let delivered = try await importer.usageDecisions(now: now)
        XCTAssertEqual(delivered.subjects.grants[subject]?.status, .closed)
        let restore = try await importer.prepareUsageDecision(.restore(subject: subject, withdrawal: digest), now: now + 2)
        _ = try await importer.commitUsageDecision(restore)
        let restored = try await importer.legacyForwardingControls(now: now)
        XCTAssertFalse(restored.paused.contains(subject))
        XCTAssertTrue(restored.subjects[subject]?.sharing == true)
    }

    func testExplicitMarkerDecisionAndStaleClaimRefusesSignature() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let (subject, producer) = try await createSharedSubject(nodes[0])
        let (writer, writerID, marker) = try await enrollDecisionWriter(host: nodes[0], producer: producer)
        let link = try await nodes[0].prepareUsageDecision(.bind(subject: subject, writer: writerID), now: now)
        _ = try await nodes[0].commitUsageDecision(link)
        try await nodes[1].pull()
        let observed = try await nodes[1].usageDecisions(now: now)
        XCTAssertEqual(observed.writers[writerID]?.link, "bound")
        let h = try XCTUnwrap(observed.writers[writerID]?.lower)
        let bounds = UsageAuthorityBounds(observed)
        let via = producer.uuidString.lowercased()
        XCTAssertTrue(bounds.includesLegacy(via: via, timestamp: h - 1))
        XCTAssertFalse(bounds.includesLegacy(via: via, timestamp: h))
        XCTAssertFalse(bounds.includesWriter(writerID, timestamp: h - 1))
        XCTAssertTrue(bounds.includesWriter(writerID, timestamp: h))
        let named = try await nodes[0].prepareUsageDecision(.rename(subject: subject, name: "Linked host"), now: now)
        _ = try await nodes[0].commitUsageDecision(named)
        try await nodes[1].pull()
        let renamed = try await nodes[1].usageDecisions(now: now)
        XCTAssertEqual(renamed.subjects.selected[subject]?.name, "Linked host")
        XCTAssertEqual(renamed.writers[writerID]?.lower, h)
        try await writer.sendHeartbeat(marker.setting("replaces", marker["replaces"]!.setting("hour", .string("2026-12-23T20:00:00Z"))))
        try await nodes[1].pull()
        let unchanged = try await nodes[1].usageDecisions(now: now)
        XCTAssertEqual(unchanged.writers[writerID]?.lower, observed.writers[writerID]?.lower)
        let rename = try await nodes[0].prepareUsageDecision(.rename(subject: subject, name: "Changed"), now: now)
        try await publish(nodes[0], key: a)
        _ = try await claim(nodes[1])
        try await expectProtocolError("usage_decision_changed") {
            _ = try await nodes[0].commitUsageDecision(rename)
        }
    }
}

extension UsageAuthorityClaimTests {
    private func enrollDecisionWriter(host: DeviceSyncEngine, producer: UUID) async throws -> (DeviceSyncEngine, String, SyncJSON) {
        let temporary = await host.store.databaseURL.deletingLastPathComponent().deletingLastPathComponent()
        let writer = DeviceSyncEngine(store: SyncStore(homeDirectory: temporary.appendingPathComponent("writer").path),
            vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true, attempts: 1)
        let code = try await host.announcePairing()
        let check = try await writer.join(code: code, name: "Writer", role: .source)
        _ = try await host.approvePairing(code: code, matchingCheck: check, sourceGrants: ["device": .write, "usage": .write])
        try await writer.completeJoin()
        let writerID = try await owner(writer)
        let marker: SyncJSON = .object(["name": .string("Writer"), "platform": .string("linux"),
            "app_version": .string("0"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false),
            "replaces": .object(["via": .string(producer.uuidString.lowercased()), "hour": .string("2026-12-23T14:00:00Z")])])
        try await writer.sendHeartbeat(marker)
        return (writer, writerID, marker)
    }

    func testCompetingBindRejectRequiresResolutionAndRetiresOldTips() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let (subject, producer) = try await createSharedSubject(nodes[0])
        let (_, writer, _) = try await enrollDecisionWriter(host: nodes[0], producer: producer)
        try await publish(nodes[0], key: a)
        let bind = try await nodes[0].prepareUsageDecision(.bind(subject: subject, writer: writer), now: now)
        let bindDigest = try await nodes[0].commitUsageDecision(bind) {
            _ = try await self.claim(nodes[1])
            let reject = try await nodes[1].prepareUsageDecision(.reject(subject: subject, writer: writer), now: self.now)
            _ = try await nodes[1].commitUsageDecision(reject)
        }
        try await nodes[1].pull()
        let via = producer.uuidString.lowercased()
        let conflict = try await nodes[1].usageDecisions(now: now)
        XCTAssertTrue(conflict.vias[via]?.conflict == true)
        let questions = try await UsageSummaryService.questions(nodes[1].summaryDecisions(now))
        let conflictQuestion = try XCTUnwrap(questions.first { $0.writer == writer })
        XCTAssertEqual(conflictQuestion.kind, .conflict)
        XCTAssertEqual(conflictQuestion.keepIfSame, bindDigest)
        XCTAssertTrue(conflictQuestion.canAnswerSame)
        XCTAssertTrue(conflictQuestion.canAnswerDifferent)
        let resolve = try await nodes[1].prepareUsageDecision(.resolve(subject: subject, keep: bindDigest), now: now)
        XCTAssertEqual(resolve.payload["hour"], bind.payload["hour"])
        let service = try await service(nodes[1])
        let answer = await service.answer(conflictQuestion, sameMachine: true)
        XCTAssertEqual(answer, .completed)
        let remaining = await service.state.questions
        XCTAssertTrue(remaining.isEmpty)
        await service.suspend()
        try await expectProtocolError("usage_decision_changed") { _ = try await nodes[1].commitUsageDecision(resolve) }
        let resolved = try await nodes[1].usageDecisions(now: now)
        XCTAssertFalse(resolved.vias[via]?.conflict ?? true)
        XCTAssertEqual(resolved.writers[writer]?.lower, bind.payload["hour"]?.text.flatMap(UsageSummaryInput.hourValue))
        for receiver in [nodes[0], nodes[2]] {
            try await receiver.pull()
            let observed = try await receiver.usageDecisions(now: now)
            XCTAssertEqual(observed.vias[via]?.bound, resolved.vias[via]?.bound)
            XCTAssertEqual(observed.vias[via]?.applied, resolved.vias[via]?.applied)
            XCTAssertEqual(observed.writers[writer]?.lower, resolved.writers[writer]?.lower)
        }
    }
}

extension UsageAuthorityClaimTests {
    func testGenericLegacySubmitRequiresConsentAuthorization() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let via = UUID().uuidString.lowercased()
        try await expectProtocolError("legacy_usage_requires_authorization") {
            try await nodes[0].submit(collection: SyncCollection.usage,
                                       changes: [.init(identifier: "v1cov/\(via)", payload: nil)])
        }
    }

    func testSummaryDecisionGateStaysClosedAfterRestartWithGrant() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        await nodes[0].stop()
        _ = try await nodes[0].restoreFromDisk()
        try await expectProtocolError("usage_decision_disabled") {
            _ = try await nodes[0].prepareUsageDecision(
                .legacyRoot(workspace: UUID(), producer: UUID(), name: "Fixture", timeZone: "UTC"), now: self.now)
        }
        let read = try await SyncViewer(engine: nodes[0]).usageSummary()
        XCTAssertNil(read)
        let pending = try await nodes[0].store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(pending.isEmpty)
    }

    func testOrdinaryWriterHeartbeatDoesNotChangeDecisionEvidence() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        _ = try await claim(nodes[0])
        let (subject, producer) = try await createSharedSubject(nodes[0])
        let (writer, id, marker) = try await enrollDecisionWriter(host: nodes[0], producer: producer)
        let plan = try await nodes[0].prepareUsageDecision(.bind(subject: subject, writer: id), now: now)
        try await writer.sendHeartbeat(marker.setting("app_version", .string("1")))
        _ = try await nodes[0].commitUsageDecision(plan)
        let view = try await nodes[0].usageDecisions(now: now)
        XCTAssertEqual(view.writers[id]?.link, "bound")
    }
}

extension UsageAuthorityClaimTests {
    func testT01WithdrawalLatchesBeforeFailedCatchUpAndSurvivesRestart() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let (subject, _) = try await createSharedSubject(nodes[1])
        try await nodes[1].pull()
        let withdraw = try await nodes[1].prepareUsageDecision(.withdraw(subject: subject), now: now)
        await transport.failNextFeed()
        do {
            _ = try await nodes[1].commitUsageDecision(withdraw)
            XCTFail("Expected catch-up failure")
        } catch SyncRelayError.unavailable {}
        await nodes[1].stop()
        _ = try await nodes[1].restoreFromDisk()
        try await nodes[1].debugEnableLegacyUsage()
        let state = try await nodes[1].legacyForwardingControls(now: now)
        XCTAssertFalse(state.subjects[subject]?.sharing ?? true)
    }

    func testT03ConcurrentWithdrawalClosesSameGrantAndLateOldRecordCannotCloseRestore() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let importer = nodes[1]
        let (subject, _) = try await createSharedSubject(importer)
        let first = try await importer.prepareUsageDecision(.withdraw(subject: subject), now: now)
        await transport.arm(status: 507, code: "storage_pressure")
        do {
            _ = try await importer.commitUsageDecision(first)
            XCTFail("Expected explicit 507")
        } catch SyncRelayError.storagePressure {}
        try await nodes[0].pull()
        let peer = try await nodes[0].prepareUsageDecision(.withdraw(subject: subject), now: now)
        let verified = try await nodes[0].commitUsageDecision(peer)
        await importer.stop()
        _ = try await importer.restoreFromDisk()
        try await importer.debugEnableLegacyUsage()
        let restore = try await importer.prepareUsageDecision(.restore(subject: subject, withdrawal: verified), now: now)
        let restored = try await importer.commitUsageDecision(restore)
        let old = SyncMutation(identifier: try XCTUnwrap(first.payload["id"]?.text), payload: first.payload)
        let late = try await importer.makeCommit(SyncCollection.usageSummary,
            work: DeviceSyncEngine.plaintext([old], reset: false, complete: true), authorizeUsageAuthority: .loopbackFixture)
        try await importer.send(late)
        try await importer.pull()
        let read = try await importer.usageDecisions(now: now)
        XCTAssertEqual(read.subjects.grants[subject]?.generation, restored)
        XCTAssertEqual(read.subjects.grants[subject]?.status, .open)
    }

    func testF7IndependentRejectCannotResolveAnEstablishedBind() throws {
        let h = UPF.at("2026-12-20T17")
        let bind = UPF.handoff(writer: UPF.w1, hour: h)
        let reject = UPF.handoff(writer: UPF.w2, hour: h, binding: "reject")
        let fabricated = UPF.handoff(writer: UPF.w2, hour: h, binding: "reject", decision: 2,
                                     resolves: [bind.digest, reject.digest])
        let view = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1), UPF.writer(UPF.w2)],
                             handoffs: [bind, reject, fabricated])
        XCTAssertNil(SyncUsageSummary.validHandoffs(view)[fabricated.digest])
    }
}

extension UsageAuthorityClaimTests {
    func testT04ThroughT09UseTheSameTransportRulesForEveryOperation() {
        typealias Outcome = SyncStore.UsageEnvelopeOutcome
        let expected = SyncCheckpoint(number: 3, hash: "signed")
        let old = SyncCheckpoint(number: 2, hash: "old")
        let replacement = SyncCheckpoint(number: 3, hash: "different")
        for operation in SyncStore.UsageOperationKind.allCases {
            let unknown = Outcome.reconcile(expected: expected, verified: old, successorPrevious: nil,
                                             last: nil, incomplete: false)
            XCTAssertTrue(unknown.mayRetry(operation: operation, evidenceValid: true))
            XCTAssertFalse(unknown.mayRetry(operation: operation, evidenceValid: false))
            XCTAssertEqual(Outcome.reconcile(expected: expected, verified: expected, successorPrevious: nil,
                                              last: nil, incomplete: false), .committed)
            XCTAssertEqual(Outcome.reconcile(expected: expected, verified: replacement, successorPrevious: nil,
                                              last: nil, incomplete: false), .displaced)
            XCTAssertEqual(Outcome.reconcile(expected: expected, verified: old, successorPrevious: nil,
                                              last: nil, incomplete: true), .waitingEvidence)
            XCTAssertEqual(Outcome.reconcile(expected: expected, verified: old, successorPrevious: nil,
                                              last: nil, incomplete: false, refused: true), .definitelyRefused)
        }
    }

    func testF4FeedApplicationLatchesWithdrawalWithoutCallingSummaryReader() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let (subject, _) = try await createSharedSubject(nodes[0])
        try await nodes[1].pull()
        let plan = try await nodes[1].prepareUsageDecision(.withdraw(subject: subject), now: now)
        let grant = try XCTUnwrap(plan.payload["grant"]?.text)
        _ = try await nodes[1].commitUsageDecision(plan)
        try await nodes[0].pull()
        let workspace = try await nodes[0].member().workspace
        let closed = try await nodes[0].store.closedUsageGrants(workspace: workspace)
        XCTAssertTrue(closed.contains(grant))
    }

    private func exerciseDecisionSettlement(_ operation: SyncStore.UsageOperationKind, scenario: String,
                                            engine: DeviceSyncEngine, transport: ClaimReviewTransport) async throws {
        let (subject, producer) = try await createSharedSubject(engine)
        let choice: UsageDecisionOperation
        switch operation {
        case .subjectDecision:
            choice = .rename(subject: subject, name: "Edited")
        case .handoffDecision:
            let (_, writer, _) = try await enrollDecisionWriter(host: engine, producer: producer)
            _ = try await claim(engine)
            choice = .bind(subject: subject, writer: writer)
        case .withdrawal:
            choice = .withdraw(subject: subject)
        default: throw SyncProtocolError("test_operation")
        }
        let decision = try await engine.prepareUsageDecision(choice, now: now)
        let before = await transport.intercepted
        if scenario == "refused" {
            await transport.arm(status: 507, code: "storage_pressure")
            do {
                _ = try await engine.commitUsageDecision(decision)
                XCTFail("Expected a definite refusal")
            } catch SyncRelayError.storagePressure {}
        } else {
            await transport.dropNextCommit()
            do {
                _ = try await engine.commitUsageDecision(decision)
                XCTFail("Expected an unresolved delivery")
            } catch is CancellationError {}
            let outbox = try await engine.store.pending(SyncCollection.usageSummary)
            let envelope = try XCTUnwrap(outbox.first)
            let work = try SyncJSON.parse(envelope.plaintext)
            XCTAssertEqual(work["operation_kind"], .string(operation.rawValue))
            XCTAssertEqual(work["changes"]?.items?.first?["payload"], decision.payload)
            if scenario == "late" {
                try await engine.store.updatePending(envelope, plaintext: work.setting("retry_invalidated", .bool(true)).encoded())
                try await expectInvalidatedRetry { try await engine.flush(SyncCollection.usageSummary) }
            }
            if scenario == "late" || scenario == "delivered" {
                await transport.arm(status: 507, code: "storage_pressure")
                if scenario == "delivered" {
                    try await expectStoragePressure { try await engine.flush(SyncCollection.usageSummary) }
                    let stillPending = try await engine.store.pending(SyncCollection.usageSummary)
                    XCTAssertEqual(stillPending.first?.body, envelope.body)
                }
                try await transport.deliverDelayedCommit()
            }
            try await engine.flush(SyncCollection.usageSummary)
        }
        let remaining = try await engine.store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(remaining.isEmpty, "\(operation.rawValue) \(scenario)")
        let sent = await transport.intercepted
        XCTAssertEqual(sent - before, scenario == "retry" || scenario == "delivered" ? 2 : 1)
    }

    private func expectStoragePressure(_ body: () async throws -> Void) async throws {
        do {
            try await body()
            XCTFail("Expected storage pressure")
        } catch SyncRelayError.storagePressure {}
    }

}

extension UsageAuthorityClaimTests {
    func testT02WithdrawalLatchesBeforeBlockedSummaryFlush() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let (subject, _) = try await createSharedSubject(nodes[0])
        let withdraw = try await nodes[0].prepareUsageDecision(.withdraw(subject: subject), now: now)
        let old = try await fixtureInitialEnvelope(nodes[0])
        try await nodes[0].store.save(old)
        try await expectInvalidatedRetry {
            _ = try await nodes[0].commitUsageDecision(withdraw)
        }
        let workspace = try await nodes[0].member().workspace
        let closed = try await nodes[0].store.closedUsageGrants(workspace: workspace)
        XCTAssertTrue(closed.contains(try XCTUnwrap(withdraw.payload["grant"]?.text)))
        let queued = try await nodes[0].store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(queued.first?.body, old.body)
        try await nodes[0].flush()
        let before = try await nodes[0].store.writerHeads()["device"] ?? 0
        try await nodes[0].sendHeartbeat(.object(["name": .string("Fixture"), "platform": .string("macos"),
            "app_version": .string("2"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)]))
        let after = try await nodes[0].store.writerHeads()["device"] ?? 0
        XCTAssertGreaterThan(after, before)
    }
}

extension UsageAuthorityClaimTests {
    func testT04ThroughT09SettleEveryOperationKindOnLoopback() async throws {
        for operation in SyncStore.UsageOperationKind.allCases {
            for scenario in ["retry", "delivered", "late", "refused"] {
                let transport = ClaimReviewTransport()
                let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
                defer { relay.kill() }
                let engine = nodes[1]
                switch operation {
                case .withdrawal, .subjectDecision, .handoffDecision:
                    try await exerciseDecisionSettlement(operation, scenario: scenario, engine: engine, transport: transport)
                    continue
                case .claim, .projectionBatch, .projectionManifest: break
                }
                let owner = try await engine.member()
                let original = try await fixtureInitialEnvelope(engine)
                var work = try SyncJSON.parse(original.plaintext)
                work = work.setting("operation_kind", .string(operation.rawValue))
                    .setting("operation_id", .string(UUID().uuidString.lowercased()))
                    .setting("retry_evidence", .string(try await engine.store.summaryRetryWitness(
                        workspace: owner.workspace, owner: owner.device)))
                if scenario == "late" { work = work.setting("retry_invalidated", .bool(true)) }
                let pending = try SyncStore.Pending(collection: original.collection, body: original.body, plaintext: work.encoded())
                try await engine.store.save(pending)
                switch scenario {
                case "delivered":
                    _ = try await owner.relay.commits(owner.workspace, token: owner.identity.token, bytes: pending.body)
                case "late":
                    try await engine.flush()
                    let held = try await engine.store.pending(SyncCollection.usageSummary)
                    XCTAssertEqual(held.first?.body, pending.body, operation.rawValue)
                    let old = try await engine.store.writerHeads()["device"] ?? 0
                    try await engine.sendHeartbeat(.object(["name": .string("Fixture"), "platform": .string("macos"),
                        "app_version": .string("2"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)]))
                    let advanced = try await engine.store.writerHeads()["device"] ?? 0
                    XCTAssertGreaterThan(advanced, old, operation.rawValue)
                    _ = try await owner.relay.commits(owner.workspace, token: owner.identity.token, bytes: pending.body)
                case "refused":
                    await transport.arm(status: 409, code: "stale_generation")
                    do {
                        try await engine.send(pending)
                        XCTFail("Expected a definite refusal")
                    } catch SyncRelayError.staleGeneration {}
                    let signed = await transport.intercepted
                    XCTAssertEqual(signed, 1, operation.rawValue)
                default: break
                }
                try await engine.flush(SyncCollection.usageSummary)
                let remaining = try await engine.store.pending(SyncCollection.usageSummary)
                XCTAssertTrue(remaining.isEmpty, "\(operation.rawValue) \(scenario)")
            }
        }
    }
}

extension UsageAuthorityClaimTests {
    func testT10AdoptionWithoutFeedAdvanceInvalidatesDecisionBeforeSigning() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let (subject, _) = try await createSharedSubject(nodes[0])
        try await publish(nodes[0], key: a)
        let plan = try await nodes[0].prepareUsageDecision(.rename(subject: subject, name: "Edited"), now: now)
        try await expectProtocolError("usage_decision_changed") {
            _ = try await nodes[0].commitUsageDecision(plan) {
                let adopted = try await SyncViewer(engine: nodes[0]).debugUsageSummary()
                XCTAssertNotNil(adopted?.accepted)
            }
        }
        let pending = try await nodes[0].store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(pending.isEmpty)
    }

    func testF2LateSignedManifestCannotReopenClosedGrant() async throws {
        try await exerciseWithdrawalContinuity(alreadyAccepted: false)
    }

    func testAlreadyAcceptedOpenManifestBecomesNoncurrentAfterWithdrawal() async throws {
        try await exerciseWithdrawalContinuity(alreadyAccepted: true)
    }

    private func exerciseWithdrawalContinuity(alreadyAccepted: Bool) async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        let (subject, _) = try await createSharedSubject(nodes[0])
        let open = try await nodes[0].usageDecisions(now: now)
        let grant = try XCTUnwrap(open.subjects.grants[subject]?.generation)
        let revision = try XCTUnwrap(open.subjects.selected[subject])
        let state = UsageSummaryState(subject: subject, revision: .init(number: 1, digest: revision.digest),
            timeZone: "UTC", history: "complete", requestDetail: "none", grant: grant).payload
        let manifest: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_manifest"), "id": .string("manifest"),
            "authority_claim": .string(a.claimDigest), "projection_version": .int(1),
            "pricing_revision": .string(price.revision), "pricing_digest": .string(price.digest),
            "inputs": .array([]), "unrecoverable_through": .null, "generated_at": .int(now),
            "day_count": .int(0), "state_count": .int(1),
            "summary_digest": .string(try SyncUsageSummary.summaryDigest(days: [], states: [state]))
        ])
        let work = DeviceSyncEngine.plaintext([.init(identifier: "state/\(subject)", payload: state),
            .init(identifier: "manifest", payload: manifest)], reset: false, complete: true)
        let old = try await nodes[0].makeCommit(SyncCollection.usageSummary, work: work, authorizeUsageAuthority: .projector(a))
        if alreadyAccepted {
            try await nodes[0].send(old)
            try await nodes[2].pull()
            let original = try await SyncViewer(engine: nodes[2]).debugUsageSummary()
            XCTAssertEqual(original?.status, .current)
        }
        try await nodes[1].pull()
        let withdraw = try await nodes[1].prepareUsageDecision(.withdraw(subject: subject), now: now)
        _ = try await nodes[1].commitUsageDecision(withdraw)
        if !alreadyAccepted { try await nodes[0].send(old) }
        try await nodes[2].pull()
        let read = try await SyncViewer(engine: nodes[2]).debugUsageSummary()
        XCTAssertNotEqual(read?.status, .current)
        if alreadyAccepted {
            XCTAssertNotNil(read?.accepted)
        } else {
            XCTAssertNil(read?.accepted)
        }
    }
}

extension UsageAuthorityClaimTests {
    func testT13RejoinDoesNotInheritOldDeviceWithdrawalIntents() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let subject = try await createSharedSubject(nodes[1]).0
        try await nodes[1].pull()
        let plan = try await nodes[1].prepareUsageDecision(.withdraw(subject: subject), now: now)
        await transport.arm(status: 507, code: "storage_pressure")
        do {
            _ = try await nodes[1].commitUsageDecision(plan)
            XCTFail("Expected refused delivery")
        } catch SyncRelayError.storagePressure {}
        let old = try await nodes[1].member()
        let stored = try await nodes[1].store.localUsageGrantIntents(workspace: old.workspace, device: old.device)
        XCTAssertEqual(stored.count, 1)
        _ = try await nodes[1].leave()
        let code = try await nodes[0].announcePairing()
        let check = try await nodes[1].join(code: code, name: "New identity")
        _ = try await nodes[0].approvePairing(code: code, matchingCheck: check)
        try await nodes[1].completeJoin()
        let fresh = try await nodes[1].member()
        XCTAssertNotEqual(fresh.device, old.device)
        let inherited = try await nodes[1].store.localUsageGrantIntents(workspace: fresh.workspace, device: fresh.device)
        XCTAssertTrue(inherited.isEmpty)
        let closedGate = try await SyncViewer(engine: nodes[1]).usageSummary()
        XCTAssertNil(closedGate)
    }

    func testMissingAcceptedRowIsRecoveryRatherThanFirstAdoption() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        try await publish(nodes[0], key: a)
        let reader = SyncViewer(engine: nodes[0])
        let current = try await reader.debugUsageSummary()
        XCTAssertNotNil(current?.accepted)
        try await nodes[0].store.eraseAcceptedForContinuityTest()
        let recovered = try await reader.debugUsageSummary()
        XCTAssertEqual(recovered?.status, .recoveryRequired)
        XCTAssertNil(recovered?.accepted)
    }
}

private extension SyncStore {
    func eraseAcceptedForContinuityTest() throws {
        try db().run("DELETE FROM usage_summary_accepted")
    }
}

extension UsageAuthorityClaimTests {
    func testRetriedSummary507DoesNotDeleteUncertainOriginal() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let plan = try await plan(nodes[1])
        await transport.dropNextCommit()
        do {
            _ = try await nodes[1].commitUsageClaim(plan, currentPricing: { [price] in price })
            XCTFail("Expected a delayed original request")
        } catch is CancellationError {}
        let before = try await nodes[1].store.pending(SyncCollection.usageSummary)
        await transport.arm(status: 507, code: "storage_pressure")
        do { try await nodes[1].flush(SyncCollection.usageSummary) }
        catch SyncRelayError.storagePressure {}
        let uncertain = try await nodes[1].store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(uncertain.first?.body, before.first?.body)
        try await transport.deliverDelayedCommit()
        try await nodes[1].pull()
        let settled = try await nodes[1].store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(settled.isEmpty)
    }

    func testWithdrawalRetrySurvivesDisabledGateAfterRestart() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let importer = nodes[1]
        let (subject, _) = try await createSharedSubject(importer)
        let withdraw = try await importer.prepareUsageDecision(.withdraw(subject: subject), now: now)
        await transport.dropNextCommit()
        do { _ = try await importer.commitUsageDecision(withdraw) }
        catch is CancellationError {}
        let original = try await importer.store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(original.count, 1)
        await importer.stop()
        _ = try await importer.restoreFromDisk()
        try await importer.pull()
        let gated = try await importer.store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(gated.isEmpty)
        let enabled = await importer.legacyUsageEnabled
        XCTAssertFalse(enabled)
        try await importer.drainUsageWithdrawals()
        let settled = try await importer.store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(settled.isEmpty)
    }

    func testDrainLatchesWithdrawalFromEarlierNewlyVisibleHead() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let (subject, _) = try await createSharedSubject(nodes[0])
        try await nodes[2].pull()
        try await nodes[1].pull()
        let withdrawal = try await nodes[1].prepareUsageDecision(.withdraw(subject: subject), now: now)
        _ = try await nodes[1].commitUsageDecision(withdrawal)
        _ = try await createSharedSubject(nodes[1])
        await nodes[2].stop()
        _ = try await nodes[2].restoreFromDisk()
        let before = try await nodes[2].store.writerHeads()[SyncCollection.usageSummary]
        try await nodes[2].pull()
        let after = try await nodes[2].store.writerHeads()[SyncCollection.usageSummary]
        XCTAssertEqual(before, after)
        let gate = try await SyncViewer(engine: nodes[2]).usageSummary()
        XCTAssertNil(gate)
        let workspace = try await nodes[2].member().workspace
        let closed = try await nodes[2].store.closedUsageGrants(workspace: workspace)
        XCTAssertTrue(closed.contains(try XCTUnwrap(withdrawal.payload["grant"]?.text)))
    }
}

extension UsageAuthorityClaimTests {
    func testWithdrawalPrepareWorksOfflineWithMissingAcceptedRow() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let owner = nodes[1]
        let key = try await claim(owner)
        try await publish(owner, key: key)
        _ = try await SyncViewer(engine: owner).debugUsageSummary()
        let subject = try await createSharedSubject(owner).0
        try await owner.store.eraseAcceptedForContinuityTest()
        await transport.failNextFeed()
        let plan = try await owner.prepareUsageDecision(.withdraw(subject: subject), now: now)
        XCTAssertEqual(plan.payload["subject"], .string(subject))
    }
}

extension UsageAuthorityClaimTests {
    func testPublicationWithdrawalBeforeDefiniteOrAmbiguous507() async throws {
        for previouslyUnknown in [false, true] {
            let transport = ClaimReviewTransport()
            let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
            defer { relay.kill() }
            let projector = nodes[1]
            let key = try await claim(projector)
            let (subject, _) = try await createSharedSubject(projector)
            let peer = nodes[0]
            try await peer.pull()
            let withdraw = try await peer.prepareUsageDecision(.withdraw(subject: subject), now: now)
            if previouslyUnknown {
                await transport.dropNextCommit()
                do {
                    try await publish(projector, key: key)
                    XCTFail("Expected a delayed original publish")
                } catch is CancellationError {}
            }
            await transport.arm(status: 507, code: "storage_pressure", beforeResponse: {
                _ = try await peer.commitUsageDecision(withdraw)
            })
            if previouslyUnknown {
                try await expectStoragePressure { try await projector.flush(SyncCollection.usageSummary) }
            } else {
                try await expectStoragePressure { try await publish(projector, key: key) }
            }
            let queued = try await projector.store.pending(SyncCollection.usageSummary)
            XCTAssertEqual(queued.count, previouslyUnknown ? 1 : 0)
            try await projector.pull()
            let view = try await projector.usageDecisions(now: now)
            XCTAssertEqual(view.subjects.grants[subject]?.status, .closed)
            if previouslyUnknown {
                try await transport.deliverDelayedCommit()
                try await projector.pull()
                let settled = try await projector.store.pending(SyncCollection.usageSummary)
                XCTAssertTrue(settled.isEmpty)
            }
        }
    }

    func testFeedRejectsWithdrawalWithUnrelatedSubjectOrRoot() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        let (subject, _) = try await createSharedSubject(nodes[0])
        let (other, _) = try await createSharedSubject(nodes[0])
        try await nodes[1].pull()
        let plan = try await nodes[1].prepareUsageDecision(.withdraw(subject: subject), now: now)
        let grant = try XCTUnwrap(plan.payload["grant"]?.text)
        let wrongSubject = plan.payload.setting("subject", .string(other)).setting("id", .string("withdraw/\(other)/\(grant)"))
        let wrongRoot = plan.payload.setting("root", .string(price.digest))
        for payload in [wrongSubject, wrongRoot] {
            let id = try XCTUnwrap(payload["id"]?.text)
            let work = DeviceSyncEngine.plaintext([.init(identifier: id, payload: payload)], reset: false, complete: true)
            let pending = try await nodes[1].makeCommit(SyncCollection.usageSummary, work: work, authorizeUsageAuthority: .loopbackFixture)
            try await nodes[1].store.save(pending)
            try await nodes[1].send(pending)
            try await nodes[2].pull()
            let workspace = try await nodes[2].member().workspace
            let closed = try await nodes[2].store.closedUsageGrants(workspace: workspace)
            XCTAssertFalse(closed.contains(grant))
        }
    }
}

extension UsageAuthorityClaimTests {
    func testConfirmAgainRefusesNewBindAndAllowsReceipt() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let host = nodes[0]
        let key = try await claim(host)
        let (subject, producer) = try await createSharedSubject(host)
        let (_, writer, _) = try await enrollDecisionWriter(host: host, producer: producer)
        let bind = try await host.prepareUsageDecision(.bind(subject: subject, writer: writer), now: now)
        _ = try await host.commitUsageDecision(bind)
        let view = try await host.usageDecisions(now: now)
        let revision = try XCTUnwrap(view.subjects.selected[subject])
        let via = producer.uuidString.lowercased()
        let evidence = try XCTUnwrap(view.vias[via]?.evidence)
        let state = UsageSummaryState(subject: subject, revision: .init(number: 1, digest: revision.digest),
            timeZone: "UTC", handoffs: [evidence.decisionDigest], history: "complete", link: "bound", writers: [writer],
            requestDetail: "partial", legacyVia: via, grant: revision.digest, bindingEvidence: evidence)
        try await publish(host, key: key, states: [state.payload])
        let accepted = try await SyncViewer(engine: host).debugUsageSummary()
        XCTAssertNotNil(accepted?.accepted)
        let id = try XCTUnwrap(bind.payload["id"]?.text)
        let work = DeviceSyncEngine.plaintext([.init(identifier: id, payload: nil)], reset: false, complete: true)
        let erase = try await host.makeCommit(SyncCollection.usageSummary, work: work, authorizeUsageAuthority: .loopbackFixture)
        try await host.store.save(erase)
        try await host.send(erase)
        try await host.pull()
        let lost = try await host.usageDecisions(now: now)
        XCTAssertEqual(lost.writers[writer]?.link, "confirm_again")
        try await expectProtocolError("usage_decision_reconfirm_required") {
            _ = try await host.prepareUsageDecision(.bind(subject: subject, writer: writer), now: self.now)
        }
        let pendingQuestions = try await UsageSummaryService.questions(host.summaryDecisions(now))
        XCTAssertEqual(pendingQuestions.first?.kind, .confirmAgain)
        XCTAssertEqual(pendingQuestions.first?.canAnswerSame, true)
        XCTAssertEqual(pendingQuestions.first?.canAnswerDifferent, false)
        let service = try await service(host)
        let answer = await service.answer(try XCTUnwrap(pendingQuestions.first), sameMachine: true)
        XCTAssertEqual(answer, .completed)
        let remaining = await service.state.questions
        XCTAssertTrue(remaining.isEmpty)
        await service.suspend()
        let restored = try await host.usageDecisions(now: now)
        XCTAssertEqual(restored.vias[via]?.bound, evidence.hour)
        XCTAssertEqual(restored.writers[writer]?.link, "bound")
    }
}

extension UsageAuthorityClaimTests {
    func testSummaryHeadConflictAtDifferentSequenceLeavesHeartbeatWritable() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let engine = nodes[1]
        let key = try await claim(engine)
        let first = try await engine.store.usageSummaryReadMark()
        let signed = try SyncJSON.parse(XCTUnwrap(first.summary[key.device]))
        try await publish(engine, key: key)
        await transport.arm(status: 409, code: "head_conflict", head: signed)
        do {
            try await publish(engine, key: key)
            XCTFail("Expected a collection conflict")
        } catch SyncRelayError.headConflict {}
        let pending = try await engine.store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(pending.count, 1)
        let before = try await engine.store.writerHeads()["device"] ?? 0
        try await engine.sendHeartbeat(.object(["name": .string("Fixture"), "platform": .string("macos"),
            "app_version": .string("2"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)]))
        let after = try await engine.store.writerHeads()["device"] ?? 0
        XCTAssertGreaterThan(after, before)
    }
}

extension UsageAuthorityClaimTests {
    func testHTTPClientDoesNotHideAnUnresolvedSummaryAttemptBehind507() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) }, attempts: 3)
        defer { relay.kill() }
        let engine = nodes[1]
        let proposal = try await plan(engine)
        let before = await transport.intercepted
        await transport.dropNextCommit(timingOut: true)
        await transport.arm(status: 507, code: "storage_pressure")
        do {
            _ = try await engine.commitUsageClaim(proposal, currentPricing: { [price] in price })
            XCTFail("Expected the first attempt to time out")
        } catch SyncRelayError.unavailable {}
        let first = await transport.intercepted
        XCTAssertEqual(first - before, 1)
        let pending = try await engine.store.pending(SyncCollection.usageSummary)
        try await expectStoragePressure { try await engine.flush(SyncCollection.usageSummary) }
        let retained = try await engine.store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(retained.first?.body, pending.first?.body)
        try await transport.deliverDelayedCommit()
        try await engine.pull()
        let settled = try await engine.store.pending(SyncCollection.usageSummary)
        XCTAssertTrue(settled.isEmpty)
    }
}

extension UsageAuthorityClaimTests {
    func testRevokedDeviceAttemptsFeedBeforeReportingUnresolvedEnvelope() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let pending = try await fixtureInitialEnvelope(nodes[1])
        try await nodes[1].store.save(pending)
        let current = try await nodes[1].member()
        try await nodes[0].revoke(device: current.device)
        let roster = try await nodes[0].member().pin?.latest
        try await nodes[1].confirmRoster(XCTUnwrap(roster), current: current)
        await transport.failNextFeed()
        do {
            try await nodes[1].pull()
            XCTFail("Expected injected feed failure before reporting unresolved envelope")
        } catch SyncRelayError.unavailable {}
        let retained = try await nodes[1].store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(retained.first?.body, pending.body)
    }
}

extension UsageAuthorityClaimTests {
    func testReaderAdoptsCalculatedPauseWithReadableRevision() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let key = try await claim(nodes[0])
        let (subject, producer) = try await createSharedSubject(nodes[0])
        let controls = try await nodes[0].usageDecisions(now: now)
        let root = try XCTUnwrap(controls.subjects.selected[subject])
        let via = producer.uuidString.lowercased()
        let facts = [UPF.fact("history", t: UPF.now - 3600, input: 8)]
        var input = UPF.input(devices: [UPF.full(key.device)],
            feeds: [UPF.feed(facts, importer: key.device, subject: subject, via: via)], subjects: [root])
        let open = try UsageProjection.run(input).get().states
        XCTAssertEqual(open.first?.timeZone, "UTC")
        try await publish(nodes[0], key: key, states: open.map(\.payload))
        try await nodes[1].pull()
        let reader = SyncViewer(engine: nodes[1])
        let first = try await reader.debugUsageSummary()
        XCTAssertEqual(first?.status, .current)
        let coverage = UPF.coverage([], subject: subject, via: via, state: "withdrawn")
        input.legacyFeeds = [UPF.feed([], importer: key.device, subject: subject, via: via, coverage: coverage)]
        input.reference = .init(states: open)
        let pause = try UsageProjection.run(input).get().states
        try await publish(nodes[0], key: key, states: pause.map(\.payload))
        try await nodes[1].pull()
        let adopted = try await reader.debugUsageSummary()
        XCTAssertEqual(adopted?.status, .current)
        XCTAssertEqual(adopted?.accepted?.states.first?["history_reason"], .string("sharing_paused"))
    }

    func testReaderAdoptsCalculatedResultAfterWriterRevocationWithIncompleteFinalHead() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let key = try await claim(nodes[0])
        let (writer, id, _) = try await enrollDecisionWriter(host: nodes[0], producer: UUID())
        let rootPlan = try await nodes[0].prepareUsageDecision(.writerRoot(writer: id), now: now)
        _ = try await nodes[0].commitUsageDecision(rootPlan)
        let controls = try await nodes[0].usageDecisions(now: now)
        let root = try XCTUnwrap(controls.subjects.selected[id])
        var input = UPF.input(devices: [UPF.full(key.device), UPF.writer(id)], subjects: [root])
        input.validClaims = [key.device: [key.claimDigest]]
        let first = try UsageProjection.run(input).get().states
        XCTAssertNotNil(first.first?.revision)
        try await publish(nodes[0], key: key, states: first.map(\.payload))
        try await nodes[1].pull()
        let reader = SyncViewer(engine: nodes[1])
        let before = try await reader.debugUsageSummary()
        XCTAssertEqual(before?.status, .current)
        try await writer.submit(collection: SyncCollection.usage, changes: [], complete: false)
        try await nodes[1].pull()
        try await nodes[0].revoke(device: id)
        input.reference = .init(states: first)
        input.devices[1].revoked = true
        input.devices[1].unavailable = true
        let next = try UsageProjection.run(input).get().states
        try await publish(nodes[0], key: key, pricing: .init(revision: "next", digest: price.digest),
                          states: next.map(\.payload))
        try await nodes[1].pull()
        let after = try await reader.debugUsageSummary()
        XCTAssertEqual(after?.status, .current)
        XCTAssertEqual(after?.accepted?.states.first { $0["subject"] == .string(id) }, first.first?.payload)
    }
}

extension UsageAuthorityClaimTests {
    func testRevokedPullSettlesSignedRosterLastWhenRelayRejectsFeed() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let pending = try await fixtureInitialEnvelope(nodes[1])
        try await nodes[1].store.save(pending)
        let current = try await nodes[1].member()
        let head = try SyncHead(XCTUnwrap(SyncJSON.parse(pending.body)["head"]))
        _ = try await current.relay.commits(current.workspace, token: current.identity.token, bytes: pending.body)
        try await nodes[0].revoke(device: current.device)
        let roster = try await nodes[0].member().pin?.latest
        try await nodes[1].confirmRoster(XCTUnwrap(roster), current: current)
        try await nodes[1].pull()
        let saved = try await nodes[1].store.head(head.scope, phase: .writer)
        let remaining = try await nodes[1].store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(saved?.checkpoint, head.checkpoint)
        XCTAssertTrue(remaining.isEmpty)
    }
}

extension UsageAuthorityClaimTests {
    func testSummaryControlsIgnoreTenThousandDailyRowsForStreamHeads() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let host = nodes[0]
        let key = try await claim(host)
        let (_, writer, _) = try await enrollDecisionWriter(host: host, producer: UUID())
        let plan = try await host.prepareUsageDecision(.writerRoot(writer: writer), now: now)
        let root = try await host.commitUsageDecision(plan)
        let db = try await host.store.db()
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withFullDate]
        dates.timeZone = TimeZone(secondsFromGMT: 0)
        try db.transaction {
            for i in 0..<10_000 {
                let date = dates.string(from: Date(timeIntervalSince1970: 946_684_800 + Double(i) * 86_400))
                let day = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: date, micros: 10, tokens: 1,
                                          ledgerTokens: 1, unpricedTokens: 0, models: [], sources: ["full_snapshot"])
                // A daily record may never supply an authority's stream head,
                // even if its payload claims the authority's identifier.
                let payload = i == 9_999 ? day.payload.setting("id", .string("authority/1/\(key.device)")) : day.payload
                let bytes = try payload.encoded()
                let rowKey = Data(String(format: "%05d", i).utf8)
                try db.run("INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?,?,?)", [
                    .int(SyncStore.Phase.visible.rawValue), .text(SyncCollection.usageSummary), .text(key.device),
                    .int(255), .bytes(rowKey), .int(10_000), .int(1), .bytes(Data()), .bytes(Data()), .bytes(bytes), .int(0)
                ])
            }
        }
        let start = ContinuousClock.now
        let controls = try await host.usageDecisions(now: now)
        print("summary controls, 10000 daily rows: \(ContinuousClock.now - start)")
        XCTAssertEqual(controls.subjects.selected[writer]?.digest, root)
    }

    func testReaderAdoptsCalculatedPauseKeepingPinnedWriterAfterMarkerMoves() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let host = nodes[0]
        let key = try await claim(host)
        let (subject, producer) = try await createSharedSubject(host)
        let (writer, id, heartbeat) = try await enrollDecisionWriter(host: host, producer: producer)
        let controls = try await host.usageDecisions(now: now)
        let root = try XCTUnwrap(controls.subjects.selected[subject])
        let via = producer.uuidString.lowercased()
        let marker = UsageSummaryInput.Marker(via: via, hour: UPF.now - 3600)
        var input = UPF.input(devices: [UPF.full(key.device), UPF.writer(id, marker: marker)],
            feeds: [UPF.feed([UPF.fact("history", t: UPF.now - 7200, input: 8)], importer: key.device,
                             subject: subject, via: via)], subjects: [root])
        let open = try UsageProjection.run(input).get().states
        XCTAssertEqual(open.first { $0.subject == subject }?.writers, [id])
        try await publish(host, key: key, states: open.map(\.payload))
        try await nodes[1].pull()
        let reader = SyncViewer(engine: nodes[1])
        let initial = try await reader.debugUsageSummary()
        XCTAssertEqual(initial?.status, .current)
        let newVia = UUID().uuidString.lowercased()
        try await writer.sendHeartbeat(heartbeat.setting("replaces", heartbeat["replaces"]?.setting("via", .string(newVia))))
        input.devices[1].marker = .init(via: newVia, hour: marker.hour)
        input.reference = .init(states: open)
        let coverage = UPF.coverage([], subject: subject, via: via, state: "withdrawn")
        input.legacyFeeds = [UPF.feed([], importer: key.device, subject: subject, via: via, coverage: coverage)]
        let paused = try UsageProjection.run(input).get().states
        XCTAssertEqual(paused.first { $0.subject == subject }?.writers, [id])
        try await publish(host, key: key, states: paused.map(\.payload))
        try await nodes[1].pull()
        let adopted = try await reader.debugUsageSummary()
        XCTAssertEqual(adopted?.status, .current)
        XCTAssertEqual(adopted?.accepted?.states.first { $0["subject"] == .string(subject) }?["history_reason"],
                       .string("sharing_paused"))
    }
}

extension UsageAuthorityClaimTests {
    func testAdoptedRefreshAutomaticallyUsesCurrentPricing() async throws {
        let (relay, nodes) = try await group(1)
        defer { relay.kill() }
        let engine = nodes[0]
        guard case let .ready(plan) = try await engine.prepareUsageClaim(now: now) else {
            return XCTFail("Expected initial authority")
        }
        let key = try await engine.commitUsageClaim(plan)
        let first = try await engine.publishUsage(key, now: now)
        XCTAssertEqual(first, .reclaimAdopted)
        let before = try await engine.store.usagePublicationProgress(for: key)
        let original = PricingResolver.active
        let alternate = PricingDataSet(schemaVersion: original.schemaVersion, updatedAt: original.updatedAt,
            calculationVersion: original.calculationVersion + 1, providers: original.providers)
        let database = await engine.store.databaseURL
        let home = database.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let cache = PricingResolver.cacheFileURL(homeDirectory: home.path)
        defer { PricingResolver.forgetCachedStateForTests() }
        try JSONEncoder().encode(alternate).write(to: cache, options: .atomic)
        _ = PricingResolver.reloadIfChanged(homeDirectory: home.path)
        guard case .alreadyProjector = try await engine.prepareUsageClaim(now: now + 2) else {
            return XCTFail("Routine price change requested a takeover")
        }
        let refreshed = try await engine.publishUsage(key, now: now + 3, refresh: true)
        XCTAssertEqual(refreshed, .reclaimAdopted)
        let accepted = try await engine.store.acceptedUsageSummary(workspace: key.workspace)
        let price = try UsageAuthorityPricing.current()
        XCTAssertEqual(accepted?.manifest.pricingRevision, price.revision)
        XCTAssertEqual(accepted?.manifest.pricingDigest, price.digest)
        XCTAssertEqual(accepted?.manifest.claim, key.claimDigest)
    }

    func testFreshPhoneViewerAdoptsPublishedManifestOnLoopback() async throws {
        let (relay, nodes) = try await group(1)
        defer { relay.kill() }
        let publisher = nodes[0]
        guard case let .ready(plan) = try await publisher.prepareUsageClaim(now: now) else {
            return XCTFail("Expected initial authority")
        }
        let key = try await publisher.commitUsageClaim(plan)
        let action = try await publisher.publishUsage(key, now: now)
        XCTAssertEqual(action, .reclaimAdopted)
        let expected = try await publisher.store.acceptedUsageSummary(workspace: key.workspace)
        XCTAssertNotNil(expected)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = DeviceSyncEngine(store: SyncStore(directory: root),
            vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true, attempts: 1)
        let code = try await publisher.announcePairing()
        let check = try await phone.join(code: code, name: "Phone", role: .viewer)
        _ = try await publisher.approvePairing(code: code, matchingCheck: check)
        try await phone.completeJoin()
        try await phone.pull()
        let result = try await SyncViewer(engine: phone).debugUsageSummary()
        XCTAssertEqual(result?.status, .current)
        XCTAssertEqual(result?.accepted?.manifest.digest, expected?.manifest.digest)
    }

    func testPublicationPumpAcrossThreeTermsAndColdRevocation() async throws {
        let (relay, nodes) = try await group(3)
        defer { relay.kill() }
        var digests = Set<String>()
        var previous: String?
        for index in [0, 1, 0] {
            let engine = nodes[index]
            try await engine.pull()
            let before = try await SyncViewer(engine: engine).usageSummary()
            XCTAssertEqual(before?.accepted?.manifest.digest, previous)
            guard case let .ready(plan) = try await engine.prepareUsageClaim(now: now) else {
                return XCTFail("Expected a fresh term")
            }
            let key = try await engine.commitUsageClaim(plan)
            XCTAssertTrue(digests.insert(key.claimDigest).inserted)
            let first = try await engine.publishUsage(key, now: now, steps: 1)
            XCTAssertEqual(first, .createPlan)
            let finished = try await engine.publishUsage(key, now: now + 1)
            XCTAssertEqual(finished, .reclaimAdopted)
            let result = try await SyncViewer(engine: engine).usageSummary()
            XCTAssertEqual(result?.accepted?.manifest.claim, key.claimDigest)
            XCTAssertEqual(result?.accepted?.manifest.payload["generated_at"], .int(now))
            previous = result?.accepted?.manifest.digest
        }
        try await nodes[1].pull()
        try await nodes[1].revoke(device: owner(nodes[0]))
        try await nodes[2].pull()
        let cold = try await SyncViewer(engine: nodes[2]).usageSummary()
        XCTAssertEqual(cold?.status, .stopped)
        XCTAssertEqual(cold?.accepted?.manifest.digest, previous)
    }
}

extension UsageAuthorityClaimTests {
    private func service(_ engine: DeviceSyncEngine) async throws -> UsageSummaryService {
        let home = await engine.store.databaseURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ledger = try UsageEventLedger(url: home.appendingPathComponent("synthetic.sqlite3"))
        let instant = Date(timeIntervalSince1970: Double(now))
        let disabled = DeviceSyncUsageService(ledger: ledger, engine: engine, homeDirectory: home.path, availability: .closed)
        XCTAssertNil(disabled.summary)
        let enabled = DeviceSyncUsageService(ledger: ledger, engine: engine, homeDirectory: home.path,
            availability: .testing, clock: { instant })
        return try XCTUnwrap(enabled.summary)
    }

    func testTrialFollowerCycleAndRecovery() async throws {
        let instant = Mutex(Date(timeIntervalSince1970: Double(now)))
        let live = SyncPollTiming.live()
        let timing = SyncPollTiming(now: { .seconds(instant.withLock { $0.timeIntervalSince1970 }) },
            wallSeconds: live.wallSeconds, sleep: live.sleep, jitter: live.jitter, slow: live.slow)
        let (relay, nodes) = try await group(2, enabled: false, timing: timing)
        defer { relay.kill() }
        let leader = try await service(nodes[0])
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("Follower")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = DeviceSyncUsageService(ledger: ledger, engine: nodes[1], homeDirectory: root.path,
            availability: .testing, clock: { instant.withLock { $0 } })
        let reader = try XCTUnwrap(host.summary)
        func sample(_ seconds: Double) async throws -> SharedUsageState {
            instant.withLock { $0 = Date(timeIntervalSince1970: Double(now) + seconds) }
            try await nodes[1].pull()
            _ = await reader.refreshMembership()
            _ = try await host.mergeVisibleUsage()
            return await reader.state
        }
        _ = await leader.enable()
        let first = try await sample(0)
        XCTAssertEqual(first.basis, .shared)
        let quiet = try await sample(10_800)
        XCTAssertEqual(quiet.basis, .shared)
        XCTAssertEqual(quiet.asOf, first.generatedAt)
        try await nodes[0].sendHeartbeat(.object(["name": .string("Publisher"), "platform": .string("macos"),
            "app_version": .string("1"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(true)]))
        let date = Date(timeIntervalSince1970: Double(now))
        try await ledger.ingest(UsageLedgerFixtures.batch(events: [
            UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: date, requestId: "trial"))
        ]))
        let late = try await sample(10_801)
        XCTAssertNotEqual(late.badge, .current)
        try await host.publish(localCost: .init(revision: 1, snapshots: [:]))
        let heads = try await nodes[1].store.writerHeads()
        XCTAssertNotNil(heads["usage"])
        let grace = try await sample(12_000)
        XCTAssertEqual(grace.basis, .shared)
        let local = try await sample(12_001)
        XCTAssertEqual(local.fallbackReason, .newerUsage)
        XCTAssertEqual(local.basis, .local)
        let adopted = await ledger.readsAdoptedUsage(.all)
        XCTAssertFalse(adopted)
        let localSummary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: date))
        XCTAssertGreaterThan(localSummary.requests, 0)
        let off = await leader.disable()
        XCTAssertEqual(off, .completed)
        try await nodes[0].sendHeartbeat(.object(["name": .string("Publisher"), "platform": .string("macos"),
            "app_version": .string("1"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)]))
        let asleep = try await sample(21_600)
        XCTAssertNotEqual(asleep.badge, .current)
        XCTAssertEqual(asleep.basis, .local)
        XCTAssertEqual(asleep.asOf, local.asOf)
        _ = await leader.enable()
        _ = await leader.recount()
        let warming = try await sample(21_601)
        XCTAssertEqual(warming.basis, .local)
        let resumed = try await sample(21_661)
        XCTAssertEqual(resumed.basis, .shared)
        let sequence = [first, quiet, late, grace, local, asleep, warming, resumed].map(\.basis)
        XCTAssertEqual(zip(sequence, sequence.dropFirst()).filter { $0 != $1 }.count, 2)
        let restored = await ledger.readsAdoptedUsage(.all)
        XCTAssertTrue(restored)
        await host.detach()
        let afterPause = try await sample(21_662)
        let stillCurrent = try await sample(23_000)
        XCTAssertEqual(afterPause.basis, .shared)
        XCTAssertEqual(stillCurrent.basis, .shared)
        XCTAssertNil(stillCurrent.fallbackReason)
        try await nodes[1].store.eraseAcceptedForContinuityTest()
        let recovery = try await sample(23_001)
        XCTAssertEqual(recovery.basis, .local)
        XCTAssertEqual(recovery.fallbackReason, .recoveryRequired)
        let head = try await nodes[1].store.writerHeads()[SyncCollection.usageSummary]
        XCTAssertNil(head)
        await reader.suspend()
        await leader.suspend()
    }

    func testTrialColdStartRespectsUsageSyncSwitch() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let writer = nodes[1]
        try await writer.setSummaryEnabled(true, availability: .testing)
        let preview = try await plan(writer)
        await transport.dropNextCommit()
        do { _ = try await writer.commitUsageClaim(preview, currentPricing: { [price] in price }) }
        catch is CancellationError {}
        let before = try await writer.store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(before.count, 1)
        await writer.stop()
        let cold = await DeviceSyncEngine(store: writer.store, vault: writer.vault, allowLoopback: true, attempts: 1,
                                    usageAvailability: .testing, usageSyncAllowed: { false })
        _ = try await cold.start(automaticPull: false)
        let enabled = await cold.legacyUsageEnabled
        XCTAssertFalse(enabled)
        let after = try await cold.store.pending(SyncCollection.usageSummary)
        XCTAssertEqual(after.first?.body, before.first?.body)
        await cold.stop()
    }

    func testTrialOptOutSurvivesLeaving() async throws {
        let (relay, nodes) = try await group(2, enabled: false)
        defer { relay.kill() }
        let a = try await service(nodes[0])
        _ = await a.enable()
        var host = try await service(nodes[1])
        for enable in [false, true] {
            if enable { _ = await host.enable() } else { _ = await host.disable() }
            await host.suspend()
            _ = try await nodes[1].leave()
            let code = try await nodes[0].announcePairing()
            let check = try await nodes[1].join(code: code, name: "Return")
            _ = try await nodes[0].approvePairing(code: code, matchingCheck: check)
            try await nodes[1].completeJoin()
            try await nodes[1].pull()
            host = try await service(nodes[1])
            _ = await host.refreshMembership()
            let value = await host.state
            XCTAssertEqual(value.preference, enable ? .automatic : .off)
            XCTAssertEqual(value.following, enable)
        }
        await host.suspend()
        await a.suspend()
    }

    func testTrialDisableWriteFailure() async throws {
        let (relay, nodes) = try await group(1, enabled: false)
        defer { relay.kill() }
        let host = try await service(nodes[0])
        _ = await host.enable()
        try await nodes[0].store.db().exec("""
            CREATE TEMP TRIGGER fail_choice BEFORE INSERT ON metadata WHEN NEW.key='usage_local_off'
            BEGIN SELECT RAISE(ABORT, 'synthetic'); END;
            """)
        guard case .failed = await host.disable() else { return XCTFail("Expected failure") }
        _ = await host.refreshMembership()
        let value = await host.state
        XCTAssertFalse(value.enabled)
        XCTAssertEqual(value.preference, .off)
        let writes = await nodes[0].legacyUsageEnabled
        XCTAssertFalse(writes)
    }

    func testFollowTracksPeerProgressAndPauses() async throws {
        let clock = Mutex(0)
        let live = SyncPollTiming.live()
        let timing = SyncPollTiming(now: { .seconds(clock.withLock { $0 }) }, wallSeconds: live.wallSeconds,
                                    sleep: live.sleep, jitter: live.jitter, slow: live.slow)
        let (relay, nodes) = try await group(3, enabled: false, timing: timing)
        defer { relay.kill() }
        let a = try await service(nodes[0]), b = try await service(nodes[1])
        _ = await a.enable()
        func sample(_ seconds: Int) async throws -> SharedUsageState {
            clock.withLock { $0 = seconds }
            try await nodes[1].pull()
            _ = await b.refreshMembership()
            return await b.state
        }
        _ = try await sample(0)
        _ = await a.disable()
        try await nodes[2].submit(collection: "usage", changes: [SyncCostAuthority.coverage])
        let behind = try await sample(1)
        XCTAssertEqual(behind.badge, .current)
        let stalled = try await sample(1201)
        XCTAssertEqual(stalled.fallbackReason, .newerUsage)
        _ = await a.enable()
        _ = await a.recount()
        try await nodes[2].submit(collection: "usage", changes: [SyncTokenAuthority.coverage])
        try await nodes[0].sendHeartbeat(.object(["name": .string("Publisher"), "platform": .string("macos"),
            "app_version": .string("1"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)]))
        _ = try await sample(1202)
        let progressing = try await sample(1262)
        XCTAssertEqual(progressing.basis, .shared)
        XCTAssertEqual(progressing.badge, .current)
        await a.suspend()
        await b.suspend()
    }

    func testFallbackLinuxReplayLifecycle() async throws {
        for end in ["recover", "filtered", "withdraw", "revoke"] {
            let seconds = Mutex(0)
            let live = SyncPollTiming.live()
            let timing = SyncPollTiming(now: { .seconds(seconds.withLock { $0 }) }, wallSeconds: live.wallSeconds,
                                        sleep: live.sleep, jitter: live.jitter, slow: live.slow)
            let (relay, nodes) = try await group(3, enabled: false, timing: timing)
            defer { relay.kill() }
            let leader = try await service(nodes[0])
            _ = await leader.enable()
            let importer = nodes[2], follower = nodes[1]
            try await importer.pull()
            let (local, root) = try UsageLedgerFixtures.makeLedger("Importer")
            defer { try? FileManager.default.removeItem(at: root) }
            let remote = try RemoteUsageLedger(url: root.appendingPathComponent("remote.sqlite3"))
            let workspace = UUID(), producer = UUID()
            let batch = try LegacyUsageForwardingTests.body(workspace: workspace, producer: producer, sequence: 1, count: 8)
            let instant = Date(timeIntervalSince1970: Double(now))
            _ = try await remote.importBatch(batch, sequence: 1, receivedAt: instant)
            let publisher = SyncUsagePublisher(ledger: local, engine: importer, homeDirectory: root.path, clock: { instant })
            try await importer.submit(collection: "usage", changes: [])
            await local.debugSetSyncPricingInProgress(true)
            try await publisher.debugConfigureLegacyForwarding(ledger: remote)
            try await publisher.shareLegacyHistory(workspace: workspace, producer: producer, name: "Linux",
                                                   timeZone: "UTC", enabled: true)
            try await publisher.publish()
            let published = await leader.recount()
            XCTAssertEqual(published, .completed)
            let (ledger, home) = try UsageLedgerFixtures.makeLedger("Follower")
            defer { try? FileManager.default.removeItem(at: home) }
            let host = DeviceSyncUsageService(ledger: ledger, engine: follower, homeDirectory: home.path,
                availability: .testing, clock: { instant.addingTimeInterval(Double(seconds.withLock { $0 })) })
            let reader = try XCTUnwrap(host.summary)
            let pendingReplay = await host.fallbackReplay
            let replay = try XCTUnwrap(pendingReplay)
            let subject = UsageSummaryInput.subjectID(workspace: workspace.uuidString.lowercased(),
                                                       producer: producer.uuidString.lowercased())
            let excludedOwner = try await owner(nodes[0])
            let preferences = DeviceSyncPreferences(excludedCostDevices: end == "filtered" ? [excludedOwner] : [])
            func tick(_ t: Int, demand: Bool = true) async throws -> AdoptedUsage? {
                seconds.withLock { $0 = t }
                try await follower.pull()
                _ = await reader.refreshMembership()
                _ = try await host.mergeVisibleUsage(preferences: preferences, demand: demand)
                return await ledger.publishedUsageScope()?.adopted
            }
            func check(_ view: AdoptedUsage?, tokens: Int64) {
                XCTAssertEqual(view?.devices[subject]?.reduce(Int64(0)) { $0 + $1.tokens }, tokens, end)
                XCTAssertEqual(view?.group.reduce(Int64(0)) { $0 + $1.tokens }, tokens, end)
            }
            let first = try await tick(0)
            let tokens = try XCTUnwrap(first?.devices[subject]?.reduce(Int64(0)) { $0 + $1.tokens })
            XCTAssertGreaterThan(tokens, 0)
            check(first, tokens: tokens)
            _ = await leader.disable()
            try await importer.submit(collection: "usage", changes: [SyncCostAuthority.coverage])
            check(try await tick(1), tokens: tokens)
            check(try await tick(1201, demand: false), tokens: tokens)
            let idle = await replay.starts
            XCTAssertEqual(idle, 0)
            let arrived = Mutex(false)
            let previous = try await UsageSelectionWorker.$afterPin.withValue({
                try await importer.submit(collection: "usage", changes: [SyncTokenAuthority.coverage])
                try await follower.pull()
                arrived.withLock { $0 = true }
            }) { try await tick(1202) }
            check(previous, tokens: tokens)
            await replay.waitForCompletion()
            XCTAssertTrue(arrived.withLock { $0 })
            let computed = try await tick(1203)
            XCTAssertTrue(computed?.localProjection == true)
            XCTAssertTrue(computed?.refreshing == true)
            check(computed, tokens: tokens)
            switch end {
            case "withdraw":
                let withdrawn = await importer.withdrawHistory(workspace: workspace, producer: producer, now: now)
                XCTAssertEqual(withdrawn, .completed)
            case "revoke":
                let id = try await owner(importer)
                try await nodes[0].revoke(device: id)
            default:
                _ = await leader.enable()
                _ = await leader.recount()
                if end == "filtered" {
                    // The resumed plan has advanced but still misses this head.
                    try await importer.submit(collection: "usage", changes: [])
                }
                let warming = try await tick(1204)
                check(warming, tokens: tokens)
                XCTAssertFalse(warming?.awaitingFirstProjection ?? true)
                XCTAssertEqual(warming?.localProjection, true)
                let restored = try await tick(1265)
                check(restored, tokens: tokens)
                XCTAssertFalse(restored?.localProjection ?? true)
            }
            if end == "revoke" {
                check(try await tick(1205, demand: false), tokens: tokens)
            }
            if end == "withdraw" {
                let after = try await tick(1205, demand: false)
                XCTAssertTrue(after?.devices[subject]?.isEmpty ?? true, end)
                XCTAssertTrue(after?.group.isEmpty ?? true, end)
            }
            await host.detach()
            await leader.suspend()
        }
    }

    func testTrialRemovedImporterInSharedAndFallbackViews() async throws {
        for mode in ["shared", "fallback", "incomplete", "takeover"] {
            let fallback = mode == "fallback"
            let seconds = Mutex(0)
            let live = SyncPollTiming.live()
            let timing = SyncPollTiming(now: { .seconds(seconds.withLock { $0 }) }, wallSeconds: live.wallSeconds,
                                        sleep: live.sleep, jitter: live.jitter, slow: live.slow)
            let (relay, nodes) = try await group(3, enabled: false, timing: timing)
            defer { relay.kill() }
            let leader = try await service(nodes[0])
            _ = await leader.enable()
            let instant = Date(timeIntervalSince1970: Double(now))
            let (ledger, root) = try UsageLedgerFixtures.makeLedger("TwoImports")
            defer { try? FileManager.default.removeItem(at: root) }
            var subjects: [String] = []
            for i in 0...1 {
                let node = nodes[i]
                try await node.pull()
                let local = try UsageEventLedger(url: root.appendingPathComponent("local-\(i).sqlite3"))
                let remote = try RemoteUsageLedger(url: root.appendingPathComponent("remote-\(i).sqlite3"))
                let workspace = UUID(), producer = UUID()
                subjects.append(UsageSummaryInput.subjectID(workspace: workspace.uuidString.lowercased(),
                                                            producer: producer.uuidString.lowercased()))
                let batch = try LegacyUsageForwardingTests.body(workspace: workspace, producer: producer,
                                                                sequence: 1, count: i + 1)
                _ = try await remote.importBatch(batch, sequence: 1, receivedAt: instant)
                let publisher = SyncUsagePublisher(ledger: local, engine: node, homeDirectory: root.path, clock: { instant })
                try await node.submit(collection: "usage", changes: [])
                await local.debugSetSyncPricingInProgress(true)
                try await publisher.debugConfigureLegacyForwarding(ledger: remote)
                try await publisher.shareLegacyHistory(workspace: workspace, producer: producer, name: "Linux",
                                                       timeZone: "UTC", enabled: true)
                try await publisher.publish()
            }
            _ = await leader.recount()
            let host = DeviceSyncUsageService(ledger: ledger, engine: nodes[2], homeDirectory: root.path,
                availability: .testing, clock: { instant.addingTimeInterval(Double(seconds.withLock { $0 })) })
            let reader = try XCTUnwrap(host.summary)
            let queue = await host.fallbackReplay
            func tick(_ time: Int) async throws -> AdoptedUsage? {
                seconds.withLock { $0 = time }
                try await nodes[2].pull()
                _ = await reader.refreshMembership()
                _ = try await host.mergeVisibleUsage()
                return await ledger.publishedUsageScope()?.adopted
            }
            let first = try await tick(0)
            let kept = try XCTUnwrap(first?.devices[subjects[0]]?.first?.tokens)
            XCTAssertGreaterThan(kept, 0)
            XCTAssertGreaterThan(first?.group.first?.tokens ?? 0, kept)
            if fallback {
                _ = await leader.disable()
                try await nodes[0].submit(collection: "usage", changes: [SyncCostAuthority.coverage])
                _ = try await tick(1)
                _ = try await tick(1201)
                await queue?.waitForCompletion()
                _ = try await tick(1202)
            }
            let removedIndex = mode == "takeover" ? 0 : 1
            let survivor = nodes[1 - removedIndex]
            let removed = try await owner(nodes[removedIndex])
            let total = try XCTUnwrap(first?.group.first?.tokens)
            if mode == "incomplete" {
                try await nodes[removedIndex].submit(collection: "usage", changes: [], complete: false)
            }
            try await survivor.pull()
            try await survivor.revoke(device: removed)
            _ = try await tick(1203)
            await queue?.waitForCompletion()
            let after = try await tick(1204)
            if mode != "takeover" { XCTAssertEqual(after?.group.first?.tokens, total, mode) }
            // The virtual 20-minute advance also expires the survivor's
            // presence. Refresh it before issuing an online-only command.
            let heartbeat: SyncJSON = .object(["name": .string("Survivor"), "platform": .string("macos"),
                "app_version": .string("2"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)])
            try await survivor.sendHeartbeat(heartbeat)
            try await survivor.pull()
            let active = try await service(survivor)
            if fallback { _ = await active.enable() }
            let outcome = mode == "takeover" ? await active.takeOver() : await active.recount()
            var settled = outcome
            for _ in 0..<4 where settled == .catchingUp {
                try await survivor.pull()
                settled = await active.recount()
            }
            XCTAssertEqual(settled, .completed, mode)
            _ = try await tick(1205)
            await queue?.waitForCompletion()
            let adopted = try await tick(1270)
            let latest = try await SyncViewer(engine: survivor).usageSummary()
            XCTAssertEqual(adopted?.digest, latest?.accepted?.manifest.digest, mode)
            XCTAssertEqual(adopted?.group.first?.tokens, total, mode)
            let subject = subjects[removedIndex]
            XCTAssertNotNil(adopted?.devices[subject]?.first, mode)
            if mode == "incomplete" {
                XCTAssertEqual(adopted?.states.first { $0.subject == subject }?.historyReason, "importer_revoked")
            }
            let withdrawal = try await survivor.prepareUsageDecision(.withdraw(subject: subject), now: now)
            _ = try await survivor.commitUsageDecision(withdrawal)
            let hidden = try await tick(1271)
            XCTAssertTrue(hidden?.devices[subject]?.isEmpty ?? true, mode)
            XCTAssertNotEqual(hidden?.group.first?.tokens, total, mode)
            try await survivor.sendHeartbeat(heartbeat.setting("app_version", .string("3")))
            try await survivor.pull()
            var republish = await active.recount()
            for _ in 0..<4 where republish == .catchingUp {
                try await survivor.pull()
                republish = await active.recount()
            }
            XCTAssertEqual(republish, .completed, mode)
            let final = try await tick(1272)
            XCTAssertEqual(final?.group.first?.tokens, first?.devices[subjects[1 - removedIndex]]?.first?.tokens, mode)
            await active.suspend()
            await host.detach()
            await leader.suspend()
        }
    }

    func testTrialPolicyHysteresisAndEvidence() {
        var policy = UsageFollowPolicy()
        func sample(_ t: Double, _ behind: Bool, _ status: SyncUsageSummary.ReadResult.Status = .current,
                    following: Bool = true) -> UsageFollowPolicy.Decision {
            policy.evaluate(device: "local", following: following, now: .seconds(t),
                            lag: behind ? ["local": 0] : [:], status: status, accepted: true)
        }
        XCTAssertEqual(sample(0, true).basis, .shared)
        XCTAssertEqual(sample(1200, true).basis, .local)
        XCTAssertEqual(sample(1201, false).basis, .local)
        XCTAssertEqual(sample(1260, true).basis, .local)
        XCTAssertEqual(sample(1261, false).basis, .shared)
        XCTAssertEqual(sample(1320, false).basis, .shared)
        XCTAssertEqual(sample(1321, false).basis, .shared)
        XCTAssertEqual(sample(1322, false, .waitingForEvidence).reason, .missingEvidence)
        XCTAssertEqual(sample(1323, true, following: false).basis, .shared)
        XCTAssertTrue(sample(8000, true, following: false).behind)
        XCTAssertEqual(sample(8001, true, .recoveryRequired, following: false).basis, .shared)
    }

    func testSharedUsageAutomaticFollower() async throws {
        let (relay, nodes) = try await group(3, enabled: false)
        defer { relay.kill() }
        let a = try await service(nodes[0]), b = try await service(nodes[1]), c = try await service(nodes[2])
        _ = await b.refreshMembership()
        let initial = await b.state
        XCTAssertFalse(initial.enabled)
        XCTAssertNil(initial.publisher)
        _ = await c.disable()
        let first = await a.enable()
        XCTAssertEqual(first, .completed)
        for node in nodes.dropFirst() { try await node.pull() }
        _ = await b.refreshMembership()
        _ = await c.refreshMembership()
        let leader = await a.state, follower = await b.state, off = await c.state
        XCTAssertEqual(leader.preference, .on)
        XCTAssertEqual(follower.preference, .automatic)
        XCTAssertTrue(follower.following)
        XCTAssertTrue(follower.enabled)
        XCTAssertEqual(follower.generatedAt, leader.generatedAt)
        XCTAssertEqual(off.preference, .off)
        XCTAssertFalse(off.enabled)
        XCTAssertEqual(off.publisher, leader.publisher)
        let accepted = try await SyncViewer(engine: nodes[1]).usageSummary()
        XCTAssertNotNil(accepted?.accepted)
        await b.reportRefreshFailure()
        let retried = await b.retry()
        XCTAssertEqual(retried, .completed)
        let recovered = await b.state
        XCTAssertTrue(recovered.following)
        XCTAssertNotEqual(recovered.badge, .failed)
        await b.suspend()
        let pausedRead = await nodes[1].readsSharedUsage
        XCTAssertFalse(pausedRead)
        _ = await b.refreshMembership()
        await b.suspend(usageSyncOff: true)
        let muted = await b.state
        XCTAssertFalse(muted.following)
        XCTAssertEqual(muted.publisher, leader.publisher)
        let mutedRead = await nodes[1].readsSharedUsage
        XCTAssertFalse(mutedRead)
        _ = await b.refreshMembership()
        let resumed = await b.state
        XCTAssertTrue(resumed.following)
        let signed = try await nodes[1].store.writerHeads()
        XCTAssertNil(signed[SyncCollection.usageSummary])
        let canPublish = await nodes[1].legacyUsageEnabled
        XCTAssertFalse(canPublish)
        let id = try await owner(nodes[0])
        try await nodes[2].revoke(device: id)
        try await nodes[1].pull()
        _ = await b.refreshMembership()
        let stopped = await b.state
        XCTAssertFalse(stopped.following)
        XCTAssertFalse(stopped.enabled)
        XCTAssertNil(stopped.publisher)
        XCTAssertEqual(stopped.notice?.action, .enable)
        _ = await c.refreshMembership()
        let inactive = await c.state
        XCTAssertNil(inactive.notice)
        let final = try await nodes[1].store.writerHeads()
        XCTAssertNil(final[SyncCollection.usageSummary])
        await a.suspend()
        await b.suspend()
        await c.suspend()
    }

    func testSharedUsageBusyAndHistory() async throws {
        let (relay, nodes) = try await group(1, enabled: false)
        defer { relay.kill() }
        let host = try await service(nodes[0])
        let work = Task { await host.simulateDelayedRead() }
        try await Task.sleep(for: .milliseconds(50))
        let result = await host.enable()
        XCTAssertEqual(result, .busy)
        await work.value
        var value = SharedUsageState(available: true)
        value.applyPresence(.asleep)
        XCTAssertEqual(value.badge, .asleep)
        value.applyPresence(.stale)
        XCTAssertEqual(value.badge, .offline)
        for (history, expected) in [("importing", SharedUsageState.History.importing), ("gap", .missing), ("unknown", .unverified)] {
            var row = UsageSummaryState(subject: UPF.subject, requestDetail: "none")
            row.history = history
            value.recordHistory(row)
            XCTAssertEqual(value.history[UPF.subject], expected)
        }
    }

    func testSharedUsageServiceLifecycle() async throws {
        let (relay, nodes) = try await group(2, enabled: false)
        defer { relay.kill() }
        let a = try await service(nodes[0]), b = try await service(nodes[1])
        let first = await a.enable()
        XCTAssertEqual(first, .completed)
        let initial = await a.state
        XCTAssertTrue(initial.isPublisher)
        XCTAssertNotNil(initial.generatedAt)
        let adopted = await b.enable()
        XCTAssertEqual(adopted, .completed)
        let peer = await b.state
        XCTAssertEqual(peer.publisher, initial.publisher)
        XCTAssertFalse(peer.isPublisher)
        let off = await a.disable()
        XCTAssertEqual(off, .completed)
        let inactive = await a.recount()
        XCTAssertEqual(inactive, .failed("usage_paused"))
        let prior = await b.state
        XCTAssertEqual(prior.generatedAt, initial.generatedAt)
        let resumed = await a.enable()
        XCTAssertEqual(resumed, .completed)
        let takeover = await b.takeOver()
        XCTAssertEqual(takeover, .completed)
        let changed = await b.state
        XCTAssertTrue(changed.isPublisher)
        let follow = await a.enable()
        XCTAssertEqual(follow, .completed)
        let follower = await a.state
        XCTAssertFalse(follower.isPublisher)
        let id = try await owner(nodes[0])
        try await nodes[1].revoke(device: id)
        _ = try? await nodes[0].pull()
        let removed = await a.recount()
        XCTAssertNotEqual(removed, .completed)
        await a.suspend()
        await b.suspend()
    }

    func testSharedUsageSingleImporter() async throws {
        let (relay, nodes) = try await group(2, enabled: false)
        defer { relay.kill() }
        let workspace = UUID(), producer = UUID()
        for node in nodes {
            let base = await node.store.databaseURL.deletingLastPathComponent().deletingLastPathComponent()
            let remote = try RemoteUsageLedger(url: base.appendingPathComponent("remote_usage.sqlite3"))
            let batch = try LegacyUsageForwardingTests.body(workspace: workspace, producer: producer, sequence: 1)
            _ = try await remote.importBatch(batch, sequence: 1, receivedAt: Date(timeIntervalSince1970: Double(now)))
        }
        let a = try await service(nodes[0]), b = try await service(nodes[1])
        _ = await a.enable()
        _ = await b.enable()
        func share(_ service: UsageSummaryService, _ enabled: Bool) async -> SharedUsageResult {
            await service.setSharing(workspace: workspace, producer: producer, name: "Synthetic", timeZone: "UTC", enabled: enabled)
        }
        let opened = await share(a, true)
        XCTAssertEqual(opened, .completed)
        let other = await share(b, true)
        XCTAssertEqual(other, .failed("usage_other_importer"))
        let original = try await owner(nodes[0])
        let view = await b.state
        XCTAssertEqual(view.machines.first?.importer, original)
        let delayed = Task { await b.simulateDelayedRead() }
        try await Task.sleep(for: .milliseconds(50))
        let withdrawn = await share(b, false)
        XCTAssertEqual(withdrawn, .completed)
        await delayed.value
        let afterWithdrawal = await b.state
        XCTAssertNotEqual(afterWithdrawal.machines.first?.sharing, .sharing)
        let reopened = await share(a, true)
        XCTAssertEqual(reopened, .completed)
        // Off on this Mac: what is still shared stays in reach, to stop.
        try await nodes[1].pull()
        _ = await b.disable()
        let off = await b.state
        XCTAssertFalse(off.enabled)
        XCTAssertEqual(off.machines.map(\.producer), [producer])
        XCTAssertEqual(off.machines.first?.sharing, .sharing)
        XCTAssertEqual(off.machines.first?.importer, original)
        _ = await b.refreshMembership()
        let refreshed = await b.state
        XCTAssertEqual(refreshed.machines, off.machines)
        let stopped = await share(b, false)
        XCTAssertEqual(stopped, .completed)
        let empty = await b.state
        XCTAssertFalse(empty.enabled)
        XCTAssertEqual(empty.machines, [])
        await a.suspend()
        await b.suspend()
    }

    @MainActor
    func testUsageMCPCancellation() async throws {
        let service = CostUsageService(homeDirectory: "/synthetic", initialSnapshots: [:])
        let request = Task {
            try await service.mcpSnapshots([.codex], devices: .all, local: nil, now: Date()) {
                withUnsafeCurrentTask { $0?.cancel() }
                return []
            }
        }
        do { _ = try await request.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
    }
}

extension UsageAuthorityClaimTests {
    func testDisabledWithdrawal() async throws {
        let privacy = Mutex(false)
        let (relay, nodes) = try await group(1, privacy: { privacy.withLock { $0 } })
        defer { relay.kill() }
        let engine = nodes[0]
        let (subject, producer) = try await createSharedSubject(engine)
        let before = try await engine.legacyForwardingControls(now: now)
        let workspace = try XCTUnwrap(before.subjects[subject]?.legacyWorkspace.flatMap(UUID.init))
        let service = try await service(engine)
        _ = await service.disable()
        // A signed, untransported claim cannot be replayed under privacy
        // and must not occupy the consent stream indefinitely.
        let pending = try await fixtureInitialEnvelope(engine)
        try await engine.store.save(pending)
        privacy.withLock { $0 = true }
        await engine.stop()
        let result = await service.setSharing(workspace: workspace, producer: producer, name: "Linux", timeZone: "UTC", enabled: false)
        XCTAssertEqual(result, .completed)
        let active = await engine.legacyUsageEnabled
        XCTAssertFalse(active)
    }

    func testGroupStreamKeepsEveryBatch() throws {
        let rows = (0..<1200).map { i in
            UPF.event(UPF.w1, id: "id-\(i)", t: UPF.now - 3600, tokens: 1, cost: 1, position: Int64(i))
        }
        let input = UPF.input(devices: [UPF.writer(UPF.w1)], writers: [UPF.w1: rows])
        let expected = try UsageProjection.run(input).get()
        let actual = try UsageProjection.run(input, stream: .arrays(input)).get()
        XCTAssertTrue(actual.days == expected.days)
        XCTAssertTrue(actual.fingerprints == expected.fingerprints)
    }

    func testSharedUsagePricePolicy() {
        func needs(_ new: Int64, _ effect: Int64?) -> Bool {
            UsageAuthorityPriceComparison(attribution: effect == nil ? .resultOnly : .priceOnly,
                previousMicros: 100, proposedMicros: new, priceEffect: effect, unattributedMicros: 0,
                unpricedTokenChange: 0, firstDay: nil, lastDay: nil, missingOldTable: effect == nil)
                .requiresTakeoverConfirmation
        }
        XCTAssertTrue(needs(100, 20))
        XCTAssertFalse(needs(100, nil))
        XCTAssertFalse(needs(120, 0))
        XCTAssertTrue(needs(120, 20))
        XCTAssertTrue(needs(80, -20))
        XCTAssertTrue(needs(80, nil))
    }

    func testDisabledUsageSyncRejectsOptIn() async throws {
        let (relay, nodes) = try await group(1, enabled: false)
        defer { relay.kill() }
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("DisabledUsageSync")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try XCTUnwrap(DeviceSyncUsageService(ledger: ledger, engine: nodes[0],
            homeDirectory: root.path, availability: .testing, syncUsage: { false }).summary)
        let result = await service.enable()
        XCTAssertEqual(result, .failed("usage_sync_disabled"))
        let active = await nodes[0].legacyUsageEnabled
        XCTAssertFalse(active)
    }

    func testSummaryRetryAndPreviewLimits() {
        XCTAssertNil(UsageSummaryService.retryDelay(attempt: 6, elapsed: .seconds(10)))
        XCTAssertGreaterThanOrEqual(UsageSummaryService.retryDelay(attempt: 1, elapsed: .seconds(10)) ?? 0, 190)
        XCTAssertTrue(UsageSummaryService.previewExpired(created: 100, now: 3701))
        XCTAssertFalse(UsageSummaryService.previewExpired(created: 100, now: 3700))
    }

    func testPartialAndOffsettingPriceConfirmation() {
        for partial in [true, false] {
            let report = UsageAuthorityPriceComparison(attribution: partial ? .resultOnly : .priceOnly,
                previousMicros: 100, proposedMicros: 100, priceEffect: partial ? nil : 0, unattributedMicros: 0,
                unpricedTokenChange: 0, firstDay: nil, lastDay: nil, missingOldTable: false,
                partial: partial, dailyAmountsChanged: !partial, dailyPriceImpact: !partial)
            XCTAssertTrue(report.requiresTakeoverConfirmation)
        }
    }

    func testOrdinaryDetachFailureRetainsAttachment() async throws {
        let (relay, nodes) = try await group(1, enabled: false)
        defer { relay.kill() }
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("Detach")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = DeviceSyncUsageService(ledger: ledger, engine: nodes[0], homeDirectory: root.path,
                                          availability: .closed)
        try await ledger.attachSyncedUsage(.init(url: root.appendingPathComponent("peer.sqlite3"),
            localDevice: UPF.macA, devices: [UPF.macB], adopted: .init(digest: "prior", days: [], states: []), published: true))
        await ledger.failNextSummaryDetach()
        await host.detach()
        let scope = await ledger.publishedUsageScope()
        XCTAssertNotNil(scope)
    }

    func testDailyPriceEffectIsSeparateFromObservedAmount() throws {
        func days(_ first: Int64, partial: Bool = false) -> [UsageSummaryDay] {
            [.init(scope: "group", subject: nil, tool: .codex, day: "2026-01-01", micros: first, partial: partial),
             .init(scope: "group", subject: nil, tool: .codex, day: "2026-01-02", micros: 100 - first)]
        }
        let previous = days(30)
        let changed = try UsageAuthorityPriceComparison.compare(previous: previous, baseline: previous,
                                                                proposed: days(50), reproduced: true)
        let report = try XCTUnwrap(changed.comparison)
        XCTAssertTrue(report.requiresTakeoverConfirmation)
        XCTAssertTrue(report.dailyAmountsChanged)
        XCTAssertEqual(report.priceEffect, 0)
        let incomplete = try UsageAuthorityPriceComparison.compare(previous: previous, baseline: days(40, partial: true),
                                                                   proposed: previous, reproduced: false)
        let fallback = try XCTUnwrap(incomplete.comparison)
        XCTAssertTrue(fallback.requiresTakeoverConfirmation)
        XCTAssertTrue(fallback.partial)
        XCTAssertNil(fallback.priceEffect)
        XCTAssertFalse(fallback.dailyAmountsChanged)
    }

    func testSharedUsageStorageBudget() {
        XCTAssertEqual((1...10).compactMap(UsageSummaryService.storageDelay), [30, 60, 120, 240, 480])
    }

    func testSharedUsageRestoresOnlyEnabledMembership() async throws {
        let (relay, nodes) = try await group(1, enabled: false)
        defer { relay.kill() }
        let engine = nodes[0]
        let first = try await service(engine)
        let result = await first.enable()
        XCTAssertEqual(result, .completed)
        let a = await first.state
        await first.suspend()
        await engine.stop()
        _ = try await engine.restoreFromDisk()
        let second = try await service(engine)
        let resumed = await second.recount()
        XCTAssertEqual(resumed, .completed)
        let b = await second.state
        XCTAssertEqual(a.publisher, b.publisher)
        let off = await second.disable()
        XCTAssertEqual(off, .completed)
        await engine.stop()
        _ = try await engine.restoreFromDisk()
        let third = try await service(engine)
        let ignored = await third.recount()
        XCTAssertEqual(ignored, .failed("usage_disabled"))
        let enabled = await engine.legacyUsageEnabled
        XCTAssertFalse(enabled)
    }

    func testSharedUsageAnswersWriterQuestions() async throws {
        for same in [false, true] {
            let (relay, nodes) = try await group(1, enabled: false)
            defer { relay.kill() }
            let service = try await service(nodes[0])
            _ = await service.enable()
            let (subject, producer) = try await createSharedSubject(nodes[0])
            let (_, writer, _) = try await enrollDecisionWriter(host: nodes[0], producer: producer)
            _ = await service.enable()
            let state = await service.state
            let question = try XCTUnwrap(state.questions.first)
            XCTAssertEqual(question.subject, subject)
            XCTAssertEqual(question.writer, writer)
            let decided = await service.answer(question, sameMachine: same)
            XCTAssertEqual(decided, .completed)
            let again = await service.answer(question, sameMachine: same)
            XCTAssertEqual(again, .completed)
            await service.suspend()
        }
    }
}

extension UsageAuthorityClaimTests {
    func testSharedUsageDisableAfterEngineStop() async throws {
        let (relay, nodes) = try await group(1, enabled: false)
        defer { relay.kill() }
        let engine = nodes[0]
        let service = try await service(engine)
        let first = await service.enable()
        XCTAssertEqual(first, .completed)
        await service.suspend()
        let paused = await service.state
        XCTAssertNil(paused.publisher)
        await engine.stop()
        let closed = await service.disable()
        XCTAssertEqual(closed, .completed)
        await engine.stop()
        _ = try await engine.restoreFromDisk()
        let restored = try await engine.restoreSummary(.testing)
        XCTAssertFalse(restored)
    }

    func testSharedUsageFailedDetachCanRetry() async throws {
        let (relay, nodes) = try await group(1, enabled: false)
        defer { relay.kill() }
        let engine = nodes[0]
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("DisableFailure")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try XCTUnwrap(DeviceSyncUsageService(ledger: ledger, engine: engine,
            homeDirectory: root.path, availability: .testing).summary)
        let first = await service.enable()
        XCTAssertEqual(first, .completed)
        try await ledger.attachSyncedUsage(.init(url: root.appendingPathComponent("peer.sqlite3"),
            localDevice: UPF.macA, devices: [UPF.macB], adopted: .init(digest: "prior", days: [], states: []), published: true))
        await ledger.failNextSummaryDetach()
        let failed = await service.disable()
        guard case .failed = failed else { return XCTFail("Expected detach failure") }
        let state = await service.state
        XCTAssertFalse(state.enabled)
        let detached = await ledger.publishedUsageScope()
        XCTAssertNil(detached)
        let retry = await service.retry()
        XCTAssertEqual(retry, .completed)
        let enabled = await engine.legacyUsageEnabled
        XCTAssertFalse(enabled)
    }

    func testSharedUsageLedgerDuringNativeRun() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("NativeRun")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = DeviceSyncEngine(store: SyncStore(directory: root.appendingPathComponent("sync")),
            vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true)
        let publisher = SyncUsagePublisher(ledger: ledger, engine: engine, homeDirectory: root.path)
        let remote = try RemoteUsageLedger(url: root.appendingPathComponent("remote.sqlite3"))
        await publisher.simulateNativePublication(true)
        await publisher.configureSummaryLedger(remote)
        await publisher.simulateNativePublication(false)
    }
}

extension UsageAuthorityClaimTests {
    func testSharedUsageRetiredMergeCannotRestoreLedger() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("Retired")
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = await ledger.summaryEpoch
        let stale = SyncUsageAttachment(url: root.appendingPathComponent("peer.sqlite3"),
            localDevice: UPF.macA, devices: [UPF.macB], adopted: .init(digest: "old", days: [], states: []), published: true)
        try await ledger.retireSummary()
        let applied = try await ledger.attachSyncedUsage(stale, expectedSummaryEpoch: epoch)
        XCTAssertFalse(applied)
        let attached = await ledger.publishedUsageScope()
        XCTAssertNil(attached)
    }
}

extension UsageAuthorityClaimTests {
    func testSharedUsageOfflineWithdrawal() async throws {
        let transport = ClaimReviewTransport()
        let (relay, nodes) = try await group(2, secondTransport: { try await transport.send($0) })
        defer { relay.kill() }
        let engine = nodes[1]
        let (subject, producer) = try await createSharedSubject(engine)
        try await engine.pull()
        let before = try await engine.legacyForwardingControls(now: now)
        let workspace = try XCTUnwrap(before.subjects[subject]?.legacyWorkspace.flatMap(UUID.init))
        let service = try await service(engine)
        await transport.failNextFeed()
        _ = await service.setSharing(workspace: workspace, producer: producer, name: "Linux", timeZone: "UTC", enabled: false)
        let (groupID, local) = try await engine.summaryIdentity()
        let pending = try await engine.store.localUsageGrantIntents(workspace: groupID, device: local)
        XCTAssertEqual(pending.first?["subject"]?.text, subject)
        _ = await service.disable()
        await engine.stop()
        _ = try await engine.restoreFromDisk()
        try await engine.drainUsageWithdrawals()
        try await nodes[0].pull()
        let peer = try await nodes[0].legacyForwardingControls(now: now)
        XCTAssertFalse(peer.subjects[subject]?.sharing ?? true)
        let remaining = try await engine.store.localUsageGrantIntents(workspace: groupID, device: local)
        XCTAssertTrue(remaining.isEmpty)
        try await engine.debugEnableLegacyUsage()
        let restored = try await engine.legacyForwardingControls(now: now)
        XCTAssertFalse(restored.subjects[subject]?.sharing ?? true)
        await service.suspend()
    }

    func testSharedUsageExhaustedStorageResumesForNewEvidenceOnly() async throws {
        let (relay, nodes) = try await group(1)
        defer { relay.kill() }
        let host = nodes[0]
        _ = try await claim(host)
        let (_, producer) = try await createSharedSubject(host)
        let (writer, _, marker) = try await enrollDecisionWriter(host: host, producer: producer)
        try await host.pull()
        let service = try await service(host)
        for _ in 0..<9 { try await service.simulateEvidenceWait(storage: true) }
        let exhausted = await service.waitingAttempts
        XCTAssertEqual(exhausted, 6)
        try await writer.sendHeartbeat(marker.setting("app_version", .string("1")))
        try await host.pull()
        try await service.simulateEvidenceWait(storage: true)
        let heartbeat = await service.waitingAttempts
        XCTAssertEqual(heartbeat, exhausted)
        try await writer.sendHeartbeat(marker.setting("replaces", nil))
        try await host.pull()
        try await service.simulateEvidenceWait(storage: true)
        let resumed = await service.waitingAttempts
        XCTAssertEqual(resumed, exhausted + 1)
        await service.suspend()
    }

    func testSuspensionBoundsWithdrawalWait() async throws {
        let (relay, nodes) = try await group(1)
        defer { relay.kill() }
        let host = try await service(nodes[0])
        await host.simulateWithdrawalDelay()
        let start = ContinuousClock.now
        await host.suspend()
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(800))
    }

    func testAbsentLegacySubjectCreatesNoStreamedCard() throws {
        let hour = UPF.now - UPF.now % 3600
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)],
            writers: [UPF.w1: [UPF.event(UPF.w1, id: "only", t: hour, tokens: 1, cost: 1)]],
            subjects: [UPF.revision()], handoffs: [UPF.handoff(writer: UPF.w1, hour: hour)])
        func days(_ stream: SelectionStream?) throws -> [UsageSummaryDay] {
            let context = try UsageProjection.prepare(input)
            XCTAssertEqual(context.writers[UPF.w1]?.subject, UPF.subject)
            context.legacy.removeAll()
            try context.buildDays(stream: stream)
            return context.computed.values.sorted { $0.id < $1.id }
        }
        XCTAssertEqual(try days(.arrays(input)), try days(nil))
    }

    func testSharedUsageExhaustedWaitResumesForNewEvidenceOnly() async throws {
        let (relay, nodes) = try await group(1)
        defer { relay.kill() }
        let host = nodes[0]
        _ = try await claim(host)
        let (_, producer) = try await createSharedSubject(host)
        let (writer, _, marker) = try await enrollDecisionWriter(host: host, producer: producer)
        try await host.pull()
        let service = try await service(host)
        for _ in 0..<9 { try await service.simulateEvidenceWait() }
        let exhausted = await service.waitingAttempts
        XCTAssertEqual(exhausted, 6)
        try await writer.sendHeartbeat(marker.setting("app_version", .string("1")))
        try await host.pull()
        try await service.simulateEvidenceWait()
        let heartbeat = await service.waitingAttempts
        XCTAssertEqual(heartbeat, exhausted)
        try await writer.sendHeartbeat(marker.setting("replaces", nil))
        try await host.pull()
        try await service.simulateEvidenceWait()
        let resumed = await service.waitingAttempts
        XCTAssertEqual(resumed, exhausted + 1)
        await service.suspend()
    }

    func testSharedUsageMarkerChangesPublicationInputs() async throws {
        let (relay, nodes) = try await group(1)
        defer { relay.kill() }
        let host = nodes[0]
        let key = try await claim(host)
        let (_, producer) = try await createSharedSubject(host)
        let (writer, _, marker) = try await enrollDecisionWriter(host: host, producer: producer)
        try await host.pull()
        let service = try await service(host)
        let original = try await service.inputs(key, now)
        try await writer.sendHeartbeat(marker.setting("app_version", .string("1")))
        try await host.pull()
        let heartbeat = try await service.inputs(key, now)
        XCTAssertEqual(original, heartbeat)
        try await writer.sendHeartbeat(marker.setting("replaces", nil))
        try await host.pull()
        let changed = try await service.inputs(key, now)
        XCTAssertNotEqual(heartbeat, changed)
    }
}
