import Foundation
import XCTest
@testable import VibeBarCore

final class LegacyUsageForwardingTests: XCTestCase {
    private let remoteWorkspace = UUID(uuidString: "00000000-0000-4000-8000-000000000010")!
    private let producer = UUID(uuidString: "00000000-0000-4000-8000-000000000020")!
    private let now = Date(timeIntervalSince1970: 1_786_000_000)

    func testUnreadyImporterPublishesLinuxWithoutChangingLocalUsage() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        let localRevision = await f.local.localContentRevision()
        let pricing = try await f.local.syncPricingState()
        XCTAssertFalse(pricing.ready)
        try await enable(f)
        try await f.publisher.publish()
        let parts = try await f.parts()
        XCTAssertEqual(parts.flatMap(\.facts).map(\.input), [13])
        let revisionAfter = await f.local.localContentRevision()
        XCTAssertEqual(revisionAfter, localRevision)
        let coverage = try await f.coverage()
        XCTAssertEqual(coverage?.state, "complete")
        XCTAssertEqual(coverage?.importedThrough, 1)
    }

    func testRepeatedBackfillAndCrossHourToolAndBoundsCorrectionsConverge() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.publisher.publish()
        try await f.publisher.publish()
        let original = try await f.parts()
        XCTAssertEqual(original.flatMap(\.facts).count, 1)

        try await seed(f.remote, sequence: 2, tool: "claude", hour: "07")
        try await f.publisher.publish()
        let parts = try await f.parts()
        XCTAssertEqual(parts.map(\.tool), ["claude"])
        XCTAssertEqual(parts.flatMap(\.facts).map(\.lid), original.flatMap(\.facts).map(\.lid))
        let corrected = try await f.coverage()
        XCTAssertEqual(corrected?.importedThrough, 2)

        try await seed(f.remote, sequence: 3, input: 1_000_000_001)
        try await f.publisher.publish()
        let excluded = try await f.parts()
        let gap = try await f.coverage()
        XCTAssertTrue(excluded.isEmpty)
        XCTAssertEqual(gap?.state, "gap")
        XCTAssertEqual(gap?.outOfBounds, 1)
    }

    func testGateOffLeavesRosterGrantsAndNetworkWritesUnchanged() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        let before = await f.engine.context?.pin?.latest
        let writes = await f.transport.writes
        try await f.engine.ensureCurrentCollections()
        try await f.publisher.publish()
        let after = await f.engine.context?.pin?.latest
        let writesAfter = await f.transport.writes
        XCTAssertEqual(before, after)
        XCTAssertNil(after?.collections["usage-summary"])
        XCTAssertTrue(after?.devices.values.allSatisfy { $0.grants["usage-summary"] == nil } == true)
        XCTAssertEqual(writes, writesAfter)
        let parts = try await f.parts()
        XCTAssertTrue(parts.isEmpty)
    }

    func testDisabledSharingPublishesNothingAndResetStartsNewCoverage() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await f.publisher.debugConfigureLegacyForwarding(ledger: f.remote)
        try await f.publisher.publish()
        let unshared = try await f.parts()
        XCTAssertTrue(unshared.isEmpty)

        try await enable(f)
        try await f.publisher.publish()
        try await f.publisher.disable()
        let cleared = try await f.coverage()
        XCTAssertNil(cleared)
        try await seed(f.remote, sequence: 2)
        try await f.publisher.publish()
        let fresh = try await f.coverage()
        XCTAssertEqual(fresh?.snapshotSequence, 2)
        XCTAssertEqual(fresh?.importedThrough, 2)
    }

    func testResetInvalidatesAnInterruptedJournalAndReestablishesCoverage() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        await f.transport.inject(.loseReceipt(complete: false))
        do {
            try await f.publisher.publish()
            XCTFail("Expected interrupted part receipt")
        } catch is CancellationError {}
        let abandoned = try await f.engine.store.legacyUsageJournal()
        XCTAssertNotNil(abandoned)
        try await f.publisher.disable()
        try await seed(f.remote, sequence: 2, input: 31, count: 8)
        try await f.publisher.publish()
        let fresh = try await f.coverage()
        let forwarded = try await f.parts().flatMap(\.facts)
        XCTAssertEqual(fresh?.snapshotSequence, 2)
        XCTAssertEqual(fresh?.importedThrough, 2)
        XCTAssertEqual(forwarded.map(\.input), Array(repeating: 31, count: 8))
        let journal = try await f.engine.store.legacyUsageJournal()
        XCTAssertNil(journal)
    }

    func testRelayAcceptanceBeforeJournalUpdateRecoversExactlyOnce() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        await f.transport.inject(.loseReceipt(complete: true))
        do {
            try await f.publisher.publish()
            XCTFail("Expected interrupted receipt")
        } catch is CancellationError {}
        let restarted = SyncUsagePublisher(ledger: f.local, engine: f.engine, homeDirectory: f.home, clock: { [now] in now })
        try await restarted.debugConfigureLegacyForwarding(ledger: f.remote)
        try await restarted.publish()
        let parts = try await f.parts()
        let coverage = try await f.coverage()
        XCTAssertEqual(parts.flatMap(\.facts).count, 1)
        XCTAssertEqual(coverage?.importedThrough, 1)
    }

    func testPartReceiptBeforeCompletingCommitDoesNotAdvanceCoverage() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        await f.transport.inject(.loseReceipt(complete: false))
        do {
            try await f.publisher.publish()
            XCTFail("Expected interrupted part receipt")
        } catch is CancellationError {}
        let partial = try await f.coverage()
        XCTAssertNil(partial)
        let snapshot = try await f.remote.forwardingSnapshot(workspace: remoteWorkspace, producer: producer, through: 0)
        XCTAssertFalse(snapshot.dirty.isEmpty)
        try await f.publisher.publish()
        let completed = try await f.coverage()
        XCTAssertEqual(completed?.factCount, 8)
    }

    func test507DuringResplitKeepsCoverageConsistentAndCanResume() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await f.publisher.publish()
        let originalParts = try await f.parts()
        XCTAssertGreaterThan(originalParts.count, 3)
        try await seed(f.remote, sequence: 2, input: 21, count: 8)
        try await enable(f, partBudget: 1500, batchBudget: 2300)
        await f.transport.inject(.storagePressure(after: 1))
        try await f.publisher.publish()
        let paused = try await f.coverage()
        let parts = try await f.parts()
        XCTAssertEqual(paused?.state, "catching_up")
        XCTAssertEqual(paused?.importedThrough, 1)
        XCTAssertEqual(paused?.factsDigest, UsageSummaryInput.factsDigest(parts.flatMap(\.facts)))
        try await f.publisher.debugResumeLegacyForwarding()
        try await f.publisher.publish()
        let resumed = try await f.coverage()
        XCTAssertEqual(resumed?.state, "complete")
        XCTAssertEqual(resumed?.importedThrough, 2)
    }

    func testLocalUsageKeepsPublishingDuringFirstBackfill() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, hour: "06")
        try await seed(f.remote, sequence: 2, hour: "07", eventOffset: 100)
        try await enable(f)
        try await ingestLocal(f, input: 7, revision: 1)
        try await f.publisher.publish()
        let first = try await f.coverage()
        XCTAssertEqual(first?.state, "backfilling")
        XCTAssertNil(first?.importedThrough)

        try await ingestLocal(f, input: 17, revision: 2)
        try await f.publisher.publish()
        let current = try await f.coverage()
        let payloads = try await f.records()
        XCTAssertEqual(current?.state, "complete")
        XCTAssertEqual(current?.importedThrough, 2)
        let own = payloads.filter { $0["kind"] == .string("usage_hour") }
        XCTAssertEqual(own.flatMap { $0["events"]?.items ?? [] }.compactMap { $0["in"]?.number }, [17])
    }

    func testForwarding507DoesNotBlockLocalPublication() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        await f.transport.inject(.storagePressure(after: 0))
        try await f.publisher.publish()
        let paused = try await f.coverage()
        XCTAssertEqual(paused?.state, "backfilling")
        XCTAssertNil(paused?.importedThrough)
        try await ingestLocal(f, input: 11, revision: 1)
        try await f.publisher.publish()
        let payloads = try await f.records()
        XCTAssertTrue(payloads.contains { $0["kind"] == .string("usage_hour") })
        XCTAssertFalse(payloads.contains { $0["kind"] == .string("usage_legacy_hour") })
    }

    func testFrozenBackfillForwardsAllEligibleLedgerFactsAndCatchesConcurrentCorrection() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        let before = try await f.remote.forwardingSnapshot(workspace: remoteWorkspace, producer: producer, through: 0)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        await f.transport.afterNextAcceptedPart { [remoteWorkspace, producer, now] in
            let correction = try Self.body(workspace: remoteWorkspace, producer: producer,
                                           sequence: 2, hour: "07", input: 99)
            _ = try await f.remote.importBatch(correction, sequence: 2, receivedAt: now)
        }
        try await f.publisher.publish()
        let firstParts = try await f.parts()
        let firstCoverage = try await f.coverage()
        XCTAssertEqual(try firstParts.flatMap(\.facts).map { try $0.json.encoded() }.sorted { $0.lexicographicallyPrecedes($1) },
                       try before.facts.map { try $0.wire.encoded() }.sorted { $0.lexicographicallyPrecedes($1) })
        XCTAssertEqual(firstCoverage?.importedThrough, 1)
        try await f.publisher.publish()
        let parts = try await f.parts()
        let latest = try await f.coverage()
        XCTAssertEqual(parts.flatMap(\.facts).count, 8)
        XCTAssertEqual(parts.flatMap(\.facts).filter { $0.input == 99 }.count, 1)
        XCTAssertEqual(latest?.importedThrough, 2)
    }

    func testExplicitWithdrawalAndRestorePublishFreshBackfill() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.publisher.publish()
        try await f.publisher.debugShareLegacyHistory(workspace: remoteWorkspace, producer: producer,
                                                     name: "Synthetic Linux", timeZone: "UTC", enabled: false)
        try await f.publisher.publish()
        let withdrawn = try await f.coverage()
        let removed = try await f.parts()
        XCTAssertEqual(withdrawn?.state, "withdrawn")
        XCTAssertTrue(removed.isEmpty)
        try await seed(f.remote, sequence: 2, eventOffset: 100)
        try await f.publisher.publish()
        let stillWithdrawn = try await f.coverage()
        XCTAssertEqual(stillWithdrawn?.state, "withdrawn")
        try await enable(f)
        try await f.publisher.publish()
        let restored = try await f.coverage()
        XCTAssertEqual(restored?.snapshotSequence, 2)
        XCTAssertEqual(restored?.factCount, 2)
    }

    func testDebugLoopbackEntryCompletesBackfillAndFeedsMacIndexWithoutV1Ledger() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, hour: "06")
        try await seed(f.remote, sequence: 2, hour: "07", eventOffset: 100)
        let coverage = try await f.publisher.debugForwardLegacyHistory(ledger: f.remote, workspace: remoteWorkspace,
            producer: producer, name: "Synthetic Linux", timeZone: "UTC")
        XCTAssertEqual(coverage?.state, "complete")
        XCTAssertEqual(coverage?.factCount, 2)
        try await f.engine.pull()
        let raw = try await f.engine.store.legacyUsageIndex(usageOwners: [f.owner], summaryOwners: [f.owner])
        XCTAssertEqual(raw.subjects.map(\.name), ["Synthetic Linux"])
        XCTAssertEqual(raw.feeds.first?.facts.map(\.input), [13, 13])
        XCTAssertEqual(raw.trusted.first?.coverage.importedThrough, 2)
    }

    func testGrokContextSizeIsForwardedForAuditAndExcludedFromUsage() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, tool: "grok", totalOnly: 1234)
        try await enable(f)
        try await f.publisher.publish()
        let parts = try await f.parts()
        let coverage = try await f.coverage()
        let fact = try XCTUnwrap(parts.flatMap(\.facts).first)
        XCTAssertEqual(fact.ex, "context_size")
        XCTAssertEqual(fact.total, 1234)
        XCTAssertEqual(coverage?.factCount, 1)
        let report = try await f.publisher.debugLegacyDifferenceReport(producer: producer)
        XCTAssertEqual(report?["context_size"]?["tokens"]?.number, 1234)
        XCTAssertEqual(report?["counted"]?["tokens"]?.number, 0)
    }

    private func ingestLocal(_ f: Fixture, input: Int, revision: Int) async throws {
        await f.local.debugSetSyncPricingInProgress(false)
        let stamp = now.addingTimeInterval(-7200)
        let event = CostUsageScanCache.ParsedEvent(date: stamp, model: "synthetic", input: input, output: 0, cache: 0,
            sessionId: "synthetic", harness: .codex, reportedCostUSD: 0.001)
        try await f.local.ingest(.init(tool: .codex, filePath: "/example/synthetic.jsonl",
                                      mtime: now.addingTimeInterval(Double(revision)), size: Int64(revision),
                                      events: [.init(event: event, costMicros: 1000)], usageParserVersion: revision))
    }

    private struct Fixture {
        let engine: DeviceSyncEngine
        let publisher: SyncUsagePublisher
        let remote: RemoteUsageLedger
        let local: UsageEventLedger
        let transport: Transport
        let home: String
        let owner: String

        func records() async throws -> [SyncJSON] {
            try await engine.pull()
            return try await engine.visibleRecords(owner: owner, collection: "usage")
        }

        func parts() async throws -> [UsageSummaryInput.LegacyHourPart] {
            try await records().compactMap(UsageSummaryInput.legacyHour)
        }

        func coverage() async throws -> UsageSummaryInput.Coverage? {
            try await records().compactMap(UsageSummaryInput.coverage).first
        }
    }

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        let home = root.appendingPathComponent("importer").path
        let transport = Transport()
        let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: home),
                                      vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                      allowLoopback: true, attempts: 1, transport: { try await transport.send($0) })
        addTeardownBlock {
            await engine.stop()
            relay.kill()
            try FileManager.default.removeItem(at: root)
        }
        let draft = try await engine.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await engine.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true,
                                   collections: DeviceSyncEngine.currentCollections.union(["device", "usage"]))
        let owner = credential.device
        let local = try UsageEventLedger(url: root.appendingPathComponent("local.sqlite3"))
        await local.debugSetSyncPricingInProgress(true)
        let remote = try RemoteUsageLedger(url: root.appendingPathComponent("remote.sqlite3"))
        return .init(engine: engine, publisher: SyncUsagePublisher(ledger: local, engine: engine, homeDirectory: home,
                                                                  clock: { [now] in now }),
                     remote: remote, local: local, transport: transport, home: home, owner: owner)
    }

    private func enable(_ f: Fixture, partBudget: Int = SyncUsagePublisher.partBudget,
                        batchBudget: Int = SyncUsagePublisher.batchBudget) async throws {
        try await f.publisher.debugConfigureLegacyForwarding(ledger: f.remote, partBudget: partBudget, batchBudget: batchBudget)
        try await f.publisher.debugShareLegacyHistory(workspace: remoteWorkspace, producer: producer,
                                                     name: "Synthetic Linux", timeZone: "UTC", enabled: true)
    }

    private func seed(_ ledger: RemoteUsageLedger, sequence: Int, tool: String = "codex", hour: String = "06",
                      input: Int64 = 13, count: Int = 1, eventOffset: Int = 0, totalOnly: Int64? = nil) async throws {
        let batch = try Self.body(workspace: remoteWorkspace, producer: producer, sequence: sequence,
                                  tool: tool, hour: hour, input: input, count: count, eventOffset: eventOffset, totalOnly: totalOnly)
        _ = try await ledger.importBatch(batch, sequence: Int64(sequence), receivedAt: now)
    }

    private static func body(workspace: UUID, producer: UUID, sequence: Int, tool: String = "codex", hour: String = "06",
                             input: Int64 = 13, count: Int = 1, eventOffset: Int = 0, totalOnly: Int64? = nil) throws -> RemoteIngestPayload {
        let instant = "2026-08-03T\(hour):00:00Z"
        let operations: [[String: Any]] = (0..<count).map { index in
            [
                "op": "usage_upsert", "source_key": String(repeating: "s", count: 43),
                "source_generation": 1, "event_key": String(repeating: "e", count: 40) + String(index + eventOffset),
                "tool": tool, "occurred_at": instant, "observed_at": instant, "model": "synthetic",
                "tokens": ["input": totalOnly == nil ? input : 0, "output": totalOnly == nil ? 5 : 0,
                           "cache_read": 0, "cache_creation": 0, "reasoning": 0, "tool": 0,
                           "total_only": totalOnly.map { $0 as Any } ?? NSNull()] as [String: Any],
                "request_count": 1, "service_tier": NSNull(), "accounting": "exact", "parser_version": 1
            ]
        }
        let json: [String: Any] = [
            "schema": 1, "workspace_id": workspace.uuidString.lowercased(),
            "producer_id": producer.uuidString.lowercased(),
            "probe": ["alias": "Synthetic Linux", "version": "0", "platform": "linux-x86_64", "timezone": "UTC"],
            "previous_sequence": sequence == 1 ? NSNull() as Any : sequence - 1,
            "operations": operations,
            "status": ["last_scan_at": instant, "backlog_batches": 1, "applied_control_sequence": 0,
                       "sources": [tool: "ok"]] as [String: Any]
        ]
        return try RemotePayloadDecoder.decode(JSONSerialization.data(withJSONObject: json))
    }

    private actor Transport {
        enum Fault { case loseReceipt(complete: Bool), storagePressure(after: Int) }
        private var fault: Fault?
        private var acceptedPart: (@Sendable () async throws -> Void)?
        private(set) var writes = 0
        private let session = URLSession(configuration: .ephemeral)

        func inject(_ fault: Fault) { self.fault = fault }

        func afterNextAcceptedPart(_ operation: @escaping @Sendable () async throws -> Void) {
            acceptedPart = operation
        }

        func send(_ request: URLRequest) async throws -> SyncRelayClient.Response {
            if request.httpMethod != "GET", request.url?.lastPathComponent != "ack" { writes += 1 }
            let head = request.httpBody.flatMap { (try? SyncJSON.parse($0))?["head"] }
            let usage = request.url?.lastPathComponent == "commits" && head?["collection"] == .string("usage")
            if usage, case let .storagePressure(after) = fault {
                if after == 0 {
                    fault = nil
                    return .init(status: 507, body: Data(#"{"error":"storage_pressure"}"#.utf8), retryAfter: nil)
                }
                fault = .storagePressure(after: after - 1)
            }
            let (body, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw SyncRelayError.invalidResponse }
            if usage, head?["complete"] == .bool(false), (200..<300).contains(response.statusCode),
               let operation = acceptedPart {
                acceptedPart = nil
                try await operation()
            }
            if usage, case let .loseReceipt(complete) = fault,
               head?["complete"] == .bool(complete), (200..<300).contains(response.statusCode) {
                fault = nil
                throw CancellationError()
            }
            return .init(status: response.statusCode, body: body, retryAfter: nil)
        }
    }
}
