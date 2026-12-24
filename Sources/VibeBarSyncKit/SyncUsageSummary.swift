import Foundation

/// Shared wire rules for unified device usage (§ 4).
public enum SyncUsageSummary {
    public enum Kind: String, CaseIterable, Sendable {
        case authority = "usage_summary_authority"
        case checkpoint = "usage_summary_checkpoint"
        case manifest = "usage_summary_manifest"
        case day = "usage_summary_day"
        case state = "usage_summary_state"
        case subject = "usage_summary_subject"
        case binding = "usage_summary_binding"
        case consent = "usage_summary_consent"
        case handoff = "usage_summary_handoff"

        public var label: String {
            SyncCrypto.label + "usage-summary-" + (self == .authority ? "claim" : String(rawValue.dropFirst(14)))
        }
    }

    package static let legacyKinds: Set<String> = ["usage_legacy_hour", "usage_legacy_coverage"]

    /// The existing protocol hash omits the signature field. Require a JSON
    /// object here, since other top-level values would be hashed as {}.
    public static func hash(_ label: String, _ value: SyncJSON) throws -> Data {
        try syncRequire(value.dictionary != nil, "object_required")
        return try SyncCrypto.hash(label, value)
    }

    public static func digest(_ label: String, _ value: SyncJSON) throws -> String {
        SyncCrypto.b64(try hash(label, value))
    }

    public static func pricingDigest(_ table: SyncJSON) throws -> String {
        try digest(SyncCrypto.label + "usage-summary-pricing", table)
    }

    public static func subjectID(workspace: String, producer: String) -> String {
        UsageSummaryInput.subjectID(workspace: workspace, producer: producer)
    }

    public static func legacyID(workspace: String, producer: String, eventKey: String) -> String {
        UsageSummaryInput.legacyID(workspace: workspace, producer: producer, eventKey: eventKey)
    }

    public static func factsDigest(_ facts: [UsageSummaryInput.LegacyFact]) -> String {
        UsageSummaryInput.factsDigest(facts)
    }

    public static func summaryDigest(days: [SyncJSON], states: [SyncJSON]) throws -> String {
        var entries: [(String, String)] = []
        var ids = Set<Data>()
        for (kind, values) in [(Kind.day, days), (.state, states)] {
            for value in values {
                guard let id = value["id"]?.text, value["kind"] == .string(kind.rawValue),
                      ids.insert(Data(id.utf8)).inserted else { throw SyncProtocolError("invalid_identifier") }
                entries.append((id, try digest(kind.label, value)))
            }
        }
        var bytes = Data()
        for (id, hash) in entries.sorted(by: { less($0.0, $1.0) }) {
            bytes.append(SyncCrypto.fields(.text(id), .text(hash)))
        }
        return SyncCrypto.b64(SyncCrypto.sha(bytes))
    }

    /// A malformed new record is isolated. Keep the exact validated JSON,
    /// including unknown fields, for later digest verification.
    public static func validate(_ value: SyncJSON, collection: String, owner: String? = nil) -> SyncJSON? {
        let kind = value["kind"]?.text
        if collection == SyncCollection.usage {
            switch kind {
            case "usage_legacy_hour":
                guard let bytes = try? value.encoded(), bytes.count <= 600 * 1024,
                      UsageSummaryInput.legacyHour(value) != nil else { return nil }
            case "usage_legacy_coverage":
                guard UsageSummaryInput.coverage(value) != nil else { return nil }
            default: return nil
            }
            return value
        }
        guard collection == SyncCollection.usageSummary, value["schema"] == .int(1),
              let kind = kind.flatMap(Kind.init(rawValue:)),
              let bytes = try? value.encoded(), bytes.count <= SyncCollection.usageDayPayloadLimit else { return nil }
        switch kind {
        case .authority: guard (try? Claim(value, owner: owner)) != nil else { return nil }
        case .checkpoint: guard (try? Checkpoint(value)) != nil else { return nil }
        case .manifest: guard (try? Manifest(value)) != nil else { return nil }
        case .day: guard (try? day(value)) != nil else { return nil }
        case .state: guard (try? state(value)) != nil else { return nil }
        case .subject:
            guard let revision = UsageSummaryInput.subjectRevision(value, owner: owner ?? ""),
                  owner == nil || revision.origin != "legacy" || revision.revision != 1 || revision.importer == owner
            else { return nil }
        case .binding: guard (try? BindingReceipt(value, owner: owner ?? "")) != nil else { return nil }
        case .consent: guard (try? Consent(value, owner: owner ?? "")) != nil else { return nil }
        case .handoff: guard UsageSummaryInput.handoff(value, owner: owner ?? "") != nil else { return nil }
        }
        return value
    }

    static func less(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }
    static func uuid(_ text: String) -> Bool { UsageSummaryInput.isUUID(text) }
    static func digestText(_ text: String) -> Bool { UsageSummaryInput.isDigest(text) }
    static func subject(_ text: String) -> Bool { UsageSummaryInput.isSubjectID(text) }
    static func dayText(_ text: String) -> Bool { SyncUsage.validDay(text) }
    static func zone(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 64 && TimeZone(identifier: text) != nil
    }

    struct Fields {
        let value: SyncJSON
        init(_ value: SyncJSON) { self.value = value }

        func required(_ key: String) throws -> SyncJSON {
            guard let field = value[key] else { throw SyncProtocolError(key) }
            return field
        }

        func checked<T>(_ key: String, _ decode: (SyncJSON) -> T?) throws -> T {
            guard let result = decode(try required(key)) else { throw SyncProtocolError(key) }
            return result
        }

        func optional<T>(_ key: String, _ decode: (SyncJSON) -> T?) throws -> T? {
            if try required(key) == .null { return nil }
            return try checked(key, decode)
        }

        func text(_ key: String, _ valid: (String) -> Bool = { _ in true }) throws -> String {
            try checked(key) { $0.text.flatMap { valid($0) ? $0 : nil } }
        }

        func nullable(_ key: String, _ valid: (String) -> Bool) throws -> String? {
            try optional(key) { $0.text.flatMap { valid($0) ? $0 : nil } }
        }

        func number(_ key: String, _ bounds: ClosedRange<Int64> = -SyncJSON.limit...SyncJSON.limit) throws -> Int64 {
            try checked(key) { $0.number.flatMap { bounds.contains($0) ? $0 : nil } }
        }

        func list(_ key: String, max: Int) throws -> [SyncJSON] {
            try checked(key) { $0.items.flatMap { $0.count <= max ? $0 : nil } }
        }

        func texts(_ key: String, max: Int, sorted: Bool = false, _ valid: (String) -> Bool) throws -> [String] {
            let values = try list(key, max: max).map { item in
                guard let text = item.text, valid(text) else { throw SyncProtocolError(key) }
                return text
            }
            try syncRequire(!sorted || zip(values, values.dropFirst()).allSatisfy(less), key)
            return values
        }
    }
}
