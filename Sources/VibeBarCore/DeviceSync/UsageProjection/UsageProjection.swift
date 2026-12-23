import Foundation

/// The offline projection calculator of `docs/device-sync-usage-summary.md`
/// § 6, steps 2–13 plus the pure half of step 1. It reads one
/// `UsageSummaryInput` and returns the day and state records a projector
/// would publish. Pure: no relay, network, storage or user interface, and
/// nothing in the app calls it yet.
public enum UsageProjection {
    /// Raised for any change that alters numbers for the same inputs (§ 4.4).
    public static let projectionVersion: Int64 = 1

    #if DEBUG
    /// Test seam: runs between the legacy facts' pricing and the writer
    /// events' pricing, so a test can move the active price table mid-run.
    nonisolated(unsafe) static var afterLegacyPricingForTesting: (() -> Void)?
    #endif

    /// The one production entry point. Stage 2 merges before stage 1, so the
    /// wire decoding, subject revision-chain selection and handoff legality
    /// and conflict resolution done here are temporary: when stage 1 lands
    /// they move to VibeBarSyncKit's shared rules, which hand this function
    /// resolved inputs. Time filtering, winners, pricing, aggregation and
    /// freezing stay here.
    public static func run(_ input: UsageSummaryInput) -> Result<UsageProjectionResult, UsageProjectionFailure> {
        var seen: Set<String> = []
        var duplicates: [String] = []
        for device in input.devices where !seen.insert(device.id).inserted { duplicates.append(device.id) }
        if let first = duplicates.min(by: UsageProjectionContext.less) { return .failure(.duplicateDevice(first)) }
        guard input.pricing.revision == PricingResolver.activeRevision else { return .failure(.pricingMismatch) }
        let context = UsageProjectionContext(input)
        context.verifyCoverage()
        context.selectSubjects()
        context.resolveHistory()
        context.classifyWriters()
        context.classifyLegacy()
        #if DEBUG
        afterLegacyPricingForTesting?()
        #endif
        do {
            try context.buildDays()
            // The last priced amount is behind us: a table that moved since
            // the entry check would have mixed two price tables (§ 6 step 8).
            guard input.pricing.revision == PricingResolver.activeRevision else {
                return .failure(.pricingMismatch)
            }
            try context.finalise()
        } catch let failure as UsageProjectionFailure {
            return .failure(failure)
        } catch {
            return .failure(.amountOverflow("unknown"))
        }
        context.buildStates()
        return .success(context.summarise())
    }
}

/// Mutable state threaded through the steps of one run.
final class UsageProjectionContext {
    typealias Input = UsageSummaryInput
    typealias Event = UsageSummaryInput.Event
    typealias Fact = UsageSummaryInput.LegacyFact
    typealias ModelRow = UsageSummaryInput.ModelRow

    let input: Input
    let now: Int64
    let devices: [String: Input.Device]
    let isGroup: Bool
    var diagnostics: [String] = []

    // Step 1.
    var trusted: [String: Input.TrustedLegacySet] = [:]
    var verified: Set<String> = []
    var failed: Set<String> = []
    var feeds: [String: Input.LegacyFeed] = [:]

    // Step 2.
    struct LegacySubject {
        var id: String
        var revision: Input.SubjectRevision?
        var paused = false
        var history: String?
        var historyReason: String?
        var earlierMissing = false
        var forwardedThrough: Int64?
        var facts: [Fact] = []
        /// Unknown ranges in Unix seconds; `to == nil` runs through today.
        var unknown: [(from: Int64, to: Int64?)] = []
        var via: String? { revision?.legacyProducer }
        var importer: String? { revision?.importer }
        var zone: String? { revision?.timeZone }
        var sharing: Bool { revision?.sharing == true && !paused }
    }
    var legacy: [String: LegacySubject] = [:]
    var writerRevisions: [String: Input.SubjectRevision] = [:]
    var validRevisions: [String: Input.SubjectRevision] = [:]

