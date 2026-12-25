import Foundation

/// What one look at Claude's prepaid wallet established. "Nothing there" is a
/// reading; "not read" is not, and must never be drawn as a zero.
public enum PrepaidCredits: Hashable, Sendable {
    case available(usd: Double)
    /// Read, with nothing in it. An account that never bought credits reports
    /// 0 with no currency, so this carries no dollar figure.
    case empty
    /// `last` is the newest reading this account ever gave, under its own
    /// time: the quota's `queriedAt` belongs to the refresh that missed it.
    case unread(UnreadReason, last: Reading? = nil)

    public struct Reading: Hashable, Sendable {
        /// 0 is an empty wallet.
        public let usd: Double
        public let readAt: Date

        public init(usd: Double, readAt: Date) {
            self.usd = usd
            self.readAt = readAt
        }
    }

    public enum UnreadReason: Hashable, Sendable {
        /// This refresh had no claude.ai session to ask with, or the reading
        /// predates the recorded state.
        case notRequested
        case timedOut
        case network
        case http(Int)
        /// A 200 without a usable amount, or a balance in another currency.
        case unrecognized

        /// Stable name for the cache and MCP.
        public var code: String {
            switch self {
            case .notRequested: "notRequested"
            case .timedOut: "timedOut"
            case .network: "network"
            case .http: "http"
            case .unrecognized: "unrecognized"
            }
        }

        public var httpStatus: Int? {
            if case .http(let status) = self { status } else { nil }
        }

        /// Localized reason to show beside the balance. Nil when nothing
        /// failed, and when the account has no such wallet or no right to
        /// read it (401, 403, 404): the same session just read the usage
        /// windows, so a warning there would be permanent and unfixable.
        public var failureText: String? {
            switch self {
            case .notRequested, .http(401), .http(403), .http(404): nil
            case .timedOut: L10n.Settings.Models.Error.timeout
            case .network: L10n.Error.network
            case .http(429): L10n.Error.rateLimited
            case .http(let status) where status >= 500: L10n.Settings.Models.Error.server(status: status)
            case .http(let status): L10n.Settings.Models.Error.http(status: status)
            case .unrecognized: L10n.Error.parseFailure
            }
        }
    }

    /// The newest reading known here, given when a fresh one was taken.
    public func lastReading(readAt: Date) -> Reading? {
        switch self {
        case .available(let usd): Reading(usd: usd, readAt: readAt)
        case .empty: Reading(usd: 0, readAt: readAt)
        case .unread(_, let last): last
        }
    }
}

extension PrepaidCredits.Reading: Codable {
    private enum CodingKeys: String, CodingKey { case usd, readAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        usd = try c.decode(Double.self, forKey: .usd)
        readAt = try c.decode(Date.self, forKey: .readAt)
        guard usd.isFinite, usd >= 0 else {
            throw DecodingError.dataCorruptedError(forKey: .usd, in: c, debugDescription: "not a balance")
        }
    }
}

extension PrepaidCredits: Codable {
    private enum CodingKeys: String, CodingKey { case state, usd, reason, httpStatus, last }

    /// A state or amount this build cannot use decodes as unread.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .state) {
        case "available":
            let usd = try c.decode(Double.self, forKey: .usd)
            guard usd.isFinite, usd >= 0 else {
                self = .unread(.notRequested)
                return
            }
            self = usd > 0 ? .available(usd: usd) : .empty
        case "empty":
            self = .empty
        default:
            let status = try? c.decodeIfPresent(Int.self, forKey: .httpStatus)
            let reason: UnreadReason = switch try? c.decodeIfPresent(String.self, forKey: .reason) {
            case "timedOut": .timedOut
            case "network": .network
            case "http": status.map { .http($0) } ?? .unrecognized
            case "unrecognized": .unrecognized
            default: .notRequested
            }
            self = .unread(reason, last: try? c.decodeIfPresent(Reading.self, forKey: .last))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .available(let usd):
            try c.encode("available", forKey: .state)
            try c.encode(usd, forKey: .usd)
        case .empty:
            try c.encode("empty", forKey: .state)
        case .unread(let reason, let last):
            try c.encode("unread", forKey: .state)
            try c.encode(reason.code, forKey: .reason)
            try c.encodeIfPresent(reason.httpStatus, forKey: .httpStatus)
            try c.encodeIfPresent(last, forKey: .last)
        }
    }
}

extension ProviderExtras {
    /// This refresh's Claude extras, with the last wallet reading kept when
    /// it brought none: a failed request, or a login that cannot ask.
    static func keepingPrepaidReading(_ current: ProviderExtras?, previous: ProviderExtras?) -> ProviderExtras? {
        guard let previous, case let .claude(known, _) = previous.subscriptionCredits,
              let last = known.lastReading(readAt: previous.updatedAt) else { return current }
        var reason = PrepaidCredits.UnreadReason.notRequested
        var promotions: [SubscriptionCredits.Promotion] = []
        if case let .claude(prepaid, rows) = current?.subscriptionCredits {
            guard case .unread(let missed, _) = prepaid else { return current }
            (reason, promotions) = (missed, rows)
        }
        var extras = current ?? ProviderExtras(tool: .claude)
        extras.subscriptionCredits = .claude(prepaid: .unread(reason, last: last), promotions: promotions)
        extras.subscriptionCreditsObservedAt = previous.subscriptionCreditsObservedAt
        return extras
    }
}
