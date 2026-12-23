import CryptoKit
import Foundation
import XCTest
@testable import VibeBarCore

private actor CommitRelay {
    enum Outcome { case storage, timeout, accepted }

    private var outcomes: [Outcome]
    private(set) var commits: [Data] = []
    private(set) var routes: [String] = []

    init(_ outcomes: [Outcome] = []) { self.outcomes = outcomes }

    func send(_ request: URLRequest) throws -> SyncRelayClient.Response {
        let route = request.url?.lastPathComponent ?? ""
        routes.append(route)
        guard route == "commits", let body = request.httpBody, !outcomes.isEmpty else {
            throw SyncRelayError.invalidRequest
        }
        commits.append(body)
        switch outcomes.removeFirst() {
        case .storage: return .init(status: 507, body: Data())
        case .timeout: throw URLError(.timedOut)
        case .accepted:
            let head = try SyncHead(XCTUnwrap(SyncJSON.parse(body)["head"]))
            let receipt = SyncJSON.object(["head": .int(head.number), "hash": .string(head.checkpoint.hash),
                                           "duplicate": .bool(false)])
            return try .init(status: 200, body: receipt.encoded())
        }
    }
}

final class DeviceSyncUsageSummaryTests: XCTestCase {
    private let owner = "10000000-0000-4000-8000-000000000001"
    private let reader = "10000000-0000-4000-8000-000000000002"
    private let workspace = "00000000-0000-4000-8000-000000000001"
    private let summary = SyncCollection.usageSummary

    private func root() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func fixture(_ name: String) throws -> SyncJSON {
        try XCTUnwrap(DeviceSyncUsageSummaryVectorTests.fixture()["payloads"]?[name])
    }

    private func roster(_ names: Set<String>, includeReader: Bool = false) throws -> (SyncRosterPin, SyncIdentity, SyncIdentity?) {
        var identity = SyncIdentity()
        let recovery = try SyncRecoveryKey(seed: SyncCrypto.random(32))
        let rings = try DeviceSyncEngine.rotatedRings(names: names, old: nil, identity: &identity)
        func entry(_ id: String, kind: SyncDeviceKind, identity: SyncIdentity) throws -> SyncJSON {
            let grants: [String: SyncGrant] = kind == .full
                ? Dictionary(uniqueKeysWithValues: names.map { ($0, .readWrite) })
                : SyncJoinRole.viewerGrants.filter { names.contains($0.key) }
            return try identity.points.merging(.object([
                "id": .string(id), "kind": .string(kind.rawValue), "status": .string("active"),
                "grants": .object(Dictionary(uniqueKeysWithValues: grants.map { (SyncJSONKey($0.key), .string($0.value.rawValue)) }))
            ]))
        }
        let first = try entry(owner, kind: .full, identity: identity)
        let unsigned = SyncJSON.object([
            "v": .int(2), "workspace": .string(workspace), "version": .int(1), "previous": .null,
            "recovery": try recovery.points, "devices": .array([first]), "collections": .array(rings), "signer": .string(owner)
        ])
        let genesis = try SyncRoster.signed(unsigned, by: identity.signing, recovery: recovery.signing)
        var pin = try SyncRosterPin(genesis: genesis.hash)
        _ = try pin.observe(genesis.wire)
        guard includeReader else { return (pin, identity, nil) }
        var viewer = SyncIdentity()
        viewer.keys = identity.keys
        let next = try SyncRoster.signed(unsigned.setting("version", .int(2)).setting("previous", .string(genesis.hash))
            .setting("devices", .array([first, entry(reader, kind: .source, identity: viewer)])), by: identity.signing)
        _ = try pin.observe(next.wire)
        return (pin, identity, viewer)
    }

