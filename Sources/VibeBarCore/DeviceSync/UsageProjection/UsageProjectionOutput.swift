import Foundation

/// `usage_summary_day` (§ 4.5). Shared as a comparison container by the
/// calculator and the reference reconciler.
public struct UsageSummaryDay: Sendable, Equatable {
    public var scope: String
    public var subject: String?
    public var tool: ToolType
    public var day: String
    public var micros: Int64
    public var tokens: Int64
    public var ledgerTokens: Int64?
    public var unpricedTokens: Int64
    public var models: [UsageSummaryInput.ModelRow]
    public var modelsTruncated: Bool
    public var sources: [String]
    public var partial: Bool
    public var final: String?
    public var finalReason: String?

    public init(scope: String, subject: String?, tool: ToolType, day: String, micros: Int64 = 0, tokens: Int64 = 0,
                ledgerTokens: Int64? = 0, unpricedTokens: Int64 = 0, models: [UsageSummaryInput.ModelRow] = [],
                modelsTruncated: Bool = false, sources: [String] = [], partial: Bool = false, final: String? = nil,
                finalReason: String? = nil) {
        self.scope = scope
        self.subject = subject
        self.tool = tool
        self.day = day
        self.micros = micros
        self.tokens = tokens
        self.ledgerTokens = ledgerTokens
        self.unpricedTokens = unpricedTokens
        self.models = models
        self.modelsTruncated = modelsTruncated
        self.sources = sources
        self.partial = partial
        self.final = final
        self.finalReason = finalReason
    }

    public static func identifier(subject: String?, tool: ToolType, day: String) -> String {
        subject.map { "day/d/\($0)/\(tool.rawValue)/\(day)" } ?? "day/g/-/\(tool.rawValue)/\(day)"
    }

    public var id: String { Self.identifier(subject: subject, tool: tool, day: day) }

    public var payload: SyncJSON {
        .object([
            "schema": .int(1), "kind": .string("usage_summary_day"), "id": .string(id),
            "scope": .string(scope), "subject": subject.map(SyncJSON.string) ?? .null,
            "tool": .string(tool.rawValue), "day": .string(day), "micros": .int(micros), "tokens": .int(tokens),
            "ledger_tokens": ledgerTokens.map(SyncJSON.int) ?? .null, "unpriced_tokens": .int(unpricedTokens),
            "models": .array(models.map { .array([.string($0.name), .int($0.tokens), .int($0.micros)]) }),
            "models_truncated": .bool(modelsTruncated), "sources": .array(sources.map(SyncJSON.string)),
            "partial": .bool(partial), "final": final.map(SyncJSON.string) ?? .null,
            "final_reason": finalReason.map(SyncJSON.string) ?? .null
        ])
    }
}

/// `usage_summary_state` (§ 4.11).
public struct UsageSummaryState: Sendable, Equatable {
    public struct Revision: Sendable, Equatable {
        public var number: Int64
        public var digest: String
        public init(number: Int64, digest: String) {
            self.number = number
            self.digest = digest
        }
    }

    public struct DayRange: Sendable, Equatable {
        public var first: String
        public var last: String
        public init(first: String, last: String) {
            self.first = first
            self.last = last
        }
    }

    public var subject: String
    public var revision: Revision?
    public var timeZone: String?
    public var handoffs: [String]
    public var history: String?
    public var historyReason: String?
    public var earlierMissing: Bool
    public var link: String
    public var writers: [String]
    public var partialFrom: String?
    public var gaps: [DayRange]
    public var requestDetail: String
    public var forwardedThrough: Int64?

    public init(subject: String, revision: Revision? = nil, timeZone: String? = nil, handoffs: [String] = [],
                history: String? = nil, historyReason: String? = nil, earlierMissing: Bool = false,
                link: String = "none", writers: [String] = [], partialFrom: String? = nil, gaps: [DayRange] = [],
                requestDetail: String, forwardedThrough: Int64? = nil) {
        self.subject = subject
        self.revision = revision
        self.timeZone = timeZone
        self.handoffs = handoffs
        self.history = history
        self.historyReason = historyReason
        self.earlierMissing = earlierMissing
        self.link = link
        self.writers = writers
        self.partialFrom = partialFrom
        self.gaps = gaps
        self.requestDetail = requestDetail
        self.forwardedThrough = forwardedThrough
    }