    // Step 3.
    struct WriterPlan {
        var id: String
        var link: String
        var held: Bool
        /// Events count only when `t >= lower`.
        var lower: Int64?
        /// The subject the writer's counted events belong to.
        var subject: String
        var zone: String
        var handoffs: [String] = []
        var heldFrom: Int64?
        var via: String?
    }
    var writers: [String: WriterPlan] = [:]
    struct ViaState {
        var contractWriter: String?
        var contractStart: Int64?
        /// Legacy facts of the via count only for `t < bound`.
        var bound: Int64?
        var applied: [String] = []
        var conflict = false
        var conflictFrom: Int64?
        var involved: Set<String> = []
        var rejected: Set<String> = []
        /// The hour of each rejected writer's decision, for a writer whose
        /// marker no longer names this `via`.
        var rejectHours: [String: Int64] = [:]
    }
    var vias: [String: ViaState] = [:]
    var drafts: [UsageProjectionWriterDraft] = []

    // Step 4.
    struct CountedFact {
        var subject: String
        var fact: Fact
        var tool: ToolType
        var tokens: Int64
        var micros: Int64?
        var day: String
    }
    var counted: [CountedFact] = []
    var report: [String: UsageProjectionDifference] = [:]

    // Steps 5–12.
    var computed: [String: UsageSummaryDay] = [:]
    var currentPrints: [String: UsageSummaryFingerprint] = [:]
    var days: [UsageSummaryDay] = []
    var fingerprints: [String: UsageSummaryFingerprint] = [:]
    var scopeSnapshots: [String: [String]] = [:]
    var unrecoverableThrough: String?
    var expiredDays: [String] = []
    var partialDays: [String: Set<String>] = [:]
    /// Subjects (legacy and writer) with at least one counted fact or event.
    var contributing: Set<String> = []
    /// Records whose sum left `Int64`; the least is reported (§ 4.5).
    var overflowIDs: Set<String> = []

    // Step 13.
    var states: [UsageSummaryState] = []

    init(_ input: Input) {
        self.input = input
        now = input.now
        var byID: [String: Input.Device] = [:]
        for device in input.devices { byID[device.id] = device }
        devices = byID
        if case .group = input.scope { isGroup = true } else { isGroup = false }
    }

    // MARK: Calendar

    private var calendars: [String: Calendar] = [:]

    func calendar(_ zone: String) -> Calendar {
        if let cached = calendars[zone] { return cached }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone) ?? TimeZone(secondsFromGMT: 0)!
        calendars[zone] = calendar
        return calendar
    }

    func label(_ t: Int64, zone: String) -> String {
        let parts = calendar(zone).dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(t)))
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    func labels(from first: String, through last: String) -> [String] {
        guard var start = Input.dayValue(first), let end = Input.dayValue(last) else { return [] }
        var result: [String] = []
        while start <= end {
            result.append(label(start, zone: "UTC"))
            start += 86_400
        }
        return result
    }

    static func less(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }

    // MARK: Checked arithmetic

    /// `a + b`, or nil when it leaves `Int64`.
    static func checked(_ a: Int64, _ b: Int64) -> Int64? {
        let (value, overflow) = a.addingReportingOverflow(b)
        return overflow ? nil : value
    }

    /// Checked addition for an accumulation that feeds record `id`: on
    /// overflow the record is noted and the sum saturates, so nothing traps
    /// and the run fails with `amountOverflow` (§ 4.5).
    func sum(_ a: Int64, _ b: Int64, _ id: @autoclosure () -> String) -> Int64 {
        if let value = Self.checked(a, b) { return value }
        overflowIDs.insert(id())
        return b < 0 ? .min : .max
    }

    static func recordID(_ subject: String?, _ tool: ToolType, _ day: String) -> String {
        UsageSummaryDay.identifier(subject: subject, tool: tool, day: day)
    }

    func summarise() -> UsageProjectionResult {
        days.sort { Self.less($0.id, $1.id) }
        states.sort { Self.less($0.id, $1.id) }
        let digest = UsageProjectionDigest.summary(days: days, states: states)
        return UsageProjectionResult(
            days: days, states: states, unrecoverableThrough: unrecoverableThrough, summaryDigest: digest,
            dayCount: days.count, stateCount: states.count,
            trusted: trusted.keys.sorted(by: Self.less).compactMap { trusted[$0] },
            fingerprints: fingerprints, scopeSnapshots: scopeSnapshots, writerRevisionDrafts: drafts.sorted { Self.less($0.subject, $1.subject) },
            differenceReport: report, diagnostics: diagnostics.sorted(by: Self.less), expiredDays: expiredDays)
    }
}
