import Foundation
import XCTest
@testable import VibeBarCore

final class UsageAuthorityClaimTests: XCTestCase {
    private let price = UsageSummaryInput.Pricing(revision: "test-a", digest: String(repeating: "A", count: 43))
    private let now: Int64 = 1_798_000_000

    private func group(_ count: Int = 2) async throws -> (LocalDeviceSyncRelay, [DeviceSyncEngine]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let relay = try LocalDeviceSyncRelay(root: root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try relay.start()
        let engines = (0..<count).map { index in
            DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("mac-\(index)").path),
                vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true, attempts: 1)
        }
        let first = engines[0]
        let draft = try await first.prepareBootstrap()
        try await first.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        try await first.debugEnableLegacyUsage()
        for next in engines.dropFirst() {
            let code = try await first.announcePairing()
            let check = try await next.join(code: code, name: "Next")
            _ = try await first.approvePairing(code: code, matchingCheck: check)
            try await next.completeJoin()
        }
        return (relay, engines)
    }

    private func preview(_ engine: DeviceSyncEngine,
                         pricing: UsageSummaryInput.Pricing? = nil) async throws -> UsageAuthorityClaimDecision {
        try await engine.debugPrepareUsageClaim(now: now, pricing: pricing ?? price) { _, _ in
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
        try await engine.debugCommitUsageClaim(plan(engine), currentPricing: { [price] in price })
    }

    private func owner(_ engine: DeviceSyncEngine) async throws -> String {
        let membership = await engine.membership()
        return try XCTUnwrap(membership?.device)
    }

    private func publish(_ engine: DeviceSyncEngine, key: UsageProjectorRunKey,
                         inputs: [SyncUsageSummary.InputHead] = []) async throws {
        let wire: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_manifest"), "id": .string("manifest"),
            "authority_claim": .string(key.claimDigest), "projection_version": .int(1),
            "pricing_revision": .string(price.revision), "pricing_digest": .string(price.digest),
            "inputs": .array(inputs.map {
                .object(["owner": .string($0.owner), "head": .int($0.number), "head_hash": .string($0.hash),
                         "observed_through": .null])
            }), "unrecoverable_through": .null, "generated_at": .int(now),
            "day_count": .int(0), "state_count": .int(0),
            "summary_digest": .string(try SyncUsageSummary.summaryDigest(days: [], states: []))
        ])
        try await engine.exclusive {
            let work = DeviceSyncEngine.plaintext([.init(identifier: "manifest", payload: wire)], reset: false, complete: true)
            let pending = try await engine.makeCommit(SyncCollection.usageSummary, work: work, authorizeUsageAuthority: {
                try await engine.debugAuthorizeUsageProjector(key)
            })
            try await engine.store.save(pending)
            try await engine.send(pending)
            try await engine.catchUp()
        }
    }

    func testInitialClaimBecomesFirstProjector() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        guard case let .ready(initial) = try await nodes[0].debugPrepareUsageClaim(now: now) else {
            return XCTFail("Expected an initial claim from the resolved table")
        }
        let key = try await nodes[0].debugCommitUsageClaim(initial)
        try await nodes[1].pull()
        let result = try await SyncViewer(engine: nodes[1]).usageSummary()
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
        let result = try await SyncViewer(engine: nodes[0]).usageSummary()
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
        let before = try await nodes[0].debugCanRetireUsageRun(a)
        XCTAssertFalse(before)
        try await publish(nodes[0], key: next)
        _ = try await SyncViewer(engine: nodes[0]).usageSummary()
        let after = try await nodes[0].debugCanRetireUsageRun(a)
        XCTAssertTrue(after)
    }

    func testUnpublishedPredecessorNeedsRecoveryConfirmation() async throws {
        let (relay, nodes) = try await group()
        defer { relay.kill() }
        let a = try await claim(nodes[0])
        guard case let .needsRecovery(recovery) = try await preview(nodes[1]) else {
            return XCTFail("Expected a recovery decision")
        }
        XCTAssertEqual(recovery.parentClaim, a.claimDigest)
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
            _ = try await nodes[1].debugCommitUsageClaim(plan, confirmPrice: true, currentPricing: { [price] in price })
            XCTFail("Used an outdated price confirmation")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "usage_claim_changed")
        }
        _ = try await nodes[1].debugCommitUsageClaim(plan, confirmPrice: true, currentPricing: { updated })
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
            _ = try await nodes[1].debugCommitUsageClaim(proposal, currentPricing: { [price] in price },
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
            _ = try await nodes[1].debugCommitUsageClaim(proposal, currentPricing: { [price] in price },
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
            _ = try await nodes[1].debugCommitUsageClaim(b, currentPricing: { [price] in price },
                beforeSigning: { [price] in
                    _ = try await nodes[2].debugCommitUsageClaim(c, currentPricing: { price })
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
        let key = try await second.debugCommitUsageClaim(secondPlan, currentPricing: { [price] in price },
            beforeSigning: { [price] in
                _ = try await first.debugCommitUsageClaim(firstPlan, currentPricing: { price })
            })
        try await first.pull()
        let loser = try await first.debugUsageClaimStatus(firstPlan.key)
        XCTAssertEqual(loser, .superseded(winner: key))
        try await expectProtocolError("usage_projector_superseded") {
            try await publish(first, key: firstPlan.key)
        }
        let winnerStatus = try await second.debugUsageClaimStatus(key)
        XCTAssertEqual(winnerStatus, .current)
        let bRows = try await second.store.visible(owner: bID, collection: SyncCollection.usageSummary)
        let cRows = try await second.store.visible(owner: cID, collection: SyncCollection.usageSummary)
        XCTAssertEqual(bRows.count, 2)
        XCTAssertEqual(cRows.count, 2)
    }

    func testRestartWithAndWithoutCheckpoint() async throws {
        for accepted in [false, true] {
            let (relay, nodes) = try await group()
            defer { relay.kill() }
            let a = try await claim(nodes[0])
            try await publish(nodes[0], key: a)
            try await nodes[1].pull()
            if accepted {
                let result = try await SyncViewer(engine: nodes[1]).usageSummary()
                XCTAssertEqual(result?.accepted?.manifest.claim, a.claimDigest)
            }
            // A deliberately faulty old publisher left an incomplete last
            // head, then was revoked. Drained peers cannot use its records.
            try await nodes[0].submit(collection: SyncCollection.usageSummary, changes: [], complete: false)
            try await nodes[1].revoke(device: a.device)
            guard case let .needsRecovery(recovery) = try await preview(nodes[1]),
                  let restart = recovery.restart else { return XCTFail("Expected restart confirmation") }
            try await expectProtocolError("usage_claim_confirmation") {
                _ = try await nodes[1].debugCommitUsageClaim(restart, currentPricing: { [price] in price })
            }
            let key = try await nodes[1].debugCommitUsageClaim(restart, confirmRestart: true, currentPricing: { [price] in price })
            let rows = try await nodes[1].store.visible(owner: key.device, collection: SyncCollection.usageSummary)
            XCTAssertEqual(rows.count, accepted ? 2 : 1)
            let result = try await SyncViewer(engine: nodes[1]).usageSummary()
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
        let accepted = try await SyncViewer(engine: nodes[1]).usageSummary()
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
        let cold = try await SyncViewer(engine: nodes[2]).usageSummary()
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
        _ = try await SyncViewer(engine: nodes[1]).usageSummary()
        let conflicting = SyncUsageSummary.InputHead(owner: a.device,
            checkpoint: .init(number: head.number, hash: String(repeating: "g", count: 43)))
        try await publish(nodes[0], key: a, inputs: [conflicting])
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
            _ = try await nodes[1].debugCommitUsageClaim(plan, confirmPrice: true, currentPricing: { updated },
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
        guard case let .confirmPrice(plan) = try await nodes[1].debugPrepareUsageClaim(now: now, pricing: updated) else {
            return XCTFail("Expected confirmation even when only the digest changed")
        }
        try await expectProtocolError("usage_claim_confirmation") {
            _ = try await nodes[1].debugCommitUsageClaim(plan, confirmPrice: true, currentPricing: { updated })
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

