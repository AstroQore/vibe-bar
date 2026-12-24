import CryptoKit
import Foundation
import zlib

public struct SyncScope: Hashable, Sendable {
    public let workspace: String
    public let collection: String
    public let owner: String

    public init(workspace: String, collection: String, owner: String) {
        self.workspace = workspace
        self.collection = collection
        self.owner = owner
    }

    public init(_ wire: SyncJSON) throws {
        try wire.checkVersion()
        workspace = try wire["workspace"]!.uuid()
        collection = try wire["collection"]!.collection()
        owner = try wire["owner"]!.uuid()
    }

    public var fields: SyncJSON {
        .object(["v": .int(2), "workspace": .string(workspace), "collection": .string(collection), "owner": .string(owner)])
    }
}

public struct SyncRecord: Sendable {
    public static let limit = 1 << 20
    public static let inflatedLimit = 8 << 20
    private static let fields: [SyncJSONKey] = ["v", "workspace", "collection", "owner", "generation", "key", "head", "deleted"]

    public let scope: SyncScope
    public let key: Data
    public let number: Int64
    public let generation: Int64
    public let deleted: Bool
    public let wire: SyncJSON
    public let bytes: Data

    public var bucket: Int { Int(key.first!) }
    public var commitment: Data { key + SyncCrypto.bigEndian(UInt64(number)) + SyncCrypto.sha(bytes) }

    public init(_ wire: SyncJSON) throws {
        try wire.shape(Self.fields + SyncCrypto.sealFields)
        bytes = try wire.encoded()
        try syncRequire(bytes.count <= Self.limit, "record_size")
        scope = try SyncScope(wire)
        generation = try wire["generation"]!.integer(1)
        key = try SyncCrypto.binary(wire["key"], 32)
        number = try wire["head"]!.integer(1)
        guard let deleted = wire["deleted"]!.boolean else { throw SyncProtocolError("invalid_boolean") }
        self.deleted = deleted
        try SyncCrypto.validateSeal(wire.without(Self.fields))
        self.wire = wire
    }

    private static func info(_ scope: SyncScope, generation: Int64, key: Data, number: Int64) -> Data {
        SyncCrypto.fields(.text(SyncCrypto.label + "record"), .text(scope.workspace), .text(scope.collection),
                          .number(UInt64(generation)), .text(scope.owner), .text(SyncCrypto.b64(key)), .number(UInt64(number)))
    }

    public static func make(_ header: SyncJSON, recipient: SyncJSON?, payload: SyncJSON, compress: Bool = false,
                     ephemeral: P256.KeyAgreement.PrivateKey = .init(), nonce: Data? = nil) throws -> Self {
        try header.shape(fields)
        let scope = try SyncScope(header)
        let generation = try header["generation"]!.integer(1)
        let number = try header["head"]!.integer(1)
        let key = try SyncCrypto.binary(header["key"], 32)
        guard let deleted = header["deleted"]!.boolean else { throw SyncProtocolError("invalid_boolean") }
        _ = try validatePayload(payload, collection: scope.collection, deleted: deleted, owner: scope.owner)
        let raw = try payload.encoded()
        try syncRequire(raw.count <= (scope.collection == SyncCollection.usageSummary ? payloadLimit(scope.collection) : inflatedLimit), "inflated_size")
        let plaintext = compress ? Data([1]) + (try deflate(raw)) : Data([0]) + raw
        let sealed = try SyncCrypto.seal(recipient, info: info(scope, generation: generation, key: key, number: number),
                                         aad: header.encoded(), plaintext: plaintext, ephemeral: ephemeral, nonce: nonce)
        return try Self(header.merging(sealed))
    }

    public func open(_ recipient: P256.KeyAgreement.PrivateKey) throws -> SyncJSON? {
        try open(recipient, preserveLegacyRejection: false)
    }

