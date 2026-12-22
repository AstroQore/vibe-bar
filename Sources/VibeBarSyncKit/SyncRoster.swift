import CryptoKit
import Foundation

public enum SyncDeviceKind: String, Sendable { case full, source }

public enum SyncGrant: String, Sendable {
    case read = "r", write = "w", readWrite = "rw"
}

public struct SyncCheckpoint: Equatable, Sendable {
    public let number: Int64
    public let hash: String

    public init(number: Int64, hash: String) {
        self.number = number
        self.hash = hash
    }

    public init(_ wire: SyncJSON) throws {
        try wire.shape(["head", "hash"])
        number = try wire["head"]!.integer(1)
        _ = try SyncCrypto.binary(wire["hash"], 32)
        hash = wire["hash"]!.text!
    }

    public var wire: SyncJSON { .object(["head": .int(number), "hash": .string(hash)]) }

    public static func decode(_ wire: SyncJSON) throws -> [String: Self] {
        var values: [String: Self] = [:]
        for (key, value) in try wire.map() {
            values[try SyncJSON.string(key.text).collection()] = try Self(value)
        }
        return values
    }

    public static func encode(_ values: [String: Self]) -> SyncJSON {
        .object(Dictionary(uniqueKeysWithValues: values.map { (SyncJSONKey($0.key), $0.value.wire) }))
    }
}

public struct SyncRoster: Equatable, Sendable {
    public static let label = SyncCrypto.label + "roster"

    public struct Device: Equatable, Sendable {
        public let wire: SyncJSON
        public let id: String
        public let kind: SyncDeviceKind
        public let active: Bool
        public let grants: [String: SyncGrant]
        public let last: [String: SyncCheckpoint]?

        public init(_ wire: SyncJSON, collections: Set<String>) throws {
            try wire.shape(["id", "kind", "status", "signing", "agreement", "grants"], optional: ["last"])
            self.wire = wire
            id = try wire["id"]!.uuid()
            guard let kind = SyncDeviceKind(rawValue: wire["kind"]!.text ?? "") else {
                throw SyncProtocolError("device_kind")
            }
            self.kind = kind
            try syncRequire(wire["status"] == .string("active") || wire["status"] == .string("revoked"), "device_status")
            active = wire["status"] == .string("active")
            _ = try SyncCrypto.point(wire["signing"])
            _ = try SyncCrypto.point(wire["agreement"])
            var grants: [String: SyncGrant] = [:]
            for (key, value) in try wire["grants"]!.map("invalid_grant") {
                let name = try SyncJSON.string(key.text).collection()
                try syncRequire(collections.contains(name), "unknown_collection")
                guard let grant = SyncGrant(rawValue: value.text ?? "") else { throw SyncProtocolError("invalid_grant") }
                grants[name] = grant
            }
            if active {
                try syncRequire(wire["last"] == nil, "unknown_field")
                if kind == .full {
                    try syncRequire(collections.allSatisfy { grants[$0] == .readWrite }, "full_grant")
                }
                last = nil
            } else {
                guard let checkpoints = wire["last"] else { throw SyncProtocolError("missing_field") }
                last = try SyncCheckpoint.decode(checkpoints)
            }
            self.grants = grants
        }

        public func reads(_ collection: String) -> Bool {
            active && (grants[collection] == .read || grants[collection] == .readWrite)
        }

        public func writes(_ collection: String) -> Bool {
            active && (grants[collection] == .write || grants[collection] == .readWrite)
        }
    }

    public let wire: SyncJSON
    public let workspace: String
    public let version: Int64
    public let signer: String
    public let hash: String
    public let devices: [String: Device]
    public let collections: [String: [SyncJSON]]

    public init(_ wire: SyncJSON) throws {
        try wire.shape(["v", "workspace", "version", "previous", "recovery", "devices",
                        "collections", "signer", "signature"], optional: ["recovery_signature"])
        try wire.checkVersion()
        workspace = try wire["workspace"]!.uuid()
        version = try wire["version"]!.integer(1)
        if version == 1 {
            try syncRequire(wire["previous"] == .null, "broken_chain")
            try syncRequire(wire["recovery_signature"] != nil, "missing_field")
            _ = try SyncCrypto.binary(wire["recovery_signature"], 64)
        } else {
            _ = try SyncCrypto.binary(wire["previous"], 32)
            try syncRequire(wire["recovery_signature"] == nil, "unknown_field")
        }
        _ = try SyncCrypto.binary(wire["signature"], 64)
        signer = wire["signer"] == .string("recovery") ? "recovery" : try wire["signer"]!.uuid()
        let recovery = wire["recovery"]!
        try recovery.shape(["signing", "agreement"])
        _ = try SyncCrypto.point(recovery["signing"])
        _ = try SyncCrypto.point(recovery["agreement"])

        let entries = try wire["collections"]!.list("invalid_collections")
        try syncRequire(entries.count <= 64, "invalid_collections")
        var collections: [String: [SyncJSON]] = [:]
        var points: Set<Data> = []
        for entry in entries {
            try entry.shape(["name", "keys"])
            let name = try entry["name"]!.collection()
            try syncRequire(collections[name] == nil, "duplicate_collection")
            let keys = try entry["keys"]!.list("invalid_generations")
            try syncRequire(!keys.isEmpty, "invalid_generations")
            var generationPoints: [SyncJSON] = []
            for (index, key) in keys.enumerated() {
                try key.shape(["generation", "public"])
                try syncRequire(try key["generation"]!.integer(1) == index + 1, "generation_sequence")
                let point = try SyncCrypto.point(key["public"])
                try syncRequire(points.insert(point).inserted, "generation_key_reuse")
                generationPoints.append(key["public"]!)
            }
            collections[name] = generationPoints
        }
        let deviceEntries = try wire["devices"]!.list("invalid_devices")
        try syncRequire(!deviceEntries.isEmpty, "invalid_devices")
        var devices: [String: Device] = [:]
        for entry in deviceEntries {
            let device = try Device(entry, collections: Set(collections.keys))
            try syncRequire(devices[device.id] == nil, "duplicate_device")
            devices[device.id] = device
        }
        self.collections = collections
        self.devices = devices
        self.wire = wire
        hash = try SyncCrypto.b64(SyncCrypto.hash(Self.label, wire))
    }

