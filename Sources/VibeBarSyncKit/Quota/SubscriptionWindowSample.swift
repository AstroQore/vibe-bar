import Foundation

/// One inferred subscription cycle for a quota bucket. The active cycle is
/// updated in place; it becomes a historical sample after a refill is inferred
/// from usage, a proportional reset-time advance, or both signals together.
public struct SubscriptionWindowSample: Codable, Hashable, Sendable {
    public enum CompletionReason: String, Codable, Hashable, Sendable {
        case refillDetected
        case scheduledReset
        case legacyTimelineMigration
    }

    /// What the provider did to the clock when it refilled, which is a
    /// different question from how the refill was noticed.
    ///
    /// A window that refills before it said it would is an event worth
    /// showing, and the two early shapes mean opposite things. When the next
    /// reset moves out to a full window from the refill, a whole window lies
    /// ahead and the extra capacity is usable. When it does not move, less
    /// than a window remains to spend the refill in, so it is the easier one
    /// to waste.
    public enum ResetKind: String, Codable, Hashable, Sendable {
        case onSchedule
        case earlyClockRestarted
        case earlyClockUnchanged
        case earlyUnclear
        /// Asked and unanswerable: the observations this cycle would have been
        /// judged from are gone, pruned or never recorded. Distinct from `nil`,
        /// which means nobody has looked — without the difference the backfill
        /// would retry every launch, forever, for a cycle whose evidence no
        /// longer exists.
        case unobserved
    }

    public var accountId: String
    public var tool: ToolType
    public var bucketId: String
    public var windowEnd: Date
    public var windowStart: Date?
    public var rawWindowSeconds: Int?
    public var peakUsedPercent: Double
    /// Present only when post-close conflicts raised the published peak.
    /// A rewind replays those conflicts from this pre-close value.
    package var peakBeforeConflicts: Double?
    public var lastUsedPercent: Double
    public var observationCount: Int
    public var firstSeenAt: Date
    public var lastSeenAt: Date
    public var completedAt: Date?
    public var completionReason: CompletionReason?
    /// Optional so samples written before this existed still decode; a nil on
    /// a completed cycle means it finished before the app classified them.
    public var resetKind: ResetKind?
    /// How long after the previous refill this one arrived. Compared against
    /// `rawWindowSeconds`, this is what shows a bucket keeping a schedule
    /// other than the one it advertises.
    public var intervalSeconds: TimeInterval?
    /// Original evidence retained when this cycle closes; older cycles may
    /// lack it and must not invent their former deadlines or their reset source.
    public var resetDetails: QuotaResetDetails?
    /// When a reset credit was spent on this refill, for every cycle — also
    /// the ones closed before `resetDetails` existed, which a receipt that
    /// arrives later can still be matched to. `resetDetails.creditRedeemedAt`
    /// keeps being written for receipts, because older builds read only that.
    public var creditResetAt: Date?
    /// True when `creditResetAt` was inferred from a falling credit count
    /// rather than read from a receipt.
    public var creditResetInferred: Bool?

    public enum Confidence: String, Codable, Hashable, Sendable { case stable, tentative }
    public var resetConfidence: Confidence?
    /// Acceptance clock of the transition (the nominal deadline can be earlier).
    public var derivedAt: Date?
    public var alertDeadline: Date?
    public var estimatePaused: Bool?
    /// A local empty pool has no anchor until first use.
    package var awaitingAnchor: Bool?
    public var isStableCycle: Bool {
        isCompleted && hasObservationGap != true && resetConfidence != .tentative
            && (!refilledEarly || resetConfirmedAt != nil || creditRedemptionDate != nil)
    }

    /// Time at which the stable evidence span was observed.
    public var resetConfirmedAt: Date?
    /// The new window began after at least one whole unobserved window.
    public var hasObservationGap: Bool?
    /// A receipt may clear several buckets, but only one cycle per bucket.
    public var creditResetID: String?

    /// The evidence-backed classification shared by the history surfaces.
    public enum ResetPresentation: Hashable, Sendable {
        case scheduled, earlyRestarted, earlyUnchanged, earlyUnclear, redeemed, unconfirmed

        public init(kind: ResetKind?, hasCredit: Bool, isConfirmed: Bool, isCompleted: Bool) {
            guard isCompleted else { self = .unconfirmed; return }
            if hasCredit { self = .redeemed; return }
            if kind == .onSchedule { self = .scheduled; return }
            guard isConfirmed else { self = .unconfirmed; return }
            self = switch kind {
            case .earlyClockRestarted: .earlyRestarted
            case .earlyClockUnchanged: .earlyUnchanged
            case .earlyUnclear: .earlyUnclear
            default: .unconfirmed
            }
        }