    private func configured(_ pin: SyncRosterPin, identity: SyncIdentity, as device: String,
                            relay: CommitRelay) async throws -> DeviceSyncEngine {
        let store = SyncStore(directory: try root())
        let engine = DeviceSyncEngine(store: store, vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                      attempts: 1, transport: { try await relay.send($0) })
        let config = try DeviceSyncEngine.Configuration(account: UUID().uuidString.lowercased(), workspace: workspace,
            device: device, origin: SyncRelayOrigin("https://relay.example.com"), kind: device == owner ? .full : .source,
            phase: .member, genesis: pin.genesis)
        var context = try await engine.configure(config, identity: identity)
        for roster in pin.history.values { try await store.persist(roster) }
        context.pin = pin
        try await engine.saveIdentity(context)
        return engine
    }

    private func parts(_ collection: String, number: Int64, payloads: [SyncJSON],
                       previous: SyncHead? = nil, retained: [SyncRecord] = [], complete: Bool = true,
                       pin: SyncRosterPin, identity: SyncIdentity) throws -> (SyncHead, [SyncRecord]) {
        let roster = try XCTUnwrap(pin.latest)
        let scope = SyncScope(workspace: workspace, collection: collection, owner: owner)
        let records = try payloads.map { payload in
            let id = try XCTUnwrap(payload["id"]?.text)
            let header = scope.fields.merging(.object(["head": .int(number), "generation": .int(1),
                "key": .string(try SyncCrypto.recordKey(identity.recordSecret, id)), "deleted": .bool(false)]))
            return try SyncRecord.make(header, recipient: roster.collections[collection]?.last, payload: payload)
        }
        let replaced = Set(records.map(\.key))
        let digest = try SyncRecordState.digest(retained.filter { !replaced.contains($0.key) } + records)
        let unsigned = scope.fields.merging(.object([
            "head": .int(number), "base": .int(0), "previous": previous.map { .string($0.checkpoint.hash) } ?? .null,
            "complete": .bool(complete), "count": .int(Int64(digest.count)), "digest": .string(SyncCrypto.b64(digest.digest)),
            "roster": .int(roster.version), "roster_hash": .string(roster.hash)
        ]))
        let head = try SyncHead(unsigned.setting("signature", SyncCrypto.sign(identity.signing, label: SyncHead.label, object: unsigned)))
        return (head, records)
    }

    private func apply(_ batch: (SyncHead, [SyncRecord]), store: SyncStore, pin: SyncRosterPin,
                       sequence: Int64, decode: @Sendable (SyncRecord) throws -> SyncJSON?) async throws {
        let entries: [(String, SyncJSON)] = [("head", batch.0.wire)] + batch.1.map { ("record", $0.wire) }
        let changes = entries.enumerated().map { ordinal, entry in
            SyncJSON.object(["type": .string(entry.0), "object": entry.1, "sequence": .int(sequence), "ordinal": .int(Int64(ordinal))])
        }
        let feed = try SyncFeedPage(.object(["changes": .array(changes), "next_after": .string(String(sequence)), "drained": .bool(true)]))
        _ = try await store.apply(feed, workspace: workspace, device: reader, pin: pin, floors: [:], decode: decode)
    }

    private var usageHour: SyncJSON {
        .object(["schema": .int(1), "kind": .string("usage_hour"), "id": .string("-/codex/2030-01-02T03/0"),
                 "harness": .string("codex"), "hour": .string("2030-01-02T03:00:00Z"), "parser": .int(1), "via": .null,
                 "events": .array([])])
    }

    private var costDay: SyncJSON {
        .object(["schema": .int(1), "kind": .string("usage_cost_day"), "id": .string("cost/codex/2030-01-02"),
                 "tool": .string("codex"), "day": .string("2030-01-02"), "tokens": .int(1), "micros": .int(1), "early": .bool(false),
                 "models": .array([]), "models_truncated": .bool(false)])
    }

