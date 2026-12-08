import Foundation

struct SyncLibraryVersion: Equatable, Codable, Sendable {
    let hash: String
    let base: String?

    init(content: Data, base: String?, setting: Bool = false) {
        let input: Data
        if setting, let base {
            input = Data("setting-v1\0".utf8) + Data(base.utf8) + Data([0]) + content
        } else {
            input = content
        }
        hash = SyncLibraryArchive.digest(input)
        self.base = base == hash ? nil : base
    }

    init?(wire: SyncJSON) {
        guard let hash = wire["hash"]?.text, SyncLibraryArchive.isDigest(hash),
              wire["base"] == .null || wire["base"]?.text.map(SyncLibraryArchive.isDigest) == true,
              wire["base"]?.text != hash else { return nil }
        self.hash = hash
        base = wire["base"]?.text
    }

    func fields(_ extra: [SyncJSONKey: SyncJSON]) -> SyncJSON {
        .object(extra.merging(["hash": .string(hash), "base": base.map(SyncJSON.string) ?? .null]) { _, value in value })
    }
}

struct SyncLibraryValue: Equatable, Sendable {
    let version: SyncLibraryVersion
    let content: Data

    init(_ content: Data, base: String? = nil, setting: Bool = false) {
        self.content = content
        version = SyncLibraryVersion(content: content, base: base, setting: setting)
    }

    init?(_ content: Data, version: SyncLibraryVersion, setting: Bool = false) {
        guard SyncLibraryVersion(content: content, base: version.base, setting: setting).hash == version.hash else { return nil }
        self.content = content
        self.version = version
    }
}

struct SyncLibraryRecords {
    static let collection = "library"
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
                          (try? SyncLibraryArchive.decode(content)) != nil {
                    values[.skill(name)] = SyncLibraryValue(content, version: version)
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
        var records: [String: SyncJSON] = [
            id: value.version.fields(["v": .int(1), "id": .string(id), "kind": .string("skill"),
                                      "size": .int(Int64(value.content.count)), "parts": .int(Int64(count))])
        ]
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
