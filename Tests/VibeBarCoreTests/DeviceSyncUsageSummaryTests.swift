import CryptoKit
import Darwin
import Foundation
import Synchronization
import XCTest
import zlib
@testable import VibeBarCore

private actor CommitRelay {
    enum Outcome { case storage, empty507, other507, timeout, accepted }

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
        case .storage: return .init(status: 507, body: Data(#"{"error":"storage_pressure"}"#.utf8))
        case .empty507: return .init(status: 507, body: Data())
        case .other507: return .init(status: 507, body: Data(#"{"error":"other"}"#.utf8))
        case .timeout: throw URLError(.timedOut)
        case .accepted:
            let head = try SyncHead(XCTUnwrap(SyncJSON.parse(body)["head"]))
            let receipt = SyncJSON.object(["head": .int(head.number), "hash": .string(head.checkpoint.hash),
                                           "duplicate": .bool(false)])
            return try .init(status: 200, body: receipt.encoded())
        }
    }
}

final class DeviceSyncUsageSummaryTests: XCTestCase, @unchecked Sendable {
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

    private func roster(_ names: Set<String>, includeReader: Bool = false, readerKind: SyncDeviceKind = .source) throws -> (SyncRosterPin, SyncIdentity, SyncIdentity?) {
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
            .setting("devices", .array([first, entry(reader, kind: readerKind, identity: viewer)])), by: identity.signing)
        _ = try pin.observe(next.wire)
        return (pin, identity, viewer)
    }

    private func configured(_ pin: SyncRosterPin, identity: SyncIdentity, as device: String,
                            relay: CommitRelay, extras: SyncStore.Extras = .init(),
                            loopback: Bool = false, vault: DeviceSyncTestVault = DeviceSyncTestVault(),
                            disabled: @escaping @Sendable () -> Bool = { false }) async throws -> DeviceSyncEngine {
        let store = SyncStore(directory: try root(), extras: extras)
        let engine = DeviceSyncEngine(store: store, vault: SyncIdentityStore(backend: vault.backend),
                                      allowLoopback: loopback, attempts: 1, transport: { try await relay.send($0) }, disabled: disabled)
        let config = try DeviceSyncEngine.Configuration(account: UUID().uuidString.lowercased(), workspace: workspace,
            device: device, origin: SyncRelayOrigin(loopback ? "http://127.0.0.1:8765" : "https://relay.example.com",
                                                   allowLoopback: loopback), kind: device == owner ? .full : .source,
            phase: .member, genesis: pin.genesis)
        var context = try await engine.configure(config, identity: identity)
        for roster in pin.history.values { try await store.persist(roster) }
        context.pin = pin
        try await engine.saveIdentity(context)
        return engine
    }

    private func parts(_ collection: String, number: Int64, payloads: [SyncJSON],
                       previous: SyncHead? = nil, retained: [SyncRecord] = [], complete: Bool = true, base: Int64 = 0,
                       pin: SyncRosterPin, identity: SyncIdentity, publishingOwner: String? = nil) throws -> (SyncHead, [SyncRecord]) {
        let owner = publishingOwner ?? self.owner
        let roster = try XCTUnwrap(pin.latest)
        let scope = SyncScope(workspace: workspace, collection: collection, owner: owner)
        let records = try payloads.map { payload in
            let id = try XCTUnwrap(payload["id"]?.text)
            let header = scope.fields.merging(.object(["head": .int(number), "generation": .int(1),
                "key": .string(try SyncCrypto.recordKey(identity.recordSecret, id)), "deleted": .bool(false)]))
            let raw = try payload.encoded()
            if collection == summary && raw.count > SyncCollection.usageDayPayloadLimit {
                let key = try XCTUnwrap(header["key"]?.text)
                let info = SyncCrypto.fields(.text(SyncCrypto.label + "record"), .text(workspace), .text(collection),
                    .number(1), .text(owner), .text(key), .number(UInt64(number)))
                var length = compressBound(uLong(raw.count))
                var compressed = Data(count: Int(length))
                let status = compressed.withUnsafeMutableBytes { output in
                    raw.withUnsafeBytes { input in
                        compress2(output.bindMemory(to: Bytef.self).baseAddress, &length,
                                  input.bindMemory(to: Bytef.self).baseAddress, uLong(raw.count), Z_DEFAULT_COMPRESSION)
                    }
                }
                XCTAssertEqual(status, Z_OK)
                let sealed = try SyncCrypto.seal(roster.collections[collection]?.last, info: info,
                    aad: header.encoded(), plaintext: Data([1]) + compressed.prefix(Int(length)))
                return try SyncRecord(header.merging(sealed))
            }
            return try SyncRecord.make(header, recipient: roster.collections[collection]?.last, payload: payload)
        }
        let replaced = Set(records.map(\.key))
        let digest = try SyncRecordState.digest(retained.filter { !replaced.contains($0.key) } + records)
        let unsigned = scope.fields.merging(.object([
            "head": .int(number), "base": .int(base), "previous": previous.map { .string($0.checkpoint.hash) } ?? .null,
            "complete": .bool(complete), "count": .int(Int64(digest.count)), "digest": .string(SyncCrypto.b64(digest.digest)),
            "roster": .int(roster.version), "roster_hash": .string(roster.hash)
        ]))
        let head = try SyncHead(unsigned.setting("signature", SyncCrypto.sign(identity.signing, label: SyncHead.label, object: unsigned)))
        return (head, records)
    }

    private func apply(_ batch: (SyncHead, [SyncRecord]), store: SyncStore, pin: SyncRosterPin,
                       sequence: Int64, as device: String? = nil, decode: @Sendable (SyncRecord) throws -> SyncJSON?) async throws {
        let entries: [(String, SyncJSON)] = [("head", batch.0.wire)] + batch.1.map { ("record", $0.wire) }
        let changes = entries.enumerated().map { ordinal, entry in
            SyncJSON.object(["type": .string(entry.0), "object": entry.1, "sequence": .int(sequence), "ordinal": .int(Int64(ordinal))])
        }
        let feed = try SyncFeedPage(.object(["changes": .array(changes), "next_after": .string(String(sequence)), "drained": .bool(true)]))
        _ = try await store.apply(feed, workspace: workspace, device: device ?? reader, pin: pin, floors: [:], decode: decode)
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

    /// A new read grant replays the feed from the start.
    func testAReplayedFeedDecodesOnlyWhatChanged() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let store = SyncStore(directory: try root())
        let decoded = Mutex(0)
        let decode: @Sendable (SyncRecord) throws -> SyncJSON? = { record in
            decoded.withLock { $0 += 1 }
            return try receiver.decrypt(record)
        }
        func hour(_ index: Int, events: Int = 0) -> SyncJSON {
            usageHour.setting("id", .string("-/codex/2030-01-02T03/\(index)")).setting("parser", .int(Int64(events + 1)))
        }
        let first = try parts("usage", number: 1, payloads: (0..<200).map { hour($0) }, pin: pin, identity: identity)
        try await apply(first, store: store, pin: pin, sequence: 1, decode: decode)
        XCTAssertEqual(decoded.withLock { $0 }, 200)
        let before = try await store.visible(owner: owner, collection: "usage")
        XCTAssertEqual(before.count, 200)

        try await apply(first, store: store, pin: pin, sequence: 1, decode: decode)
        XCTAssertEqual(decoded.withLock { $0 }, 200, "nothing changed")
        let again = try await store.visible(owner: owner, collection: "usage")
        XCTAssertEqual(again, before)

        // The replay goes on into a head this Mac has not seen.
        let second = try parts("usage", number: 2, payloads: [hour(7, events: 1)], previous: first.0,
                               retained: first.1, pin: pin, identity: identity)
        let kept = first.1.filter { $0.key != second.1[0].key }
        try await apply((second.0, kept + second.1), store: store, pin: pin, sequence: 2, decode: decode)
        XCTAssertEqual(decoded.withLock { $0 }, 201)
        let head = try await store.head(second.0.scope, phase: .visible)
        XCTAssertEqual(head?.checkpoint, second.0.checkpoint)
        let after = try await store.visible(owner: owner, collection: "usage")
        XCTAssertEqual(after.count, 200)
        XCTAssertTrue(after.contains(hour(7, events: 1)))
        XCTAssertFalse(after.contains(hour(7)))

        // A record whose bytes differ is read again, and still refused when
        // the signed head does not cover it.
        let other = try parts("usage", number: 2, payloads: [hour(8, events: 9)], previous: first.0, pin: pin, identity: identity)
        try await apply((second.0, other.1), store: store, pin: pin, sequence: 3, decode: decode)
        let refused = try await store.visible(owner: owner, collection: "usage")
        XCTAssertEqual(refused, after)
        XCTAssertEqual(decoded.withLock { $0 }, 201)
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
        let markBeforeDecode = try await store.usageSummaryReadMark()
        let changed = try await store.rereadUnreadable(local: reader) { try receiver.decrypt($0) }
        XCTAssertEqual(changed, ["usage", summary])
        let markAfterDecode = try await store.usageSummaryReadMark()
        XCTAssertEqual(markBeforeDecode.visibleUsage, markAfterDecode.visibleUsage)
        XCTAssertEqual(markBeforeDecode.visibleSummary, markAfterDecode.visibleSummary)
        XCTAssertNotEqual(markBeforeDecode, markAfterDecode)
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
        let engine = try await configured(pin, identity: identity, as: owner, relay: relay, loopback: true)
        let hour = try fixture("usage_legacy_hour")
        let id = try XCTUnwrap(hour["id"]?.text)
        let ownID = try XCTUnwrap(usageHour["id"]?.text)
        let own = SyncMutation(identifier: ownID, payload: usageHour)
        let forward = SyncMutation(identifier: id, payload: hour)
        do {
            try await submitLegacyWireFixture(engine, changes: [own, forward])
            XCTFail("Expected storage pressure")
        } catch { XCTAssertEqual(error as? SyncRelayError, .storagePressure) }
        let refused = try await engine.store.pending("usage")
        XCTAssertTrue(refused.isEmpty)
        try await engine.submit(collection: "usage", changes: [own])
        do {
            try await submitLegacyWireFixture(engine, changes: [forward])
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
                [.init(identifier: "v1/wrong", payload: hour)], reset: false, complete: true), authorizeUsageAuthority: .loopbackFixture)
            XCTFail("Expected invalid identifier")
        } catch { XCTAssertEqual((error as? SyncProtocolError)?.code, "invalid_identifier") }
    }

    func testSummaryReadAcceptsAndRetainsAcrossMismatchAndRelaunch() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let relay = CommitRelay()
        let engine = try await configured(pin, identity: receiver, as: reader, relay: relay, extras: SyncStore.macExtras)
        let claim = try fixture("usage_summary_authority")
        let day = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: "2030-01-02", tokens: 1).payload
        let state = try fixture("usage_summary_state")
        let manifest = try fixture("usage_summary_manifest").setting("day_count", .int(1)).setting("state_count", .int(1))
            .setting("summary_digest", .string(SyncUsageSummary.summaryDigest(days: [day], states: [state])))
        let published = try parts(summary, number: 1, payloads: [claim, day, state, manifest], pin: pin, identity: identity)
        try await apply(published, store: engine.store, pin: pin, sequence: 1) { try receiver.decrypt($0) }
        let result = try await SyncViewer(engine: engine).debugUsageSummary()
        XCTAssertEqual(result?.status, .current)
        XCTAssertEqual(result?.accepted?.days, [day])
        let adopted = try await engine.store.metadata("usage_summary_adopted")
        XCTAssertEqual(adopted, .string(workspace))
        let acceptedBytes = try result?.accepted?.payload.encoded()
        try await engine.store.invalidateUsageIndexForTesting()
        await engine.store.close()
        let reopenedStore = await engine.store
        let offline = DeviceSyncEngine(store: reopenedStore, vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                       attempts: 1, transport: { try await relay.send($0) })
        let cached = try await SyncViewer(engine: offline).lastAcceptedUsageSummary()
        XCTAssertEqual(try cached?.payload.encoded(), acceptedBytes)
        let malformed = day.setting("tokens", .int(-1))
        let incomplete = manifest.setting("generated_at", .int(1_893_553_201))
        let mismatch = try parts(summary, number: 2, payloads: [malformed, incomplete],
                                 previous: published.0, retained: published.1, pin: pin, identity: identity)
        try await apply(mismatch, store: engine.store, pin: pin, sequence: 2) { try receiver.decrypt($0) }
        let held = try await SyncViewer(engine: engine).debugUsageSummary()
        XCTAssertEqual(held?.status, .updating)
        XCTAssertEqual(try held?.accepted?.payload.encoded(), acceptedBytes)
        let regressed = incomplete.setting("inputs", .array([]))
        let behind = try parts(summary, number: 3, payloads: [day, regressed], previous: mismatch.0,
                               retained: published.1 + mismatch.1, pin: pin, identity: identity)
        try await apply(behind, store: engine.store, pin: pin, sequence: 3) { try receiver.decrypt($0) }
        let rejected = try await SyncViewer(engine: engine).debugUsageSummary()
        XCTAssertEqual(rejected?.status, .behind)
        XCTAssertEqual(try rejected?.accepted?.payload.encoded(), acceptedBytes)
        let routes = await relay.routes
        XCTAssertTrue(routes.isEmpty)
        try await engine.store.leaveWorkspace()
        let afterLeave = try await engine.store.acceptedUsageSummary(workspace: workspace)
        let adoptionAfterLeave = try await engine.store.metadata("usage_summary_adopted")
        XCTAssertNil(afterLeave)
        XCTAssertNil(adoptionAfterLeave)
    }

    /// Exercises the actual split, compression and encrypted record codec.
    /// A synthetic regression sample, never a hosted-capacity sign-off.
    func testSyntheticEncryptedUsageFootprint() throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let hour = LegacyUsageForwarding.hour(UPF.now)
        let facts = (0..<1000).map { UPF.fact("fixture-\($0)", t: hour + Int64($0), input: Int64($0 + 1)) }
        let batches = try LegacyUsageForwarding.parts(facts, group: .init(tool: "codex", hour: hour),
            via: UPF.producer, subject: UPF.subject, budget: SyncUsagePublisher.partBudget)
        func bytes(_ collection: String, _ payload: SyncJSON, number: Int64 = 1, deleted: Bool = false) throws -> Int {
            let scope = SyncScope(workspace: workspace, collection: collection, owner: owner)
            let key = try SyncCrypto.recordKey(identity.recordSecret, XCTUnwrap(payload["id"]?.text))
            let header = scope.fields.merging(.object(["head": .int(number), "generation": .int(1),
                "key": .string(key), "deleted": .bool(deleted)]))
            let body = deleted ? SyncJSON.object([:]) : payload
            return try SyncRecord.make(header, recipient: pin.latest?.collections[collection]?.last, payload: body,
                                       compress: body.encoded().count > 48_000).bytes.count
        }
        let payloads = try batches.map { try XCTUnwrap($0.payload) }
        XCTAssertEqual(payloads.reduce(0) { $0 + ($1["facts"]?.items?.count ?? 0) }, 1000)
        let forwarded = try payloads.map { try bytes("usage", $0) }.reduce(0, +)
        let first = try XCTUnwrap(payloads.first)
        let replay = try bytes("usage", first, number: 2)
        let tombstone = try bytes("usage", first, number: 3, deleted: true)
        let group = try bytes(summary, UsageSummaryDay(scope: "group", subject: nil, tool: .codex,
            day: UPF.day, micros: 100, tokens: 100, ledgerTokens: 100).payload)
        let device = try bytes(summary, UsageSummaryDay(scope: "device", subject: owner, tool: .codex,
            day: UPF.day, micros: 100, tokens: 100, ledgerTokens: 100).payload)
        let manifest = try fixture("usage_summary_manifest").encoded().count
        let checkpoint = try fixture("usage_summary_checkpoint").encoded().count
        XCTAssertGreaterThan(forwarded, tombstone)
        XCTAssertGreaterThan(replay, tombstone)
        print("synthetic usage bytes forwarded1000=\(forwarded) rewrite=\(replay) tombstone=\(tombstone) group=\(group) device=\(device) manifestPlain=\(manifest) checkpointPlain=\(checkpoint)")
    }

    func testAdoptedReaderRetainsRecoveryLossBoundary() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(),
                                          extras: SyncStore.macExtras, loopback: true)
        let day = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: "2030-01-02",
                                  micros: 15, tokens: 7, ledgerTokens: 5).payload
        let claim = try fixture("usage_summary_authority")
        let manifest = try fixture("usage_summary_manifest").setting("inputs", .array([]))
            .setting("unrecoverable_through", .string("2029-01-01"))
            .setting("day_count", .int(1)).setting("state_count", .int(0))
            .setting("summary_digest", .string(SyncUsageSummary.summaryDigest(days: [day], states: [])))
        let batch = try parts(summary, number: 1, payloads: [claim, manifest, day], pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        let now = Date(timeIntervalSince1970: 1_893_600_000)
        let viewer = SyncViewer(engine: engine)
        let off = try await viewer.usageSummary()
        XCTAssertNil(off)
        let verified = try await viewer.debugUsageSummary()
        XCTAssertEqual(verified?.status, .current)
        let disabled = try await engine.readAdoptedUsage(verified, now: now, preferences: .default)
        XCTAssertNil(disabled)
        try await engine.bindSyntheticSummaryReader()
        let offline = try await engine.readAdoptedUsage(nil, now: now, preferences: .default)
        XCTAssertEqual(offline?.group.first?.ledgerTokens, 5)
        XCTAssertEqual(offline?.status, .updating)
        let current = try await engine.readAdoptedUsage(verified, now: now, preferences: .default)
        XCTAssertEqual(current?.group.first?.micros, 15)
        let adoption = try XCTUnwrap(current)
        for selection in [UsageDeviceSelection.all, .devices([owner])] {
            XCTAssertThrowsError(try adoption.rows(selection, local: owner, range: "2028-01-01"..."2029-01-01"))
            XCTAssertThrowsError(try adoption.rows(selection, local: owner, range: "2029-01-01"..."2030-01-02"))
        }
        XCTAssertEqual(try adoption.rows(.all, local: owner, range: "2029-01-02"..."2030-01-02").first?.tokens, 7)
        XCTAssertNil(adoption.contribution(now: now, calendar: .current).publishedTotal)
        XCTAssertEqual(try adoption.rows(.local, local: owner), [])
    }

    func testUncachedSelectionBetweenPeerIndexAndAdoption() async throws {
        let (pin, identity, other) = try roster(["device", "usage", summary], includeReader: true, readerKind: .full)
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(),
                                          extras: SyncStore.macExtras, loopback: true)
        let day = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: "2030-01-02",
                                  micros: 15, tokens: 7, ledgerTokens: 5).payload
        let claim = try fixture("usage_summary_authority")
        let manifest = try fixture("usage_summary_manifest").setting("inputs", .array([]))
            .setting("day_count", .int(1)).setting("state_count", .int(0))
            .setting("summary_digest", .string(SyncUsageSummary.summaryDigest(days: [day], states: [])))
        let batch = try parts(summary, number: 1, payloads: [claim, manifest, day], pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        let now = Date(timeIntervalSince1970: 1_893_600_000)
        let viewer = SyncViewer(engine: engine)
        let off = try await viewer.usageSummary()
        XCTAssertNil(off)
        let verified = try await viewer.debugUsageSummary()
        XCTAssertEqual(verified?.status, .current)
        let disabled = try await engine.readAdoptedUsage(verified, now: now, preferences: .default)
        XCTAssertNil(disabled)
        try await engine.bindSyntheticSummaryReader()
        let offline = try await engine.readAdoptedUsage(nil, now: now, preferences: .default)
        XCTAssertEqual(offline?.group.first?.ledgerTokens, 5)
        XCTAssertEqual(offline?.status, .updating)
        let current = try await engine.readAdoptedUsage(verified, now: now, preferences: .default)
        XCTAssertEqual(current?.group.first?.micros, 15)
        let peer = try XCTUnwrap(other)
        let incoming = try parts("usage", number: 1,
            payloads: [try XCTUnwrap(SyncCostAuthority.coverage.payload), costDay],
            pin: pin, identity: peer, publishingOwner: reader)
        try await apply(incoming, store: engine.store, pin: pin, sequence: 2, as: owner) { try identity.decrypt($0) }
        do {
            let during = try await engine.readAdoptedUsage(verified, now: now, preferences: .default, reusing: current)
            XCTAssertEqual(during?.group, current?.group)
        } catch { XCTFail("Published totals lost during index catch-up: \(error)") }
        _ = try await engine.indexVisibleUsage(identityBatch: nil, floors: [:], now: now, prepareAuthority: true)
        let old = try XCTUnwrap(current)
        let selection = UsageDeviceSelection.devices([owner, reader])
        do {
            _ = try await old.preparing(selection, local: owner)
            XCTFail("A stale generation read a newer peer head")
        } catch UsageAuthoritySnapshotError.changing {}
        let next = try await engine.readAdoptedUsage(verified, now: now, preferences: .default, reusing: old)
        let refreshed = try XCTUnwrap(next)
        let ready = try await refreshed.preparing(selection, local: owner)
        XCTAssertEqual(try ready.rows(selection, local: owner).first?.tokens, 1)
        let scope: Set<String> = [owner, reader]
        var prior = refreshed
        let source = try XCTUnwrap(refreshed.selection)
        prior.selection = .init(input: source.input, mark: source.mark, local: .init(
            usageGeneration: "prior", legacyGeneration: source.local.legacyGeneration,
            retentionStart: source.local.retentionStart, devices: source.local.devices))
        let cache = try XCTUnwrap(prior.selection?.cache)
        try cache.publish(.init(subjects: scope, days: [], expired: [], expiredTools: [:],
                                refreshAt: .now + .seconds(600)))
        cache.force() // The UI can run before adoption makes the rows stale.
        let forced = try await engine.readAdoptedUsage(verified, now: now, preferences: .default,
                                                       reusing: prior, force: true)
        let inherited = try XCTUnwrap(forced?.selection?.cache.lookup(scope))
        XCTAssertTrue(inherited.stale)
        XCTAssertLessThanOrEqual(inherited.refreshAt, .now)
    }

    func testAdoptedMacReaderKeepsTheGateAndLocalCacheSeparate() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(),
                                          extras: SyncStore.macExtras, loopback: true)
        let day = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: "2030-01-02",
                                  micros: 15, tokens: 7, ledgerTokens: 5).payload
        let claim = try fixture("usage_summary_authority")
        let manifest = try fixture("usage_summary_manifest").setting("inputs", .array([]))
            .setting("day_count", .int(1)).setting("state_count", .int(0))
            .setting("summary_digest", .string(SyncUsageSummary.summaryDigest(days: [day], states: [])))
        let batch = try parts(summary, number: 1, payloads: [claim, manifest, day], pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        let now = Date(timeIntervalSince1970: 1_893_600_000)
        let viewer = SyncViewer(engine: engine)
        let off = try await viewer.usageSummary()
        XCTAssertNil(off)
        let verified = try await viewer.debugUsageSummary()
        XCTAssertEqual(verified?.status, .current)
        let disabled = try await engine.readAdoptedUsage(verified, now: now, preferences: .default)
        XCTAssertNil(disabled)
        try await engine.bindSyntheticSummaryReader()
        let offline = try await engine.readAdoptedUsage(nil, now: now, preferences: .default)
        XCTAssertEqual(offline?.group.first?.ledgerTokens, 5)
        XCTAssertEqual(offline?.status, .updating)
        let current = try await engine.readAdoptedUsage(verified, now: now, preferences: .default)
        XCTAssertEqual(current?.group.first?.micros, 15)
        let again = try await engine.readAdoptedUsage(verified, now: now, preferences: .default, reusing: current)
        let cache = try XCTUnwrap(current?.selection?.cache)
        XCTAssertTrue(again?.selection?.cache === cache)
        var filtered = DeviceSyncPreferences.default
        filtered.excludedLegacyDevices = [owner]
        let forced = try await engine.readAdoptedUsage(verified, now: now, preferences: filtered, reusing: current, force: true)
        XCTAssertFalse(try XCTUnwrap(forced).unavailable)
        let firstFiltered = try await engine.readAdoptedUsage(verified, now: now, preferences: filtered)
        let runs = try XCTUnwrap(firstFiltered?.selection?.cache.runs.withLock { $0 })
        XCTAssertGreaterThan(runs, 0)
        let secondFiltered = try await engine.readAdoptedUsage(verified, now: now, preferences: filtered, reusing: firstFiltered)
        XCTAssertEqual(firstFiltered, secondFiltered)
        XCTAssertTrue(firstFiltered?.selection?.cache === secondFiltered?.selection?.cache)
        XCTAssertEqual(secondFiltered?.selection?.cache.runs.withLock { $0 }, runs)
        let later = try await engine.readAdoptedUsage(verified, now: now.addingTimeInterval(3600),
                                                       preferences: .default, reusing: current)
        let updated = try XCTUnwrap(later?.selection?.cache)
        XCTAssertTrue(updated === cache)
        let heartbeat = try parts("device", number: 1, payloads: [], pin: pin, identity: identity)
        try await apply(heartbeat, store: engine.store, pin: pin, sequence: 2, as: owner) { try identity.decrypt($0) }
        let afterBeat = try await engine.readAdoptedUsage(verified, now: now.addingTimeInterval(3600),
                                                         preferences: filtered, reusing: firstFiltered)
        XCTAssertEqual(afterBeat, firstFiltered)
        XCTAssertTrue(afterBeat?.selection?.cache === firstFiltered?.selection?.cache)
        XCTAssertEqual(afterBeat?.selection?.cache.runs.withLock { $0 }, runs)
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("Heartbeat")
        defer { try? FileManager.default.removeItem(at: root) }
        var scope = SyncUsageAttachment(url: root.appendingPathComponent("usage.sqlite3"), localDevice: owner,
                                        devices: [owner], adopted: firstFiltered, published: true)
        try await ledger.attachSyncedUsage(scope)
        let before = await ledger.publishedUsageRevision()
        scope.adopted = afterBeat
        try await ledger.attachSyncedUsage(scope)
        let after = await ledger.publishedUsageRevision()
        XCTAssertEqual(before, after)
        // An accepted result can survive loss of the separate metadata marker.
        try await engine.store.setMetadata("usage_summary_adopted", nil)
        let (attachment, _) = try await engine.indexVisibleUsage(identityBatch: nil, floors: [:], now: now,
                                                                  prepareAuthority: true)
        XCTAssertNotNil(attachment)
    }

    func testViewerRequiresVerifiedActiveOwnerAfterEmptyReset() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let relay = CommitRelay()
        let engine = try await configured(pin, identity: receiver, as: reader, relay: relay)
        let usage = try parts("usage", number: 1, payloads: [usageHour], pin: pin, identity: identity)
        try await apply(usage, store: engine.store, pin: pin, sequence: 1) { try receiver.decrypt($0) }
        let reset = try parts("usage", number: 2, payloads: [], previous: usage.0, base: 2, pin: pin, identity: identity)
        try await apply(reset, store: engine.store, pin: pin, sequence: 2) { try receiver.decrypt($0) }

        let claim = try fixture("usage_summary_authority")
        let manifest = try fixture("usage_summary_manifest").setting("day_count", .int(0)).setting("state_count", .int(0))
            .setting("summary_digest", .string(SyncUsageSummary.summaryDigest(days: [], states: [])))
            .setting("inputs", .array([]))
        let omitted = try parts(summary, number: 1, payloads: [claim, manifest], pin: pin, identity: identity)
        try await apply(omitted, store: engine.store, pin: pin, sequence: 3) { try receiver.decrypt($0) }
        let syncViewer = SyncViewer(engine: engine)
        let rejected = try await syncViewer.debugUsageSummary()
        XCTAssertEqual(rejected?.status, .behind)
        XCTAssertNil(rejected?.accepted)
        let inputs: SyncJSON = .array([.object(["owner": .string(owner), "head": .int(2),
                                                "head_hash": .string(reset.0.checkpoint.hash), "observed_through": .null])])
        let included = try parts(summary, number: 2, payloads: [manifest.setting("inputs", inputs)],
                                 previous: omitted.0, retained: omitted.1, pin: pin, identity: identity)
        try await apply(included, store: engine.store, pin: pin, sequence: 4) { try receiver.decrypt($0) }
        let accepted = try await syncViewer.debugUsageSummary()
        XCTAssertEqual(accepted?.status, .current)
        XCTAssertEqual(accepted?.accepted?.manifest.inputs.map(\.owner), [owner])
        let routes = await relay.routes
        XCTAssertTrue(routes.isEmpty)
    }

    func testViewerAdoptsDespiteHeartbeatDuringScan() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let engine = try await configured(pin, identity: receiver, as: reader, relay: CommitRelay())
        let claim = try fixture("usage_summary_authority")
        let manifest = try fixture("usage_summary_manifest").setting("day_count", .int(0)).setting("state_count", .int(0))
            .setting("summary_digest", .string(SyncUsageSummary.summaryDigest(days: [], states: [])))
        let published = try parts(summary, number: 1, payloads: [claim, manifest], pin: pin, identity: identity)
        try await apply(published, store: engine.store, pin: pin, sequence: 1) { try receiver.decrypt($0) }
        let heartbeat = try parts("device", number: 1, payloads: [], pin: pin, identity: identity)
        let snapshot = try await SyncViewer(engine: engine).debugUsageSummary(afterScan: {
            try await self.apply(heartbeat, store: engine.store, pin: pin, sequence: 2) { try receiver.decrypt($0) }
        })
        XCTAssertEqual(snapshot?.status, .current)
    }

    func testKilledWriterPreservesOldAdoptionBytes() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let engine = try await configured(pin, identity: receiver, as: reader, relay: CommitRelay())
        let claim = try fixture("usage_summary_authority")
        let manifest = try fixture("usage_summary_manifest").setting("day_count", .int(0)).setting("state_count", .int(0))
            .setting("summary_digest", .string(SyncUsageSummary.summaryDigest(days: [], states: [])))
        let published = try parts(summary, number: 1, payloads: [claim, manifest], pin: pin, identity: identity)
        try await apply(published, store: engine.store, pin: pin, sequence: 1) { try receiver.decrypt($0) }
        let reader = SyncViewer(engine: engine)
        let accepted = try await reader.debugUsageSummary()
        let old = try XCTUnwrap(accepted?.accepted?.payload.encoded())
        let updated = try XCTUnwrap(accepted?.accepted?.payload)
            .setting("manifest", manifest.setting("generated_at", .int(1_893_553_201)))
        let oldHex = old.map { String(format: "%02x", $0) }.joined()
        let hex = try updated.encoded().map { String(format: "%02x", $0) }.joined()
        let db = await engine.store.databaseURL
        await engine.store.close()

        let marker = try root().appendingPathComponent("uncommitted")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        child.arguments = ["-batch", "-bail", db.path]
        let input = Pipe()
        child.standardInput = input
        try child.run()
        defer {
            if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
        }
        let sql = """
            BEGIN IMMEDIATE;
            UPDATE usage_summary_accepted SET body=X'\(oldHex)';
            COMMIT;
            BEGIN IMMEDIATE;
            UPDATE usage_summary_accepted SET body=X'\(hex)';
            .shell /usr/bin/touch '\(marker.path)'

            """
        try input.fileHandleForWriting.write(contentsOf: Data(sql.utf8))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while child.isRunning && !FileManager.default.fileExists(atPath: marker.path) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(Darwin.kill(child.processIdentifier, SIGKILL), 0)
        child.waitUntilExit()
        let reopened = try await reader.lastAcceptedUsageSummary()
        XCTAssertEqual(try reopened?.payload.encoded(), old)
        let mark = try await engine.store.metadata("usage_summary_adopted")
        XCTAssertEqual(mark, .string(workspace))
    }

    func testAuthoritySnapshotRescansWhenOwnerHeadAdvancesAndSendsNoRequests() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let relay = CommitRelay()
        let engine = try await configured(pin, identity: identity, as: owner, relay: relay, extras: SyncStore.macExtras, loopback: true)
        let legacy = try fixture("usage_legacy_hour")
        let coverage = try fixture("usage_legacy_coverage")
        let old = try parts("usage", number: 1, payloads: [costDay, legacy, coverage], pin: pin, identity: identity)
        let oldFacts = try XCTUnwrap(legacy["facts"]?.items)
        let changedLegacy = legacy.setting("facts", .array(oldFacts.map { $0.setting("in", .int(103)) }))
        // The new facts fail the old coverage digest. The old trusted copy must survive.
        let new = try parts("usage", number: 2,
            payloads: [costDay.setting("tokens", .int(2)), changedLegacy, coverage],
            previous: old.0, retained: old.1, pin: pin, identity: identity)
        try await apply(old, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        try await indexUsage(engine)
        let initial = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""))
        XCTAssertEqual(initial.inputs.first?.hash, old.0.checkpoint.hash)
        XCTAssertEqual(initial.metadata.full[owner]?.costDays.first?.tokens, 1)
        let snapshot = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""),
            afterControls: {
                let head = try await engine.store.head(old.0.scope, phase: .visible)
                guard head?.number == old.0.number else { return }
                try await self.apply(new, store: engine.store, pin: pin, sequence: 2, as: self.owner) { try identity.decrypt($0) }
                do {
                    _ = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""))
                    XCTFail("A new head must wait for the index")
                } catch let error as UsageAuthoritySnapshotError {
                    XCTAssertEqual(error, .indexBehind(owner: self.owner, collection: SyncCollection.usage))
                }
                try await self.indexUsage(engine)
            })
        XCTAssertEqual(snapshot.inputs.first?.number, 2)
        XCTAssertEqual(snapshot.inputs.first?.hash, new.0.checkpoint.hash)
        XCTAssertEqual(snapshot.metadata.full[owner]?.costDays.first?.tokens, 2)
        let materialized = try await snapshot.materialize()
        XCTAssertEqual(materialized.full[owner]?.costDays.first?.tokens, 2)
        let feed = try XCTUnwrap(materialized.legacyFeeds.first)
        XCTAssertEqual(feed.headHash, new.0.checkpoint.hash)
        let trusted = try await snapshot.facts.trustedCoverage(owner: owner, before: 2)
        let trustedHead = try XCTUnwrap(trusted.first)
        let trustedPage = try await snapshot.facts.trustedPage(owner: owner, subject: trustedHead.subject, head: trustedHead.head)
        XCTAssertEqual(trustedPage.facts.map(\.input), [100, 100])
        XCTAssertFalse(SyncUsageSummary.coverageMatches(try XCTUnwrap(feed.coverage), facts: feed.facts))
        let oldFeed = try XCTUnwrap(initial.metadata.legacyFeeds.first)
        let stillPinned = try await initial.facts.legacyPage(owner: owner, subject: oldFeed.subject, via: oldFeed.via)
        XCTAssertEqual(stillPinned.facts.map(\.lid), feed.facts.map(\.lid))
        XCTAssertEqual(stillPinned.facts.map(\.input), [100, 100])
        XCTAssertEqual(feed.facts.map(\.input), [103, 103])
        await initial.close()
        await snapshot.close()
        let requests = await relay.routes
        XCTAssertTrue(requests.isEmpty)
    }

    func testAuthorityReferenceKeepsAdoptedRevisionAlongsideCallerStates() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        let claim = try fixture("usage_summary_authority")
        let state = try fixture("usage_summary_state")
        let adopted = try SyncUsageSummary.state(state)
        let manifest = try fixture("usage_summary_manifest").setting("day_count", .int(0)).setting("state_count", .int(1))
            .setting("summary_digest", .string(SyncUsageSummary.summaryDigest(days: [], states: [state])))
        let published = try parts(summary, number: 1, payloads: [claim, state, manifest], pin: pin, identity: identity)
        try await apply(published, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        let result = try await SyncViewer(engine: engine).debugUsageSummary()
        XCTAssertEqual(result?.status, .current)
        var conflicting = adopted
        conflicting.revision = nil
        let other = UsageSummaryState(subject: reader, requestDetail: "none")
        let snapshot = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""),
                                                               reference: .init(states: [conflicting, other]))
        let input = try await snapshot.materialize()
        XCTAssertEqual(input.reference.states.first { $0.subject == adopted.subject }?.revision, adopted.revision)
        XCTAssertTrue(input.reference.states.contains(other))
        await snapshot.close()
    }

    func testAuthoritySnapshotReportsContinuouslyChangingInput() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        do {
            _ = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""),
                afterControls: {
                    try await engine.store.setMetadata("payload_reader", .string(UUID().uuidString))
                })
            XCTFail("Expected a retryable snapshot failure")
        } catch let error as UsageAuthoritySnapshotError {
            XCTAssertEqual(error, .changing)
        }
    }

    func testSnapshotRejectsUndrainedRevocationInBothCollections() async throws {
        let names = Set(["device", "usage", summary])
        var (pin, identity, peer) = try roster(names, includeReader: true)
        let peerIdentity = try XCTUnwrap(peer)
        let latest = try XCTUnwrap(pin.latest)
        let oldUsage = try parts("usage", number: 1, payloads: [], complete: false,
                                 pin: pin, identity: peerIdentity, publishingOwner: reader).0
        let finalUsage = try parts("usage", number: 2, payloads: [], previous: oldUsage, complete: false,
                                   pin: pin, identity: peerIdentity, publishingOwner: reader).0
        let finalSummary = try parts(summary, number: 1, payloads: [], complete: false,
                                     pin: pin, identity: peerIdentity, publishingOwner: reader).0
        let revoked = try XCTUnwrap(latest.devices[reader]).wire.setting("status", .string("revoked"))
            .setting("last", SyncCheckpoint.encode(["usage": finalUsage.checkpoint, summary: finalSummary.checkpoint]))
        let rings = try DeviceSyncEngine.rotatedRings(names: names, old: latest, identity: &identity)
        let next = try SyncRoster.signed(DeviceSyncEngine.successor(latest, signer: owner)
            .setting("collections", .array(rings))
            .setting("devices", .array([try XCTUnwrap(latest.devices[owner]).wire, revoked])), by: identity.signing)
        _ = try pin.observe(next.wire)
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        func expectBlock(_ collection: String) async throws {
            do {
                _ = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""))
                XCTFail("Expected the revoked owner to block capture")
            } catch let error as UsageAuthoritySnapshotError {
                XCTAssertEqual(error, .revokedOwnerNotDrained(owner: reader, collection: collection))
            }
        }
        try await expectBlock("usage")
        for state in ["conflict", "incomplete"] {
            try await engine.store.seedSnapshotStreamForTesting(oldUsage, state: state)
            try await expectBlock("usage")
        }
        try await engine.store.seedSnapshotStreamForTesting(finalUsage, state: "incomplete")
        try await expectBlock(summary)
        try await engine.store.seedSnapshotStreamForTesting(finalSummary, state: "incomplete")
        let snapshot = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""))
        XCTAssertTrue(snapshot.inputs.isEmpty)
        XCTAssertTrue(snapshot.controls.unavailableSummaryOwners.contains(reader))
        await snapshot.close()
    }

    func testSingleDeviceSnapshotReplaysMissingIndexAndClosesOnLeave() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let vault = DeviceSyncTestVault()
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras, vault: vault)
        let batch = try parts("usage", number: 1, payloads: [costDay], pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        _ = try await engine.indexVisibleUsage(identityBatch: nil, floors: [:], now: Date(timeIntervalSince1970: 1), prepareAuthority: true)
        let emptyDevice = try parts("device", number: 1, payloads: [], pin: pin, identity: identity)
        try await apply(emptyDevice, store: engine.store, pin: pin, sequence: 2, as: owner) { try identity.decrypt($0) }
        let original = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""))
        XCTAssertEqual(original.metadata.full[owner]?.costDays.first?.tokens, 1)
        try await engine.store.dropCostDayIndexForTesting()
        await engine.store.close()
        _ = try await engine.indexVisibleUsage(identityBatch: nil, floors: [:], now: Date(timeIntervalSince1970: 1), prepareAuthority: true)
        let replayed = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""))
        XCTAssertEqual(replayed.metadata.full[owner]?.costDays.first?.tokens, 1)
        XCTAssertEqual(replayed.metadata.retentionStart, -400 * 86_400)
        XCTAssertEqual(replayed.metadata.devices.first?.deviceHeadVerified, false)
        XCTAssertFalse(vault.accounts.isEmpty)
        let result = try await engine.leave()
        XCTAssertTrue(vault.accounts.isEmpty)
        guard case .completed = result else { return XCTFail("Expected local identity removal") }
        do {
            _ = try await replayed.facts.eventPage(owner: owner)
            XCTFail("A retired snapshot exposed its database")
        } catch let error as UsageAuthoritySnapshotError {
            XCTAssertEqual(error, .closed)
        }
    }

    func testReplayRebuildsEachUsageDerivedTableInIsolation() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        let cursor = SyncLedgerTokenDay(tool: .cursor, day: "2030-01-02", tokens: 5, previousUTC: 2, nextUTC: 1)
        let event = SyncJSON.object(["id": .null, "t": .int(1_893_553_201), "m": .string("gpt-5.5"),
                                      "s": .string("test"), "in": .int(20), "out": .int(5),
                                      "cr": .int(0), "cw": .int(0), "cw1h": .int(0)])
        let legacyDay = SyncJSON.object(["schema": .int(1), "kind": .string("usage_legacy"),
            "id": .string("legacy/codex/2030-01-02"), "harness": .string("codex"), "day": .string("2030-01-02"),
            "totals": .object(["requests": .int(1), "in": .int(2), "out": .int(0), "cr": .int(0), "cw": .int(0),
                               "cw1h": .int(0), "cost": .int(0), "unpriced": .int(0), "failed": .int(0)])])
        let legacyPart = try fixture("usage_legacy_hour")
        let rejected = legacyPart.setting("id", .string(try XCTUnwrap(legacyPart["id"]?.text) + "-bad"))
            .setting("facts", .array([]))
        let fixturePayloads = [try XCTUnwrap(SyncTokenAuthority.record(cursor, early: false).payload),
                               try XCTUnwrap(SyncTokenAuthority.coverage.payload),
                               try XCTUnwrap(SyncCostAuthority.coverage.payload), try XCTUnwrap(SyncUsage.coverage.payload),
                               costDay, legacyDay, legacyPart, rejected, try fixture("usage_legacy_coverage"),
                               usageHour.setting("events", .array([event]))]
        let batch = try parts("usage", number: 1, payloads: fixturePayloads, pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) {
            try identity.decrypt($0, preserveLegacyRejection: true)
        }
        let controls = try parts(summary, number: 1,
                                 payloads: [try fixture("usage_summary_subject"), try fixture("usage_summary_handoff")],
                                 pin: pin, identity: identity)
        try await apply(controls, store: engine.store, pin: pin, sequence: 2, as: owner) { try identity.decrypt($0) }
        let device = SyncJSON.object(["id": .string("device"), "name": .string("Fixture"), "platform": .string("mac"),
            "app_version": .string("1"), "time_zone": .string("UTC"), "sources": .object([:]),
            "roster": .int(1), "sleep": .bool(false), "interval": .int(60), "heads": .object([:]),
            "replaces": .object(["via": .string("fixture"), "hour": .string("2030-01-02T03:00:00Z")])])
        let heartbeat = try parts("device", number: 1, payloads: [device], pin: pin, identity: identity)
        try await apply(heartbeat, store: engine.store, pin: pin, sequence: 3, as: owner) { try identity.decrypt($0) }
        let now = Date(timeIntervalSince1970: 1)
        let local = [SyncLocalUsageID(id: "test", tool: .codex, timestamp: 1)]
        _ = try await engine.indexVisibleUsage(identityBatch: local, floors: [:], now: now, prepareAuthority: true)
        let tables = ["usage_index_heads", "usage_remote_events", "usage_remote_slots", "usage_legacy",
                      "usage_coverage", "usage_cost_coverage", "usage_cost_days", "usage_token_days",
                      "usage_token_coverage", "usage_cursor_utc", "usage_replacements", "usage_local_ids",
                      "usage_legacy_index_heads", "usage_legacy_facts", "usage_legacy_rejected_parts",
                      "usage_legacy_coverage", "usage_summary_subjects", "usage_summary_handoffs"]
        let baseline = try await engine.store.dumpDerivedRowsForTesting(tables)
        for table in tables where table != "usage_local_ids" {
            XCTAssertFalse(baseline[table]?.isEmpty ?? true, "Fixture must populate \(table)")
        }
        XCTAssertEqual(baseline["usage_cursor_utc"]?.count, 1)
        for table in tables {
            try await engine.store.damageUsageRowsForTesting("DROP TABLE \(table)")
            await engine.store.close()
            _ = try await engine.indexVisibleUsage(identityBatch: local, floors: [:], now: now, prepareAuthority: true)
            let rebuilt = try await engine.store.dumpDerivedRowsForTesting(tables)
            XCTAssertEqual(rebuilt, baseline, "After replacing \(table)")
        }
        // Published usage deliberately ignores the local identity batch.
        // Exercise this table separately while the local scanner is authoritative.
        let scanning = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        let unpublished = try parts("usage", number: 1, payloads: [costDay], pin: pin, identity: identity)
        try await apply(unpublished, store: scanning.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        _ = try await scanning.indexVisibleUsage(identityBatch: local, floors: [:], now: now, prepareAuthority: true)
        let ids = try await scanning.store.dumpDerivedRowsForTesting(["usage_local_ids"])
        XCTAssertEqual(ids["usage_local_ids"]?.count, 1)
        try await scanning.store.damageUsageRowsForTesting("DROP TABLE usage_local_ids")
        await scanning.store.close()
        _ = try await scanning.indexVisibleUsage(identityBatch: local, floors: [:], now: now, prepareAuthority: true)
        let restored = try await scanning.store.dumpDerivedRowsForTesting(["usage_local_ids"])
        XCTAssertEqual(restored, ids)
    }

    func testOutstandingReaderClosesWhenHostDisablesSync() async throws {
        let gate = TestUsageDisableGate()
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(),
                                          extras: SyncStore.macExtras, disabled: { gate.disabled })
        let batch = try parts("usage", number: 1, payloads: [costDay], pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        try await indexUsage(engine)
        let snapshot = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""))
        gate.disable()
        do {
            _ = try await snapshot.facts.eventPage(owner: owner)
            XCTFail("Disabled readers must close before paging")
        } catch let error as UsageAuthoritySnapshotError {
            XCTAssertEqual(error, .closed)
        }
    }

    func testSelectionCloseDuringElection() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        let batch = try parts("usage", number: 1, payloads: [costDay], pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        try await indexUsage(engine)
        let large = ProcessInfo.processInfo.environment["VIBEBAR_LARGE_CLOSE"] == "1"
        try await engine.store.insertBenchmarkUsageEvents(owner: owner, count: large ? 400_000 : 8200)
        let snapshot = try await engine.usageAuthoritySnapshot(now: 1893553200, pricing: .init(revision: "", digest: ""))
        let entered = expectation(description: "first batch")
        let task = Task.detached {
            var batches = 0
            try snapshot.facts.selectionStream().scan { _ in
                batches += 1
                if batches == 1 {
                    entered.fulfill()
                    Thread.sleep(forTimeInterval: 0.35)
                }
            }
        }
        await fulfillment(of: [entered], timeout: 3)
        let start = ContinuousClock.now
        await engine.store.closeUsageReadConnections()
        let elapsed = start.duration(to: .now)
        print("Selection close latency", elapsed)
        XCTAssertLessThan(elapsed, .milliseconds(150))
        do { try await task.value; XCTFail("closed scan finished") }
        catch { XCTAssertEqual((error as? SyncProtocolError)?.code, "usage_snapshot_closed") }

        let gate = TestUsageDisableGate()
        let connection = try await engine.store.openUsageReadConnection(disabled: { gate.disabled })
        let reader = UsageAuthorityFactReader(connection: connection, owners: [owner])
        var seen = 0
        XCTAssertThrowsError(try reader.selectionStream().scan { _ in
            seen += 1
            gate.disable()
        }) { XCTAssertEqual(($0 as? SyncProtocolError)?.code, "usage_snapshot_closed") }
        XCTAssertEqual(seen, 1)
    }

    func testSelectionStreamChecksBothSidesOfTheDirtyBoundary() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        let batch = try parts("usage", number: 1, payloads: [costDay], pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        try await indexUsage(engine)
        try await engine.store.insertBenchmarkUsageEvents(owner: owner, count: 4)
        try await engine.store.damageUsageRowsForTesting("""
            UPDATE usage_remote_events SET native_id='same', ts=ts+(position-1)*86400 WHERE position<=2
            """)
        let snapshot = try await engine.usageAuthoritySnapshot(now: 1893553200, pricing: .init(revision: "", digest: ""))
        let independent = try await snapshot.facts.independentSuffix(1893553300)
        XCTAssertFalse(independent)
        var events: [UsageSummaryInput.Event] = []
        try snapshot.facts.selectionStream().scan { events += $0 }
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events.compactMap(\.nativeID), ["same", "same"])
        var suffix = 0
        try snapshot.facts.selectionStream(from: 1893553300).scan { suffix += $0.count }
        XCTAssertEqual(suffix, 1)
        await snapshot.close()
    }

    func testDashboardPruningAdvancesAuthorityRetentionAtUnchangedHead() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary], includeReader: true)
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        let batch = try parts("usage", number: 1, payloads: [costDay], pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        try await indexUsage(engine)
        try await engine.store.insertBenchmarkUsageEvents(owner: owner, count: 2)
        let cutoff: Int64 = 1_893_556_800
        let now = Date(timeIntervalSince1970: TimeInterval(cutoff + 400 * 86_400))
        _ = try await engine.indexVisibleUsage(identityBatch: nil, floors: [:], now: now)
        let snapshot = try await engine.usageAuthoritySnapshot(now: Int64(now.timeIntervalSince1970),
                                                               pricing: .init(revision: "", digest: ""))
        let page = try await snapshot.facts.eventPage(owner: owner)
        XCTAssertTrue(page.events.isEmpty)
        XCTAssertEqual(snapshot.inputs.first?.number, 1)
        XCTAssertEqual(snapshot.metadata.retentionStart, cutoff)
        await snapshot.close()
    }

    func testBoundedPagesRejectMissingTrustedFactsAndMaterializeUnknownHistory() async throws {
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        let coverage = try fixture("usage_legacy_coverage")
        let subject = try XCTUnwrap(coverage["subject"]?.text)
        let via = try XCTUnwrap(coverage["via"]?.text)
        let legacy = try fixture("usage_legacy_hour")
        let fact = try XCTUnwrap(legacy["facts"]?.items?.first)
        let first = try parts("usage", number: 1, payloads: [], pin: pin, identity: identity)
        let batch = try parts("usage", number: 2, payloads: [usageHour, coverage], previous: first.0, pin: pin, identity: identity)
        try await apply(first, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        try await apply(batch, store: engine.store, pin: pin, sequence: 2, as: owner) { try identity.decrypt($0) }
        let controls = try parts(summary, number: 1, payloads: [try fixture("usage_summary_subject")],
                                 pin: pin, identity: identity)
        try await apply(controls, store: engine.store, pin: pin, sequence: 3, as: owner) { try identity.decrypt($0) }
        try await indexUsage(engine)
        try await engine.store.insertBenchmarkUsageEvents(owner: owner, count: 513)
        try await engine.store.insertBenchmarkLegacyFacts(owner: owner, coverage: coverage, fact: fact, count: 513)
        try await engine.store.seedTrustedPagesForTesting(owner: owner, coverage: coverage)
        await engine.store.close()
        let pricing = UPF.pricing
        let complete = try await engine.usageAuthoritySnapshot(now: 1, pricing: pricing)
        let e1 = try await complete.facts.eventPage(owner: owner)
        let e2 = try await complete.facts.eventPage(owner: owner, after: XCTUnwrap(e1.next))
        XCTAssertEqual([e1.events.count, e2.events.count], [512, 1])
        let l1 = try await complete.facts.legacyPage(owner: owner, subject: subject, via: via)
        let l2 = try await complete.facts.legacyPage(owner: owner, subject: subject, via: via, after: XCTUnwrap(l1.next))
        XCTAssertEqual([l1.facts.count, l2.facts.count], [512, 1])
        let intact = try await complete.materialize()
        XCTAssertEqual(intact.trusted.first?.facts.count, 513)
        await complete.close()
        let corruptions = [
            "UPDATE usage_legacy_trusted_facts SET fact=CAST(json_set(CAST(fact AS TEXT),'$.in',456) AS BLOB) WHERE ordinal=512",
            "DELETE FROM usage_legacy_trusted_facts WHERE ordinal=512",
            "DROP TABLE usage_legacy_trusted_facts"
        ]
        for (index, damage) in corruptions.enumerated() {
            try await engine.store.damageUsageRowsForTesting(damage)
            await engine.store.close()
            let snapshot = try await engine.usageAuthoritySnapshot(now: 1, pricing: pricing)
            do {
                let first = try await snapshot.facts.trustedPage(owner: owner, subject: subject, head: 1)
                if let cursor = first.next {
                    _ = try await snapshot.facts.trustedPage(owner: owner, subject: subject, head: 1, after: cursor)
                }
                XCTFail("A truncated trusted set must fail its terminal page")
            } catch let error as UsageAuthoritySnapshotError {
                XCTAssertEqual(error, .invalidTrustedHistory(owner: owner, subject: subject))
            }
            let input = try await snapshot.materialize()
            XCTAssertTrue(input.trusted.isEmpty)
            XCTAssertFalse(SyncUsageSummary.coverageMatches(try XCTUnwrap(input.legacyFeeds.first?.coverage),
                                                            facts: try XCTUnwrap(input.legacyFeeds.first?.facts)))
            let projected = try UsageProjection.run(input).get()
            XCTAssertEqual(projected.states.first { $0.subject == subject }?.history, "unknown")
            XCTAssertEqual(projected.states.first { $0.subject == subject }?.historyReason, "coverage_missing")
            await snapshot.close()
            if index == 0 {
                try await engine.store.damageUsageRowsForTesting("""
                    UPDATE usage_legacy_trusted_facts SET fact=(
                      SELECT fact FROM usage_legacy_facts ORDER BY lid DESC LIMIT 1
                    ) WHERE ordinal=512
                    """)
            }
        }
    }

    func testAssembleAuthoritySnapshotWith300000IndexedFacts() async throws {
        guard ProcessInfo.processInfo.environment["VIBEBAR_AUTHORITY_BENCHMARK"] == "1" else {
            throw XCTSkip("Set VIBEBAR_AUTHORITY_BENCHMARK=1 to measure materialization")
        }
        let (pin, identity, _) = try roster(["device", "usage", summary])
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        let legacy = try fixture("usage_legacy_hour")
        let coverage = try fixture("usage_legacy_coverage")
        let batch = try parts("usage", number: 1, payloads: [usageHour, coverage], pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        try await indexUsage(engine)
        try await engine.store.insertBenchmarkUsageEvents(owner: owner, count: 150_000)
        try await engine.store.insertBenchmarkLegacyFacts(owner: owner, coverage: coverage,
            fact: XCTUnwrap(legacy["facts"]?.items?.first), count: 150_000)
        let interval = AuthorityMemoryInterval()
        let baseline = interval.sample()
        let monitor = Task.detached {
            while !Task.isCancelled {
                _ = interval.sample()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let start = ContinuousClock.now
        let snapshot = try await engine.usageAuthoritySnapshot(now: 1, pricing: .init(revision: "", digest: ""))
        let input = try await snapshot.materialize()
        _ = interval.sample()
        monitor.cancel()
        await monitor.value
        await snapshot.close()
        XCTAssertEqual(input.full[owner]?.events.count, 150_000)
        XCTAssertEqual(input.legacyFeeds.first?.facts.count, 150_000)
        XCTAssertEqual(input.legacyFeeds.first?.facts.first?.json, .null)
        print("Authority materialize: \(ContinuousClock.now - start), RSS baseline=\(baseline), peak=\(interval.peak), increase=\(interval.peak - baseline) bytes")

    }

    private func indexUsage(_ engine: DeviceSyncEngine) async throws {
        _ = try await engine.store.updateUsageIndex(local: owner, devices: [owner: .full],
            identityBatch: nil, floors: [:], now: Date(timeIntervalSince1970: 1), recordAuthorityRetention: true)
        _ = try await engine.store.legacyUsageIndex(usageOwners: [owner], summaryOwners: [], readHistory: false)
    }

    func testAdoptionRollsBackResultOnInterruptedTransaction() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let engine = try await configured(pin, identity: receiver, as: reader, relay: CommitRelay())
        let claim = try fixture("usage_summary_authority")
        let day = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: "2030-01-02", tokens: 1).payload
        let manifest = try fixture("usage_summary_manifest").setting("day_count", .int(1)).setting("state_count", .int(0))
            .setting("summary_digest", .string(SyncUsageSummary.summaryDigest(days: [day], states: [])))
        let published = try parts(summary, number: 1, payloads: [claim, day, manifest], pin: pin, identity: identity)
        try await apply(published, store: engine.store, pin: pin, sequence: 1) { try receiver.decrypt($0) }
        let viewerReader = SyncViewer(engine: engine)
        try await engine.store.interruptUsageSummaryAdoptionForTesting()
        do {
            _ = try await viewerReader.debugUsageSummary()
            XCTFail("Expected the write of the adoption mark to abort")
        } catch let error as SyncStoreError {
            guard case .sqlite = error else { throw error }
        }
        await engine.store.close()
        let before = try await viewerReader.lastAcceptedUsageSummary()
        let mark = try await engine.store.metadata("usage_summary_adopted")
        XCTAssertNil(before)
        XCTAssertNil(mark)
        let after = try await viewerReader.debugUsageSummary()
        XCTAssertEqual(after?.accepted?.days, [day])
        let committedMark = try await engine.store.metadata("usage_summary_adopted")
        XCTAssertEqual(committedMark, .string(workspace))
    }

    func testProjectorStateIsolatedByClaimAndSurvivesDerivedIndexRebuild() async throws {
        let store = SyncStore(directory: try root(), extras: SyncStore.macExtras)
        try await store.setMetadata("configuration", .object(["workspace": .string(workspace), "device": .string(owner)]))
        let first = try SyncUsageSummary.Claim(fixture("usage_summary_authority"), owner: owner)
        let firstKey = UsageProjectorRunKey(workspace: workspace, device: owner, claimDigest: first.digest)
        let next = try SyncUsageSummary.digest("test", .object(["epoch": .int(3)]))
        let nextKey = UsageProjectorRunKey(workspace: workspace, device: owner, claimDigest: next)
        let state = UsageProjectorRunState(
            fingerprints: ["frozen-day": .init(writers: [owner], scope: "scope")],
            scopeSnapshots: ["scope": [owner]],
            inheritance: .unrecoverable,
            unrecoverableThrough: "2025-01-01")
        try await store.saveUsageProjectorRunState(state, for: firstKey)
        let head = try SyncUsageSummary.InputHead(.object(["owner": .string(owner), "head": .int(1),
            "head_hash": .string(next), "observed_through": .int(100)]), manifest: true)
        let publication = UsageProjectorPublication(inputs: [head], summaryDigest: first.digest, configurationDigest: next)
        try await store.saveUsageProjectorPublication(publication, for: firstKey)
        try await store.acknowledgeUsageProjectorRecords(["day/1": next, "state/1": first.digest],
                                                        publication: publication, for: firstKey)
        let other = try await store.usageProjectorRunState(for: nextKey)
        XCTAssertNil(other)
        try await store.saveUsageProjectorRunState(.init(inheritance: .inherited), for: nextKey)
        try await store.invalidateUsageIndexForTesting()
        await store.close()
        let restored = try await store.usageProjectorRunState(for: firstKey)
        let second = try await store.usageProjectorRunState(for: nextKey)
        XCTAssertEqual(restored, state)
        let progress = try await store.usageProjectorPublication(for: firstKey)
        XCTAssertEqual(progress?.inputs, [head])
        XCTAssertEqual(progress?.acknowledgedRecords, ["day/1": next, "state/1": first.digest])
        let replacement = UsageProjectorPublication(inputs: [], summaryDigest: next, configurationDigest: next)
        try await store.saveUsageProjectorPublication(replacement, for: firstKey)
        let replanned = try await store.usageProjectorPublication(for: firstKey)
        XCTAssertEqual(replanned?.acknowledgedRecords, progress?.acknowledgedRecords)
        try await store.acknowledgeUsageProjectorRecords([:], removedRecordIDs: ["day/1"],
                                                        publication: replacement, for: firstKey)
        let afterDeletion = try await store.usageProjectorPublication(for: firstKey)
        XCTAssertEqual(afterDeletion?.acknowledgedRecords, ["state/1": first.digest])
        try await store.deleteUsageProjectorRun(for: firstKey)
        let deleted = try await store.usageProjectorPublication(for: firstKey)
        XCTAssertNil(deleted)
        try await store.setUnknownProjectorStateVersionForTesting()
        let unknown = try await store.usageProjectorRunState(for: nextKey)
        XCTAssertNil(unknown)
        XCTAssertEqual(second, .init(inheritance: .inherited))
        try await store.leaveWorkspace()
        let afterLeave = try await store.usageProjectorRunState(for: firstKey)
        XCTAssertNil(afterLeave)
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
            let root = UPF.revision()
            let input = UPF.input(devices: devices, writers: events, subjects: [root],
                                  handoffs: decisions, consents: sharing ? [] : [UPF.consent(root)])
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

    func testOversizedSummaryDayDoesNotPoisonHead() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let store = SyncStore(directory: try root())
        let claim = try fixture("usage_summary_authority")
        let subject = try fixture("usage_summary_subject")
        let day = try fixture("usage_summary_day").setting("padding", .string(String(repeating: "x", count: 32768)))
        let batch = try parts(summary, number: 1, payloads: [claim, subject, day], pin: pin, identity: identity)
        try await apply(batch, store: store, pin: pin, sequence: 1) { try receiver.decrypt($0) }
        let states = try await store.streamStates()
        let visible = try await store.visible(owner: owner, collection: summary)
        XCTAssertEqual(states[owner]?[summary], "current")
        XCTAssertEqual(Set(visible.compactMap { $0["kind"]?.text }), ["usage_summary_authority", "usage_summary_subject"])
    }

    func testAmbiguous507KeepsExactOutboxBytes() async throws {
        let (pin, identity, _) = try roster(["device", "usage"])
        let hour = try fixture("usage_legacy_hour")
        for outcome in [CommitRelay.Outcome.empty507, .other507] {
            let relay = CommitRelay([outcome, .accepted])
            let engine = try await configured(pin, identity: identity, as: owner, relay: relay, loopback: true)
            do {
                try await submitLegacyWireFixture(engine, changes: [.init(identifier: XCTUnwrap(hour["id"]?.text), payload: hour)])
                XCTFail("Expected ambiguous reply")
            } catch { XCTAssertNotEqual(error as? SyncRelayError, .storagePressure) }
            let pending = try await engine.store.pending("usage")
            try await engine.flush("usage")
            let sent = await relay.commits
            XCTAssertEqual(sent.count, 2)
            XCTAssertEqual(pending.first?.body, sent.first)
            XCTAssertEqual(sent.first, sent.last)
        }
    }

    func testCoverageBoundsAndCanonicalDigests() throws {
        let coverage = try fixture("usage_legacy_coverage")
        for key: SyncJSONKey in ["snapshot_sequence", "imported_through"] {
            XCTAssertNotNil(UsageSummaryInput.coverage(coverage.setting(key, .int(0))))
            XCTAssertNotNil(UsageSummaryInput.coverage(coverage.setting(key, .null)))
            XCTAssertNil(UsageSummaryInput.coverage(coverage.setting(key, .int(-1))))
        }
        XCTAssertNil(UsageSummaryInput.coverage(coverage.setting("first_t", .null)))
        XCTAssertNil(UsageSummaryInput.coverage(coverage.setting("fact_count", .int(0))))
        XCTAssertNotNil(UsageSummaryInput.coverage(coverage.setting("fact_count", .int(0))
            .setting("first_t", .null).setting("last_t", .null)))
        XCTAssertFalse(UsageSummaryInput.isDigest(String(repeating: "B", count: 43)))
        let unavailable = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: "2030-01-02",
            ledgerTokens: nil, partial: true, final: "unavailable", finalReason: "withdrawn")
        XCTAssertThrowsError(try SyncUsageSummary.day(unavailable.payload))
    }

    func testSummaryMarkIgnoresUnrelatedFeedCursor() async throws {
        let store = SyncStore(directory: try root())
        let before = try await store.usageSummaryReadMark()
        try await store.setMetadata("cursor", .string("42"))
        let after = try await store.usageSummaryReadMark()
        XCTAssertEqual(before, after)
    }

    func testTransitiveResolutionAncestorDoesNotReplaceContract() throws {
        let hours = (10...12).map { UPF.at("2026-12-20T\($0)") }
        let a = UPF.handoff(writer: UPF.w1, hour: hours[0])
        let b = UPF.handoff(writer: UPF.w2, hour: hours[1])
        let c = UPF.handoff(writer: UPF.w3, hour: hours[2])
        let r1 = UPF.handoff(writer: UPF.w1, hour: hours[0], decision: 2, resolves: [a.digest, b.digest])
        let r2 = UPF.handoff(writer: UPF.w3, hour: hours[2], decision: 3, resolves: [r1.digest, c.digest])
        let bad = UPF.handoff(writer: UPF.w1, hour: hours[0], decision: 4, resolves: [a.digest, r2.digest])
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1), UPF.writer(UPF.w2), UPF.writer(UPF.w3)],
                              subjects: [UPF.revision()], handoffs: [a,b,c,r1,r2,bad])
        XCTAssertNil(SyncUsageSummary.validHandoffs(input)[bad.digest])
        XCTAssertEqual(try UsageProjection.run(input).get().states.first { $0.subject == UPF.w3 }?.link, "bound")
        XCTAssertEqual(UsageReconciler.reconcile(input).states.first { $0.subject == UPF.w3 }?.link, "bound")
    }

    func testKeptBindDoesNotHoldIndependentReject() throws {
        let h = UPF.at("2026-12-20T12")
        let a = UPF.handoff(writer: UPF.w1, hour: h - 7200)
        let b = UPF.handoff(writer: UPF.w2, hour: h - 3600)
        let c = UPF.handoff(writer: UPF.w3, hour: h, binding: "reject")
        let reference = UsageSummaryState(subject: UPF.subject, handoffs: [a.digest], requestDetail: "partial")
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1), UPF.writer(UPF.w2), UPF.writer(UPF.w3)],
            subjects: [UPF.revision()], handoffs: [a,b,c], reference: .init(states: [reference]))
        let result = SyncUsageSummary.resolve(input)
        XCTAssertEqual(result.writers[UPF.w3]?.lower, h)
        XCTAssertEqual(result.vias[UPF.producer]?.applied, [a.digest])
        XCTAssertEqual(UsageReconciler.reconcile(input).states.first { $0.subject == UPF.w3 }?.link, "rejected")
    }

    func testWriterRootPinsAndUnavailableClaimIsIgnored() throws {
        let h = UPF.at("2026-12-20T12")
        let old = UPF.writerRevision(UPF.w1, zone: "Asia/Tokyo")
        let alternate = UPF.writerRevision(UPF.w1, owner: UPF.macB, zone: "UTC")
        let prior = UsageSummaryState(subject: UPF.w1, revision: .init(number: 1, digest: old.digest),
            timeZone: old.timeZone, link: "confirm_again", writers: [UPF.w1], requestDetail: "full")
        let handoff = UPF.handoff(writer: UPF.w1, hour: h)
        var input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.writer(UPF.w1)],
            subjects: [alternate], handoffs: [handoff], reference: .init(states: [prior]))
        input.unavailableSummaryOwners = [UPF.macA]
        XCTAssertTrue(SyncUsageSummary.selectSubjects(input).paused.contains(UPF.w1))
        XCTAssertTrue(SyncUsageSummary.validHandoffs(input).isEmpty)
        XCTAssertEqual(try UsageProjection.run(input).get().states.first { $0.subject == UPF.w1 }?.link, "confirm_again")
        XCTAssertEqual(UsageReconciler.reconcile(input).states.first { $0.subject == UPF.w1 }?.timeZone, old.timeZone)
        input.unavailableSummaryOwners = []
        input.subjects.append(old)
        XCTAssertEqual(SyncUsageSummary.selectSubjects(input).selected[UPF.w1]?.digest, old.digest)
    }

    func testPausedRootKeepsContractZoneAndRestoresOriginalChain() throws {
        let h = UPF.at("2026-12-20T17")
        let root = UPF.revision(zone: "Asia/Tokyo")
        let contract = UPF.handoff(writer: UPF.w1, hour: h)
        let prior = UsageSummaryState(subject: root.subject, revision: .init(number: 1, digest: root.digest),
            timeZone: root.timeZone, handoffs: [contract.digest], link: "bound", writers: [UPF.w1], requestDetail: "partial", legacyVia: UPF.producer)
        var input = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)],
            writers: [UPF.w1: [UPF.event(UPF.w1, id: nil, t: h - 1, tokens: 5),
                             UPF.event(UPF.w1, id: nil, t: h, tokens: 9)]],
            subjects: [], handoffs: [contract], reference: .init(states: [prior]))
        let frozen = UsageSummaryDay(scope: "device", subject: root.subject, tool: .codex, day: "2025-11-20",
                                     micros: 9, tokens: 11, sources: ["legacy_hour"], final: "frozen")
        input.reference.days = [frozen]
        let paused = SyncUsageSummary.resolve(input)
        XCTAssertTrue(paused.subjects.paused.contains(root.subject))
        XCTAssertNil(paused.subjects.selected[root.subject])
        XCTAssertEqual(paused.writers[UPF.w1]?.zone, root.timeZone)
        XCTAssertEqual(paused.writers[UPF.w1]?.lower, h)
        let during = try UsageProjection.run(input).get()
        XCTAssertEqual(during.days.first { $0.id == frozen.id }, frozen)
        let state = try XCTUnwrap(during.states.first { $0.subject == root.subject })
        XCTAssertEqual(state.revision, prior.revision)
        XCTAssertEqual(state.legacyVia, prior.legacyVia)
        XCTAssertEqual(state.link, prior.link)
        XCTAssertEqual(state.handoffs, prior.handoffs)
        XCTAssertEqual(state.writers, prior.writers)
        XCTAssertEqual(state.timeZone, prior.timeZone)
        XCTAssertEqual(UsageReconciler.reconcile(input).states.first { $0.subject == root.subject }, state)
        input.reference = .init(states: during.states)
        input.subjects = [root]
        let restored = SyncUsageSummary.resolve(input)
        XCTAssertEqual(restored.writers[UPF.w1]?.zone, paused.writers[UPF.w1]?.zone)
        XCTAssertEqual(restored.writers[UPF.w1]?.lower, paused.writers[UPF.w1]?.lower)
        XCTAssertEqual(restored.vias[UPF.producer]?.bound, paused.vias[UPF.producer]?.bound)
        let after = try UsageProjection.run(input).get()
        XCTAssertEqual(during.days.filter { $0.subject == nil }, after.days.filter { $0.subject == nil })
        XCTAssertEqual(restored.subjects.selected[root.subject]?.sharing, true)
    }

    func testLocalWithdrawalPendingKeepsHistoryPaused() throws {
        let root = UPF.revision()
        var input = UPF.input(devices: [UPF.full(UPF.macA)], subjects: [root])
        input.closedGrants = [root.digest]
        XCTAssertEqual(try UsageProjection.run(input).get().states.first?.historyReason, "sharing_paused")
        XCTAssertEqual(UsageReconciler.reconcile(input).states.first?.historyReason, "sharing_paused")
    }

    func testMovedMarkerEscapesUnconfirmedPinAcrossThreePublications() throws {
        let hour = UPF.at("2026-12-20T12")
        let root = UPF.revision()
        let contract = UPF.handoff(writer: UPF.w1, hour: hour)
        let own = UPF.event(UPF.w1, id: nil, t: hour, tokens: 9, cost: 1)
        var input = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1, marker: .init(via: UPF.producer, hour: hour))],
                              writers: [UPF.w1: [own]], subjects: [root], handoffs: [contract])
        var comparison = input
        for round in 1...3 {
            if round == 2 {
                let moved = UPF.writer(UPF.w1, marker: .init(via: UPF.producer2, hour: hour))
                input.devices[1] = moved
                comparison.devices[1] = moved
                input.subjects = []
                comparison.subjects = []
                input.handoffs = []
                comparison.handoffs = []
            }
            let projected = try UsageProjection.run(input).get()
            let reconciled = UsageReconciler.reconcile(comparison)
            XCTAssertEqual(projected.days.first { $0.subject == nil }?.tokens, 9, "projection round \(round)")
            XCTAssertEqual(reconciled.days.first { $0.subject == nil }?.tokens, 9, "reference round \(round)")
            for states in [projected.states, reconciled.states] {
                let prior = try XCTUnwrap(states.first { $0.subject == root.subject })
                XCTAssertEqual(prior.revision?.digest, root.digest)
                XCTAssertEqual(prior.handoffs, [contract.digest])
                if round >= 2 {
                    XCTAssertEqual(prior.writers, [])
                    XCTAssertEqual(prior.legacyVia, UPF.producer)
                    XCTAssertEqual(states.first { $0.subject == UPF.w1 }?.link, "own")
                }
            }
            func withoutConfirmedContract(_ states: [UsageSummaryState]) throws -> [UsageSummaryState] {
                try states.map {
                    var state = try SyncUsageSummary.state($0.payload)
                    state.bindings = []
                    return state
                }
            }
            input.reference = .init(states: try withoutConfirmedContract(projected.states))
            comparison.reference = .init(states: try withoutConfirmedContract(reconciled.states))
        }
    }

    func testPendingCoverageRequiresOrderedMergedWholeHours() throws {
        let coverage = try fixture("usage_legacy_coverage")
        func range(_ from: Int64, _ to: Int64) -> SyncJSON { .object(["from": .int(from), "to": .int(to)]) }
        let invalid: [[SyncJSON]] = [
            [range(1, 3600)], [range(0, 3601)], [range(7200, 10800), range(0, 3600)],
            [range(0, 7200), range(3600, 10800)], [range(0, 3600), range(3600, 7200)],
            [range(3600, 3600)]
        ]
        for pending in invalid {
            XCTAssertNil(UsageSummaryInput.coverage(coverage.setting("pending", .array(pending))), "\(pending)")
        }
        XCTAssertNotNil(UsageSummaryInput.coverage(coverage.setting("pending", .array([range(0, 3600), range(7200, 10800)]))))
    }

    func testLegacyViaFieldRejectsInvalidStateButAllowsOmission() throws {
        let legacy = try fixture("usage_summary_state")
        let writer = UsageSummaryState(subject: UPF.w1, requestDetail: "full").payload
        XCTAssertEqual(SyncUsageSummary.validate(legacy.setting("legacy_via", nil), collection: summary),
                       legacy.setting("legacy_via", nil))
        for payload in [
            legacy.setting("legacy_via", .null),
            legacy.setting("legacy_via", .string("not-a-uuid")),
            legacy.setting("legacy_via", .string("A0000000-0000-4000-8000-000000000001")),
            writer.setting("legacy_via", .string(UPF.producer))
        ] {
            XCTAssertNil(SyncUsageSummary.validate(payload, collection: summary))
        }
        let known = legacy.setting("legacy_via", .string(UPF.producer))
        XCTAssertEqual(SyncUsageSummary.validate(known, collection: summary), known)
    }

    func testBackfillLegacyViaUsesOnlyUnambiguousReadableEvidence() throws {
        let hour = UPF.at("2026-12-20T12")
        let root = UPF.revision()
        let previous = UsageSummaryState(subject: root.subject,
            revision: .init(number: 1, digest: root.digest), link: "confirm_again", writers: [UPF.w1],
            requestDetail: "partial")
        let devices = [UPF.full(UPF.macA), UPF.full(UPF.macB),
                       UPF.writer(UPF.w1, marker: .init(via: UPF.producer2, hour: hour))]
        let known = UPF.feed([], subject: root.subject, via: UPF.producer)
        let conflict = UPF.feed([], importer: UPF.macB, subject: root.subject, via: UPF.producer2)
        var otherRevision = root
        otherRevision.owner = UPF.macB
        otherRevision.legacyProducer = UPF.producer2
        otherRevision.digest = SyncCrypto.b64(Data(repeating: 11, count: 32))

        let scenarios: [([UsageSummaryInput.LegacyFeed], [UsageSummaryInput.SubjectRevision], Set<String>, Bool)] = [
            ([known], [], [], true),
            ([known, conflict], [], [], false),
            ([], [], [], false),
            ([known], [otherRevision], [], false),
            ([known], [otherRevision], [UPF.macB], true)
        ]
        for (feeds, revisions, unavailable, resolved) in scenarios {
            var input = UPF.input(devices: devices, feeds: feeds, subjects: revisions, reference: .init(states: [previous]))
            input.unavailableSummaryOwners = unavailable
            let actual = try UsageProjection.run(input).get()
            let reference = UsageReconciler.reconcile(input)
            for states in [actual.states, reference.states] {
                let paused = try XCTUnwrap(states.first { $0.subject == root.subject })
                XCTAssertEqual(paused.legacyVia, resolved ? UPF.producer : nil)
                XCTAssertEqual(paused.writers, resolved ? [] : [UPF.w1])
                XCTAssertEqual(states.first { $0.subject == UPF.w1 }?.link, resolved ? "own" : "confirm_again")
            }
        }
    }

    func testDisabledPublicationDoesNotRegisterGrantOrWrite() async throws {
        let (pin, identity, _) = try roster(["device", "usage"])
        let relay = CommitRelay()
        let engine = try await configured(pin, identity: identity, as: owner, relay: relay)
        let result = try await SyncViewer(engine: engine).debugUsageSummary()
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

private extension SyncStore {
    func insertBenchmarkUsageEvents(owner: String, count: Int64) throws {
        try db().run("""
            WITH RECURSIVE counter(n) AS (
              SELECT 1 UNION ALL SELECT n+1 FROM counter WHERE n<?
            )
            INSERT INTO usage_remote_events(
                device,record_key,wire_id,rank,parser,position,tool,harness,ts,day,model,
                fresh_input,output,cache_read,cache_creation,cache_1h,winner
            )
            SELECT ?,CAST(printf('%032d',n/1024) AS BLOB),'-/codex/2030-01-02T03/0',0,1,n,'codex','codex',1893553200+n,
                   '2030-01-02','gpt-5.5',123,45,67,8,0,0 FROM counter
            """, [.int(count), .text(owner)])
    }

    func insertBenchmarkLegacyFacts(owner: String, coverage: SyncJSON, fact: SyncJSON, count: Int64) throws {
        try db().run("""
            WITH RECURSIVE counter(n) AS (
              SELECT 1 UNION ALL SELECT n+1 FROM counter WHERE n<?
            )
            INSERT INTO usage_legacy_facts(owner,record_key,subject,via,tool,hour,lid,fact)
            SELECT ?,CAST(printf('%032d',n/1024) AS BLOB),?,?,'codex',1893553200,
                   printf('%042dA',n),CAST(json_set(CAST(? AS TEXT),'$.lid',printf('%042dA',n)) AS BLOB)
            FROM counter
            """, [.int(count), .text(owner), .text(try XCTUnwrap(coverage["subject"]?.text)),
                  .text(try XCTUnwrap(coverage["via"]?.text)), .bytes(try fact.encoded())])
    }

    func interruptUsageSummaryAdoptionForTesting() throws {
        try db().exec("""
            CREATE TEMP TRIGGER interrupt_usage_summary_adoption
            BEFORE INSERT ON metadata WHEN NEW.key='usage_summary_adopted'
            BEGIN SELECT RAISE(ROLLBACK, 'interrupted adoption'); END
            """)
    }

    func invalidateUsageIndexForTesting() throws {
        try db().exec("DROP TABLE usage_remote_events; DROP TABLE usage_legacy_facts; DELETE FROM usage_index_format;")
    }
}


private extension SyncStore {
    func dropCostDayIndexForTesting() throws {
        try db().exec("DROP TABLE usage_cost_days")
    }
}

private final class AuthorityMemoryInterval: @unchecked Sendable {
    private let lock = NSLock()
    private var maximum: UInt64 = 0
    var peak: UInt64 { lock.withLock { maximum } }

    func sample() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        return lock.withLock {
            maximum = max(maximum, info.resident_size)
            return info.resident_size
        }
    }
}