    public var id: String { "state/\(subject)" }

    public static func hourText(_ value: Int64) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = calendar.dateComponents([.year, .month, .day, .hour], from: Date(timeIntervalSince1970: Double(value)))
        return String(format: "%04d-%02d-%02dT%02d:00:00Z", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                      parts.hour ?? 0)
    }

    public var payload: SyncJSON {
        func text(_ value: String?) -> SyncJSON { value.map(SyncJSON.string) ?? .null }
        return .object([
            "schema": .int(1), "kind": .string("usage_summary_state"), "id": .string(id),
            "subject": .string(subject),
            "revision": revision.map { .array([.int($0.number), .string($0.digest)]) } ?? .null,
            "time_zone": text(timeZone), "handoffs": .array(handoffs.map(SyncJSON.string)),
            "history": text(history), "history_reason": text(historyReason),
            "earlier_missing": .bool(earlierMissing), "link": .string(link),
            "writers": .array(writers.map(SyncJSON.string)), "partial_from": text(partialFrom),
            "gaps": .array(gaps.map { .array([.string($0.first), .string($0.last)]) }),
            "request_detail": .string(requestDetail),
            "forwarded_through": forwardedThrough.map { .string(Self.hourText($0)) } ?? .null
        ])
    }
}

/// A writer subject's revision 1, for the caller to write (§ 4.6, § 6 step 3).
public struct UsageProjectionWriterDraft: Sendable, Equatable {
    public var subject: String
    public var name: String
    public var timeZone: String
}

/// The importer's difference report for one subject (§ 8.6).
public struct UsageProjectionDifference: Sendable, Equatable {
    public struct Class: Sendable, Equatable {
        public var facts: Int64 = 0
        public var tokens: Int64 = 0
    }
    public var afterHandoff = Class()
    /// Facts only: the projector never sees an out-of-bounds fact's tokens.
    public var outOfBounds = Class()
    public var contextSize = Class()
    public var counted = Class()
    /// Forwarded facts with `t` after `now`, not yet in any class.
    public var notDue = Class()
    public var forwarded: Int64 = 0
    public var contributing: Int64 = 0
}

public struct UsageProjectionResult: Sendable {
    public var days: [UsageSummaryDay]
    public var states: [UsageSummaryState]
    public var unrecoverableThrough: String?
    public var summaryDigest: String
    public var dayCount: Int
    public var stateCount: Int
    public var trusted: [UsageSummaryInput.TrustedLegacySet]
    public var fingerprints: [String: UsageSummaryFingerprint]
    /// Every scope snapshot `fingerprints` refers to: digest → sorted member
    /// ids. Kept beside the fingerprints and handed back in the reference.
    public var scopeSnapshots: [String: [String]]
    public var writerRevisionDrafts: [UsageProjectionWriterDraft]
    public var differenceReport: [String: UsageProjectionDifference]
    public var diagnostics: [String]
    /// `.custom` only: final day labels the selection cannot be computed for.
    public var expiredDays: [String]
}

public enum UsageProjectionFailure: Error, Equatable, Sendable {
    case amountOverflow(String)
    case pricingMismatch
    /// Two entries of `devices` share an id.
    case duplicateDevice(String)
}

enum UsageProjectionDigest {
    static func summary(days: [UsageSummaryDay], states: [UsageSummaryState]) -> String {
        var entries: [(String, String)] = []
        for day in days {
            entries.append((day.id, (try? SyncCrypto.hash("vibebar/v2/usage-summary-day", day.payload))
                .map(SyncCrypto.b64) ?? ""))
        }
        for state in states {
            entries.append((state.id, (try? SyncCrypto.hash("vibebar/v2/usage-summary-state", state.payload))
                .map(SyncCrypto.b64) ?? ""))
        }
        entries.sort { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
        var data = Data()
        for (id, hash) in entries { data.append(SyncCrypto.fields([.text(id), .text(hash)])) }
        return SyncCrypto.b64(SyncCrypto.sha(data))
    }
}