    package func open(_ recipient: P256.KeyAgreement.PrivateKey, preserveLegacyRejection: Bool) throws -> SyncJSON? {
        guard Self.known(scope.collection) else { return nil }
        let header = wire.without(SyncCrypto.sealFields)
        let plaintext = try SyncCrypto.open(recipient, info: Self.info(scope, generation: generation, key: key, number: number),
                                            aad: header.encoded(), sealed: wire.without(Self.fields))
        let isSummary = scope.collection == SyncCollection.usageSummary
        let raw: Data
        switch plaintext.first {
        case 0: raw = Data(plaintext.dropFirst())
        case 1:
            do {
                raw = try Self.inflate(Data(plaintext.dropFirst()),
                                       limit: isSummary ? 1 << 20 : Self.payloadLimit(scope.collection))
            } catch let error as SyncProtocolError where isSummary && error.code == "inflated_size" {
                return nil
            }
        default: throw SyncProtocolError("compression_mode")
        }
        if isSummary, raw.count > SyncCollection.usageDayPayloadLimit { return nil }
        try syncRequire(raw.count <= Self.payloadLimit(scope.collection), "inflated_size")
        let value = try SyncJSON.parse(raw)
        let validated = try Self.validatePayload(value, collection: scope.collection, deleted: deleted, owner: scope.owner)
        if validated == nil, preserveLegacyRejection, !deleted, scope.collection == "usage",
           value["kind"] == .string("usage_legacy_hour"), let subject = value["subject"]?.text,
           subject.hasPrefix("s-"), UsageSummaryInput.isSubjectID(subject) {
            // Keep only the identity needed by the Mac index. This marker is local.
            return .object(["kind": .string("local_legacy_part_rejected"), "subject": .string(subject)])
        }
        return validated
    }

    public static func known(_ collection: String) -> Bool { ["device", "usage", "quota", SyncCollection.quotaForecast, SyncCollection.usageSummary, "session", "transcript", "request", SyncCollection.library].contains(collection) }

    private static func validatePayload(_ value: SyncJSON, collection: String, deleted: Bool, owner: String) throws -> SyncJSON? {
        if deleted {
            try value.shape([])
            return value
        }
        switch collection {
        case "device": return try SyncUsage.validateDevice(value)
        case "usage": return try SyncUsage.validatePayload(value)
        case SyncCollection.usageSummary: return SyncUsageSummary.validate(value, collection: collection, owner: owner)
        case "quota": return value["kind"] == .string("quota_snapshot") && value["schema"] == .int(1) ? value : nil
        case SyncCollection.quotaForecast:
            return value["kind"] == .string("quota_forecast_lane") && value["schema"] == .int(1) ? value : nil
        case "session": return value["kind"] == .string("session_block") && value["schema"] == .int(1) ? value : nil
        case "transcript":
            return value["schema"] == .int(1) && value["kind"] == .string("transcript") ? value : nil
        case "request":
            return value["schema"] == .int(1) && ["transcript_request", "transcript_response"].contains(value["kind"]?.text ?? "") ? value : nil
        // Scope-specific validation happens per item, after head verification.
        case SyncCollection.library: return value
        default: return nil
        }
    }

    private static func deflate(_ data: Data) throws -> Data {
        var size = compressBound(uLong(data.count))
        var compressed = Data(count: Int(size))
        let status = compressed.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                compress2(out.bindMemory(to: Bytef.self).baseAddress, &size,
                          input.bindMemory(to: Bytef.self).baseAddress, uLong(data.count), Z_DEFAULT_COMPRESSION)
            }
        }
        try syncRequire(status == Z_OK, "invalid_zlib")
        return Data(compressed.prefix(Int(size)))
    }

    private static func payloadLimit(_ collection: String) -> Int {
        switch collection {
        case SyncCollection.usageSummary: SyncCollection.usageDayPayloadLimit
        case "quota": SyncCollection.quotaPayloadLimit
        case "session": SyncCollection.sessionBlockLimit
        case "transcript": SyncCollection.transcriptPayloadLimit
        case "request": 4 * 1024
        default: inflatedLimit
        }
    }

    private static func inflate(_ data: Data, limit: Int) throws -> Data {
        // Leave one byte beyond the limit to distinguish an exact-size
        // stream from one whose output exceeds the bound.
        var output = Data(count: limit + 1)
        var stream = z_stream()
        try syncRequire(inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK, "invalid_zlib")
        defer { inflateEnd(&stream) }
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                stream.next_out = out.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(out.count)
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                return zlib.inflate(&stream, Z_FINISH)
            }
        }
        try syncRequire(stream.total_out <= limit, "inflated_size")
        try syncRequire(status == Z_STREAM_END && stream.avail_in == 0, "invalid_zlib")
        return Data(output.prefix(Int(stream.total_out)))
    }
}

public struct SyncHead: Sendable {
    public static let label = SyncCrypto.label + "head"
    public let wire: SyncJSON
    public let scope: SyncScope
    public let number: Int64
    public let base: Int64
    public let complete: Bool
    public let count: Int64
    public let digest: Data
    public let roster: Int64
    public let checkpoint: SyncCheckpoint