        public var isConfirmedEarly: Bool {
            switch self {
            case .earlyRestarted, .earlyUnchanged, .earlyUnclear: true
            default: false
            }
        }

        public var showsMarker: Bool { isConfirmedEarly || self == .redeemed }
    }

    public var resetPresentation: ResetPresentation {
        guard resetConfidence != .tentative, hasObservationGap != true else { return .unconfirmed }
        return ResetPresentation(kind: resetKind, hasCredit: creditRedemptionDate != nil,
                          isConfirmed: resetConfirmedAt != nil, isCompleted: isCompleted)
    }

    /// The chart counts confirmed early refills, including early redemptions.
    package var countsAsEarlyRefill: Bool { refilledEarly && resetPresentation.showsMarker }

    public var hasEarlyResetMarker: Bool { resetPresentation.isConfirmedEarly }

    public var isCompleted: Bool { completedAt != nil }

    /// The credit spent on this refill, whichever record holds it.
    public var creditRedemptionDate: Date? { creditResetAt ?? resetDetails?.creditRedeemedAt }
    public var creditRedemptionInferred: Bool { creditRedemptionDate != nil && creditResetInferred == true }

    /// Did this window refill before it said it would?
    public var refilledEarly: Bool {
        switch resetKind {
        case .earlyClockRestarted, .earlyClockUnchanged, .earlyUnclear: true
        case .onSchedule, .unobserved, nil: false
        }
    }
    public var remainingPercentAtReset: Double {
        max(0, 100 - peakUsedPercent)
    }

    public init(
        accountId: String,
        tool: ToolType,
        bucketId: String,
        windowEnd: Date,
        windowStart: Date? = nil,
        rawWindowSeconds: Int? = nil,
        peakUsedPercent: Double,
        lastUsedPercent: Double,
        observationCount: Int = 1,
        firstSeenAt: Date,
        lastSeenAt: Date,
        completedAt: Date? = nil,
        completionReason: CompletionReason? = nil,
        resetKind: ResetKind? = nil,
        intervalSeconds: TimeInterval? = nil,
        resetDetails: QuotaResetDetails? = nil,
        creditResetAt: Date? = nil,
        creditResetInferred: Bool? = nil
    ) {
        self.accountId = accountId
        self.tool = tool
        self.bucketId = bucketId
        self.windowEnd = windowEnd
        self.windowStart = windowStart
        self.rawWindowSeconds = rawWindowSeconds
        self.peakUsedPercent = Self.clamp(peakUsedPercent)
        self.lastUsedPercent = Self.clamp(lastUsedPercent)
        self.observationCount = max(0, observationCount)
        self.firstSeenAt = firstSeenAt
        self.lastSeenAt = lastSeenAt
        self.completedAt = completedAt
        self.completionReason = completionReason
        self.resetKind = resetKind
        self.intervalSeconds = intervalSeconds
        self.resetDetails = resetDetails
        self.creditResetAt = creditResetAt
        self.creditResetInferred = creditResetInferred
    }

    private static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(100, max(0, value))
    }
}

public struct QuotaResetDetails: Codable, Hashable, Sendable {
    public var previousResetAt: Date?
    public var nextResetAt: Date?
    public var previousUsedPercent: Double
    public var nextUsedPercent: Double
    public var observedAfter: Date
    public var observedBefore: Date
    /// Adapter timestamp of the first post-reset reading, when it precedes
    /// acceptance. History keeps acceptance time for trusted sync intervals.
    public var observedReadingAt: Date?
    /// Confirmed redemption near this transition, not a falling grant count.
    public var creditRedeemedAt: Date?
    public var plan: String?
    public var previousRemaining: Int?
    public var nextRemaining: Int?

    public init(previousResetAt: Date?, nextResetAt: Date?, previousUsedPercent: Double,
                nextUsedPercent: Double, observedAfter: Date, observedBefore: Date,
                creditRedeemedAt: Date? = nil, plan: String? = nil,
                previousRemaining: Int? = nil, nextRemaining: Int? = nil) {
        self.previousResetAt = previousResetAt; self.nextResetAt = nextResetAt
        self.previousUsedPercent = previousUsedPercent; self.nextUsedPercent = nextUsedPercent
        self.observedAfter = observedAfter; self.observedBefore = observedBefore
        self.creditRedeemedAt = creditRedeemedAt; self.plan = plan
        self.previousRemaining = previousRemaining; self.nextRemaining = nextRemaining
    }
}
