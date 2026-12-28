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

    /// The one production entry point. The shared kernel adjudicates
    /// subject revisions and handoffs before the calculator applies time
    /// bounds, pricing, aggregation and freezing.
    public static func run(_ input: UsageSummaryInput) -> Result<UsageProjectionResult, UsageProjectionFailure> {
        run(input, stream: nil)
    }

    struct RejectedFeed: Error {
        let importer: String
        let subject: String
    }

    static func prepare(_ input: UsageSummaryInput, reader: UsageAuthorityFactReader? = nil) throws -> UsageProjectionContext {
        var candidate = input
        while true {
            do { return try prepareCandidate(candidate, reader: reader) }
            catch let rejected as RejectedFeed {
                try Task.checkCancellation()
                // Discard the entire provisional fold, including model
                // runs. Re-elect against the verified predecessor. Each
                // retry removes at least one candidate from consideration.
                guard candidate.trusted.contains(where: {
                    $0.importer == rejected.importer && $0.subject == rejected.subject
                }), let i = candidate.legacyFeeds.firstIndex(where: {
                    $0.importer == rejected.importer && $0.subject == rejected.subject &&
                        $0.coverage?.hasRejectedPart == false
                }) else { throw SyncProtocolError("usage_legacy_digest") }
                candidate.legacyFeeds[i].coverage?.hasRejectedPart = true
            }
        }
    }

    private static func prepareCandidate(_ input: UsageSummaryInput, reader: UsageAuthorityFactReader? = nil) throws -> UsageProjectionContext {
        let context = UsageProjectionContext(input)
        context.verifyCoverage(streamed: reader != nil)
        let subjects = SyncUsageSummary.selectSubjects(input)
        context.applySubjects(subjects)
        context.resolveHistory()
        let paused = Set(context.legacy.values.filter(\.paused).map(\.id))
        context.applyHandoffs(SyncUsageSummary.resolveHandoffs(input, subjects: subjects, coveragePaused: paused))
        try context.classifyLegacy(reader)
        return context
    }

    static func run(_ input: UsageSummaryInput, stream: SelectionStream?, prefix: [UsageSummaryDay] = [],
                    capture: (([UsageSummaryDay]) -> Void)? = nil) -> Result<UsageProjectionResult, UsageProjectionFailure> {
        do { return .success(try calculate(input, stream: stream, prefix: prefix, capture: capture)) }
        catch let failure as UsageProjectionFailure { return .failure(failure) }
        catch { return .failure(.amountOverflow("unknown")) }
    }

    static func calculate(_ input: UsageSummaryInput, stream: SelectionStream?, prefix: [UsageSummaryDay] = [],
                          capture: (([UsageSummaryDay]) -> Void)? = nil) throws -> UsageProjectionResult {
        var seen: Set<String> = []
        var duplicates: [String] = []
        for device in input.devices where !seen.insert(device.id).inserted { duplicates.append(device.id) }
        if let first = duplicates.min(by: UsageProjectionContext.less) { throw UsageProjectionFailure.duplicateDevice(first) }
        guard input.pricing.revision == PricingResolver.activeRevision else { throw UsageProjectionFailure.pricingMismatch }
        let context = try prepare(input, reader: stream?.legacyReader)
        #if DEBUG
        afterLegacyPricingForTesting?()
        #endif
        do {
            try context.buildDays(stream: stream)
            // The last priced amount is behind us: a table that moved since
            // the entry check would have mixed two price tables (§ 6 step 8).
            guard input.pricing.revision == PricingResolver.activeRevision else {
                throw UsageProjectionFailure.pricingMismatch
            }
            for day in prefix { context.computed[day.id] = day }
            capture?(Array(context.computed.values))
            try context.finalise()
        }
        context.buildStates()
        var result = context.summarise()
        result.nextPartialChange = context.nextPartialChange
        return result
    }
}

/// Mutable state threaded through the steps of one run.
final class UsageProjectionContext {
    typealias Input = UsageSummaryInput
    typealias Event = UsageSummaryInput.Event
    typealias Fact = UsageSummaryInput.LegacyFact
    typealias ModelRow = UsageSummaryInput.ModelRow

    struct DayKey: Hashable {
        let owner: String
        let tool: ToolType
        let day: String
        init(_ owner: String, _ tool: ToolType, _ day: String) {
            self.owner = owner
            self.tool = tool
            self.day = day
        }
    }
    var costKeys = Set<DayKey>()
    var tokenKeys = Set<DayKey>()
    var costsByDay: [DayKey: [Input.CostDay]] = [:]
    var tokensByDay: [DayKey: [Input.TokenDay]] = [:]
    let input: Input
    let now: Int64
    var nextPartialChange: Int64 = .max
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

    // Step 3.
    var writers: [String: SyncUsageSummary.WriterPlan] = [:]
    var movedWriters: [String: Set<String>] = [:]
    var suspendedVias: [String: String] = [:]
    var vias: [String: SyncUsageSummary.ViaState] = [:]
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
    var legacyTotals: [String: Accumulator] = [:]
    var legacyUsed: [String: Set<String>] = [:]
    var legacyUTC: [String: Int64] = [:]
    var legacyModels: LegacyModelMerge?
    var report: [String: UsageProjectionDifference] = [:]

    // Steps 5–12.
    var computed: [String: UsageSummaryDay] = [:]
    var currentPrints: [String: UsageSummaryFingerprint] = [:]
    var days: [UsageSummaryDay] = []
    var fingerprints: [String: UsageSummaryFingerprint] = [:]
    var scopeSnapshots: [String: [String]] = [:]
    var unrecoverableThrough: String?
    var expiredDays: [String] = []
    var expiredTools: [String: Set<ToolType>] = [:]
    var partialDays: [String: Set<String>] = [:]
    /// Subjects (legacy and writer) with at least one counted fact or event.
    var contributing: Set<String> = []
    /// Records whose sum left `Int64`; the least is reported (§ 4.5).
    var overflowIDs: Set<String> = []

    // Step 13.
    var states: [UsageSummaryState] = []

    init(_ input: Input) {
        self.input = input
        for (owner, data) in input.full {
            for row in data.costDays {
                let key = DayKey(owner, row.tool, row.day)
                costsByDay[key, default: []].append(row)
                if data.costCoverage && !row.account.hasPrefix("gx-") { costKeys.insert(key) }
            }
            for row in data.tokenDays {
                let key = DayKey(owner, row.tool, row.day)
                tokensByDay[key, default: []].append(row)
                if data.tokenCoverage { tokenKeys.insert(key) }
            }
        }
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
            differenceReport: report, diagnostics: diagnostics.sorted(by: Self.less), expiredDays: expiredDays, expiredTools: expiredTools)
    }
}