    public init(_ wire: SyncJSON) throws {
        try wire.shape(["v", "workspace", "collection", "owner", "head", "previous", "base", "complete", "count",
                        "digest", "roster", "roster_hash", "signature"])
        scope = try SyncScope(wire)
        number = try wire["head"]!.integer(1)
        if number == 1 {
            try syncRequire(wire["previous"] == .null, "head_previous")
        } else {
            _ = try SyncCrypto.binary(wire["previous"], 32)
        }
        base = try wire["base"]!.integer(0, number)
        guard let complete = wire["complete"]!.boolean else { throw SyncProtocolError("invalid_boolean") }
        self.complete = complete
        count = try wire["count"]!.integer()
        digest = try SyncCrypto.binary(wire["digest"], 32)
        roster = try wire["roster"]!.integer(1)
        _ = try SyncCrypto.binary(wire["roster_hash"], 32)
        _ = try SyncCrypto.binary(wire["signature"], 64)
        checkpoint = try SyncCheckpoint(number: number, hash: SyncCrypto.b64(SyncCrypto.hash(Self.label, wire)))
        self.wire = wire
    }

    public func verify(pin: SyncRosterPin, scope: SyncScope) throws {
        try syncRequire(self.scope == scope, "wrong_owner_scope")
        guard let roster = pin.history[roster], wire["roster_hash"] == .string(roster.hash) else {
            throw SyncProtocolError("unknown_roster")
        }
        try syncRequire(roster.workspace == scope.workspace, "wrong_workspace")
        guard let owner = roster.devices[scope.owner], owner.writes(scope.collection) else {
            throw SyncProtocolError("write_grant")
        }
        try syncRequire(roster.collections[scope.collection] != nil, "unknown_collection")
        try SyncCrypto.verify(owner.wire["signing"], label: Self.label, object: wire, signature: wire["signature"])
    }

    public func verifyCheckpoint(pin: SyncRosterPin, scope: SyncScope, verified: SyncHead?, floor: SyncCheckpoint?) throws {
        try syncRequire(!pin.forked, "roster_fork")
        try verify(pin: pin, scope: scope)
        if let verified {
            try syncRequire(number >= verified.number, "head_rollback")
            if number == verified.number {
                try syncRequire(checkpoint == verified.checkpoint, "head_fork")
            }
            try syncRequire(base >= verified.base, "base_rollback")
        }
        if let floor {
            try syncRequire(number >= floor.number, "below_floor")
            if number == floor.number { try syncRequire(checkpoint == floor, "head_fork") }
        }
        if let owner = pin.latest?.devices[scope.owner], !owner.active {
            try syncRequire(owner.last?[scope.collection] == checkpoint, "revoked_last")
        }
    }
}

public struct SyncBucketDigest: Sendable {
    public static let empty = SyncCrypto.sha(Data())
    public private(set) var hashes = [Data](repeating: empty, count: 256)
    public private(set) var counts = [Int](repeating: 0, count: 256)

    public init() {}

    public var count: Int { counts.reduce(0, +) }
    public var digest: Data {
        var bytes = Data(capacity: 8192)
        for hash in hashes { bytes.append(hash) }
        return SyncCrypto.sha(bytes)
    }

    public mutating func set(bucket: Int, hash: Data, count: Int) {
        hashes[bucket] = hash
        counts[bucket] = count
    }

    public mutating func refresh(bucket: Int, entries: [Data]) {
        var bytes = Data(capacity: entries.count * 72)
        for entry in entries { bytes.append(entry) }
        set(bucket: bucket, hash: SyncCrypto.sha(bytes), count: entries.count)
    }

    public func verify(_ head: SyncHead) throws {
        try syncRequire(count == head.count, "count_mismatch")
        try syncRequire(digest == head.digest, "digest_mismatch")
    }
}

/// Each mutation copies only the affected bucket when another snapshot
/// references its rows. Unmodified content shares storage across snapshots.
public struct SyncRecordState: Sendable {
    public private(set) var buckets = [[Data: SyncRecord]](repeating: [:], count: 256)
    public private(set) var digest = SyncBucketDigest()

    public init() {}

    public var records: [SyncRecord] { buckets.flatMap { $0.values } }

    public static func digest(_ records: [SyncRecord]) throws -> SyncBucketDigest {
        try syncRequire(Set(records.map(\.key)).count == records.count, "duplicate_record")
        var state = Self()
        state.update(records)
        return state.digest
    }

    public mutating func update(_ records: [SyncRecord]) {
        var dirty: Set<Int> = []
        for record in records {
            buckets[record.bucket][record.key] = record
            dirty.insert(record.bucket)
        }
        refresh(dirty)
    }

    public mutating func drop(before base: Int64) {
        var dirty: Set<Int> = []
        for i in buckets.indices {
            let kept = buckets[i].filter { $0.value.number >= base }
            if kept.count != buckets[i].count {
                buckets[i] = kept
                dirty.insert(i)
            }
        }
        refresh(dirty)
    }

