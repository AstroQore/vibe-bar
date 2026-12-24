import Foundation

public enum SyncUsage {
    private static let counts: [SyncJSONKey] = ["in", "out", "cr", "cw", "cw1h"]
    private static let eventFields: [SyncJSONKey] = ["id", "t", "m", "s"] + counts
    private static let optionalEventFields: [SyncJSONKey] = ["cost", "tier", "status", "project", "est", "source_day", "basis"]
    private static let hourFields: [SyncJSONKey] = ["schema", "kind", "id", "harness", "hour", "parser", "via", "events"]
    private static let legacyFields: [SyncJSONKey] = ["schema", "kind", "id", "harness", "day", "totals"]
    public static let maximumCost: Int64 = 10_000_000_000
    public static let legacyMetrics: [SyncJSONKey] = ["requests", "in", "out", "cr", "cw", "cw1h", "cost", "unpriced", "failed"]
    public static let coverageID = "coverage/usage"
    public static let coverage = SyncMutation(identifier: coverageID, payload: .object([
        "schema": .int(1), "kind": .string("usage_coverage"), "id": .string(coverageID)
    ]))

    public static func validDay(_ value: String) -> Bool {
        guard let time = try? calendarTime(value, isHour: false) else { return false }
        return (0...253_402_214_399).contains(time)
    }

