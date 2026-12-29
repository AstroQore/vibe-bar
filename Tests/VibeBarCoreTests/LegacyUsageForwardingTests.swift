import Darwin
import Foundation
import SQLite3
import XCTest
@testable import VibeBarCore

final class LegacyUsageForwardingTests: XCTestCase {
    private let remoteWorkspace = UUID(uuidString: "00000000-0000-4000-8000-000000000010")!
    private let producer = UUID(uuidString: "00000000-0000-4000-8000-000000000020")!
    private let now = Date(timeIntervalSince1970: 1_786_000_000)

    func testRestoredConsentDiscardsDeferredWithdrawalBeforeSigning() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.publisher.publish()
        let seconds = Int64(now.timeIntervalSince1970)
        try await f.engine.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: false, now: seconds)
        await f.transport.inject(.storagePressure(after: 0))
        try await f.publisher.publish()
        let deferred = try await f.engine.store.legacyUsageJournal()
        XCTAssertEqual(deferred?["deferred_withdrawal"], .bool(true))

        typealias Model = LegacyForwardingReferenceModel
        let sequence: [Model.Event] = [
            .plan, .send, .ack, .send, .ack, .withdraw, .pull, .plan, .send,
            .definite507, .restore, .pull, .plan, .send
        ]
        let trace = sequence.map(\.rawValue).joined(separator: " → ")
        var model = Model.State()
        var lastSignature: Model.Packet?
        for event in sequence {
            let step = try XCTUnwrap(Model.transition(model, event), trace)
            model = step.state
            if let signed = step.signed { lastSignature = signed }
        }
        XCTAssertEqual(lastSignature?.plan.kind, .history, trace)
        XCTAssertEqual(lastSignature?.plan.epoch, .restored, trace)
        try await restoreSharing(f)
        let before = await f.transport.usageBodies.count
        try await f.publisher.publish()
        let context = await f.engine.context
        let identity = try XCTUnwrap(context?.identity)
        let envelopes = await f.transport.usageBodies
        for body in envelopes.dropFirst(before) {
            let records = try XCTUnwrap(SyncJSON.parse(body)["records"]?.items)
            for wire in records {
                let record = try SyncRecord(wire)
                XCTAssertFalse(record.deleted)
                let payload = try identity.decrypt(record)
                XCTAssertNotEqual(payload?["state"], .string("withdrawn"))
            }
        }
        let coverage = try await f.coverage()
        let parts = try await f.parts()
        XCTAssertEqual(coverage?.state, "complete")
        XCTAssertEqual(parts.flatMap(\.facts).count, 1)
    }

    func testReferenceFaultTracesMatchLoopbackSignedOutboxAndVisibleCoverage() async throws {
        typealias Model = LegacyForwardingReferenceModel
        // Each prefix stops at its first fault. The visible head and pending
        // signed bytes can be observed there, before the reliable continuation.
        let faults: [Model.Event] = [.timeoutBeforeAcceptance, .timeoutAfterAcceptance, .ambiguous507]
        for fault in faults {
            var model = Model.State()
            let prefix: [Model.Event] = [.plan, .send, fault]
            let label = prefix.map(\.rawValue).joined(separator: " → ")
            for event in prefix { model = try XCTUnwrap(Model.transition(model, event), label).state }

            let f = try await fixture()
            try await seed(f.remote, sequence: 1, count: 8)
            try await enable(f, partBudget: 900, batchBudget: 2300)
            switch fault {
            case .timeoutBeforeAcceptance: await f.transport.inject(.stopBeforeSend)
            case .timeoutAfterAcceptance: await f.transport.inject(.loseReceipt(complete: false))
            case .ambiguous507: await f.transport.inject(.ambiguousStoragePressure)
            default: XCTFail("Unsupported fault"); return
            }
            let before = await f.transport.usageEnvelopes
            do {
                try await f.publisher.publish()
                XCTFail("Expected injected fault: \(label)")
            } catch is CancellationError {
                XCTAssertNotEqual(fault, .ambiguous507, label)
            } catch SyncRelayError.httpStatus(507) {
                XCTAssertEqual(fault, .ambiguous507, label)
            }
            let after = await f.transport.usageEnvelopes
            XCTAssertEqual(after - before, 1, label)
            let pending = try await f.engine.store.pending("usage")
            XCTAssertEqual(!pending.isEmpty, model.outbox != nil, label)
            let initial = try await f.engine.visibleRecords(owner: f.owner, collection: "usage")
            XCTAssertEqual(initial.compactMap(UsageSummaryInput.coverage).isEmpty, model.coverage == .absent, label)

            // Cold restart. The checked publication triggers exact signed
            // replay, and only the completing batch exposes coverage.
            await f.engine.stop()
            let store = SyncStore(homeDirectory: f.home)
            let engine = DeviceSyncEngine(store: store, vault: SyncIdentityStore(backend: f.vault.backend),
                allowLoopback: true, attempts: 1, transport: { try await f.transport.send($0) })
            _ = try await engine.restoreFromDisk()
            let restarted = SyncUsagePublisher(ledger: f.local, engine: engine, homeDirectory: f.home, clock: { [now] in now })
            try await restarted.debugConfigureLegacyForwarding(ledger: f.remote, partBudget: 900, batchBudget: 2300)
            let beforeRecovery = await f.transport.usageBodies.count
            let suffix: [Model.Event] = [.crash, .restart, .send, .ack, .send, .ack, .pull]
            for event in suffix { model = try XCTUnwrap(Model.transition(model, event), label).state }
            try await restarted.publish()
            let envelopes = await f.transport.usageBodies
            let replayAndCompletion = Array(envelopes.dropFirst(beforeRecovery))
            XCTAssertEqual(replayAndCompletion.first, pending.first?.body, label)
            let rest = replayAndCompletion.dropFirst()
            XCTAssertFalse(rest.isEmpty, label)
            let context = await engine.context
            let identity = try XCTUnwrap(context?.identity, label)
            for (index, envelope) in rest.enumerated() {
                let body = try SyncJSON.parse(envelope)
                let last = index == rest.count - 1
                XCTAssertEqual(body["head"]?["complete"], .bool(last), label)
                let records = try XCTUnwrap(body["records"]?.items, label)
                for wire in records {
                    let record = try SyncRecord(wire)
                    XCTAssertFalse(record.deleted, label)
                    let payload = try XCTUnwrap(identity.decrypt(record), label)
                    let kind = payload["kind"]?.text
                    XCTAssertTrue(kind == "usage_legacy_hour" || (last && kind == "usage_legacy_coverage"), label)
                }
            }
            let recovered = try await store.pending("usage")
            XCTAssertEqual(!recovered.isEmpty, model.outbox != nil, label)
            try await engine.pull()
            let visible = try await engine.visibleRecords(owner: f.owner, collection: "usage")
            let coverage = try XCTUnwrap(visible.compactMap(UsageSummaryInput.coverage).first, label)
            let facts = visible.compactMap(UsageSummaryInput.legacyHour).flatMap(\.facts)
            XCTAssertEqual(coverage.state == "complete", model.coverage == .completeOld, label)
            XCTAssertEqual(coverage.importedThrough, 1, label)
            XCTAssertTrue(SyncUsageSummary.coverageMatches(coverage, facts: facts), label)
            await engine.stop()
        }
    }

    func testReferenceCrossesWithdrawalPressurePaginationAndColdRestart() async throws {
        typealias Model = LegacyForwardingReferenceModel
        let trace: [Model.Event] = [
            .plan, .send, .timeoutAfterAcceptance, .send, .ack, .withdraw, .pull,
            .crash, .restart, .nativeUpdate, .plan, .send, .definite507,
            .plan, .send, .ack, .plan, .send, .ack, .send, .ack, .pull
        ]
        let label = trace.map(\.rawValue).joined(separator: " → ")
        var model = Model.State()
        var expectedClosures = 0
        for event in trace {
            let step = try XCTUnwrap(Model.transition(model, event), label)
            if step.signed?.plan.kind == .withdrawal { expectedClosures += 1 }
            model = step.state
        }

        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await interruptLegacyBatch(f)
        let seconds = Int64(now.timeIntervalSince1970)
        try await f.engine.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: false, now: seconds)
        let previous = try await f.engine.usagePublicationState()
        XCTAssertFalse(previous.complete, label)
        await f.engine.stop()

        let store = SyncStore(homeDirectory: f.home)
        let engine = DeviceSyncEngine(store: store, vault: SyncIdentityStore(backend: f.vault.backend),
            allowLoopback: true, attempts: 1, transport: { try await f.transport.send($0) })
        _ = try await engine.restoreFromDisk()
        let publisher = SyncUsagePublisher(ledger: f.local, engine: engine, homeDirectory: f.home, clock: { [now] in now })
        try await publisher.debugConfigureLegacyForwarding(ledger: f.remote, partBudget: 900, batchBudget: 2300)
        try await ingestLocal(f, input: 199, revision: 1)
        await f.transport.inject(.storagePressure(after: 0))
        let before = await f.transport.usageBodies.count
        try await publisher.publish()
        let envelopes = await f.transport.usageBodies
        let context = await engine.context
        let identity = try XCTUnwrap(context?.identity, label)
        var closures = 0
        for envelope in envelopes.dropFirst(before) {
            let rows = try XCTUnwrap(SyncJSON.parse(envelope)["records"]?.items, label)
            for row in rows {
                let payload = try identity.decrypt(SyncRecord(row))
                XCTAssertNotEqual(payload?["kind"], .string("usage_legacy_hour"), label)
                if payload?["kind"] == .string("usage_legacy_coverage") {
                    XCTAssertEqual(payload?["state"], .string("withdrawn"), label)
                    closures += 1
                }
            }
        }
        XCTAssertEqual(closures, expectedClosures, label)
        let outbox = try await store.pending("usage")
        XCTAssertEqual(!outbox.isEmpty, model.outbox != nil, label)
        try await engine.pull()
        let visible = try await engine.visibleRecords(owner: f.owner, collection: "usage")
        XCTAssertEqual(visible.contains { $0["kind"] == .string("usage_hour") }, model.nativePublished, label)
        XCTAssertEqual(visible.compactMap(UsageSummaryInput.coverage).first?.state == "withdrawn",
                       model.coverage == .withdrawn, label)
        XCTAssertTrue(visible.compactMap(UsageSummaryInput.legacyHour).isEmpty, label)
        await engine.stop()
    }

    func testReferenceNativeHeadTracePreventsForwarderCompletion() async throws {
        typealias Model = LegacyForwardingReferenceModel
        let prefix: [Model.Event] = [.nativeUpdate, .plan, .send, .ack]
        var model = Model.State()
        for event in prefix { model = try XCTUnwrap(Model.transition(model, event)).state }
        XCTAssertEqual(model.stagedOwner, .native)

        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.engine.submit(collection: "usage", changes: [], complete: false)
        let before = await f.transport.usageEnvelopes
        try await f.publisher.publish()
        let after = await f.transport.usageEnvelopes
        XCTAssertEqual(after, before)
        let staged = try await f.engine.usagePublicationState()
        XCTAssertFalse(staged.complete)
        let outbox = try await f.engine.store.pending("usage")
        XCTAssertTrue(outbox.isEmpty)
        let earlyCoverage = try await f.coverage()
        XCTAssertNil(earlyCoverage)

        for event in [Model.Event.send, .ack, .plan, .send, .ack, .send, .ack, .pull] {
            model = try XCTUnwrap(Model.transition(model, event)).state
        }
        try await ingestLocal(f, input: 197, revision: 1)
        try await f.publisher.publish()
        let envelopes = await f.transport.usageBodies
        let context = await f.engine.context
        let identity = try XCTUnwrap(context?.identity)
        var nativeCompleted = false
        for envelope in envelopes.dropFirst(before) {
            let body = try SyncJSON.parse(envelope)
            let records = try XCTUnwrap(body["records"]?.items)
            var historical = false
            for wire in records {
                let payload = try identity.decrypt(SyncRecord(wire))
                if payload?["kind"] == .string("usage_legacy_hour") ||
                    payload?["kind"] == .string("usage_legacy_coverage") { historical = true }
            }
            if historical { XCTAssertTrue(nativeCompleted) }
            else if body["head"]?["complete"] == .bool(true) { nativeCompleted = true }
        }
        XCTAssertEqual(nativeCompleted, model.nativePublished)
        let settled = try await f.coverage()
        XCTAssertEqual(settled?.state == "complete", model.coverage == .completeOld)
    }

    func testWithdrawalWithOne507StillAllowsNativePublication() async throws {
        try await checkWithdrawalPressureAllowsNativePublication(refusals: 1)
    }

    func testWithdrawalWithTwo507sStillAllowsNativePublication() async throws {
        try await checkWithdrawalPressureAllowsNativePublication(refusals: 2)
    }

    private func checkWithdrawalPressureAllowsNativePublication(refusals: Int) async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f)
        try await f.publisher.publish()
        try await f.engine.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: false, now: Int64(now.timeIntervalSince1970))
        await f.transport.inject(.storagePressure(after: 0, count: refusals))
        // Keep native pricing unready until every injected refusal has
        // landed on withdrawal, rather than refusing a native commit.
        for _ in 0..<refusals { try await f.publisher.publish() }
        try await ingestLocal(f, input: 193, revision: 1)
        try await f.publisher.publish(localCost: DeviceSyncLocalCost(revision: 1, snapshots: [:]))
        let native = try await f.records()
        XCTAssertTrue(native.contains { $0["kind"] == .string("usage_hour") })
        XCTAssertTrue(native.contains { $0["kind"] == .string(SyncCostAuthority.coverageKind) })
        XCTAssertTrue(native.contains { $0["kind"] == .string(SyncTokenAuthority.coverageKind) })
        for _ in 0..<4 { try await f.publisher.publish(localCost: DeviceSyncLocalCost(revision: 1, snapshots: [:])) }
        let coverage = try await f.coverage()
        let parts = try await f.parts()
        XCTAssertEqual(coverage?.state, "withdrawn")
        XCTAssertTrue(parts.isEmpty)
        let journal = try await f.engine.store.legacyUsageJournal()
        XCTAssertNil(journal)
    }

    func testMoveAcrossBudgetKeepsBothHoursAfterSourceHourUpdatesAgain() async throws {
        let f = try await fixtureWithOversizedMove()
        for _ in 0..<4 { try await f.publisher.publish() }

        let parts = try await f.parts()
        let facts = parts.flatMap(\.facts)
        XCTAssertEqual(facts.count, 4_003)
        XCTAssertEqual(Set(facts.map(\.lid)).count, 4_003)
        XCTAssertEqual(facts.filter { $0.input == 97 }.count, 1)
        XCTAssertEqual(facts.filter { $0.input == 83 }.count, 1)
        let coverage = try await f.coverage()
        XCTAssertEqual(coverage?.state, "complete")
        XCTAssertEqual(coverage?.importedThrough, 4)
        XCTAssertEqual(coverage?.factsDigest, UsageSummaryInput.factsDigest(facts))
    }

    func testDuplicateEvidenceParksTheUnchangedProducerRevision() async throws {
        let f = try await fixtureWithOversizedMove()
        let db = try SyncDatabase(url: f.remote.location, flags: SQLITE_OPEN_READWRITE)
        try db.exec("DELETE FROM remote_forwarding_moves")
        let before = await f.transport.usageEnvelopes
        try await f.publisher.publish()
        let progress = try await f.engine.store.metadata("usage_legacy_forwarding")
        XCTAssertEqual(progress?["progress"]?[subjectID(producer: producer)]?["diagnostic"],
                       SyncJSON.string("legacy_index_duplicate"))
        try await f.publisher.publish()
        let after = await f.transport.usageEnvelopes
        XCTAssertEqual(after, before)
    }

    private func fixtureWithOversizedMove() async throws -> Fixture {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, hour: "04", count: 4_001)
        try await seed(f.remote, sequence: 2, hour: "05", count: 2, eventOffset: 10_000)
        try await enable(f)
        for _ in 0..<4 { try await f.publisher.publish() }
        let initial = try await f.parts().flatMap(\.facts)
        XCTAssertEqual(initial.count, 4_003)
        try await seed(f.remote, sequence: 3, hour: "04", input: 97, eventOffset: 10_000)
        try await seed(f.remote, sequence: 4, hour: "05", input: 83, eventOffset: 10_001)
        return f
    }

    func testWithdrawalClosesStagedHeadAfterTwo507sBeforeNativePublication() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await interruptLegacyBatch(f)
        try await f.engine.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: false, now: Int64(now.timeIntervalSince1970))
        await f.transport.inject(.storagePressure(after: 0, count: 2))
        try await ingestLocal(f, input: 194, revision: 1)
        try await f.publisher.publish()
        let native = try await f.records()
        XCTAssertTrue(native.contains { $0["kind"] == .string("usage_hour") })
        let coverage = try await f.coverage()
        let parts = try await f.parts()
        XCTAssertEqual(coverage?.state, "withdrawn")
        XCTAssertTrue(parts.isEmpty)
    }

    func testWithdrawalBlocksCoverageOnlyRepairAfter507() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.publisher.publish()
        let records = try await f.records()
        let part = try XCTUnwrap(records.first { $0["kind"] == .string("usage_legacy_hour") })
        let partID = try XCTUnwrap(part["id"]?.text)
        let coverage = try XCTUnwrap(records.first { $0["kind"] == .string("usage_legacy_coverage") })
        let id = try XCTUnwrap(coverage["id"]?.text)
        let writer = try await f.engine.legacyForwardingWriter(now: Int64(now.timeIntervalSince1970))
        let head = try XCTUnwrap(writer.head)
        await f.transport.inject(.storagePressure(after: 0))
        do {
            try await f.engine.submitLegacyUsage([SyncMutation(identifier: partID, payload: part)],
                boundTo: writer.binding, expectedHead: head, complete: false)
            XCTFail("Expected 507 before constructing the repair marker")
        } catch SyncRelayError.storagePressure {}
        try await f.engine.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: false, now: Int64(now.timeIntervalSince1970))
        let before = await f.transport.usageEnvelopes
        let marker = coverage.setting("state", .string("catching_up"))
        do {
            try await f.engine.submitLegacyUsage([SyncMutation(identifier: id, payload: marker)],
                boundTo: writer.binding, expectedHead: head, complete: true)
            XCTFail("Signed a coverage repair after applying withdrawal")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "legacy_sharing_changed")
        }
        let after = await f.transport.usageEnvelopes
        XCTAssertEqual(after, before)
        try await f.publisher.publish()
        let withdrawn = try await f.coverage()
        XCTAssertEqual(withdrawn?.state, "withdrawn")
    }

    func testWithdrawalPreventsResigningRefusedCoverageOnlyCommit() async throws {
        try await checkWithdrawalDuringRefusedRetry(tombstone: false)
    }

    func testWithdrawalPreventsResigningRefusedTombstoneOnlyCommit() async throws {
        try await checkWithdrawalDuringRefusedRetry(tombstone: true)
    }

    private func checkWithdrawalDuringRefusedRetry(tombstone: Bool) async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.publisher.publish()

        let vault = DeviceSyncTestVault()
        let peer = DeviceSyncEngine(store: SyncStore(homeDirectory: f.home + "-peer"),
            vault: SyncIdentityStore(backend: vault.backend), allowLoopback: true, attempts: 1)
        let pair = try await f.engine.announcePairing()
        let check = try await peer.join(code: pair, name: "Withdrawal peer")
        _ = try await f.engine.approvePairing(code: pair, matchingCheck: check)
        try await peer.completeJoin()
        try await peer.debugEnableLegacyUsage()
        addTeardownBlock { await peer.stop() }

        let records = try await f.records()
        let kind = tombstone ? "usage_legacy_hour" : "usage_legacy_coverage"
        let record = try XCTUnwrap(records.first { $0["kind"] == .string(kind) })
        let id = try XCTUnwrap(record["id"]?.text)
        let coverage = try XCTUnwrap(records.first { $0["kind"] == .string("usage_legacy_coverage") })
        let writer = try await f.engine.legacyForwardingWriter(now: Int64(now.timeIntervalSince1970))
        let head = try XCTUnwrap(writer.head)
        // Leave a real plan for the publisher to replace with withdrawal.
        let mutation = SyncMutation(identifier: id, payload: tombstone ? nil : record)
        let changes = try XCTUnwrap(DeviceSyncEngine.plaintext([mutation], reset: false, complete: true)["changes"])
        try await f.engine.store.beginLegacyUsageJournal(.object([
            "binding": writer.binding.wire, "start": .int(head), "coverage": coverage,
            "via": .string(producer.uuidString.lowercased()), "from": .int(0), "chunks": .array([changes])
        ]))
        let before = await f.transport.usageEnvelopes
        await f.transport.refuseNextUsageAfter {
            try await peer.shareLegacyHistory(workspace: self.remoteWorkspace, producer: self.producer,
                name: "Synthetic Linux", timeZone: "UTC", enabled: false, now: Int64(self.now.timeIntervalSince1970))
        }
        do {
            try await f.engine.submitLegacyUsage([mutation], boundTo: writer.binding, expectedHead: head, complete: true)
            XCTFail("Re-signed a refused legacy mutation after catch-up")
        } catch SyncRelayError.rosterConflict {}
        let after = await f.transport.usageEnvelopes
        XCTAssertEqual(after, before + 1)
        try await f.publisher.publish()
        let withdrawn = try await f.coverage()
        let parts = try await f.parts()
        XCTAssertEqual(withdrawn?.state, "withdrawn")
        XCTAssertTrue(parts.isEmpty)
    }

    func testAppliedWithdrawalRejectsNextUnsignedLegacyBatch() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.publisher.publish()
        let records = try await f.records()
        let payload = try XCTUnwrap(records.first { $0["kind"] == .string("usage_legacy_hour") })
        let id = try XCTUnwrap(payload["id"]?.text)
        let writer = try await f.engine.legacyForwardingWriter(now: Int64(now.timeIntervalSince1970))
        try await f.engine.submitLegacyUsage([.init(identifier: id, payload: payload)], boundTo: writer.binding,
                                             expectedHead: try XCTUnwrap(writer.head), complete: false)
        try await f.publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
                                                      name: "Synthetic Linux", timeZone: "UTC", enabled: false)
        let before = await f.transport.usageEnvelopes
        do {
            try await f.engine.submitLegacyUsage([.init(identifier: id, payload: payload)], boundTo: writer.binding,
                                                 expectedHead: try XCTUnwrap(writer.head) + 1, complete: false)
            XCTFail("Signed another history part after applying withdrawal")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "legacy_sharing_changed")
        }
        let after = await f.transport.usageEnvelopes
        XCTAssertEqual(after, before)
    }

    func testColdPublisherDiscardsJournalFromBeforeAcknowledgedReset() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await interruptLegacyBatch(f)
        try await f.engine.clearPublishedCollection("usage")
        let interrupted = try await f.engine.store.legacyUsageJournal()
        XCTAssertNotNil(interrupted)
        await f.engine.stop()
        let store = SyncStore(homeDirectory: f.home)
        let engine = DeviceSyncEngine(store: store, vault: SyncIdentityStore(backend: f.vault.backend), allowLoopback: true)
        _ = try await engine.restoreFromDisk()
        let publisher = SyncUsagePublisher(ledger: f.local, engine: engine, homeDirectory: f.home, clock: { [now] in now })
        try await ingestLocal(f, input: 177, revision: 1)
        try await publisher.publish()
        try await engine.pull()
        let visible = try await engine.visibleRecords(owner: f.owner, collection: "usage")
        XCTAssertTrue(visible.contains { $0["kind"] == .string("usage_hour") })
        let remaining = try await store.legacyUsageJournal()
        XCTAssertNil(remaining)
        await engine.stop()
    }

    func testDirtyAndDueHoursRespectTheSamePageBudget() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, hour: "03", count: 3)
        try await seed(f.remote, sequence: 2, hour: "04", count: 3, eventOffset: 10)
        try await seed(f.remote, sequence: 3, hour: "05", count: 3, eventOffset: 20)
        let current = Int64(now.timeIntervalSince1970)
        let dirty = try await f.remote.forwardingSnapshot(workspace: remoteWorkspace, producer: producer, through: 0,
                                                         now: current, backfill: false, limit: 4)
        XCTAssertTrue(dirty.more)
        XCTAssertEqual(dirty.facts.count, 3)
        let due = try await f.remote.forwardingSnapshot(workspace: remoteWorkspace, producer: producer,
            through: dirty.revision, now: current, frontier: current, backfill: false,
            dueFrom: try XCTUnwrap(dirty.facts.first?.time), limit: 4)
        XCTAssertTrue(due.more)
        XCTAssertEqual(due.facts.count, 3)
    }

    func testRetireDuringAdoptionRecovery() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await interruptLegacyBatch(f)
        let workspace = try await f.engine.member().workspace
        try await f.engine.store.setMetadata("usage_summary_adopted", .string(workspace))
        try await f.engine.setSummaryEnabled(false, availability: .testing)
        try await f.publisher.publish()
        try await f.engine.submit(collection: "usage", changes: [])
        let blocked = try await f.engine.hasBlockingLegacyUsageJournal()
        XCTAssertFalse(blocked)
    }

    func testRestoreKeepsAvailableLegacyEnvelope() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await f.engine.setSummaryEnabled(true, availability: .testing)
        await f.transport.inject(.stopBeforeSend)
        do { try await f.publisher.publish() } catch is CancellationError {}
        let queued = try await f.engine.store.pending("usage")
        let body = try XCTUnwrap(queued.first?.body)
        await f.engine.stop()
        let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: f.home),
            vault: SyncIdentityStore(backend: f.vault.backend), allowLoopback: true, attempts: 1,
            usageAvailability: .testing, transport: { try await f.transport.send($0) })
        _ = try await engine.start(automaticPull: false)
        let earlyPublisher = SyncUsagePublisher(ledger: f.local, engine: engine, homeDirectory: f.home, clock: { [now] in now })
        try await earlyPublisher.publish()
        let restored = try await engine.restoreSummary(.testing)
        XCTAssertTrue(restored)
        try await engine.flush("usage")
        let sent = await f.transport.usageBodies
        XCTAssertTrue(sent.filter { $0 == body }.count >= 2)
        await earlyPublisher.configureSummaryLedger(f.remote)
        try await earlyPublisher.publish()
        try await engine.pull()
        let visible = try await engine.visibleRecords(owner: f.owner, collection: "usage")
        XCTAssertEqual(visible.compactMap(UsageSummaryInput.coverage).first?.factCount, 8)
        await engine.stop()
    }

    func testFlushSettlesLateRetiredHead() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        await f.transport.inject(.stopBeforeSend)
        do { try await f.publisher.publish() } catch is CancellationError {}
        let queued = try await f.engine.store.pending("usage")
        let old = try XCTUnwrap(queued.first)
        try await f.engine.setSummaryEnabled(false, availability: .testing)
        try await f.publisher.publish()
        let current = try await f.engine.member()
        let native = try await f.engine.makeCommit("usage", work: DeviceSyncEngine.plaintext([], reset: false, complete: true))
        try await f.engine.store.save(native)
        _ = try await current.relay.commits(current.workspace, token: current.identity.token, bytes: old.body)
        try await f.engine.flush("usage")
        let pending = try await f.engine.store.pending("usage")
        XCTAssertTrue(pending.isEmpty)
        try await f.publisher.publish()
        try await f.engine.submit(collection: "usage", changes: [])
    }

    func testUnavailableReleaseDrainsAndResumes() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await f.engine.setSummaryEnabled(true, availability: .testing)
        let initial = try await f.engine.store.writerHeads()
        await f.transport.inject(.stopBeforeSend)
        do { try await f.publisher.publish() } catch is CancellationError {}
        await f.engine.stop()
        let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: f.home),
            vault: SyncIdentityStore(backend: f.vault.backend), allowLoopback: true, attempts: 1, usageAvailability: .closed)
        _ = try await engine.restoreFromDisk()
        try await engine.pull()
        let rolled = try await engine.store.writerHeads()
        XCTAssertEqual(rolled["usage"], initial["usage"])
        XCTAssertEqual(rolled[SyncCollection.usageSummary], initial[SyncCollection.usageSummary])
        let publisher = SyncUsagePublisher(ledger: f.local, engine: engine, homeDirectory: f.home, clock: { [now] in now })
        try await publisher.publish()
        try await engine.submit(collection: "usage", changes: [])
        let outcome = await engine.withdrawHistory(workspace: remoteWorkspace, producer: producer,
                                                    now: Int64(now.timeIntervalSince1970))
        XCTAssertEqual(outcome, .completed)
        let restored = try await engine.restoreSummary(.testing)
        XCTAssertTrue(restored)
        let controls = try await engine.legacyForwardingControls(now: Int64(now.timeIntervalSince1970))
        XCTAssertFalse(controls.subjects.values.contains { $0.sharing })
        let withdrawal = try XCTUnwrap(controls.grants.values.first?.verifiedWithdrawals.first)
        await publisher.configureSummaryLedger(f.remote)
        try await publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: producer, name: "Linux",
            timeZone: "UTC", enabled: true, restoring: withdrawal)
        try await publisher.publish()
        let resumed = try await engine.usagePublicationState()
        XCTAssertTrue(resumed.receipts.keys.contains { $0.hasPrefix("v1/") })
        await engine.stop()
    }

    func testUnrelatedConflictStillStopsWriterAfterRetirement() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        await f.transport.inject(.stopBeforeSend)
        do { try await f.publisher.publish() } catch is CancellationError {}
        try await f.engine.setSummaryEnabled(false, availability: .testing)
        try await f.publisher.publish()
        let current = try await f.engine.member()
        let other = try await f.engine.makeCommit("usage",
            work: DeviceSyncEngine.plaintext([], reset: false, complete: false))
        _ = try await current.relay.commits(current.workspace, token: current.identity.token, bytes: other.body)
        do {
            try await f.engine.submit(collection: "usage", changes: [])
            XCTFail("An unrelated signed head must still stop writing")
        } catch let error as SyncProtocolError { XCTAssertEqual(error.code, "identity_in_use") }
        let stopped = try await f.engine.store.metadata("identity_in_use")
        XCTAssertEqual(stopped, .bool(true))
    }

    func testLateRetiredEnvelopeDoesNotStopWriter() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        await f.transport.inject(.stopBeforeSend)
        do { try await f.publisher.publish() } catch is CancellationError {}
        let pending = try await f.engine.store.pending("usage")
        let old = try XCTUnwrap(pending.first)
        try await f.engine.setSummaryEnabled(false, availability: .testing)
        try await f.publisher.publish()
        await f.engine.stop()
        _ = try await f.engine.restoreFromDisk()
        let current = try await f.engine.member()
        _ = try await current.relay.commits(current.workspace, token: current.identity.token, bytes: old.body)
        do { try await f.engine.submit(collection: "usage", changes: []) }
        catch let error as SyncProtocolError where error.code == "usage_writer_changed" {}
        try await f.publisher.publish()
        try await f.engine.submit(collection: "usage", changes: [])
        let stopped = try await f.engine.store.metadata("identity_in_use")
        XCTAssertNil(stopped)
    }

    func testDisabledLegacyJournalReleasesNativeWriter() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await interruptLegacyBatch(f)
        try await f.engine.setSummaryEnabled(false, availability: .testing)
        await f.local.debugSetSyncPricingInProgress(false)
        try await f.publisher.publish()
        let blocked = try await f.engine.hasBlockingLegacyUsageJournal()
        XCTAssertFalse(blocked)
        let writer = try await f.engine.usagePublicationState()
        XCTAssertTrue(writer.complete)
    }

    func testDisabledLegacyOutboxDoesNotReplay() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        await f.transport.inject(.stopBeforeSend)
        do { try await f.publisher.publish() } catch is CancellationError {}
        let pending = try await f.engine.store.pending("usage")
        XCTAssertEqual(pending.count, 1)
        try await f.engine.setSummaryEnabled(false, availability: .testing)
        _ = try await f.engine.usagePublicationState()
        let after = try await f.engine.store.pending("usage")
        XCTAssertTrue(after.isEmpty)
    }

    func testDisabledLegacyOutboxSurvivesRestartWithoutSending() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        let initial = try await f.engine.store.writerHeads()["usage"]
        await f.transport.inject(.stopBeforeSend)
        do { try await f.publisher.publish() } catch is CancellationError {}
        try await f.engine.setSummaryEnabled(false, availability: .testing)
        await f.engine.stop()
        let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: f.home),
            vault: SyncIdentityStore(backend: f.vault.backend), allowLoopback: true, attempts: 1)
        _ = try await engine.restoreFromDisk()
        try await engine.pull()
        _ = try await engine.usagePublicationState()
        let final = try await engine.store.writerHeads()["usage"]
        let queued = try await engine.store.pending("usage")
        XCTAssertEqual(final, initial)
        XCTAssertTrue(queued.isEmpty)
        await engine.stop()
    }

    func testColdUnavailablePublisherRepairsInterruptedLegacyHead() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await interruptLegacyBatch(f)
        _ = try await f.engine.usagePublicationState()
        let pending = try await f.engine.store.pending("usage")
        XCTAssertTrue(pending.isEmpty)
        await f.engine.stop()
        await f.engine.store.close()

        let store = SyncStore(homeDirectory: f.home)
        let engine = DeviceSyncEngine(store: store, vault: SyncIdentityStore(backend: f.vault.backend),
                                      allowLoopback: true, attempts: 1, usageAvailability: .closed)
        _ = try await engine.restoreFromDisk()
        let publisher = SyncUsagePublisher(ledger: f.local, engine: engine, homeDirectory: f.home, clock: { [now] in now })
        await f.local.debugSetSyncPricingInProgress(false)
        try await publisher.publish()
        let writer = try await engine.usagePublicationState()
        XCTAssertTrue(writer.complete)
        let journal = try await store.legacyUsageJournal()
        XCTAssertNil(journal)
        await engine.stop()
    }

    func testWithdrawalDiscardsUnsentJournalParts() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await interruptLegacyBatch(f)
        _ = try await f.engine.usagePublicationState()
        try await f.publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: false)
        let before = await f.transport.usageEnvelopes
        try await f.publisher.publish()
        let after = await f.transport.usageEnvelopes
        // One withdrawn coverage plus tombstones fits this fixture in one commit.
        XCTAssertEqual(after, before + 1)
        let withdrawn = try await f.coverage()
        XCTAssertEqual(withdrawn?.state, "withdrawn")
    }

    func testSameProducerInTwoWorkspacesForwardsAndWithdrawsSubjectsIndependently() async throws {
        let f = try await fixture()
        let otherWorkspace = UUID(uuidString: "00000000-0000-4000-8000-000000000020")!
        let first = subjectID(producer: producer)
        let second = UsageSummaryInput.subjectID(workspace: otherWorkspace.uuidString, producer: producer.uuidString)
        try await seed(f.remote, sequence: 1)
        let batch = try Self.body(workspace: otherWorkspace, producer: producer, sequence: 1)
        _ = try await f.remote.importBatch(batch, sequence: 1, receivedAt: now)
        try await enable(f)
        try await f.publisher.shareLegacyHistory(workspace: otherWorkspace, producer: producer,
            name: "Other workspace", timeZone: "UTC", enabled: true)
        try await f.publisher.publish()
        let before = try await f.records()
        XCTAssertEqual(Set(before.compactMap(UsageSummaryInput.legacyHour).map(\.subject)), [first, second])
        XCTAssertEqual(Set(before.compactMap(UsageSummaryInput.coverage).map(\.subject)), [first, second])

        try await f.publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: false)
        try await f.publisher.publish()
        let after = try await f.records()
        XCTAssertEqual(after.compactMap(UsageSummaryInput.legacyHour).map(\.subject), [second])
        let coverage = Dictionary(uniqueKeysWithValues: after.compactMap(UsageSummaryInput.coverage).map { ($0.subject, $0.state) })
        XCTAssertEqual(coverage, [first: "withdrawn", second: "complete"])
    }

    func testFirstHeadWaitsForNativePublisherWhenPricingIsUnready() async throws {
        let f = try await fixture(existingHead: false)
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.publisher.publish()
        let before = await f.transport.usageEnvelopes
        XCTAssertEqual(before, 0)
        await f.local.debugSetSyncPricingInProgress(false)
        try await f.publisher.publish()
        let coverage = try await f.coverage()
        XCTAssertEqual(coverage?.state, "complete")
    }

    func testDoubleStoragePressurePreservesLastVisibleCoverage() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await f.publisher.publish()
        let before = try await f.coverage()
        try await seed(f.remote, sequence: 2, count: 8, eventOffset: 100)
        await f.transport.inject(.storagePressure(after: 1, count: 2))
        try await f.publisher.publish()
        try await ingestLocal(f, input: 88, revision: 1)
        try await f.publisher.publish()
        let visible = try await f.records()
        XCTAssertTrue(visible.contains { $0["kind"] == .string("usage_hour") })
        let after = try await f.coverage()
        XCTAssertEqual(after, before)
    }

    private func interruptLegacyBatch(_ f: Fixture) async throws {
        await f.transport.inject(.loseReceipt(complete: false))
        do {
            try await f.publisher.publish()
            XCTFail("Expected the first staged receipt to be interrupted")
        } catch is CancellationError {}
    }

    func testMalformedExtraPartPoisonsOnlyItsSubjectsCoverageAfterPull() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.publisher.publish()
        let visible = try await f.records()
        let part = try XCTUnwrap(visible.first { $0["kind"] == .string("usage_legacy_hour") })
        let originalID = try XCTUnwrap(part["id"]?.text)
        let id = String(originalID.dropLast()) + "9"
        let malformed = part.setting("id", .string(id)).setting("facts", .array([.null]))
        let work = DeviceSyncEngine.plaintext([.init(identifier: id, payload: malformed)], reset: false, complete: true)
        let pending = try await f.engine.makeCommit("usage", work: work, authorizeUsageAuthority: .loopbackFixture)
        try await f.engine.send(pending)
        let records = try await f.records()
        XCTAssertTrue(records.contains(part))
        let indexed = try await f.engine.store.legacyUsageIndex(usageOwners: [f.owner], summaryOwners: [])
        let feed = try XCTUnwrap(indexed.feeds.first)
        let coverage = try XCTUnwrap(feed.coverage)
        XCTAssertFalse(SyncUsageSummary.coverageMatches(coverage, facts: feed.facts))
        XCTAssertTrue(indexed.trusted.isEmpty)
    }

    func testClockRollbackWithLedgerChangeDoesNotPublishMismatchedCoverage() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, hour: "06")
        try await enable(f)
        try await f.publisher.publish()
        try await seed(f.remote, sequence: 2, hour: "04", eventOffset: 100)
        let rolledBack = ISO8601DateFormatter().date(from: "2026-08-03T05:00:00Z")!
        let publisher = SyncUsagePublisher(ledger: f.local, engine: f.engine, homeDirectory: f.home, clock: { rolledBack })
        try await publisher.debugConfigureLegacyForwarding(ledger: f.remote)
        try await publisher.publish()
        let coverage = try await f.coverage()
        let parts = try await f.parts()
        XCTAssertEqual(coverage?.factsDigest, UsageSummaryInput.factsDigest(parts.flatMap(\.facts)))
        XCTAssertEqual(coverage?.importedThrough, 2)
    }

    func testRestoredLedgerWithLowerRevisionRebuildsCoverage() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await seed(f.remote, sequence: 2, eventOffset: 100)
        try await enable(f)
        try await f.publisher.publish()
        let prior = try await f.coverage()
        XCTAssertEqual(prior?.factCount, 2)
        let replacement = try RemoteUsageLedger(url: URL(fileURLWithPath: f.home).appendingPathComponent("restored.sqlite3"))
        try await seed(replacement, sequence: 1, input: 123, eventOffset: 200)
        try await f.publisher.debugConfigureLegacyForwarding(ledger: replacement)
        try await f.publisher.publish()
        let coverage = try await f.coverage()
        let parts = try await f.parts()
        XCTAssertEqual(coverage?.snapshotSequence, 1)
        XCTAssertEqual(coverage?.importedThrough, 1)
        XCTAssertEqual(parts.flatMap(\.facts).map(\.input), [123])
        XCTAssertEqual(coverage?.factsDigest, UsageSummaryInput.factsDigest(parts.flatMap(\.facts)))
    }

    func testWithdrawalThenRestoreDiscardsThePreviousEpochJournal() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await interruptLegacyBatch(f)
        _ = try await f.engine.usagePublicationState()
        try await f.publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: false)
        try await restoreSharing(f)
        try await f.publisher.publish()
        let intermediate = try await f.coverage()
        XCTAssertEqual(intermediate?.state, "withdrawn")
        try await f.publisher.publish()
        let final = try await f.coverage()
        XCTAssertEqual(final?.state, "complete")
    }

    func testBadPartReceiptDoesNotBlockNativeUsageAfterCompleteHead() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        await f.transport.inject(.loseReceipt(complete: true))
        do { try await f.publisher.publish(); XCTFail("Expected lost receipt") } catch is CancellationError {}
        _ = try await f.engine.usagePublicationState()
        let stored = try await f.engine.store.legacyUsageJournal()
        let plan = try XCTUnwrap(stored)
        let chunks = try XCTUnwrap(plan["chunks"]?.items)
        let malformed = chunks.map { chunk in
            SyncJSON.array((chunk.items ?? []).map { change in
                change.setting("payload", change["payload"]?.setting("test_corruption", .bool(true)))
            })
        }
        try await f.engine.store.markLegacyUsageJournalForRepair(plan.setting("chunks", .array(malformed)))
        try await ingestLocal(f, input: 81, revision: 1)
        try await f.publisher.publish()
        let records = try await f.records()
        XCTAssertTrue(records.contains { $0["kind"] == .string("usage_hour") })
        let remaining = try await f.engine.store.legacyUsageJournal()
        XCTAssertNil(remaining)
    }

    func testRestartCorrectsPublishedHoursBeforeContinuingBackfill() async throws {
        let f = try await fixture()
        for sequence in 1...4 {
            try await seed(f.remote, sequence: sequence, hour: "0\(sequence + 2)", count: 8, eventOffset: sequence * 20)
        }
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await f.publisher.publish()
        let initial = try await f.coverage()
        XCTAssertEqual(initial?.state, "backfilling")
        let pending = await f.publisher.hasPendingPublication()
        XCTAssertTrue(pending)
        try await seed(f.remote, sequence: 5, hour: "03", input: 59, eventOffset: 20)
        let publisher = SyncUsagePublisher(ledger: f.local, engine: f.engine, homeDirectory: f.home, clock: { [now] in now })
        try await publisher.debugConfigureLegacyForwarding(ledger: f.remote, partBudget: 900, batchBudget: 2300)
        try await publisher.publish()
        let intermediate = try await f.coverage()
        let parts = try await f.parts()
        XCTAssertEqual(intermediate?.state, "backfilling")
        XCTAssertEqual(intermediate?.forwardedThrough, initial?.forwardedThrough)
        XCTAssertTrue(parts.flatMap(\.facts).contains { $0.input == 59 })
    }

    func testNewlyDueFactRebuildsItsWholePreviouslyPublishedHour() async throws {
        let f = try await fixture()
        let clock = TestClock(ISO8601DateFormatter().date(from: "2026-08-03T06:10:00Z")!)
        try await seed(f.remote, sequence: 1, hour: "06")
        let second = try Self.body(workspace: remoteWorkspace, producer: producer, sequence: 2,
                                   hour: "06", input: 29, eventOffset: 500, minute: "30")
        _ = try await f.remote.importBatch(second, sequence: 2, receivedAt: now)
        let publisher = SyncUsagePublisher(ledger: f.local, engine: f.engine, homeDirectory: f.home, clock: { clock.read() })
        try await publisher.debugConfigureLegacyForwarding(ledger: f.remote)
        try await publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: true)
        try await publisher.publish()
        let first = try await f.parts()
        XCTAssertEqual(first.flatMap(\.facts).map(\.input), [13])
        clock.set(ISO8601DateFormatter().date(from: "2026-08-03T06:31:00Z")!)
        try await publisher.publish()
        let final = try await f.parts()
        XCTAssertEqual(final.flatMap(\.facts).map(\.input).sorted(), [13, 29])
    }

    func testFutureFactWakesOnClockWithoutLedgerWrite() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, hour: "07")
        let before = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-03T06:00:00Z"))
        let clock = TestClock(before)
        let publisher = SyncUsagePublisher(ledger: f.local, engine: f.engine, homeDirectory: f.home, clock: { clock.read() })
        try await publisher.debugConfigureLegacyForwarding(ledger: f.remote)
        try await publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: true)
        try await publisher.publish()
        let earlier = try await f.parts()
        XCTAssertTrue(earlier.isEmpty)
        let revision = try await f.remote.forwardingRevision()
        clock.set(before.addingTimeInterval(3601))
        try await publisher.publish()
        let later = try await f.parts()
        let revisionAfter = try await f.remote.forwardingRevision()
        XCTAssertEqual(revisionAfter, revision)
        XCTAssertEqual(later.flatMap(\.facts).map(\.input), [13])
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        func read() -> Date { lock.withLock { date } }
        func set(_ date: Date) { lock.withLock { self.date = date } }
    }

    func testUnreadableSubjectRootWithdrawsItsForwardedCoverage() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.publisher.publish()
        let records = try await f.engine.visibleRecords(owner: f.owner, collection: "usage-summary")
        let root = try XCTUnwrap(records.first { $0["kind"] == .string("usage_summary_subject") })
        let first = try XCTUnwrap(UsageSummaryInput.subjectRevision(root, owner: f.owner))
        let id = "subject/\(first.subject)/2/\(UUID().uuidString.lowercased())"
        let child = root.setting("id", .string(id)).setting("revision", .int(2))
            .setting("previous", .string(first.digest)).setting("name", .string("Renamed"))
            .setting("grant", .string(first.digest))
        let work = DeviceSyncEngine.plaintext([
            .init(identifier: id, payload: child),
            .init(identifier: try XCTUnwrap(root["id"]?.text), payload: nil)
        ], reset: false, complete: true)
        let pending = try await f.engine.makeCommit(SyncCollection.usageSummary, work: work,
                                                     authorizeUsageAuthority: .loopbackFixture)
        try await f.engine.send(pending)
        try await f.engine.pull()
        try await f.publisher.publish()
        let coverage = try await f.coverage()
        let parts = try await f.parts()
        XCTAssertEqual(coverage?.state, "withdrawn")
        XCTAssertTrue(parts.isEmpty)
    }

    func testAmbiguous507ReplaysIdenticalLegacyEnvelope() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        await f.transport.inject(.ambiguousStoragePressure)
        do { try await f.publisher.publish(); XCTFail("Expected unknown 507") }
        catch SyncRelayError.httpStatus(507) {}
        let pending = try await f.engine.store.pending("usage")
        let body = try XCTUnwrap(pending.first?.body)
        try await f.publisher.publish()
        let bodies = await f.transport.usageBodies
        XCTAssertEqual(Array(bodies.suffix(2)), [body, body])
    }

    private func visibleLegacyFactCount(_ fixture: Fixture) async throws -> Int {
        try await fixture.engine.pull()
        var cursor: SyncStore.VisibleCursor?
        var count = 0
        repeat {
            let fetched = try await fixture.engine.visibleRecordPage(owner: fixture.owner, collection: "usage",
                kinds: ["usage_legacy_hour"], maximumPayloadBytes: SyncUsagePublisher.partBudget, after: cursor, limit: 4)
            let page = try XCTUnwrap(fetched)
            for payload in page.payloads {
                count += try XCTUnwrap(UsageSummaryInput.legacyHour(payload)).facts.count
            }
            cursor = page.next
        } while cursor != nil
        return count
    }

    func testSyntheticLegacyBackfillBenchmark() async throws {
        guard let raw = ProcessInfo.processInfo.environment["VIBEBAR_LEGACY_BENCHMARK_COUNT"],
              let count = Int(raw), count >= 20 else { throw XCTSkip("Set VIBEBAR_LEGACY_BENCHMARK_COUNT") }
        let f = try await fixture()
        await f.transport.discardCapturedBodies()
        let oneHour = ProcessInfo.processInfo.environment["VIBEBAR_LEGACY_BENCHMARK_ONE_HOUR"] == "1"
        let producers = oneHour ? [producer] : [producer] + (21...23).map {
            UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", $0))!
        }
        let db = try SyncDatabase(url: f.remote.location, flags: SQLITE_OPEN_READWRITE)
        let origin = Int64(now.timeIntervalSince1970) - 365 * 86_400
        for (index, id) in producers.enumerated() {
            let share = count / producers.count + (index < count % producers.count ? 1 : 0)
            try db.transaction {
                try db.run("""
                    WITH RECURSIVE seed(i) AS (
                        SELECT 0 UNION ALL SELECT i+1 FROM seed WHERE i+1<?
                    )
                    INSERT INTO remote_usage_facts
                    SELECT ?,?,printf('synthetic-forwarding-%030d',i),'benchmark',1,'codex',?+(i/400)*?, ?,
                           'synthetic',13,5,0,0,0,0,NULL,1,NULL,'exact',1 FROM seed
                    """,
                    [.int(Int64(share)), .text(remoteWorkspace.uuidString.lowercased()), .text(id.uuidString.lowercased()),
                     .int(origin), .int(oneHour ? 0 : 3600), .int(origin)])
                try db.run("INSERT INTO remote_imported_batches VALUES (?,?,1,?)",
                           [.text(remoteWorkspace.uuidString.lowercased()), .text(id.uuidString.lowercased()), .int(origin)])
            }
        }
        try await f.publisher.debugConfigureLegacyForwarding(ledger: f.remote)
        for (index, id) in producers.enumerated() {
            try await f.publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: id,
                name: "Synthetic Linux \(index)", timeZone: "UTC", enabled: true)
        }
        let clock = ContinuousClock()
        var rounds: [Duration] = []
        var nativeSend: [Duration] = []
        let start = clock.now
        var forwarded: Int64 = 0
        for revision in 1...500 {
            try await ingestLocal(f, input: 100 + revision, revision: revision)
            let requestIndex = await f.transport.usageEnvelopes
            let round = clock.now
            try await f.publisher.publish()
            let sent = await f.transport.usageSendTimes
            if sent.indices.contains(requestIndex) { nativeSend.append(round.duration(to: sent[requestIndex])) }
            rounds.append(round.duration(to: clock.now))
            forwarded = 0
            for id in producers {
                forwarded += try await f.engine.store.legacyForwardingIndexedCount(subject: subjectID(producer: id))
            }
            if forwarded == count { break }
        }
        let backfill = start.duration(to: clock.now)
        XCTAssertEqual(forwarded, Int64(count))
        let writerBefore = try await f.engine.usagePublicationState()
        let visibleBefore = try await visibleLegacyFactCount(f)
        XCTAssertTrue(writerBefore.complete)
        XCTAssertEqual(visibleBefore, count)
        let batch = try Self.body(workspace: remoteWorkspace, producer: producer, sequence: 2,
                                  count: 100, eventOffset: count)
        _ = try await f.remote.importBatch(batch, sequence: 2, receivedAt: now)
        let incrementStart = clock.now
        try await f.publisher.publish()
        let increment = incrementStart.duration(to: clock.now)
        let visibleAfter = try await visibleLegacyFactCount(f)
        XCTAssertEqual(visibleAfter, count + 100)
        var resource = rusage()
        getrusage(RUSAGE_SELF, &resource)
        print("legacy-benchmark facts=\(forwarded) producers=\(producers.count) rounds=\(rounds.count) total=\(backfill)"
              + " max_round=\(rounds.max() ?? .zero) peak_rss_bytes=\(resource.ru_maxrss)"
              + " max_native_send=\(nativeSend.max() ?? .zero) incremental_100=\(increment)")

    }

    func testJournalBeforeOutboxCanResumeWithoutSkippingParts() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        await f.transport.inject(.stopBeforeSend)
        do { try await f.publisher.publish(); XCTFail("Expected unsent commit") } catch is CancellationError {}
        for pending in try await f.engine.store.pending("usage") {
            // The transport never sent this request; reconstruct the persisted state
            // of a crash just before the outbox write.
            try await f.engine.store.discardRefused(pending)
        }
        try await f.publisher.publish()
        let parts = try await f.parts()
        XCTAssertEqual(parts.flatMap(\.facts).count, 8)
    }

    func testSavedProgressBeforeJournalClearDoesNotPublishTwice() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        await f.transport.inject(.loseReceipt(complete: true))
        do { try await f.publisher.publish(); XCTFail("Expected lost receipt") } catch is CancellationError {}
        let stored = try await f.engine.store.legacyUsageJournal()
        let journal = try XCTUnwrap(stored)
        try await f.publisher.publish()
        let before = await f.transport.usageEnvelopes
        try await f.engine.store.beginLegacyUsageJournal(journal)
        try await f.publisher.publish()
        let after = await f.transport.usageEnvelopes
        XCTAssertEqual(before, after)
        let remaining = try await f.engine.store.legacyUsageJournal()
        XCTAssertNil(remaining)
    }

    func testInterruptedPauseRepairCanResumeWithoutCompletingAnInvalidHead() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 8)
        try await enable(f, partBudget: 900, batchBudget: 2300)
        try await f.publisher.publish()
        try await seed(f.remote, sequence: 2, count: 8, eventOffset: 100)
        await f.transport.inject(.storagePressure(after: 1, count: 2))
        try await f.publisher.publish()
        let paused = try await f.engine.store.legacyUsageJournal()
        XCTAssertEqual(paused?["paused_locally"], .bool(true))
        try await f.publisher.debugResumeLegacyForwarding()
        try await f.publisher.publish()
        try await f.publisher.publish()
        let coverage = try await f.coverage()
        let facts = try await f.parts().flatMap(\.facts)
        XCTAssertEqual(coverage?.importedThrough, 2)
        XCTAssertEqual(coverage?.factsDigest, UsageSummaryInput.factsDigest(facts))
    }

    func testSameRevisionReplacementReopensWithoutReconfiguringPublisher() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        try await f.publisher.publish()

        let directory = f.remote.location.deletingLastPathComponent()
        let retired = directory.deletingLastPathComponent().appendingPathComponent("v1-retired")
        try FileManager.default.moveItem(at: directory, to: retired)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let replacement = try RemoteUsageLedger(url: f.remote.location)
        try await seed(replacement, sequence: 1, input: 137, eventOffset: 500)
        let originalRevision = try await f.remote.forwardingRevision(workspace: remoteWorkspace, producer: producer)
        let replacementRevision = try await replacement.forwardingRevision(workspace: remoteWorkspace, producer: producer)
        XCTAssertEqual(originalRevision, replacementRevision)
        try await f.publisher.publish()

        let parts = try await f.parts()
        let coverage = try await f.coverage()
        XCTAssertEqual(parts.flatMap(\.facts).map(\.input), [137])
        XCTAssertEqual(coverage?.factCount, 1)
        XCTAssertEqual(coverage?.factsDigest, UsageSummaryInput.factsDigest(parts.flatMap(\.facts)))
    }

    func testMissingLedgerRecordsProducerDiagnosticBeforeJournal() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1)
        try await enable(f)
        let directory = f.remote.location.deletingLastPathComponent()
        let retired = directory.deletingLastPathComponent().appendingPathComponent("v1-missing")
        try FileManager.default.moveItem(at: directory, to: retired)
        try await f.publisher.publish()
        let state = try await f.engine.store.metadata("usage_legacy_forwarding")
        let journal = try await f.engine.store.legacyUsageJournal()
        XCTAssertEqual(state?["progress"]?[subjectID(producer: producer)]?["diagnostic"], .string("legacy_ledger"))
        XCTAssertNil(journal)
    }

    func testForwardingPageStopsBetweenWholeHours() async throws {
        let f = try await fixture()
        for index in 1...3 {
            try await seed(f.remote, sequence: index, hour: "0\(index + 2)", count: 3, eventOffset: index * 10)
        }
        let revision = try await f.remote.forwardingRevision(workspace: remoteWorkspace, producer: producer)
        let page = try await f.remote.forwardingSnapshot(workspace: remoteWorkspace, producer: producer, through: revision,
                                                        now: Int64(now.timeIntervalSince1970), limit: 4)
        XCTAssertTrue(page.more)
        XCTAssertEqual(page.facts.count, 3)
        let next = try await f.remote.forwardingSnapshot(workspace: remoteWorkspace, producer: producer, through: revision,
            now: Int64(now.timeIntervalSince1970), frontier: page.end, limit: 4)
        XCTAssertEqual(next.facts.count, 3)
        XCTAssertTrue(Set(page.facts.map(\.time)).isDisjoint(with: Set(next.facts.map(\.time))))
    }

    func testFactsTableLossRebuildsFromAcknowledgedParts() async throws {
        let f = try await fixture()
        try await seed(f.remote, sequence: 1, count: 5)
        try await enable(f)
        try await f.publisher.publish()
        let storeDB = try SyncDatabase(url: await f.engine.store.databaseURL, flags: SQLITE_OPEN_READWRITE)
        try storeDB.exec("DROP TABLE legacy_forward_index_facts")
        try await seed(f.remote, sequence: 2, hour: "07", count: 3, eventOffset: 30)
        try await f.publisher.publish()
        let parts = try await f.parts()
        let coverage = try await f.coverage()
        let indexed = try await f.engine.store.projectedLegacyEvidence(subject: subjectID(producer: producer), changes: [])
        XCTAssertEqual(parts.flatMap(\.facts).count, 8)
        XCTAssertEqual(indexed.digest, UsageSummaryInput.factsDigest(parts.flatMap(\.facts)))
        XCTAssertEqual(coverage?.factsDigest, indexed.digest)
    }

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
        try await ingestLocal(f, input: 38, revision: 1)
        try await f.publisher.publish()
        let receiptsBefore = try await f.engine.usagePublicationState().receipts.mapValues(\.digest)
        XCTAssertTrue(receiptsBefore.keys.contains { $0.hasPrefix("-/") })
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
        let receiptsAfter = try await f.engine.usagePublicationState().receipts.mapValues(\.digest)
        XCTAssertEqual(receiptsAfter, receiptsBefore)
        let parts = try await f.parts()
        XCTAssertTrue(parts.isEmpty)
    }

    func testTrialReopenedLedgerStartsUnacknowledged() async throws {
        let f = try await fixture()
        let url = URL(fileURLWithPath: f.home).appendingPathComponent("restart.sqlite3")
        do {
            let original = try UsageEventLedger(url: url)
            try await original.ingest(UsageLedgerFixtures.batch(events: [
                UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: now.addingTimeInterval(-3600)))
            ]))
        }
        let reopened = try UsageEventLedger(url: url)
        let publisher = SyncUsagePublisher(ledger: reopened, engine: f.engine, homeDirectory: f.home, clock: { [now] in now })
        let revision = await reopened.localContentRevision()
        XCTAssertEqual(revision, 0)
        let pending = await publisher.hasUnpublishedUsage()
        XCTAssertTrue(pending)
        try await publisher.publish()
        let sent = await publisher.hasUnpublishedUsage()
        XCTAssertFalse(sent)
    }

    func testTrialClearingUsageInvalidatesAcknowledgement() async throws {
        let f = try await fixture()
        try await f.local.ingest(UsageLedgerFixtures.batch(events: [
            UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: now.addingTimeInterval(-3600)))
        ]))
        await f.local.debugSetSyncPricingInProgress(false)
        try await f.publisher.publish()
        let sent = await f.publisher.hasUnpublishedUsage()
        XCTAssertFalse(sent)
        try await f.publisher.disable()
        let cleared = await f.publisher.hasUnpublishedUsage()
        XCTAssertTrue(cleared)
        try await f.publisher.publish()
        let resumed = await f.publisher.hasUnpublishedUsage()
        XCTAssertFalse(resumed)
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
        try await f.publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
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
        do {
            try await enable(f)
            XCTFail("An unnamed restore must stay withdrawn")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "usage_decision_withdrawal")
        }
        try await restoreSharing(f)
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
        let vault: DeviceSyncTestVault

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

    private func fixture(existingHead: Bool = true) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        let home = root.appendingPathComponent("importer").path
        let transport = Transport()
        let vault = DeviceSyncTestVault()
        let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: home),
                                      vault: SyncIdentityStore(backend: vault.backend),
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
        if existingHead { try await engine.submit(collection: "usage", changes: []) }
        let owner = credential.device
        let local = try UsageEventLedger(url: root.appendingPathComponent("local.sqlite3"))
        await local.debugSetSyncPricingInProgress(true)
        let remoteDirectory = root.appendingPathComponent("v1-ledger")
        try FileManager.default.createDirectory(at: remoteDirectory, withIntermediateDirectories: false)
        let remote = try RemoteUsageLedger(url: remoteDirectory.appendingPathComponent("remote.sqlite3"))
        return .init(engine: engine, publisher: SyncUsagePublisher(ledger: local, engine: engine, homeDirectory: home,
                                                                  clock: { [now] in now }),
                     remote: remote, local: local, transport: transport, home: home, owner: owner, vault: vault)
    }

    private func subjectID(producer: UUID) -> String {
        UsageSummaryInput.subjectID(workspace: remoteWorkspace.uuidString, producer: producer.uuidString)
    }

    private func restoreSharing(_ f: Fixture) async throws {
        let controls = try await f.engine.legacyForwardingControls(now: Int64(now.timeIntervalSince1970))
        let subject = UsageSummaryInput.subjectID(workspace: remoteWorkspace.uuidString.lowercased(),
                                                  producer: producer.uuidString.lowercased())
        let withdrawal = try XCTUnwrap(controls.grants[subject]?.verifiedWithdrawals.sorted().first)
        try await f.publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
            name: "Synthetic Linux", timeZone: "UTC", enabled: true, restoring: withdrawal)
    }

    private func enable(_ f: Fixture, partBudget: Int = SyncUsagePublisher.partBudget,
                        batchBudget: Int = SyncUsagePublisher.batchBudget) async throws {
        try await f.publisher.debugConfigureLegacyForwarding(ledger: f.remote, partBudget: partBudget, batchBudget: batchBudget)
        try await f.publisher.shareLegacyHistory(workspace: remoteWorkspace, producer: producer,
                                                     name: "Synthetic Linux", timeZone: "UTC", enabled: true)
    }

    private func seed(_ ledger: RemoteUsageLedger, sequence: Int, tool: String = "codex", hour: String = "06",
                      input: Int64 = 13, count: Int = 1, eventOffset: Int = 0, totalOnly: Int64? = nil) async throws {
        let batch = try Self.body(workspace: remoteWorkspace, producer: producer, sequence: sequence,
                                  tool: tool, hour: hour, input: input, count: count, eventOffset: eventOffset, totalOnly: totalOnly)
        _ = try await ledger.importBatch(batch, sequence: Int64(sequence), receivedAt: now)
    }

    static func body(workspace: UUID, producer: UUID, sequence: Int, tool: String = "codex", hour: String = "06",
                             input: Int64 = 13, count: Int = 1, eventOffset: Int = 0, totalOnly: Int64? = nil,
                             minute: String = "00") throws -> RemoteIngestPayload {
        let instant = "2026-08-03T\(hour):\(minute):00Z"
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
        enum Fault { case loseReceipt(complete: Bool), storagePressure(after: Int, count: Int = 1), ambiguousStoragePressure, stopBeforeSend }
        private var fault: Fault?
        private var refuseUsage: (@Sendable () async throws -> Void)?
        private var acceptedPart: (@Sendable () async throws -> Void)?
        private(set) var writes = 0
        private(set) var usageEnvelopes = 0
        private(set) var usageBodies: [Data] = []
        private var captureBodies = true
        private(set) var usageSendTimes: [ContinuousClock.Instant] = []
        private let session = URLSession(configuration: .ephemeral)

        func discardCapturedBodies() { captureBodies = false; usageBodies.removeAll() }

        func inject(_ fault: Fault) { self.fault = fault }

        func refuseNextUsageAfter(_ operation: @escaping @Sendable () async throws -> Void) {
            refuseUsage = operation
        }

        func afterNextAcceptedPart(_ operation: @escaping @Sendable () async throws -> Void) {
            acceptedPart = operation
        }

        func send(_ request: URLRequest) async throws -> SyncRelayClient.Response {
            if request.httpMethod != "GET", request.url?.lastPathComponent != "ack" { writes += 1 }
            let head = request.httpBody.flatMap { (try? SyncJSON.parse($0))?["head"] }
            let usage = request.url?.lastPathComponent == "commits" && head?["collection"] == .string("usage")
            if usage {
                usageEnvelopes += 1
                usageSendTimes.append(ContinuousClock().now)
                if captureBodies, let body = request.httpBody { usageBodies.append(body) }
                if let operation = refuseUsage {
                    refuseUsage = nil
                    try await operation()
                    return .init(status: 409, body: Data(#"{"error":"roster_conflict"}"#.utf8), retryAfter: nil)
                }
                if case .stopBeforeSend = fault {
                    fault = nil
                    throw CancellationError()
                }
                if case .ambiguousStoragePressure = fault {
                    fault = nil
                    return .init(status: 507, body: Data(), retryAfter: nil)
                }
            }
            if usage, case let .storagePressure(after, count) = fault {
                if after == 0 {
                    fault = count > 1 ? .storagePressure(after: 0, count: count - 1) : nil
                    return .init(status: 507, body: Data(#"{"error":"storage_pressure"}"#.utf8), retryAfter: nil)
                }
                fault = .storagePressure(after: after - 1, count: count)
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
