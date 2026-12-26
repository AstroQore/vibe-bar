import Foundation

/// Which countries each provider may be reached through.
///
/// Edited on the company pages in Settings. A company with a non-empty list
/// is checked by `ExitRegionGuard` before Vibe Bar contacts it; an absent or
/// empty list means no check, so the feature is off until a list is written.
public struct ExitRegionSettings: Codable, Equatable, Sendable {
    /// Keyed by a `CompanyID` raw value, or by a `ToolType` raw value for a
    /// rule that covers one tool and takes precedence over its company's.
    /// Settings offers the core companies and TypeSafe; any other rule is
    /// hand-written.
    public private(set) var rules: [String: [String]]

    /// What this build could not read, handed back unchanged on save. A rule
    /// in here is still a rule: nothing is known to be allowed under it.
    private var unreadRules: [String: JSONValue] = [:]
    private var otherKeys: [String: JSONValue] = [:]

    public static let `default` = ExitRegionSettings()

    public init(rules: [String: [String]] = [:]) {
        self.rules = rules.mapValues(Self.normalized).filter { !$0.value.isEmpty }
    }

    public init(from decoder: Decoder) throws {
        var object = try decoder.singleValueContainer().decode([String: JSONValue].self)
        var rules: [String: [String]] = [:]
        if case let .object(entries)? = object["rules"] {
            object.removeValue(forKey: "rules")
            for (key, value) in entries {
                let codes = switch value {
                case let .array(items): Self.normalized(items.compactMap(Self.string))
                default: Self.normalized([Self.string(value)].compactMap(\.self))
                }
                if !codes.isEmpty {
                    rules[key] = codes
                } else if ![.null, .array([]), .string("")].contains(value) {
                    unreadRules[key] = value
                }
            }
        }
        self.rules = rules
        otherKeys = object
    }

    public func encode(to encoder: Encoder) throws {
        var object = otherKeys
        object["rules"] = .object(unreadRules.merging(
            rules.mapValues { .array($0.map(JSONValue.string)) }, uniquingKeysWith: { $1 }
        ))
        var container = encoder.singleValueContainer()
        try container.encode(object)
    }

    /// The codes a request about `subject` must come out of, or nil when
    /// nobody asked for a check.
    public func allowedRegions(for subject: ExitRegionSubject) -> [String]? {
        if case let .tool(tool) = subject, let own = rule(tool.rawValue) { return own }
        return subject.companyKey.flatMap(rule)
    }

    private func rule(_ key: String) -> [String]? {
        rules[key] ?? (unreadRules[key] == nil ? nil : [])
    }

    private static func string(_ value: JSONValue) -> String? {
        if case let .string(text) = value { text } else { nil }
    }

    public func regions(for scope: ExitRegionScope) -> [String] { rules[scope.ruleKey] ?? [] }

    public mutating func setRegions(_ codes: [String], for scope: ExitRegionScope) {
        let codes = Self.normalized(codes)
        unreadRules.removeValue(forKey: scope.ruleKey)
        rules[scope.ruleKey] = codes.isEmpty ? nil : codes
    }

    private static func normalized(_ codes: [String]) -> [String] {
        var seen: Set<String> = []
        return codes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    // MARK: - What a person types

    /// The country codes in a typed list, in order, and the words that are
    /// not one. Any punctuation separates; case does not matter.
    public static func parse(_ text: String) -> (codes: [String], invalid: [String]) {
        let words = normalized(text.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return (words.filter(isCountryCode), words.filter { !isCountryCode($0) })
    }

    static func isCountryCode(_ code: String) -> Bool { countryCodes.contains(code) }

    private static let countryCodes = Set(
        Locale.Region.isoRegions.map(\.identifier).filter { code in
            code.utf8.count == 2 && code.utf8.allSatisfy { (0x41...0x5A).contains($0) }
        }
    )
}

/// What one list in Settings covers.
public enum ExitRegionScope: Hashable, Sendable {
    case company(CompanyID)
    /// A misc provider, which has no company page.
    case tool(ToolType)

    var ruleKey: String {
        switch self {
        case let .company(company): company.rawValue
        case let .tool(tool): tool.rawValue
        }
    }
}

/// Something about to send a request with an account attached.
public enum ExitRegionSubject: Hashable, Sendable {
    /// Everything `tool`'s refresh path contacts.
    case tool(ToolType)
    /// A billing console read, which talks to hosts of its own.
    case console(ConsoleCreditProvider)

    /// The company whose rule covers this request.
    var companyKey: String? {
        switch self {
        case let .tool(tool):
            ProviderCatalog.quotaIdentity(tool: tool, bucketID: nil)?.company.id.rawValue
        case .console(.openAI): CompanyID.openAI.rawValue
        case .console(.anthropic): CompanyID.anthropic.rawValue
        case .console(.googleCloud): CompanyID.googleAI.rawValue
        }
    }
}