    public static func validModel(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 256 && !text.hasPrefix("/") && !text.contains("\\")
            && text.unicodeScalars.contains(where: { scalar in
                switch scalar.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                     .decimalNumber, .letterNumber, .otherNumber:
                    return true
                default:
                    return false
                }
            })
            && !text.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
            })
    }

    public static func estimate(_ cost: Int64?, revision: String) -> SyncJSON {
        .object(["micros": cost.flatMap { (0...maximumCost).contains($0) ? .int($0) : nil } ?? .null,
                 "revision": .string(revision)])
    }

    public static func estimateCost(_ estimate: SyncJSON?) -> Int64? {
        guard let revision = estimate?["revision"]?.text, !revision.isEmpty, revision.utf8.count <= 128,
              revision.utf8.allSatisfy({ $0 == 45 || $0 == 95 || (48...57).contains($0)
                  || (65...90).contains($0) || (97...122).contains($0) }),
              let cost = estimate?["micros"]?.number, (0...maximumCost).contains(cost) else { return nil }
        return cost
    }

    public static func legacyMutation(id: String, harness: String, day: String, models: [String: [Int64]], toolTotal: Bool) -> SyncMutation {
        var total = Array(repeating: Int64(0), count: legacyMetrics.count)
        let rows = models.keys.sorted().map { model -> SyncJSON in
            let metrics = models[model]!
            for index in total.indices { total[index] += metrics[index] }
            return .array([.string(model)] + metrics.map(SyncJSON.int))
        }
        return SyncMutation(identifier: id, payload: .object([
            "schema": .int(1), "kind": .string("usage_legacy"), "id": .string(id),
            "harness": .string(harness), "day": .string(day), "models": .array(rows),
            "totals": .object(Dictionary(uniqueKeysWithValues: zip(legacyMetrics, total.map(SyncJSON.int)))),
            "tool_total": toolTotal ? .bool(true) : .null
        ]))
    }

    private static let deviceFields: [SyncJSONKey] = ["name", "platform", "app_version", "time_zone", "sources",
                                                       "roster", "sleep", "interval", "heads"]

    /// The native tuples currently preserved by the Swift scanners, keyed
    /// by the harness's wire name.
    public static let nativeIdentityKinds: [String: String] = [
        "codex": "response",
        "chatgptWork": "response",
        "claudeCode": "message-request",
        "claudeCowork": "message-request",
        "grokBuild": "event-model",
        "museCode": "stream-record",
        "devin": "session-request",
        "openCode": "session-reply",
        "workBuddy": "session-reply",
        "codeBuddy": "session-reply"
    ]

    public static func id(harness: String, native: UsageNativeIdentity?) -> String? {
        guard let native else { return nil }
        let desktop = harness == "grokBuild" && native.kind == "desktop-generation"
        guard desktop || nativeIdentityKinds[harness] == native.kind,
              native.ids.count == (desktop || native.kind == "response" ? 1 : 2),
              native.ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4096 })
        else { return nil }
        let fields = [harness, native.kind] + native.ids
        return SyncCrypto.b64(SyncCrypto.sha(Data((SyncCrypto.label + "usage-id\0").utf8) +
            SyncCrypto.fields(fields.map(SyncCrypto.Field.text))))
    }

    private static func pick(_ object: SyncJSON, _ keys: [SyncJSONKey]) -> SyncJSON {
        .object((object.dictionary ?? [:]).filter { keys.contains($0.key) })
    }

    private static func calendarTime(_ value: String, isHour: Bool) throws -> Int64 {
        let pattern = isHour ? #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:00:00Z\z"# :
            #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z"#
        let code = isHour ? "invalid_hour" : "invalid_day"
        try syncRequire(value.range(of: pattern, options: .regularExpression) != nil, code)
        let bytes = Array(value.utf8)
        func int(_ range: Range<Int>) -> Int {
            bytes[range].reduce(0) { $0 * 10 + Int($1 - 48) }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let year = int(0..<4)
        let month = int(5..<7)
        let day = int(8..<10)
        let hour = isHour ? int(11..<13) : 0
        let components = DateComponents(year: year, month: month, day: day, hour: hour)
        guard year > 0, components.isValidDate(in: calendar), let date = calendar.date(from: components) else {
            throw SyncProtocolError(code)
        }
        return Int64(date.timeIntervalSince1970)
    }

    private static func component(_ value: SyncJSON) throws -> String {
        let text = try value.nonempty()
        try syncRequire(!text.contains("/"), "invalid_identifier")
        return text
    }

    private static func validateCounts(_ object: SyncJSON) throws {
        for key in counts { _ = try object[key.text]!.integer() }
        try syncRequire(object["cw1h"]!.number! <= object["cw"]!.number!, "cache_write_subset")
        if let cost = object["cost"], cost != .null { _ = try cost.integer() }
    }

    public static func validatePayload(_ object: SyncJSON) throws -> SyncJSON? {
        try object.shape(["kind"], open: true)
        let kind = try object["kind"]!.nonempty()
        if SyncUsageSummary.legacyKinds.contains(kind) {
            return SyncUsageSummary.validate(object, collection: SyncCollection.usage)
        }
        if kind == SyncTokenAuthority.kind || kind == SyncTokenAuthority.coverageKind {
            return SyncTokenAuthority.validate(object)
        }
        if kind == SyncCostAuthority.kind || kind == SyncCostAuthority.coverageKind {
            return SyncCostAuthority.validate(object)
        }
        if kind == "usage_coverage" {
            return object["id"] == .string(coverageID) && object["schema"] == .int(1) ? coverage.payload : nil
        }
        guard kind == "usage_hour" || kind == "usage_legacy" else { return nil }
        let hourly = kind == "usage_hour"
        try object.shape(hourly ? hourFields : legacyFields, open: true)
        try syncRequire(object["schema"] == .int(1), "payload_schema")
        let harness = try component(object["harness"]!)
        try syncRequire(harness.range(of: #"\A[a-z][A-Za-z0-9]*\z"#, options: .regularExpression) != nil, "invalid_harness")
        try syncRequire(harness != "cursor" && harness != "grokBot", "account_wide_usage")
        if !hourly {
            let day = object["day"]?.text ?? ""
            _ = try calendarTime(day, isHour: false)
            try syncRequire(object["id"] == .string("legacy/\(harness)/\(day)"), "invalid_identifier")
            let totals = object["totals"]!
            try totals.shape(counts, open: true)
            try validateCounts(totals)
            return pick(object, legacyFields + ["models", "tool_total"]).setting("totals", pick(totals, legacyMetrics))
        }
        let hour = object["hour"]?.text ?? ""
        let start = try calendarTime(hour, isHour: true)
        _ = try object["parser"]!.integer(1)
        let via = object["via"] == .null ? "-" : try component(object["via"]!)
        try syncRequire(object["via"] == .null || via != "-", "invalid_identifier")
        let prefix = "\(via)/\(harness)/\(hour.prefix(13))/"
        let id = object["id"]?.text ?? ""
        try syncRequire(id.utf8.count <= 256 && id.utf8.starts(with: prefix.utf8), "invalid_identifier")
        let part = String(decoding: id.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        try syncRequire(part.range(of: #"\A(?:0|[1-9][0-9]*)\z"#, options: .regularExpression) != nil,
                        "invalid_identifier")
        let events = try object["events"]!.list("invalid_events").map { event in
            try event.shape(eventFields, open: true)
            if event["id"] != .null { _ = try SyncCrypto.binary(event["id"], 32) }
            let time = try event["t"]!.integer()
            try syncRequire(time >= start && time < start + 3600, "event_hour")
            for key in ["m", "s"] { _ = try event[key]!.nonempty() }
            for key in ["tier", "status", "project"] {
                if let value = event[key], value != .null { _ = try value.nonempty() }
            }
            try validateCounts(event)
            return pick(event, eventFields + optionalEventFields)
        }
        return pick(object, hourFields).setting("events", .array(events))
    }

    public static func validateDevice(_ object: SyncJSON) throws -> SyncJSON {
        try object.shape(deviceFields, open: true)
        for key in ["name", "platform", "app_version", "time_zone"] {
            let text = try object[key]!.nonempty()
            try syncRequire(text.utf8.count <= 256 && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                            "invalid_device_text")
        }
        let sources = try object["sources"]!.map()
        try syncRequire(sources.count <= 128, "invalid_device_sources")
        for (key, value) in sources {
            try syncRequire(!key.text.isEmpty && key.text.utf8.count <= 64, "invalid_device_sources")
            try syncRequire(["ok", "absent", "locked", "unsupported", "error"].contains(value.text ?? ""), "source_status")
        }
        _ = try object["roster"]!.integer(1)
        try syncRequire(object["sleep"]!.boolean != nil, "invalid_boolean")
        _ = try object["interval"]!.integer(1)
        for (key, value) in try object["heads"]!.map() {
            let name = try SyncJSON.string(key.text).collection()
            try syncRequire(name != "device", "device_self_head")
            _ = try value.integer(1)
        }
        var result = pick(object, deviceFields)
        if let at = object["at"] {
            _ = try at.integer(0, 253_402_300_799)
            result = result.setting("at", at)
        }
        if let replacement = object["replaces"] {
            try replacement.shape(["via", "hour"], open: true)
            try syncRequire(try component(replacement["via"]!) != "-", "invalid_identifier")
            _ = try calendarTime(replacement["hour"]?.text ?? "", isHour: true)
            result = result.setting("replaces", pick(replacement, ["via", "hour"]))
        }
        return result
    }

    private struct Rank: Equatable {
        public let source: Int
        public let parser: Int64
        public let device: String
        public let record: Data

        public func beats(_ other: Self) -> Bool {
            if source != other.source { return source < other.source }
            if parser != other.parser { return parser > other.parser }
            if device != other.device { return device < other.device }
            return other.record.lexicographicallyPrecedes(record)
        }
    }

    public static func count(_ reports: [SyncJSON], replacements: [String: String] = [:],
                             includeLegacy: Bool = false) throws -> SyncJSON {
        var chosen: [String: (Rank, SyncJSON, Bool)] = [:]
        var legacy: [SyncJSON] = []
        var unkeyed: [SyncJSON] = []
        for report in reports {
            try report.shape(["device", "kind", "payload"])
            let device = try report["device"]!.uuid()
            guard let kind = SyncDeviceKind(rawValue: report["kind"]!.text ?? "") else {
                throw SyncProtocolError("device_kind")
            }
            guard let payload = try validatePayload(report["payload"]!) else { continue }
            if payload["kind"] == .string("usage_legacy") {
                legacy.append(report.setting("payload", payload))
                continue
            }
            let via = payload["via"]!
            if let via = via.text, let cutoff = replacements[via] {
                let hour = try calendarTime(payload["hour"]!.text!, isHour: true)
                if hour >= (try calendarTime(cutoff, isHour: true)) { continue }
            }
            let rank = Rank(source: via == .null ? (kind == .full ? 0 : 1) : 2, parser: payload["parser"]!.number!,
                            device: device, record: Data(payload["id"]!.text!.utf8))
            var recordEvents: [String: SyncJSON] = [:]
            for event in payload["events"]!.items! {
                let row = SyncJSON.object(["device": .string(device), "harness": payload["harness"]!,
                                           "via": via, "event": event])
                if let id = event["id"]!.text { recordEvents[id] = row }
                else { unkeyed.append(row) }
            }
            for (id, row) in recordEvents {
                if let old = chosen[id], !rank.beats(old.0) {
                    if rank == old.0 {
                        let canonical = { (row: SyncJSON) in
                            var event = row["event"]!
                            for key in optionalEventFields where event[key.text] == .null {
                                event = event.setting(key, nil)
                            }
                            return row.setting("event", event)
                        }
                        let ambiguous = old.2 || canonical(row) != canonical(old.1)
                        let first = try row.encoded().lexicographicallyPrecedes(old.1.encoded()) ? row : old.1
                        chosen[id] = (rank, first, ambiguous)
                    }
                } else {
                    chosen[id] = (rank, row, false)
                }
            }
        }
        try syncRequire(chosen.values.allSatisfy { !$0.2 }, "usage_ambiguous")
        let events = chosen.values.map { $0.1 } + unkeyed
        var counted = events.map { $0["event"]! }
        if includeLegacy { counted += legacy.map { $0["payload"]!["totals"]! } }
        var totals: [SyncJSONKey: SyncJSON] = [:]
        for key in counts {
            var total: Int64 = 0
            for row in counted {
                let sum = total.addingReportingOverflow(row[key.text]!.number!)
                try syncRequire(!sum.overflow, "integer_range")
                total = sum.partialValue
            }
            totals[key] = .int(total)
        }
        func sorted(_ values: [SyncJSON]) throws -> SyncJSON {
            let keyed = try values.map { (try $0.encoded(), $0) }
            return .array(keyed.sorted { $0.0.lexicographicallyPrecedes($1.0) }.map(\.1))
        }
        return try .object(["events": sorted(events), "legacy": sorted(legacy), "totals": .object(totals)])
    }
}