    func testUnknownCollectionAndKindsKeepHeadsCurrentAcrossReaders() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let old = SyncStore(directory: try root())
        let new = SyncStore(directory: try root())
        let legacy = try fixture("usage_legacy_hour")
        let claim = try fixture("usage_summary_authority")
        let unknown = SyncJSON.object(["id": .string("future"), "schema": .int(1), "kind": .string("future_kind")])
        let history = try parts("usage", number: 1, payloads: [legacy, unknown], pin: pin, identity: identity)
        let stats = try parts(summary, number: 1, payloads: [claim, unknown], pin: pin, identity: identity)
        for (offset, batch) in [history, stats].enumerated() {
            try await apply(batch, store: old, pin: pin, sequence: Int64(offset + 1)) { _ in nil }
            try await apply(batch, store: new, pin: pin, sequence: Int64(offset + 1)) { try receiver.decrypt($0) }
            let oldHead = try await old.head(batch.0.scope, phase: .visible)
            let newHead = try await new.head(batch.0.scope, phase: .visible)
            XCTAssertEqual(oldHead?.checkpoint, batch.0.checkpoint)
            XCTAssertEqual(newHead?.checkpoint, batch.0.checkpoint)
        }
        let oldRows = try await old.visible(owner: owner, collection: summary)
        let newRows = try await new.visible(owner: owner, collection: summary)
        let newUsage = try await new.visible(owner: owner, collection: "usage")
        XCTAssertEqual(oldRows, [])
        XCTAssertEqual(newRows, [claim])
        XCTAssertEqual(newUsage, [legacy])
    }

    func testV112PayloadlessVisibleAndStagedRowsDecodeOnUpgrade() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let store = SyncStore(directory: try root())
        let hour = try fixture("usage_legacy_hour")
        let coverage = try fixture("usage_legacy_coverage")
        let claim = try fixture("usage_summary_authority")
        let summaryHead = try parts(summary, number: 1, payloads: [claim], pin: pin, identity: identity)
        let complete = try parts("usage", number: 1, payloads: [hour], pin: pin, identity: identity)
        let staged = try parts("usage", number: 2, payloads: [coverage], previous: complete.0, retained: complete.1,
                               complete: false, pin: pin, identity: identity)
        try await apply(summaryHead, store: store, pin: pin, sequence: 1) { _ in nil }
        try await apply(complete, store: store, pin: pin, sequence: 2) { _ in nil }
        try await apply(staged, store: store, pin: pin, sequence: 3) { _ in nil }
        try await store.setMetadata("payload_reader", .string("2/synthetic"))
        let changed = try await store.rereadUnreadable(local: reader) { try receiver.decrypt($0) }
        XCTAssertEqual(changed, ["usage", summary])
        let visible = try await store.visible(owner: owner, collection: "usage")
        let visibleClaims = try await store.visible(owner: owner, collection: summary)
        XCTAssertEqual(visible, [hour])
        XCTAssertEqual(visibleClaims, [claim])
        let last = try parts("usage", number: 3, payloads: [], previous: staged.0, retained: complete.1 + staged.1,
                             pin: pin, identity: identity)
        try await apply(last, store: store, pin: pin, sequence: 4) { _ in XCTFail("staged payload should already be decoded"); return nil }
        let after = try await store.visible(owner: owner, collection: "usage")
        XCTAssertEqual(Set(after.compactMap { $0["kind"]?.text }), ["usage_legacy_hour", "usage_legacy_coverage"])
    }

    func testMalformedForwardedHourIsIsolatedFromValidUsageAndCostDays() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage"], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let store = SyncStore(directory: try root())
        let malformed = try fixture("usage_legacy_hour").setting("facts", .array([.object([:])]))
        let batch = try parts("usage", number: 1, payloads: [usageHour, costDay, malformed], pin: pin, identity: identity)
        try await apply(batch, store: store, pin: pin, sequence: 1) { try receiver.decrypt($0) }
        let state = try await store.streamStates()
        let visible = try await store.visible(owner: owner, collection: "usage")
        XCTAssertEqual(state[owner]?["usage"], "current")
        XCTAssertEqual(Set(visible.compactMap { $0["kind"]?.text }), ["usage_hour", "usage_cost_day"])
    }

    func testDefinite507ReusesHeadAndTimeoutReplaysIdenticalCommit() async throws {
        let (pin, identity, _) = try roster(["device", "usage"])
        let relay = CommitRelay([.storage, .accepted, .timeout, .accepted, .storage])
        let engine = try await configured(pin, identity: identity, as: owner, relay: relay)
        let hour = try fixture("usage_legacy_hour")
        let id = try XCTUnwrap(hour["id"]?.text)
        let ownID = try XCTUnwrap(usageHour["id"]?.text)
        let own = SyncMutation(identifier: ownID, payload: usageHour)
        let forward = SyncMutation(identifier: id, payload: hour)
        do {
            try await engine.submit(collection: "usage", changes: [own, forward])
            XCTFail("Expected storage pressure")
        } catch { XCTAssertEqual(error as? SyncRelayError, .storagePressure) }
        let refused = try await engine.store.pending("usage")
        XCTAssertTrue(refused.isEmpty)
        try await engine.submit(collection: "usage", changes: [own])
        do {
            try await engine.submit(collection: "usage", changes: [forward])
            XCTFail("Expected timeout")
        } catch { XCTAssertEqual(error as? SyncRelayError, .unavailable) }
        try await engine.flush("usage")
        do {
            try await engine.submit(collection: "usage", changes: [own])
            XCTFail("Expected storage pressure on the existing publication path")
        } catch { XCTAssertEqual(error as? SyncRelayError, .storagePressure) }
        let sent = await relay.commits
        XCTAssertEqual(sent.count, 5)
        guard sent.count == 5 else { return }
        let heads = try sent.map { try SyncHead(XCTUnwrap(SyncJSON.parse($0)["head"])) }
        XCTAssertEqual(heads.map(\.number), [1, 1, 2, 2, 3])
        XCTAssertEqual(heads[0].wire["previous"], heads[1].wire["previous"])
        XCTAssertGreaterThan(sent[0].count, sent[1].count)
        XCTAssertEqual(sent[2], sent[3])
        let pending = try await engine.store.pending("usage")
        XCTAssertEqual(pending.first?.body, sent[4])
        let receipts = try await engine.store.publishedUsage(now: 2000)
        XCTAssertEqual(receipts[id]?.digest, SyncCrypto.sha(try hour.encoded()))
        do {
            _ = try await engine.makeCommit("usage", work: DeviceSyncEngine.plaintext(
                [.init(identifier: "v1/wrong", payload: hour)], reset: false, complete: true))
            XCTFail("Expected invalid identifier")
        } catch { XCTAssertEqual((error as? SyncProtocolError)?.code, "invalid_identifier") }
    }

    func testSummaryReadAcceptsAndRetainsAcrossMismatchAndRelaunch() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let relay = CommitRelay()
        let engine = try await configured(pin, identity: receiver, as: reader, relay: relay)
        let claim = try fixture("usage_summary_authority")
        let day = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: "2030-01-02", tokens: 1).payload
        let manifest = try fixture("usage_summary_manifest").setting("day_count", .int(1)).setting("state_count", .int(0))
            .setting("summary_digest", .string(SyncUsageSummary.summaryDigest(days: [day], states: [])))
        let published = try parts(summary, number: 1, payloads: [claim, day, manifest], pin: pin, identity: identity)
        try await apply(published, store: engine.store, pin: pin, sequence: 1) { try receiver.decrypt($0) }
        let result = try await SyncViewer(engine: engine).usageSummary()
        XCTAssertEqual(result?.status, .current)
        XCTAssertEqual(result?.accepted?.days, [day])
        let adopted = try await engine.store.metadata("usage_summary_adopted")
        XCTAssertEqual(adopted, .string(workspace))
        await engine.store.close()
        let malformed = day.setting("tokens", .int(-1))
        let mismatch = try parts(summary, number: 2, payloads: [malformed], previous: published.0, retained: published.1,
                                 pin: pin, identity: identity)
        try await apply(mismatch, store: engine.store, pin: pin, sequence: 2) { try receiver.decrypt($0) }
        let held = try await SyncViewer(engine: engine).usageSummary()
        XCTAssertEqual(held?.status, .updating)
        XCTAssertEqual(held?.accepted?.days, [day])
        let routes = await relay.routes
        XCTAssertTrue(routes.isEmpty)
        try await engine.store.leaveWorkspace()
        let afterLeave = try await engine.store.acceptedUsageSummary(workspace: workspace)
        let adoptionAfterLeave = try await engine.store.metadata("usage_summary_adopted")
        XCTAssertNil(afterLeave)
        XCTAssertNil(adoptionAfterLeave)
    }

    func testEffectiveRejectSurvivesOtherBindConflictAndWithdrawal() throws {
        let h = UPF.at("2026-12-20T12")
        let marker = UsageSummaryInput.Marker(via: UPF.producer, hour: h - 3600)
        let devices = [UPF.full(UPF.macA), UPF.writer(UPF.w1, marker: marker), UPF.writer(UPF.w2, marker: marker),
                       UPF.writer(UPF.w3, marker: marker)]
        let rejects = UPF.handoff(writer: UPF.w3, hour: h, binding: "reject")
        let otherBinds = [UPF.handoff(writer: UPF.w1, hour: h), UPF.handoff(writer: UPF.w2, hour: h)]
        let events = [UPF.w3: [UPF.event(UPF.w3, id: "before", t: h - 1, tokens: 5, cost: 5),
                              UPF.event(UPF.w3, id: "after", t: h + 1, tokens: 9, cost: 9)]]
        for sharing in [true, false] {
            let decisions = [rejects] + (sharing ? otherBinds : [])
            let input = UPF.input(devices: devices, writers: events, subjects: [UPF.revision(sharing: sharing)],
                                  handoffs: decisions)
            let result = try UsageProjection.run(input).get()
            let reference = UsageReconciler.reconcile(input)
            XCTAssertEqual(result.states.first { $0.subject == UPF.w3 }?.link, "rejected")
            XCTAssertEqual(reference.states.first { $0.subject == UPF.w3 }?.link, "rejected")
            XCTAssertEqual(result.days.first { $0.subject == UPF.w3 }?.tokens, 9)
            XCTAssertEqual(reference.days.first { $0.subject == UPF.w3 }?.tokens, 9)
        }
    }

    func testUnreadableAdoptedSubjectRootStaysPinnedAcrossPublications() throws {
        let root = UPF.revision()
        let pinned = UsageSummaryState.Revision(number: root.revision, digest: root.digest)
        var input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
            feeds: [UPF.feed([UPF.fact("competing-root", t: UPF.now - 1, input: 9)], importer: UPF.macB)],
            subjects: [UPF.revision(owner: UPF.macB)],
            reference: .init(states: [.init(subject: root.subject, revision: pinned, requestDetail: "none")]))
        for _ in 0..<2 {
            let projected = try UsageProjection.run(input).get()
            let reconciled = UsageReconciler.reconcile(input)
            XCTAssertTrue(projected.days.isEmpty)
            XCTAssertTrue(reconciled.days.isEmpty)
            XCTAssertEqual(projected.states.first?.historyReason, "sharing_paused")
            XCTAssertEqual(reconciled.states.first?.historyReason, "sharing_paused")
            XCTAssertEqual(projected.states.first?.revision, pinned)
            XCTAssertEqual(reconciled.states.first?.revision, pinned)
            input.reference = .init(states: projected.states)
        }
    }

    func testDisabledPublicationDoesNotRegisterGrantOrWrite() async throws {
        let (pin, identity, _) = try roster(["device", "usage"])
        let relay = CommitRelay()
        let engine = try await configured(pin, identity: identity, as: owner, relay: relay)
        let result = try await SyncViewer(engine: engine).usageSummary()
        XCTAssertNil(result)
        XCTAssertFalse(DeviceSyncEngine.currentCollections.contains(summary))
        XCTAssertEqual(SyncJoinRole.viewerGrants[summary], .read)
        let latest = await engine.context?.pin?.latest
        let routes = await relay.routes
        XCTAssertNil(latest?.collections[summary])
        XCTAssertEqual(latest?.version, 1)
        XCTAssertTrue(routes.isEmpty)
    }
}
