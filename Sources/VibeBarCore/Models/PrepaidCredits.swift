import Foundation

/// What one look at Claude's prepaid wallet established. "Nothing there" is a
/// reading; "not read" is not, and must never be drawn as a zero.
public enum PrepaidCredits: Hashable, Sendable {
    case available(usd: Double)
    /// Read, with nothing in it. An account that never bought credits reports
    /// 0 with no currency, so this carries no dollar figure.
    case empty
    case unread(UnreadReason)

    public enum UnreadReason: Hashable, Sendable {
        /// This refresh had no claude.ai session to ask with, or the reading
        /// predates the recorded state.
        case notRequested
        case timedOut
        case network
        case http(Int)
        /// A 200 without a usable amount, or a balance in another currency.
        case unrecognized

        /// Nil when nothing failed, so there is nothing to warn about.
        public var error: QuotaError? {
            switch self {
            case .notRequested: nil
            case .timedOut: .network("timeout")
            case .network: .network("")
            case .http(429): .rateLimited
            case .http(let code) where code >= 500: .network("server \(code)")
            // The same session just read the usage windows, so a refusal
            // here is about the wallet and not a reason to sign in again.
            case .http(let code): .unknown("HTTP \(code)")
            case .unrecognized: .parseFailure("")
            }
        }
    }
}

extension PrepaidCredits: Codable {
    private enum CodingKeys: String, CodingKey { case state, usd, reason, httpStatus }

    /// A state this build does not know decodes as unread.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .state) {
        case "available":
            let usd = try c.decode(Double.self, forKey: .usd)
            self = usd > 0 ? .available(usd: usd) : .empty
        case "empty":
            self = .empty
        default:
            switch try c.decodeIfPresent(String.self, forKey: .reason) {
            case "timedOut": self = .unread(.timedOut)
            case "network": self = .unread(.network)
            case "http": self = .unread(.http(try c.decode(Int.self, forKey: .httpStatus)))
            case "unrecognized": self = .unread(.unrecognized)
            default: self = .unread(.notRequested)
            }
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
        case .unread(let reason):
            try c.encode("unread", forKey: .state)
            switch reason {
            case .notRequested: try c.encode("notRequested", forKey: .reason)
            case .timedOut: try c.encode("timedOut", forKey: .reason)
            case .network: try c.encode("network", forKey: .reason)
            case .http(let code):
                try c.encode("http", forKey: .reason)
                try c.encode(code, forKey: .httpStatus)
            case .unrecognized: try c.encode("unrecognized", forKey: .reason)
            }
        }
    }
}
