import CryptoKit
import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncPerformanceTests: XCTestCase {
    func testIncrementalWriteAndVerificationAtFiftyThousandRecords() async throws {
        guard ProcessInfo.processInfo.environment["VIBEBAR_SYNC_BENCHMARK"] == "1" else {
            throw XCTSkip("Set VIBEBAR_SYNC_BENCHMARK=1 to run the 50,000-record benchmark")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(homeDirectory: root.path)
        let rosterURL = try XCTUnwrap(Bundle.module.url(forResource: "roster", withExtension: "json", subdirectory: "device-sync-v2"))
        let fixtures = try SyncJSON.decode(Data(contentsOf: rosterURL))
        var pin = try SyncRosterPin(genesis: fixtures["genesis_hash"]!.text!)
        _ = try pin.observe(fixtures["chain"]!["genesis"]!)
        let roster = try XCTUnwrap(pin.latest)
        let owner = try XCTUnwrap(roster.devices.keys.first)
        let scope = SyncScope(workspace: roster.workspace, collection: "future-collection", owner: owner)
        var scalar = Data(count: 31)
        scalar.append(11)
        let key = try P256.Signing.PrivateKey(rawRepresentation: scalar)
        let sealed = SyncJSON.object(["ephemeral": roster.collections["future-collection"]!.last!,
            "nonce": .string(SyncCrypto.b64(Data(count: 12))), "ciphertext": .string(SyncCrypto.b64(Data(count: 16)))])
        func record(_ id: Int, head: Int64) throws -> SyncRecord {
            let lookup = SyncCrypto.sha(SyncCrypto.bigEndian(UInt64(id)))
            return try SyncRecord(scope.fields.merging(.object(["head": .int(head),
                "generation": .int(1), "key": .string(SyncCrypto.b64(lookup)), "deleted": .bool(false)])).merging(sealed))
        }
        func head(_ number: Int64, previous: SyncHead?, digest: SyncBucketDigest) throws -> SyncHead {
            let unsigned = scope.fields.merging(.object(["head": .int(number), "base": .int(0),
                "previous": previous.map { .string($0.checkpoint.hash) } ?? .null, "complete": .bool(true),
                "count": .int(Int64(digest.count)), "digest": .string(SyncCrypto.b64(digest.digest)),
                "roster": .int(roster.version), "roster_hash": .string(roster.hash)]))
            return try SyncHead(unsigned.setting("signature", SyncCrypto.sign(key, label: SyncHead.label, object: unsigned)))
        }
        func page(records: ArraySlice<SyncRecord>, head: SyncHead?, sequence: Int64, drained: Bool) throws -> SyncFeedPage {
            var changes: [(SyncFeedPage.Kind, SyncJSON)] = head.map { [(.head, $0.wire)] } ?? []
            changes += records.map { (.record, $0.wire) }
            let items = changes.enumerated().map { offset, item in
                SyncJSON.object(["type": .string(item.0.rawValue), "object": item.1, "sequence": .int(sequence),
                                 "ordinal": .int(Int64(offset))])
            }
            return try SyncFeedPage(.object(["changes": .array(items), "next_after": .string(String(sequence)),
                                              "drained": .bool(drained)]))
        }

        let clock = ContinuousClock()
        let seededAt = clock.now
        let records = try (0..<50_000).map { try record($0, head: 1) }
        let digest = try SyncRecordState.digest(records)
        let initial = try head(1, previous: nil, digest: digest)
        let seed = SyncStore.Pending(collection: scope.collection, body: Data(), plaintext: Data())
        try await store.acknowledge(seed, head: initial, records: records)
        for start in stride(from: 0, to: records.count, by: 199) {
            let end = min(start + 199, records.count)
            let feed = try page(records: records[start..<end], head: start == 0 ? initial : nil,
                                sequence: Int64(start + 1), drained: end == records.count)
            _ = try await store.apply(feed, workspace: roster.workspace, device: owner, pin: pin, floors: [:], decode: { _ in nil })
        }
        let seedElapsed = seededAt.duration(to: clock.now)
        let visible1 = try await store.head(scope, phase: .visible)
        XCTAssertEqual(visible1?.number, 1)

        let commitStart = clock.now
        let replacement = records[42].wire.without(SyncCrypto.sealFields).setting("head", .int(2))
        let payload = SyncJSON.object(["future_field": .int(42)])
        let newRecord = try SyncRecord.make(replacement, recipient: roster.collections[scope.collection]!.last, payload: payload)
        let proposed = try await store.proposedDigest(scope: scope, records: [newRecord], reset: false)
        let latest = try head(2, previous: initial, digest: proposed)
        let body = try SyncJSON.object(["head": latest.wire, "records": .array([newRecord.wire])]).encoded()
        let pending = try SyncStore.Pending(collection: scope.collection, body: body, plaintext: payload.encoded())
        try await store.save(pending)
        try await store.acknowledge(pending, head: latest, records: [newRecord])
        let commitElapsed = commitStart.duration(to: clock.now)

        let incremental = try page(records: [newRecord][...], head: latest, sequence: 50_001, drained: true)
        let verifyStart = clock.now
        _ = try await store.apply(incremental, workspace: roster.workspace, device: owner, pin: pin, floors: [:], decode: { _ in nil })
        let verifyElapsed = verifyStart.duration(to: clock.now)
        let visible2 = try await store.head(scope, phase: .visible)
        XCTAssertEqual(visible2?.number, 2)
        XCTAssertEqual(proposed.count, 50_000)
        XCTAssertEqual(zip(digest.hashes, proposed.hashes).filter { $0 != $1 }.count, 1)

        var expected = records
        expected[42] = newRecord
        let fullStart = clock.now
        let full = try SyncRecordState.digest(expected)
        let fullElapsed = fullStart.duration(to: clock.now)
        XCTAssertEqual(proposed.digest, full.digest)
        print("DeviceSync 50000 records: seed=\(seedElapsed), incremental write=\(commitElapsed), incremental verify=\(verifyElapsed), full digest=\(fullElapsed)")
        await store.close()
    }
}
