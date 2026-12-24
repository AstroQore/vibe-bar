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
        guard case let .ready(claim) = try await engine.debugPrepareUsageClaim(now: now) else {
            return XCTFail("Expected an initial claim")
        }
        let key = try await engine.debugCommitUsageClaim(claim)
        let usageScope = SyncScope(workspace: key.workspace, collection: SyncCollection.usage, owner: key.device)
        var inputs: [SyncHead] = []
        if fault == .network {
            try await engine.submit(collection: SyncCollection.usage, changes: [nativeUsage()])
            let native = try await engine.store.head(usageScope, phase: .writer)
            inputs = [try XCTUnwrap(native)]
        }
        let mirror = try await engine.debugRebuildUsagePublicationOwnerMirror(key)
        let plan = try makePlan(key, mirror: mirror, inputs: inputs)
        XCTAssertTrue(mirror.records.isEmpty)
        try await engine.store.installUsagePublicationPlan(plan, fingerprints: .init(
            targetManifestDigest: plan.manifestDigest, fingerprints: [:], scopeSnapshots: [:]))
        let prepare = try await engine.debugStepUsagePublication(key)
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
            let action = try await engine.debugStepUsagePublication(key)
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
        let selected = try await restarted.debugStepUsagePublication(key, execute: false)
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
                let action = try await restarted.debugStepUsagePublication(key)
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
        } else {
            if fault == .loseReceipt {
                let db = try await restarted.store.db()
                try db.exec("""
                    CREATE TRIGGER fail_receipt BEFORE INSERT ON usage_publication_journal
                    WHEN NEW.category='receipt' BEGIN SELECT RAISE(ABORT, 'fixture'); END;
                    """)
                do {
                    try await restarted.debugStepUsagePublication(key)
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
                let action = try await restarted.debugStepUsagePublication(key)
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
            let advance = try await restarted.debugStepUsagePublication(key)
            XCTAssertEqual(advance, .advanceConfirmed)
            let manifest = try await restarted.debugStepUsagePublication(key)
            XCTAssertEqual(manifest, .verifyTargetAndWriteManifest)
            let advanceManifest = try await restarted.debugStepUsagePublication(key)
            XCTAssertEqual(advanceManifest, .advanceConfirmed)
            let next = try await restarted.debugStepUsagePublication(key)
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
        guard case let .ready(claim) = try await publisher.debugPrepareUsageClaim(now: now) else {
            return XCTFail("Expected an initial claim")
        }
        let key = try await publisher.debugCommitUsageClaim(claim)
        try await source.submit(collection: SyncCollection.usage, changes: [nativeUsage()], reset: true)
        let sourceContext = try await source.member()
        let scope = SyncScope(workspace: key.workspace, collection: SyncCollection.usage, owner: sourceContext.device)
        let initial = try await source.store.head(scope, phase: .writer)
        let input = try XCTUnwrap(initial)
        let mirror = try await publisher.debugRebuildUsagePublicationOwnerMirror(key)
        let plan = try makePlan(key, mirror: mirror, inputs: [input])
        try await publisher.store.installUsagePublicationPlan(plan, fingerprints: .init(
            targetManifestDigest: plan.manifestDigest, fingerprints: [:], scopeSnapshots: [:]))
        for expected in [UsagePublicationAction.prepareRecords, .writeRecords, .advanceConfirmed] {
            let action = try await publisher.debugStepUsagePublication(key)
            XCTAssertEqual(action, expected)
        }
        await transport.arm(.network, competitor: nil)
        do {
            try await publisher.debugStepUsagePublication(key)
            XCTFail("Expected the manifest request to fail")
        } catch SyncRelayError.unavailable {}
        let pending = try await publisher.store.pending(SyncCollection.usageSummary).first
        let signedManifest = try XCTUnwrap(pending)
        let before = try await publisher.store.summaryRetryWitness(workspace: key.workspace, owner: key.device)
        try await source.submit(collection: SyncCollection.usage, changes: [], reset: true)
        try await publisher.revoke(device: sourceContext.device)
        let action = try await publisher.debugStepUsagePublication(key, execute: false)
        XCTAssertEqual(action, .settleAndMayRetry)
        let after = try await publisher.store.summaryRetryWitness(workspace: key.workspace, owner: key.device)
        XCTAssertNotEqual(after, before)
        let latest = try await publisher.store.head(scope, phase: .visible)
        let resetHead = try XCTUnwrap(latest)
        XCTAssertGreaterThan(resetHead.base, input.base)
        let controls = try await publisher.store.visible(owner: key.device, collection: SyncCollection.usageSummary)
        let claimWire = try XCTUnwrap(controls.first { $0["kind"] == .string("usage_summary_authority") })
        let signedClaim = try SyncUsageSummary.Claim(claimWire, owner: key.device)
        let authority = SyncUsageSummary.Authority(chain: [signedClaim], validClaims: [:], checkpoints: [:], orphaned: [])
        let outcomes: [(SyncUsageSummary.Acceptance, UsagePublicationReplayVerdict)] = [
            (.accepted, .valid), (.awaitingFloor, .waitingEvidence), (.watermark, .invalid)
        ]
        for (acceptance, expected) in outcomes {
            let evidence = UsagePublicationReplayEvidence(authority: authority, previous: nil, omittable: [],
                heads: [sourceContext.device: resetHead], missing: [], closed: [], stable: true, acceptInputs: { frozen in
                    XCTAssertEqual(frozen.digest, plan.manifestDigest)
                    XCTAssertEqual(frozen.inputs.first?.number, input.number)
                    return acceptance
                })
            XCTAssertEqual(try evidence.verdict(for: plan.header.envelope(index: 1), against: plan.header), expected)
        }
        let retained = try await publisher.store.pending(SyncCollection.usageSummary).first
        XCTAssertEqual(retained?.body, signedManifest.body)
        let restored = try await publisher.store.usagePublicationProgress(for: key)?.header
        XCTAssertEqual(restored?.manifest, plan.manifest)
        XCTAssertEqual(restored?.evidence.inputBases, [sourceContext.device: input.base])
        do {
            try await publisher.debugStepUsagePublication(key)
        } catch SyncRelayError.rosterConflict {
            // The Relay can refuse an old generation. Its response cannot
            // settle the earlier uncertain attempt.
        } catch SyncRelayError.staleGeneration {}
        let sent = await transport.sent
        XCTAssertEqual(sent, [signedManifest.body, signedManifest.body])
        await source.stop()
        await publisher.stop()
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
                          inputs: [SyncHead] = []) throws -> UsagePublicationPlan {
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
            consentGenerations: [:], handoffDigest: digest, pricingGeneration: nil, priceConfirmationReference: nil)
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
