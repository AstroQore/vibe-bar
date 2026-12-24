import CryptoKit
import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncVectorTests: XCTestCase {
    private func fixture(_ name: String) throws -> SyncJSON {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "device-sync-v2"))
        return try SyncJSON.decode(Data(contentsOf: url))
    }

    private func hex(_ value: SyncJSON?) throws -> Data {
        let text = Array(try XCTUnwrap(value?.text))
        return try Data(stride(from: 0, to: text.count, by: 2).map {
            try XCTUnwrap(UInt8(String(text[$0...$0 + 1]), radix: 16))
        })
    }

    private func reject<T>(_ reason: String, file: StaticString = #filePath, line: UInt = #line,
                           _ action: () throws -> T) {
        XCTAssertThrowsError(try action(), file: file, line: line) {
            XCTAssertEqual(($0 as? SyncProtocolError)?.code, reason, file: file, line: line)
        }
    }

    private func pin(_ fixture: SyncJSON, through names: [String]) throws -> SyncRosterPin {
        var pin = try SyncRosterPin(genesis: fixture["genesis_hash"]!.text!)
        for name in names { _ = try pin.observe(fixture["chain"]![name]!) }
        return pin
    }

    private func value(_ optional: SyncJSON?) -> SyncJSON? { optional == .null ? nil : optional }

    func testWire() async throws {
        let vector = try fixture("wire")
        let token = vector["token"]!
        let rawToken = try hex(token["raw_hex"])
        XCTAssertEqual(.string(SyncCrypto.b64(rawToken)), token["bearer"])
        XCTAssertEqual(.string(try SyncCrypto.tokenHash(rawToken)), token["digest"])
        reject(token["reject"]!["reason"]!.text!) { try SyncCrypto.tokenHash(hex(token["reject"]!["raw_hex"])) }
        let json = vector["json"]!
        let bytes = try hex(json["hex"])
        XCTAssertEqual(try json["object"]!.encoded(), bytes)
        XCTAssertEqual(try SyncJSON.parse(bytes), json["object"])
        try SyncJSON.parse(hex(json["valid_shape_hex"])).shape(["a"])
        for item in json["reject"]!.items! {
            reject(item["reason"]!.text!) { try SyncJSON.parse(hex(item["hex"])).shape(["a"]) }
        }
        // Swift String treats these two keys as equal, but the wire does not.
        let distinct = Data("{\"e\u{301}\":1,\"é\":2}".utf8)
        XCTAssertEqual(try SyncJSON.parse(distinct).dictionary?.count, 2)

        let message = vector["message"]!
        let label = message["label"]!.text!
        let obj = message["object"]!
        XCTAssertEqual(try SyncCrypto.message(label, obj), try hex(message["m_hex"]))
        let digest = try SyncCrypto.binary(message["hash"], 32)
        XCTAssertEqual(try SyncCrypto.hash(label, obj), digest)
        let badMessage = message["reject"]!
        reject(badMessage["reason"]!.text!) {
            try syncRequire(try SyncCrypto.hash(label, badMessage["object"]!) == digest, "hash_mismatch")
        }
        func fields(_ input: SyncJSON) throws -> Data {
            let fields = try input.items!.map { value -> SyncCrypto.Field in
                if let text = value.text { return .text(text) }
                if let number = value["u64"]?.text {
                    guard let v = UInt64(number) else { throw SyncProtocolError("integer_range") }
                    return .number(v)
                }
                return .bytes(try hex(value["hex"]))
            }
            return SyncCrypto.fields(fields)
        }
        let typed = vector["fields"]!
        XCTAssertEqual(try fields(typed["values"]!), try hex(typed["hex"]))
        reject(typed["reject"]!["reason"]!.text!) { try fields(typed["reject"]!["values"]!) }

        let sig = vector["signature"]!
        let signed = sig["object"]!
        let purpose = sig["label"]!.text!
        try SyncCrypto.verify(sig["public"], label: purpose, object: signed, signature: signed["signature"])
        let invalid = sig["reject"]!
        reject(invalid["reason"]!.text!) {
            try SyncCrypto.verify(sig["public"], label: purpose, object: signed, signature: invalid["signature"])
        }
        let key = try P256.Signing.PrivateKey(rawRepresentation: hex(sig["input"]!["private_scalar_hex"]))
        let new = try SyncCrypto.sign(key, label: purpose, object: signed)
        try SyncCrypto.verify(sig["public"], label: purpose, object: signed, signature: new)

        let seal = vector["seal"]!
        let recipient = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex(seal["recipient_scalar_hex"]))
        let ephemeral = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex(seal["input"]!["ephemeral_scalar_hex"]))
        let info = try hex(seal["info_hex"])
        let aad = try hex(seal["aad_hex"])
        let plaintext = try hex(seal["plaintext_hex"])
        let peer = SyncJSON.string(SyncCrypto.b64(recipient.publicKey.x963Representation))
        let box = try SyncCrypto.seal(peer, info: info, aad: aad, plaintext: plaintext,
                                     ephemeral: ephemeral, nonce: hex(seal["input"]!["nonce_hex"]))
        XCTAssertEqual(box, seal["sealed"])
        XCTAssertEqual(try SyncCrypto.open(recipient, info: info, aad: aad, sealed: box), plaintext)
        reject(seal["reject"]!["reason"]!.text!) {
            try SyncCrypto.open(recipient, info: info, aad: hex(seal["reject"]!["aad_hex"]), sealed: box)
        }
    }

    func testRoster() async throws {
        let vector = try fixture("roster")
        let chain = vector["chain"]!
        let heads = try SyncPairing.floors(vector["current_heads"]!)
        var pinned = try pin(vector, through: [])
        XCTAssertEqual(try pinned.observe(chain["genesis"]!, confirmed: false), .unconfirmed)
        XCTAssertNil(pinned.latest)
        for name in ["genesis", "admitted", "rotated", "revoked"] {
            try SyncRoster(chain[name]!).verify(after: pinned.latest, currentHeads: heads)
            XCTAssertEqual(try pinned.observe(chain[name]!), .pinned)
        }
        XCTAssertEqual(try pinned.observe(chain["admitted"]!), .ignored)
        XCTAssertEqual(try pinned.observe(chain["revoked"]!), .pinned)
        for item in vector["reject"]!.items! {
            reject(item["reason"]!.text!) {
                try SyncRoster(item["object"]!).verify(after: SyncRoster(chain[item["parent"]!.text!]!), currentHeads: heads)
            }
        }
        let missing = vector["missing_genesis_signature"]!
        reject(missing["reason"]!.text!) { try SyncRoster(missing["object"]!).verify() }
        var fork = try pin(vector, through: ["genesis", "admitted", "rotated"])
        let forkVector = vector["fork"]!
        reject(forkVector["reason"]!.text!) { try fork.observe(forkVector["object"]!) }
        XCTAssertTrue(fork.forked)
        XCTAssertEqual(fork.latest?.wire, chain["rotated"])
    }

    func testRosterCollectionLimit() throws {
        let cases = try XCTUnwrap(fixture("roster-collection-limit").items)
        XCTAssertEqual(cases.map { $0["count"]?.number }, [64, 65])
        for item in cases {
            let wire = try XCTUnwrap(item["roster"])
            if let reason = item["reason"]?.text {
                reject(reason) { try SyncRoster(wire).verify() }
            } else {
                try SyncRoster(wire).verify()
            }
        }
    }

    func testKeys() async throws {
        let vector = try fixture("keys")
        let roster = try SyncRoster(vector["roster"]!)
        try roster.verify()
        let seed = try hex(vector["seed_hex"])
        let recovery = try SyncRecoveryKey(seed: seed)
        XCTAssertEqual(.string(recovery.text), vector["text"])
        for name in ["text", "alias_text"] {
            XCTAssertEqual(try SyncRecoveryKey(text: vector[name]!.text!).seed, seed)
        }
        let badText = vector["reject_text"]!
        reject(badText["reason"]!.text!) { try SyncRecoveryKey(text: badText["text"]!.text!) }
        for (name, scalar) in [("signing", try recovery.signing.rawRepresentation),
                               ("agreement", try recovery.agreement.rawRepresentation)] {
            XCTAssertEqual(scalar, try hex(vector["derived"]![name]!["scalar_hex"]))
            XCTAssertEqual(try recovery.points[name], vector["derived"]![name]!["point"])
        }
        let packet = vector["packet"]!
        let agreement = try recovery.agreement
        for (name, item) in [("packet/right", packet), ("packet/wrong", packet["reject"]!)] {
            let input = vector["seal_inputs"]![name]!
            let expected = try SyncKeyPacket(item["object"]!)
            let actual = try SyncKeyPacket.make(workspace: expected.workspace, index: expected.index,
                recipient: recovery.points["agreement"], scalar: hex(item["scalar_hex"]),
                ephemeral: P256.KeyAgreement.PrivateKey(rawRepresentation: hex(input["ephemeral_scalar_hex"])),
                nonce: hex(input["nonce_hex"]))
            XCTAssertEqual(actual.wire, expected.wire)
            if let reason = item["reason"]?.text {
                reject(reason) { try actual.open(agreement, roster: roster) }
            } else {
                XCTAssertEqual(try actual.open(agreement, roster: roster), try hex(item["scalar_hex"]))
            }
        }
    }

    func testRecordsAndDigests() async throws {
        let vector = try fixture("records")
        let scalars = try vector["ring_scalars_hex"]!.items!.map { try P256.KeyAgreement.PrivateKey(rawRepresentation: hex($0)) }
        for (name, payload) in vector["payloads"]!.dictionary! {
            let wire = vector["records"]![name.text]!
            let record = try SyncRecord(wire)
            let key = scalars[Int(record.generation) - 1]
            XCTAssertEqual(try record.open(key), payload)
            XCTAssertEqual(try SyncCrypto.recordKey(hex(vector["record_secret_hex"]), vector["identifiers"]![name.text]!.text!),
                           SyncCrypto.b64(record.key))
            if name.text != "replacement" {
                let input = vector["seal_inputs"]![name.text]!
                let made = try SyncRecord.make(wire.without(SyncCrypto.sealFields),
                    recipient: .string(SyncCrypto.b64(key.publicKey.x963Representation)), payload: payload,
                    ephemeral: P256.KeyAgreement.PrivateKey(rawRepresentation: hex(input["ephemeral_scalar_hex"])),
                    nonce: hex(input["nonce_hex"]))
                XCTAssertEqual(made.wire, wire)
            }
        }
        for (name, reason) in vector["reject_open"]!.dictionary! {
            reject(reason.text!) { try SyncRecord(vector["records"]![name.text]!).open(scalars[0]) }
        }
        for item in vector["digests"]!.dictionary!.values {
            let records = try item["records"]!.items!.map { try SyncRecord(vector["records"]![$0.text!]!) }
            let digest = try SyncRecordState.digest(records)
            XCTAssertEqual(.string(SyncCrypto.b64(digest.digest)), item["digest"])
            let nonempty = digest.hashes.enumerated().filter { $0.element != SyncBucketDigest.empty }
            XCTAssertEqual(.object(Dictionary(uniqueKeysWithValues: nonempty.map {
                (SyncJSONKey(String($0.offset)), .string(SyncCrypto.b64($0.element)))
            })), item["buckets"])
        }
        let bad = vector["reject_digest"]!
        reject(bad["reason"]!.text!) {
            try SyncRecordState.digest(bad["records"]!.items!.map { try SyncRecord(vector["records"]![$0.text!]!) })
        }
    }

    func testReaderAndCommitTransitions() async throws {
        let vector = try fixture("records")
        let roster = try fixture("roster")
        let scope = try SyncScope(vector["scope"]!)
        let records = vector["records"]!
        let heads = vector["heads"]!
        for item in vector["reader"]!.items! {
            var chain = ["genesis", "admitted", "rotated"]
            if item["revoked"] == .bool(true) { chain.append("revoked") }
            var pin = try pin(roster, through: chain)
            let floor = try item["floor"]?.text.map { try SyncHead(heads[$0]!).checkpoint }
            var reader = SyncReader(scope: scope, floor: floor)
            for page in item["pages"]!.items! {
                if let update = page["roster"]?.text {
                    XCTAssertEqual(try pin.observe(XCTUnwrap(roster["alternate_revocations"]?[update])), .pinned)
                }
                let head = try page["head"]?.text.map { try XCTUnwrap(heads[$0]) }
                let result = try reader.page(head: head,
                    records: page["records"]!.items!.map { records[$0.text!]! },
                    pin: pin, drained: page["drained"]!.boolean!)
                XCTAssertEqual(.string(result.state), page["state"], item["name"]!.text!)
                XCTAssertEqual(result.reason.map(SyncJSON.string) ?? .null, page["reason"])
                XCTAssertEqual(reader.verified.map { .int($0.number) } ?? .null, page["verified"])
                XCTAssertEqual(reader.visibleHead.map { .int($0.number) } ?? .null, page["visible"])
                let expected = [1: "adds", 2: "delete", 5: "late"][page["visible"]?.number ?? 0] ?? "empty"
                XCTAssertEqual(.string(SyncCrypto.b64(reader.visible.digest.digest)), vector["digests"]![expected]!["digest"])
            }
        }
        for sequence in ["commit", "commit_incomplete"] {
            var pin = try pin(roster, through: ["genesis"])
            var state = SyncCommitState(scope: scope)
            for item in vector[sequence]!.items! {
                if item["rotate"] == .bool(true) {
                    for name in ["admitted", "rotated"] { _ = try pin.observe(roster["chain"]![name]!) }
                }
                let bytes = try SyncJSON.object(["head": heads[item["head"]!.text!]!,
                    "records": .array(item["records"]!.items!.map { records[$0.text!]! })]).encoded()
                let previous = state.lastBytes
                let digest = state.records.digest.digest
                if let reason = item["reason"]?.text {
                    reject(reason) { try state.apply(bytes, pin: pin) }
                    XCTAssertEqual(state.lastBytes, previous)
                    XCTAssertEqual(state.records.digest.digest, digest)
                } else {
                    XCTAssertEqual(.string(try state.apply(bytes, pin: pin)), item["result"])
                    XCTAssertEqual(state.lastBytes, bytes)
                    XCTAssertEqual(state.records.digest.digest, state.head?.digest)
                }
            }
        }
    }

    func testRosterOnlyPageWithdrawsVisibleRecordsAtIncompleteLast() async throws {
        try await exerciseIncompleteLastRevocation(alreadyPinned: false)
    }

    func testFirstDrainRepairsPreviouslyPinnedIncompleteLast() async throws {
        try await exerciseIncompleteLastRevocation(alreadyPinned: true)
    }

    private func exerciseIncompleteLastRevocation(alreadyPinned: Bool) async throws {
        let vector = try fixture("records")
        let roster = try fixture("roster")
        let scope = try SyncScope(XCTUnwrap(vector["scope"]))
        var pinned = try pin(roster, through: ["genesis", "admitted", "rotated"])
        let reader = try XCTUnwrap(pinned.latest?.devices.values.first { $0.id != scope.owner && $0.reads(scope.collection) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(homeDirectory: root.path)
        let transition = try XCTUnwrap(vector["reader"]?.items?.first { $0["name"]?.text == "revoked-at-incomplete-reset" })

        for (index, step) in try XCTUnwrap(transition["pages"]?.items).enumerated() {
            var changes: [(String, SyncJSON)] = []
            if let head = step["head"]?.text {
                changes.append(("head", try XCTUnwrap(vector["heads"]?[head])))
            }
            for name in try XCTUnwrap(step["records"]?.items) {
                changes.append(("record", try XCTUnwrap(vector["records"]?[XCTUnwrap(name.text)])))
            }
            if let update = step["roster"]?.text {
                let wire = try XCTUnwrap(roster["alternate_revocations"]?[update])
                if alreadyPinned {
                    _ = try pinned.observe(wire)
                    // Recreate an old database that persisted the roster and
                    // cursor while leaving the incomplete stream visible.
                    try await store.install(pinned, metadata: [
                        ("revoked_incomplete_visibility_v1", nil),
                        ("cursor", .string(String(index + 1)))
                    ])
                    await store.close()
                    pinned = try await store.pin(genesis: pinned.genesis)
                } else {
                    changes.append(("roster", wire))
                }
            }
            let sequence = Int64(index + 1)
            let page = try SyncFeedPage(.object(["changes": .array(changes.enumerated().map { ordinal, change in
                .object(["type": .string(change.0), "sequence": .int(sequence),
                         "ordinal": .int(Int64(ordinal)), "object": change.1])
            }), "next_after": .string(String(sequence)), "drained": .bool(true)]))
            let result = try await store.applyReportingChanges(page, workspace: scope.workspace, device: reader.id,
                pin: pinned, floors: [:], decode: { record in .object(["id": .string(SyncCrypto.b64(record.key))]) })
            pinned = result.pin
            let verified = try await store.head(scope, phase: .staged)
            let visible = try await store.head(scope, phase: .visible)
            let records = try await store.visible(owner: scope.owner, collection: scope.collection)
            XCTAssertEqual(verified?.number, step["verified"]?.number)
            XCTAssertEqual(visible?.number, step["visible"]?.number)
            XCTAssertEqual(records.count, visible == nil ? 0 : 2)
            XCTAssertEqual(result.removed, visible == nil ? [scope.collection] : [])
            if alreadyPinned, visible == nil {
                let repeated = try await store.applyReportingChanges(page, workspace: scope.workspace,
                    device: reader.id, pin: pinned, floors: [:], decode: { _ in nil })
                XCTAssertTrue(repeated.removed.isEmpty)
            }
        }
        await store.close()
    }

    func testSQLitePageRollsBackAndResumesFromItsCursor() async throws {
        let fixture = try fixture("records")
        let roster = try self.fixture("roster")
        let scope = try SyncScope(fixture["scope"]!)
        let pin = try pin(roster, through: ["genesis", "admitted", "rotated"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(homeDirectory: root.path)

        func page(_ sequence: Int64, head: String, records: [SyncJSON], drained: Bool) throws -> SyncFeedPage {
            let objects = [fixture["heads"]![head]!] + records
            let changes = objects.enumerated().map { offset, object in
                SyncJSON.object(["type": .string(offset == 0 ? "head" : "record"),
                    "sequence": .int(sequence), "ordinal": .int(Int64(offset)), "object": object])
            }
            return try SyncFeedPage(.object(["changes": .array(changes), "next_after": .string(String(sequence)),
                                              "drained": .bool(drained)]))
        }
        let first = try page(1, head: "first", records: [fixture["records"]!["add"]!], drained: false)
        _ = try await store.apply(first, workspace: scope.workspace, device: scope.owner, pin: pin, floors: [:], decode: { _ in nil })
        let invalid = try page(2, head: "changed", records: [fixture["records"]!["replacement"]!, .object([:])], drained: true)
        do {
            _ = try await store.apply(invalid, workspace: scope.workspace, device: scope.owner, pin: pin, floors: [:], decode: { _ in nil })
            XCTFail("A malformed page moved the cursor")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "missing_field")
        }
        await store.close()
        let reopened = SyncStore(homeDirectory: root.path)
        let before = try await reopened.cursor()
        let candidate = try await reopened.candidateHeads().first
        let visible = try await reopened.head(scope, phase: .visible)
        XCTAssertEqual(before, "1")
        XCTAssertEqual(candidate?.number, 1)
        XCTAssertNil(visible)
        let valid = try page(2, head: "changed",
            records: [fixture["records"]!["deletion"]!, fixture["records"]!["replacement"]!], drained: true)
        _ = try await reopened.apply(valid, workspace: scope.workspace, device: scope.owner, pin: pin, floors: [:], decode: { _ in nil })
        let after = try await reopened.cursor()
        let verified = try await reopened.head(scope, phase: .visible)
        XCTAssertEqual(after, "2")
        XCTAssertEqual(verified?.number, 2)
        await reopened.close()
    }

    func testPairing() async throws {
        let vector = try fixture("pairing")
        let roster = try fixture("roster")
        let invite = vector["invite"]!
        let invitation = try SyncInvitation(text: invite["text"]!.text!)
        XCTAssertEqual(try invitation.text(), invite["text"]!.text)
        XCTAssertEqual(try invitation.bytes(), try hex(invite["bytes_hex"]))
        XCTAssertEqual(invitation.workspace, invite["workspace"]!.text)
        XCTAssertEqual(invitation.genesis, invite["genesis_hash"]!.text)
        XCTAssertEqual(invitation.origin.url.absoluteString, invite["relay"]!.text)
        XCTAssertEqual(invitation.secret, try hex(vector["secret_hex"]))
        XCTAssertEqual(invitation.pairingID, try hex(vector["pairing_id_hex"]))
        for item in invite["reject"]!.items! {
            reject(item["reason"]!.text!) { try SyncInvitation(text: item["text"]!.text!) }
        }
        let slots = vector["slots"]!
        for slot in [SyncPairing.Slot.join, .accept] {
            let item = slots[slot.rawValue]!
            XCTAssertEqual(try SyncPairing.seal(item["object"]!, slot: slot, invitation: invitation,
                                               nonce: hex(item["input"]!["nonce_hex"])), item["sealed"])
            XCTAssertEqual(try SyncPairing.open(item["sealed"]!, slot: slot, invitation: invitation), item["object"])
        }
        for item in vector["reject_slots"]!.items! {
            let wrong = try SyncInvitation(workspace: invitation.workspace, pairingID: invitation.pairingID,
                secret: hex(item["secret_hex"]), genesis: invitation.genesis, origin: invitation.origin)
            reject(item["reason"]!.text!) {
                try SyncPairing.open(slots[item["sealed"]!.text!]!["sealed"]!,
                                     slot: SyncPairing.Slot(rawValue: item["context"]!.text!)!, invitation: wrong)
            }
        }
        let unknown = vector["reject_unknown_slot_field"]!
        reject(unknown["reason"]!.text!) { try SyncPairing.open(unknown["object"]!, slot: .join, invitation: invitation) }
        let join = slots["join"]!["object"]!
        let accept = slots["accept"]!["object"]!
        XCTAssertEqual(.string(try SyncPairing.check(join)), vector["check"])
        let pinned = try pin(roster, through: ["genesis", "admitted"])
        try SyncPairing.verifyAcceptance(accept, join: join, pin: pinned)
        XCTAssertEqual(pinned.latest?.wire, roster["chain"]!["admitted"])
        XCTAssertFalse(try SyncPairing.floors(accept["heads"]!).isEmpty)
        for bad in vector["reject_accept"]!.items! {
            let history = bad["chain"]!.items!.map { roster["chain"]![$0.text!]! }
            reject(bad["reason"]!.text!) {
                let pin = try SyncPairing.history(history, genesis: invitation.genesis, workspace: bad["workspace"]!.text!)
                try SyncPairing.verifyAcceptance(accept, join: join, pin: pin)
            }
        }
    }

    func testRecovery() async throws {
        let vector = try fixture("recovery")
        let roster = try fixture("roster")
        let key = try SyncRecoveryKey(seed: hex(vector["seed_hex"]))
        let workspace = vector["workspace"]!.text!
        let chain = roster["chain"]!.setting("forged", vector["forged"])
        for item in vector["history"]!.items! {
            let history = item["chain"]!.items!.map { chain[$0.text!]! }
            let minimum = item["minimum"]!.number!
            if let reason = item["reason"]?.text {
                reject(reason) { try key.history(history, workspace: workspace, minimum: minimum) }
            } else {
                XCTAssertEqual(try key.history(history, workspace: workspace, minimum: minimum).latest?.wire, history.last!)
            }
        }
        let challenge = try hex(vector["challenge_hex"])
        let issued = vector["issued_at"]!.number!
        let signing = try key.points["signing"]
        let auth = vector["auth"]!
        let rejects = vector["auth_reject"]!
        var state = SyncRecoveryChallenge(workspace: workspace, challenge: challenge, issuedAt: issued)
        try state.authenticate(auth, signing: signing, now: issued + 299)
        reject(rejects["used"]!.text!) { try state.authenticate(auth, signing: signing, now: issued + 299) }
        var expired = SyncRecoveryChallenge(workspace: workspace, challenge: challenge, issuedAt: issued)
        reject(rejects["expired"]!.text!) { try expired.authenticate(auth, signing: signing, now: issued + 300) }
        reject(rejects["wrong_challenge"]!.text!) {
            try SyncRecoveryKey.verifyAuth(auth, signing: signing, workspace: workspace, challenge: Data(count: 32))
        }
        try SyncRecoveryKey.verifyTakeover(SyncRoster(vector["takeover"]!), previous: SyncRoster(chain["admitted"]!),
            kept: Set(vector["kept"]!.items!.map { $0.text! }), heads: SyncPairing.floors(roster["current_heads"]!))
    }

    func testGrowth() async throws {
        let vector = try fixture("growth")
        let roster = try fixture("roster")
        var chain = roster["chain"]!
        for name in ["source", "historical", "added"] { chain = chain.setting(SyncJSONKey(name), vector[name]) }
        let heads = try SyncPairing.floors(roster["current_heads"]!)
        for (name, item) in vector["publication"]!.dictionary! {
            let old = try item["previous"]?.text.map { try SyncRoster(chain[$0]!) }
            let candidate = try SyncRoster(chain[name.text]!)
            let packets = item["packets"]!.items!
            let expected = Set(item["required"]!.items!.map {
                SyncKeyPacket.Index(collection: $0.items![0].text!, generation: $0.items![1].number!, recipient: $0.items![2].text!)
            })
            XCTAssertEqual(SyncKeyPacket.required(previous: old, candidate: candidate), expected)
            try SyncKeyPacket.verifyPublication(previous: old, candidate: candidate, packets: packets, heads: heads)
            reject(vector["reject_duplicate"]!.text!) {
                try SyncKeyPacket.verifyPublication(previous: old, candidate: candidate, packets: packets + packets.prefix(1), heads: heads)
            }
            let missing = vector["reject_missing"]!
            if let index = packets.firstIndex(where: { $0["collection"] == missing["collection"] }) {
                var fewer = packets
                fewer.remove(at: index)
                reject(missing["reason"]!.text!) {
                    try SyncKeyPacket.verifyPublication(previous: old, candidate: candidate, packets: fewer, heads: heads)
                }
            }
        }
        let strict = vector["strict"]!
        let reason = strict["reason"]!.text!
        let objects = strict["objects"]!
        reject(reason) { try SyncRoster(objects["roster"]!) }
        reject(reason) { try SyncHead(objects["head"]!) }
        reject(reason) { try SyncRecord(objects["record"]!) }
        reject(reason) { try SyncKeyPacket(objects["keypacket"]!) }
        for (name, item) in vector["records"]!.dictionary! {
            let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex(item["private_scalar_hex"]))
            if name.text == "bad-known-field" {
                reject(item["result"]!.text!) { try SyncRecord(item["record"]!).open(key) }
            } else {
                XCTAssertEqual(try SyncRecord(item["record"]!).open(key), value(item["result"]))
            }
        }
        let pinned = try pin(roster, through: ["genesis"])
        let head = try SyncHead(vector["head"]!)
        var reader = SyncReader(scope: head.scope)
        let future = vector["records"]!["unknown-collection"]!["record"]!
        XCTAssertEqual(try reader.page(head: head.wire, records: [future], pin: pinned, drained: true).state, "current")
        XCTAssertEqual(reader.visible.digest.count, 1)
    }

    func testUsage() async throws {
        let vector = try fixture("usage")
        func identity(_ item: SyncJSON) throws -> SyncJSON {
            let harness = try XCTUnwrap(Harness(rawValue: item["harness"]!.text!))
            let ids = item["ids"]!.items!.map(\.text)
            let native = ids.count == 1 ? UsageNativeIdentity(item["kind"]!.text!, ids[0])
                : UsageNativeIdentity(item["kind"]!.text!, ids[0], ids[1])
            return SyncUsage.id(harness: harness, native: native).map(SyncJSON.string) ?? .null
        }
        for item in vector["identities"]!.items! {
            let harness = item["harness"]!.text!
            let bytes = Data(item["jsonl"]!.text!.utf8)
            for path in item["paths"]!.items! {
                let log = try SyncJSON.decode(bytes)
                var native: [String: String] = [:]
                switch harness {
                case "claudeCode":
                    native["message_id"] = log["message"]?["id"]?.text
                    native["request_id"] = log["requestId"]?.text
                case "grokBuild":
                    let params = log["params"]!
                    native["event_id"] = params["_meta"]?["eventId"]?.text
                    if let model = item["model_row"]?.text, params["update"]?["usage"]?["modelUsage"]?[model] != nil {
                        native["model"] = model
                    }
                default: native["response_id"] = log["payload"]?["response_id"]?.text
                }
                XCTAssertEqual(.object(Dictionary(uniqueKeysWithValues: native.map {
                    (SyncJSONKey($0.key), .string($0.value))
                })), item["native"])
                XCTAssertEqual(try identity(item), item["id"], path.text ?? "")
            }
        }
        for item in vector["tuples"]!.items! {
            XCTAssertEqual(try identity(item), item["id"], item["harness"]!.text!)
        }
        let device = try SyncUsage.validateDevice(vector["device"]!)
        XCTAssertNil(device["future_display"])
        XCTAssertEqual(device["at"], vector["device"]!["at"])
        XCTAssertEqual(device["heads"], vector["device"]!["heads"])
        for item in vector["cases"]!.items! {
            let reports = item["reports"]!.items!.map { vector["reports"]![$0.text!]! }
            let replacements = Dictionary(uniqueKeysWithValues: (item["replacements"]?.dictionary ?? [:]).map {
                ($0.key.text, $0.value.text!)
            })
            for order in [reports, Array(reports.reversed())] {
                let count = { try SyncUsage.count(order, replacements: replacements, includeLegacy: item["include_legacy"] == .bool(true)) }
                if let reason = item["reason"]?.text {
                    reject(reason, count)
                } else {
                    let result = try count()
                    let winners = result["events"]!.items!.map { $0["device"]!.text! }.sorted()
                    XCTAssertEqual(.array(winners.map(SyncJSON.string)), item["winners"])
                    XCTAssertEqual(Int64(result["legacy"]!.items!.count), item["legacy_count"]?.number ?? 0)
                    XCTAssertEqual(result["totals"]!["in"]!.number, item["total_in"]?.number ?? Int64(winners.count * 10))
                    if let expected = item["total_out"] { XCTAssertEqual(result["totals"]!["out"], expected) }
                }
            }
        }
    }
}
