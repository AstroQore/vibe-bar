import Foundation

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
    var expiredTools: [String: Set<ToolType>] = [:]
    /// Reader deadline only. It never enters a published record or digest.
    var nextPartialChange: Int64 = .max
}

public enum UsageProjectionFailure: Error, Equatable, Sendable {
    case amountOverflow(String)
    case pricingMismatch
    /// Two entries of `devices` share an id.
    case duplicateDevice(String)
}

enum UsageProjectionDigest {
    static func summary(days: [UsageSummaryDay], states: [UsageSummaryState]) -> String {
        (try? SyncUsageSummary.summaryDigest(days: days.map(\.payload), states: states.map(\.payload))) ?? ""
    }
}
