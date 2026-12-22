import Foundation

struct SyncLibraryVersion: Equatable, Codable, Sendable {
    let hash: String
    let base: String?
    // Resolutions and descendants have revision IDs distinct from content IDs.
    let parents: [String]?
    let history: [String]?
    let resolutions: [String: String]?

    static let ancestryLimit = 96
    static let resolutionLimit = 16

    var directParents: [String] { parents ?? base.map { [$0] } ?? [] }

    /// The parent set identifies a fork independently of the chosen bytes.
    var fork: String? {
        guard let parents, parents.count > 1 else { return nil }
        return SyncLibraryArchive.digest(Data(parents.joined(separator: ",").utf8))
    }

    var decisions: [String: String] {
        var result = resolutions ?? [:]
        if let fork { result[fork] = hash }
        return result
    }

    init(content: Data, parents: [String], history: [String], resolutions: [String: String] = [:]) {
        let parents = Array(Set(parents)).sorted()
        let history = Array(Set(history).subtracting(parents)).sorted()
        self.parents = parents
        self.history = history
        self.resolutions = resolutions.isEmpty ? nil : resolutions
        base = nil
        let witnesses = resolutions.keys.sorted().map { $0 + ":" + resolutions[$0, default: ""] }
        let ancestry = parents.joined(separator: ",") + "\0" + history.joined(separator: ",") + "\0" + witnesses.joined(separator: ",")
        hash = SyncLibraryArchive.digest(Data("library-v2\0".utf8) + Data(ancestry.utf8) + Data([0]) + content)
    }

    init(content: Data, base: String?, setting: Bool = false) {
        let input: Data
        if setting, let base {
            input = Data("setting-v1\0".utf8) + Data(base.utf8) + Data([0]) + content
        } else {
            input = content
        }
        hash = SyncLibraryArchive.digest(input)
        self.base = base == hash ? nil : base
        parents = nil
        history = nil
        resolutions = nil
    }

    init?(wire: SyncJSON) {
        guard let hash = wire["hash"]?.text, SyncLibraryArchive.isDigest(hash),
              wire["base"] == .null || wire["base"]?.text.map(SyncLibraryArchive.isDigest) == true,
              wire["base"]?.text != hash else { return nil }
        self.hash = hash
        base = wire["base"]?.text
        if wire["parents"] != nil || wire["history"] != nil || wire["resolutions"] != nil {
            guard base == nil, let parents = Self.digests(wire["parents"], limit: 4_096), !parents.isEmpty,
                  let history = Self.digests(wire["history"]), !parents.contains(hash), !history.contains(hash),
                  Set(parents).isDisjoint(with: history) else { return nil }
            self.parents = parents
            self.history = history
            if let carried = wire["resolutions"] {
                guard let fields = try? carried.map(), (1...Self.resolutionLimit).contains(fields.count) else { return nil }
                var witnesses: [String: String] = [:]
                for (fork, value) in fields {
                    guard SyncLibraryArchive.isDigest(fork.text), let decision = value.text,
                          decision != hash, SyncLibraryArchive.isDigest(decision) else { return nil }
                    witnesses[fork.text] = decision
                }
                resolutions = witnesses
            } else {
                resolutions = nil
            }
        } else {
            parents = nil
            history = nil
            resolutions = nil
        }
    }

    func fields(_ extra: [SyncJSONKey: SyncJSON]) -> SyncJSON {
        var fields = extra
        fields["hash"] = .string(hash)
        fields["base"] = base.map(SyncJSON.string) ?? .null
        if let parents, let history {
            fields["parents"] = .array(parents.map(SyncJSON.string))
            fields["history"] = .array(history.map(SyncJSON.string))
        }
        if let resolutions {
            fields["resolutions"] = .object(Dictionary(uniqueKeysWithValues: resolutions.map { (SyncJSONKey($0.key), .string($0.value)) }))
        }
        return .object(fields)
    }

    private static func digests(_ value: SyncJSON?, limit: Int = ancestryLimit) -> [String]? {
        guard let elements = value?.items, elements.count <= limit else { return nil }
        let hashes = elements.compactMap(\.text)
        guard hashes.count == elements.count, hashes == Array(Set(hashes)).sorted(),
              hashes.allSatisfy(SyncLibraryArchive.isDigest) else { return nil }
        return hashes
    }
}

struct SyncLibraryValue: Equatable, Sendable {
    let version: SyncLibraryVersion
    let content: Data
    var modifiedAt: Date? = nil

    init(_ content: Data, base: String? = nil, setting: Bool = false) {
        self.content = content
        version = SyncLibraryVersion(content: content, base: base, setting: setting)
    }

    init(_ content: Data, parents: [String], history: [String], resolutions: [String: String] = [:]) {
        self.content = content
        version = SyncLibraryVersion(content: content, parents: parents, history: history, resolutions: resolutions)
    }

    init?(_ content: Data, version: SyncLibraryVersion, setting: Bool = false, modifiedAt: Date? = nil) {
        let expected = version.parents.map {
            SyncLibraryVersion(content: content, parents: $0, history: version.history ?? [], resolutions: version.resolutions ?? [:])
        }
            ?? SyncLibraryVersion(content: content, base: version.base, setting: setting)
        guard expected.hash == version.hash else { return nil }
        self.modifiedAt = modifiedAt
        self.content = content
        self.version = version
    }
}

struct SyncLibraryRecords {
    static let collection = SyncCollection.library
    static let chunkSize = 384 << 10
    static let instructionLimit = 256 << 10
    static let maximumChunks = (SyncLibraryArchive.limit + chunkSize - 1) / chunkSize

    var records: [String: SyncJSON] = [:]
    var values: [DeviceSyncLibraryItemID: SyncLibraryValue] = [:]
    var removed: Set<String> = []