private extension SyncStore {
    func setUnknownProjectorStateVersionForTesting() throws {
        try db().run("UPDATE usage_projector_runs SET body=?", [.bytes(Data(#"{"version":100}"#.utf8))])
    }
}


private extension SyncStore {
    func seedSnapshotStreamForTesting(_ head: SyncHead, state: String) throws {
        try db().run("INSERT OR REPLACE INTO streams(collection,owner,verified,state) VALUES (?,?,?,?)",
                     [.text(head.scope.collection), .text(head.scope.owner), .bytes(try head.wire.encoded()), .text(state)])
    }
}

private final class TestUsageDisableGate: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var disabled: Bool { lock.withLock { value } }
    func disable() { lock.withLock { value = true } }
}

private extension SyncStore {
    func damageUsageRowsForTesting(_ sql: String) throws { try db().exec(sql) }

    func dumpDerivedRowsForTesting(_ tables: [String]) throws -> [String: [String]] {
        let database = try db()
        return try Dictionary(uniqueKeysWithValues: tables.map { table in
            let columns = try database.all("PRAGMA table_info(\(table))").compactMap { $0[1].text }
                .filter { !(table == "usage_remote_events" && $0 == "id") }
            let quoted = columns.map { "quote(\($0))" }.joined(separator: ",")
            let rows = try database.all("SELECT \(quoted) FROM \(table)").map { row in
                row.compactMap(\.text).joined(separator: "|")
            }.sorted()
            return (table, rows)
        })
    }

    func seedTrustedPagesForTesting(owner: String, coverage: SyncJSON) throws {
        let database = try db()
        let subject = try XCTUnwrap(coverage["subject"]?.text)
        let rows = try database.all("SELECT tool,hour,fact FROM usage_legacy_facts ORDER BY lid")
        let facts = try rows.compactMap { try Self.decodeIndexedLegacyFact($0) }
        let trusted = coverage.setting("fact_count", .int(Int64(facts.count)))
            .setting("facts_digest", .string(UsageSummaryInput.factsDigest(facts)))
        let aggregate = SyncJSON.array(facts.map { fact in
            .object(["tool": .string(fact.tool), "fact": fact.json])
        })
        try database.run("INSERT INTO usage_legacy_trusted VALUES (?,?,1,?,?,?)",
                         [.text(owner), .text(subject), .text("trusted"), .bytes(try trusted.encoded()),
                          .bytes(try aggregate.encoded())])
        try database.run("DELETE FROM metadata WHERE key=?", [.text("usage_trusted_facts_v1")])
    }
}


private extension DeviceSyncEngine {
    func bindSyntheticSummaryReader() throws {
        guard let context, context.configuration.origin.url.host == "127.0.0.1" else {
            throw SyncProtocolError("fixture_requires_loopback")
        }
        usageAvailability = .testing
        usageSummaryScope = (context.workspace, context.device)
    }
}

private func submitLegacyWireFixture(_ engine: DeviceSyncEngine, changes: [SyncMutation]) async throws {
    // These transport tests intentionally exercise replay on an enabled build.
    try await engine.bindSyntheticSummaryReader()
    let work = DeviceSyncEngine.plaintext(changes, reset: false, complete: true)
    let pending = try await engine.makeCommit("usage", work: work, authorizeUsageAuthority: .loopbackFixture)
    try await engine.store.save(pending)
    try await engine.send(pending)
}

extension DeviceSyncUsageSummaryTests {
    func testRevokedFinalSummaryHeadLatchesPreviouslyVisibleWithdrawal() async throws {
        let names: Set<String> = ["device", summary]
        let (active, identity, other) = try roster(names, includeReader: true, readerKind: .full)
        let publisher = try XCTUnwrap(other)
        let store = SyncStore(directory: try root())
        try await store.setMetadata("configuration", .object(["workspace": .string(workspace), "device": .string(owner)]))
        let rootPayload = UPF.revisionJSON(owner: owner)
        let root = try XCTUnwrap(UsageSummaryInput.subjectRevision(rootPayload, owner: owner))
        let withdrawal: SyncJSON = .object(["schema": .int(1), "kind": .string("usage_summary_consent"),
            "id": .string("withdraw/\(root.subject)/\(root.digest)"), "subject": .string(root.subject),
            "root": .string(root.digest), "grant": .string(root.digest), "action": .string("withdraw")])
        let earlier = try parts(summary, number: 1, payloads: [withdrawal], pin: active,
                                identity: publisher, publishingOwner: reader)
        let final = try parts(summary, number: 2, payloads: [], previous: earlier.0, retained: earlier.1,
                              pin: active, identity: publisher, publishingOwner: reader)
        try await apply(earlier, store: store, pin: active, sequence: 1, as: owner) { try identity.decrypt($0) }

        let previous = try XCTUnwrap(active.latest)
        let removed = try XCTUnwrap(previous.devices[reader]).wire.setting("status", .string("revoked"))
            .setting("last", SyncCheckpoint.encode([summary: final.0.checkpoint]))
        var rotatedIdentity = identity
        let rings = try DeviceSyncEngine.rotatedRings(names: names, old: previous, identity: &rotatedIdentity)
        let next = try SyncRoster.signed(DeviceSyncEngine.successor(previous, signer: owner)
            .setting("collections", .array(rings))
            .setting("devices", .array([try XCTUnwrap(previous.devices[owner]).wire, removed])), by: identity.signing)
        var revoked = active
        _ = try revoked.observe(next.wire)
        let rootBatch = try parts(summary, number: 1, payloads: [rootPayload], pin: active, identity: identity)
        try await apply(rootBatch, store: store, pin: revoked, sequence: 2, as: owner) { try identity.decrypt($0) }
        let waiting = try await store.closedUsageGrants(workspace: workspace)
        XCTAssertFalse(waiting.contains(root.digest))

        try await apply(final, store: store, pin: revoked, sequence: 3, as: owner) { try identity.decrypt($0) }
        let visible = try await store.head(final.0.scope, phase: .visible)
        XCTAssertEqual(visible?.checkpoint, final.0.checkpoint)
        await store.close()
        let latched = try await store.closedUsageGrants(workspace: workspace)
        XCTAssertTrue(latched.contains(root.digest))
    }
}

extension DeviceSyncUsageSummaryTests {
    func testCalculatedPlanSurvivesColdViewerAndPartialDelivery() async throws {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true)
        let receiver = try XCTUnwrap(viewer)
        let engine = try await configured(pin, identity: identity, as: owner, relay: CommitRelay(), extras: SyncStore.macExtras)
        let claim = try fixture("usage_summary_authority")
        let key = try UsageProjectorRunKey(workspace: workspace, device: owner, claimDigest: SyncUsageSummary.Claim(claim).digest)
        let disabled = try await engine.publishUsage(key, now: 1)
        XCTAssertEqual(disabled, .suspend)
        let batch = try parts("usage", number: 1, payloads: [costDay, XCTUnwrap(SyncCostAuthority.coverage.payload)], pin: pin, identity: identity)
        try await apply(batch, store: engine.store, pin: pin, sequence: 1, as: owner) { try identity.decrypt($0) }
        let first = try parts(summary, number: 1, payloads: [claim], pin: pin, identity: identity)
        try await apply(first, store: engine.store, pin: pin, sequence: 2, as: owner) { try identity.decrypt($0) }
        let now: Int64 = 1_893_600_000
        _ = try await engine.indexVisibleUsage(identityBatch: nil, floors: [:], now: Date(timeIntervalSince1970: Double(now)),
                                               prepareAuthority: true)
        let price = try UsageAuthorityPricing.snapshot()
        let snapshot = try await engine.usageAuthoritySnapshot(now: now, pricing: price.pricing)
        let input = try await snapshot.materialize()
        await snapshot.close()
        let result = try UsageProjection.run(input).get()
        let plan = try snapshot.projectionPlan(key, output: result,
            mirror: .init(verifiedHead: 1, verifiedHash: first.0.checkpoint.hash, records: []),
            now: now, pricing: price.pricing, generation: price.generation)
        let records = try plan.target.map { try SyncJSON.parse($0.payload) }
        XCTAssertEqual(result.days.first { $0.scope == "group" }?.tokens, 1)
        let cold = try await configured(pin, identity: receiver, as: reader, relay: CommitRelay(), extras: SyncStore.macExtras)
        try await apply(batch, store: cold.store, pin: pin, sequence: 1) { try receiver.decrypt($0) }
        let half = try parts(summary, number: 1, payloads: [claim] + records, pin: pin, identity: identity)
        try await apply(half, store: cold.store, pin: pin, sequence: 2) { try receiver.decrypt($0) }
        let view = SyncViewer(engine: cold)
        let waiting = try await view.debugUsageSummary()
        XCTAssertNil(waiting?.accepted)
        let full = try parts(summary, number: 2, payloads: [SyncJSON.parse(plan.manifest)], previous: half.0,
                             retained: half.1, pin: pin, identity: identity)
        try await apply(full, store: cold.store, pin: pin, sequence: 3) { try receiver.decrypt($0) }
        let accepted = try await view.debugUsageSummary()
        XCTAssertEqual(accepted?.status, .current)
        XCTAssertEqual(accepted?.accepted?.manifest.digest, plan.manifestDigest)
    }
}