    public func verify(after previous: Self? = nil, currentHeads: [String: [String: SyncCheckpoint]]? = nil,
                recoverySigning: SyncJSON? = nil) throws {
        let recovery = wire["recovery"]!
        guard let previous else {
            try syncRequire(version == 1, "broken_chain")
            guard devices.count == 1, collections["device"] != nil, let first = devices[signer],
                  first.kind == .full, first.active else { throw SyncProtocolError("invalid_genesis") }
            try syncRequire(collections.values.allSatisfy { $0.count == 1 }, "generation_sequence")
            try syncRequire(recoverySigning == nil || recovery["signing"] == recoverySigning, "recovery_key_mismatch")
            try SyncCrypto.verify(recovery["signing"], label: Self.label, object: wire, signature: wire["recovery_signature"])
            try SyncCrypto.verify(first.wire["signing"], label: Self.label, object: wire, signature: wire["signature"])
            return
        }

        try syncRequire(version == previous.version + 1 && wire["previous"] == .string(previous.hash), "broken_chain")
        try syncRequire(workspace == previous.workspace, "immutable_workspace")
        try syncRequire(recovery == previous.wire["recovery"], "immutable_recovery")
        let signing: SyncJSON?
        if signer == "recovery" {
            signing = recovery["signing"]
        } else {
            guard let device = previous.devices[signer] else { throw SyncProtocolError("self_admission") }
            try syncRequire(device.active && device.kind == .full, "unauthorized_signer")
            signing = device.wire["signing"]
        }
        try SyncCrypto.verify(signing, label: Self.label, object: wire, signature: wire["signature"])
        for (name, keys) in previous.collections {
            let updated = collections[name] ?? []
            try syncRequire(updated.prefix(keys.count).elementsEqual(keys), "immutable_generation")
            try syncRequire(updated.count <= keys.count + 1, "generation_sequence")
        }
        for (name, keys) in collections where previous.collections[name] == nil {
            try syncRequire(keys.count == 1, "generation_sequence")
        }

        for (id, old) in previous.devices {
            guard let new = devices[id] else { throw SyncProtocolError("device_removed") }
            if !old.active {
                try syncRequire(new == old, "immutable_revoked_device")
                continue
            }
            for field in ["kind", "signing", "agreement"] {
                try syncRequire(old.wire[field] == new.wire[field], "immutable_device_" + field)
            }
            if !new.active {
                try syncRequire(old.grants == new.grants, "revoked_grants_changed")
            }
            for (name, keys) in previous.collections {
                if old.reads(name), !new.reads(name) {
                    try syncRequire(collections[name]!.count > keys.count, "rotation_required")
                }
                if new.active, old.writes(name) {
                    try syncRequire(new.writes(name), "write_grant_removed")
                }
            }
            if !new.active, let currentHeads {
                try syncRequire(new.last == (currentHeads[id] ?? [:]), "stale_last")
            }
        }
        for (id, new) in devices where previous.devices[id] == nil {
            try syncRequire(new.active, "device_status")
        }
    }

    public static func signed(_ body: SyncJSON, by signing: P256.Signing.PrivateKey,
                       recovery: P256.Signing.PrivateKey? = nil) throws -> Self {
        var signed = try body.setting("signature", SyncCrypto.sign(signing, label: label, object: body))
        if let recovery {
            signed = try signed.setting("recovery_signature", SyncCrypto.sign(recovery, label: label, object: body))
        }
        return try Self(signed)
    }
}

public struct SyncRosterPin: Sendable {
    public enum Observation: String { case ignored, pinned, unconfirmed }

    public let genesis: String
    public private(set) var history: [Int64: SyncRoster] = [:]
    public private(set) var forked = false

    public var latest: SyncRoster? { history[Int64(history.count)] }

    public init(genesis: String) throws {
        _ = try SyncCrypto.binary(.string(genesis), 32)
        self.genesis = genesis
    }

    public mutating func observe(_ wire: SyncJSON, confirmed: Bool = true) throws -> Observation {
        guard confirmed else { return .unconfirmed }
        _ = try wire.map()
        let number = try (wire["version"] ?? .null).integer(1)
        if let latest, number < latest.version { return .ignored }
        let candidate = try SyncRoster(wire)
        try candidate.verify(after: history[number - 1])
        if (number == 1 && candidate.hash != genesis) ||
            (history[number].map { $0.hash != candidate.hash } ?? false) {
            forked = true
        }
        try syncRequire(!forked, "roster_fork")
        history[number] = candidate
        return .pinned
    }
}