    init(_ wire: [SyncJSON]) {
        var duplicated: Set<String> = []
        for payload in wire {
            guard payload["v"] == .int(1), let id = payload["id"]?.text,
                  id.utf8.count <= 300, !duplicated.contains(id) else { continue }
            if records.updateValue(payload, forKey: id) != nil {
                records[id] = nil
                duplicated.insert(id)
            }
        }
        for (id, payload) in records {
            switch payload["kind"]?.text {
            case "skill":
                guard id.hasPrefix("skill/") else { continue }
                let name = String(id.dropFirst(6))
                guard (try? SyncLibraryArchive.validateName(name)) != nil else { continue }
                if payload["removed"] == .bool(true) {
                    removed.insert(name)
                } else if let version = SyncLibraryVersion(wire: payload),
                          let content = contents(under: id, payload: payload, version: version),
                          let entries = try? SyncLibraryArchive.decode(content) {
                    let modifiedAt = payload["modified_at"]?.number.map { Date(timeIntervalSince1970: Double($0)) }
                    guard var value = SyncLibraryValue(content, version: version, modifiedAt: modifiedAt) else { continue }
                    let shared = SyncLibraryArchive.portableEntries(entries)
                    if shared.count != entries.count {
                        guard version.parents == nil, let filtered = try? SyncLibraryArchive.encode(shared) else { continue }
                        value = SyncLibraryValue(filtered, parents: [version.hash], history: version.directParents)
                        value.modifiedAt = modifiedAt
                    }
                    values[.skill(name)] = value
                }
            case "instructions" where id == "instructions":
                if let version = SyncLibraryVersion(wire: payload),
                   let content = Self.bytes(payload["text"], limit: Self.instructionLimit),
                   let text = String(data: content, encoding: .utf8),
                   !text.contains("<!-- vibebar:local-only -->"),
                   !text.contains("<!-- /vibebar:local-only -->") {
                    values[.instructions] = SyncLibraryValue(content, version: version)
                }
            case "settings" where id == "settings":
                for key in DeviceSyncLibrarySetting.allCases {
                    guard let field = payload["values"]?[key.rawValue],
                          let version = SyncLibraryVersion(wire: field),
                          let fieldValue = field["value"] else { continue }
                    let value = key.isBoolean ? fieldValue.boolean.map { $0 ? "true" : "false" } : fieldValue.text
                    guard let value, value.utf8.count <= 80, key.documentValue(value) != nil else { continue }
                    values[.setting(key)] = SyncLibraryValue(Data(value.utf8), version: version, setting: true)
                }
            default: continue
            }
        }
    }

    private func contents(under id: String, payload: SyncJSON, version: SyncLibraryVersion) -> Data? {
        guard let length = payload["size"]?.number, (1...Int64(SyncLibraryArchive.limit)).contains(length),
              let count = payload["parts"]?.number, (1...Int64(Self.maximumChunks)).contains(count),
              count == (length + Int64(Self.chunkSize) - 1) / Int64(Self.chunkSize) else { return nil }
        var content = Data()
        for index in 0..<Int(count) {
            guard let part = records[Self.partID(id, version.hash, index)], part["kind"] == .string("skill_part"),
                  let bytes = Self.bytes(part["data"], limit: Self.chunkSize),
                  bytes.count == min(Self.chunkSize, Int(length) - content.count) else { return nil }
            content.append(bytes)
        }
        return content
    }

    private static func bytes(_ value: SyncJSON?, limit: Int) -> Data? {
        guard let text = value?.text, text.utf8.count <= 4 * ((limit + 2) / 3),
              let data = Data(base64Encoded: text), data.count <= limit else { return nil }
        return data
    }

    static func partID(_ id: String, _ hash: String, _ index: Int) -> String {
        "\(id)/part/\(hash)/\(index)"
    }

    static func record(_ id: String, kind: String, fields: [SyncJSONKey: SyncJSON] = [:]) -> SyncJSON {
        .object(fields.merging(["v": .int(1), "id": .string(id), "kind": .string(kind)]) { _, value in value })
    }

    static func skill(_ id: String, _ value: SyncLibraryValue) -> [String: SyncJSON] {
        let count = (value.content.count + chunkSize - 1) / chunkSize
        var fields: [SyncJSONKey: SyncJSON] = ["v": .int(1), "id": .string(id), "kind": .string("skill"),
            "size": .int(Int64(value.content.count)), "parts": .int(Int64(count))]
        if let seconds = value.modifiedAt.flatMap(SyncQuota.seconds) { fields["modified_at"] = .int(seconds) }
        var records = [id: value.version.fields(fields)]
        for index in 0..<count {
            let offset = index * chunkSize
            let data = value.content.subdata(in: offset..<min(offset + chunkSize, value.content.count))
            let part = partID(id, value.version.hash, index)
            records[part] = record(part, kind: "skill_part", fields: ["data": .string(data.base64EncodedString())])
        }
        return records
    }

    static func instructions(_ value: SyncLibraryValue) -> SyncJSON {
        value.version.fields(["v": .int(1), "id": .string("instructions"), "kind": .string("instructions"),
                              "text": .string(value.content.base64EncodedString())])
    }

    static func settings(_ values: [DeviceSyncLibrarySetting: SyncLibraryValue]) -> SyncJSON {
        let fields = Dictionary(uniqueKeysWithValues: values.map { key, item in
            let text = String(decoding: item.content, as: UTF8.self)
            let value: SyncJSON = key.isBoolean ? .bool(text == "true") : .string(text)
            return (SyncJSONKey(key.rawValue), item.version.fields(["value": value]))
        })
        return record("settings", kind: "settings", fields: ["values": .object(fields)])
    }
}