    private mutating func refresh(_ dirty: Set<Int>) {
        for i in dirty {
            let values = buckets[i].values.sorted { $0.key.lexicographicallyPrecedes($1.key) }
            digest.refresh(bucket: i, entries: values.map(\.commitment))
        }
    }
}

public struct SyncReader: Sendable {
    public private(set) var latest: SyncHead?
    public private(set) var verified: SyncHead?
    public private(set) var visibleHead: SyncHead?
    public private(set) var visible = SyncRecordState()
    private var staged = SyncRecordState()
    private var changed: [Data: SyncRecord] = [:]
    public let scope: SyncScope
    public let floor: SyncCheckpoint?

    public init(scope: SyncScope, floor: SyncCheckpoint? = nil) {
        self.scope = scope
        self.floor = floor
    }

    public mutating func page(head: SyncJSON?, records: [SyncJSON], pin: SyncRosterPin,
                       drained: Bool) throws -> (state: String, reason: String?) {
        let incoming = try records.map(SyncRecord.init)
        try syncRequire(incoming.allSatisfy { $0.scope == scope }, "wrong_owner_scope")
        let retained = incoming.filter { $0.number >= (verified?.base ?? 0) }
        for record in retained { changed[record.key] = record }
        staged.update(retained)
        if let head { latest = try SyncHead(head) }
        guard drained else { return ("pending", nil) }
        do {
            guard let head = latest else { throw SyncProtocolError("missing_head") }
            try head.verifyCheckpoint(pin: pin, scope: scope, verified: verified, floor: floor)
            var candidate = staged
            let reset = head.base > (verified?.base ?? 0)
            if reset { candidate.drop(before: head.base) }
            try syncRequire(candidate.digest.count == head.count, "count_mismatch")
            let toCheck = reset ? candidate.records : Array(changed.values)
            for record in toCheck {
                try syncRequire(record.number >= head.base && record.number <= head.number, "record_head")
                try syncRequire(record.generation <= (pin.latest?.collections[scope.collection]?.count ?? 0), "unknown_generation")
            }
            try candidate.digest.verify(head)
            staged = candidate
            changed.removeAll()
            verified = head
            guard head.complete else {
                if pin.latest?.devices[scope.owner]?.last?[scope.collection] == head.checkpoint {
                    visible = SyncRecordState()
                    visibleHead = nil
                }
                return ("incomplete", nil)
            }
            visibleHead = head
            visible = candidate
            return ("current", nil)
        } catch let error as SyncProtocolError {
            let conflict = ["head_rollback", "head_fork", "roster_fork"].contains(error.code)
            return (conflict ? "conflict" : "incomplete", error.code)
        }
    }
}

public struct SyncCommitState: Sendable {
    public let scope: SyncScope
    public private(set) var head: SyncHead?
    public private(set) var records = SyncRecordState()
    public private(set) var lastBytes: Data?

    public init(scope: SyncScope) {
        self.scope = scope
    }

    public mutating func apply(_ bytes: Data, pin: SyncRosterPin) throws -> String {
        if bytes == lastBytes { return "repeated" }
        try syncRequire(bytes.count <= 4 << 20, "commit_size")
        let wire = try SyncJSON.parse(bytes)
        try wire.shape(["head", "records"])
        let new = try SyncHead(wire["head"]!)
        try new.verify(pin: pin, scope: scope)
        try syncRequire(!pin.forked, "roster_fork")
        let number = (head?.number ?? 0) + 1
        try syncRequire(new.number == number && new.wire["previous"] == (head.map { .string($0.checkpoint.hash) } ?? .null),
                        "head_conflict")
        try syncRequire(new.base == (head?.base ?? 0) || new.base == number, "invalid_base")
        try syncRequire(pin.latest?.devices[scope.owner]?.writes(scope.collection) == true, "write_grant")
        let generation = pin.latest?.collections[scope.collection]?.count ?? 0
        var next = new.base == number ? SyncRecordState() : records
        let changes = try wire["records"]!.list("invalid_records").map(SyncRecord.init)
        var keys: Set<Data> = []
        for record in changes {
            try syncRequire(record.scope == scope, "wrong_owner_scope")
            try syncRequire(record.number == number, "record_head")
            try syncRequire(record.generation == generation, "stale_generation")
            try syncRequire(keys.insert(record.key).inserted, "duplicate_record")
        }
        next.update(changes)
        try next.digest.verify(new)
        self.head = new
        records = next
        lastBytes = bytes
        return "applied"
    }
}
