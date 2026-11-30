import Foundation

/// Where a session stands with respect to its user.
public enum SessionAttentionState: String, Codable, CaseIterable, Sendable, Hashable {
    /// The agent finished a turn and asked something, or handed the turn back.
    case waitingReply
    /// A tool call is pending on an idle log — most often a permission prompt.
    case waitingApproval
    /// The log is being written.
    case running
    /// Done: the work was reported, the user stopped it, or nothing has
    /// happened for a long time.
    case ended
    /// The last turn stopped on a failed action.
    case error

    /// The two states the "Waiting for me" group collects.
    public var needsUser: Bool { self == .waitingReply || self == .waitingApproval }
}

/// The structural facts the status rules read. Everything here comes from
/// the session's structure (`SessionStructure`) and the file's modification
/// date; `lastMessageTail` stays on this Mac unless the model is asked.
public struct SessionAttentionSignals: Equatable, Sendable {
    /// Index of the last turn, `nil` when the structure had none.
    public var lastTurnIndex: Int?
    public var lastTurnStatus: SessionStructure.TurnStatus?
    /// The end of the last turn's final assistant message, capped locally.
    public var lastMessageTail: String?
    /// Action steps of the last turn still waiting for their result.
    public var pendingActions: Int
    /// The last action of the last turn reported failure.
    public var lastActionFailed: Bool
    /// Seconds since the log was last written.
    public var secondsSinceWrite: TimeInterval

    public init(
        lastTurnIndex: Int?,
        lastTurnStatus: SessionStructure.TurnStatus?,
        lastMessageTail: String? = nil,
        pendingActions: Int = 0,
        lastActionFailed: Bool = false,
        secondsSinceWrite: TimeInterval
    ) {
        self.lastTurnIndex = lastTurnIndex
        self.lastTurnStatus = lastTurnStatus
        self.lastMessageTail = lastMessageTail
        self.pendingActions = pendingActions
        self.lastActionFailed = lastActionFailed
        self.secondsSinceWrite = secondsSinceWrite
    }

    /// Reads the signals off a structure whose last turn is in full detail
    /// (steps and final answer present). An outline-only last turn still
    /// yields status, counts and the write age.
    public init(structure: SessionStructure, lastTurn: SessionStructure.Turn?, secondsSinceWrite: TimeInterval) {
        let turn = lastTurn ?? structure.turns.last
        let actions = turn?.steps.filter { $0.kind.isAction } ?? []
        self.init(
            lastTurnIndex: turn?.index,
            lastTurnStatus: turn?.status,
            lastMessageTail: turn?.finalAnswer.map { String($0.suffix(SessionAttentionRules.tailLimit)) },
            pendingActions: actions.filter { $0.pairing == .pending }.count,
            lastActionFailed: actions.last?.isError ?? false,
            secondsSinceWrite: secondsSinceWrite
        )
    }
}

public struct SessionAttentionVerdict: Equatable, Sendable, Hashable {
    public var state: SessionAttentionState
    public var confidence: Double
    public var source: InsightSource
    /// The turn the verdict is about, for notification de-duplication.
    public var turnIndex: Int?

    public init(state: SessionAttentionState, confidence: Double, source: InsightSource, turnIndex: Int?) {
        self.state = state
        self.confidence = confidence
        self.source = source
        self.turnIndex = turnIndex
    }

    /// Shown as "uncertain" rather than as `state`.
    public var isUncertain: Bool { InsightConfidence.isUncertain(confidence) }
}

/// The structural rules. Code owns the decision; the model is consulted only
/// for `needsModel` verdicts — a completed turn whose last message neither
/// ends in a question nor is old enough to count as ended — and only with
/// the end of that message.
public enum SessionAttentionRules {
    /// A log written this recently is running.
    public static let runningWindow: TimeInterval = 45
    /// A log idle this long is ended, whatever its last turn said.
    public static let endedAfter: TimeInterval = 12 * 3_600
    /// The end of the last message kept locally.
    public static let tailLimit = 1_200
    /// What a model sees of it.
    public static let excerptLimit = 600

    public struct Outcome: Equatable, Sendable {
        public var verdict: SessionAttentionVerdict
        /// The structure could not decide between waiting and finished; a
        /// model may refine the verdict from the last message.
        public var needsModel: Bool
    }

    public static func classify(_ signals: SessionAttentionSignals) -> Outcome {
        let turn = signals.lastTurnIndex
        func verdict(_ state: SessionAttentionState, _ confidence: Double, model: Bool = false) -> Outcome {
            Outcome(
                verdict: SessionAttentionVerdict(state: state, confidence: confidence, source: .rule, turnIndex: turn),
                needsModel: model
            )
        }
        let idle = signals.secondsSinceWrite
        guard let status = signals.lastTurnStatus else {
            if idle < runningWindow { return verdict(.running, InsightConfidence.ruleLikely) }
            return verdict(.ended, idle >= endedAfter ? InsightConfidence.ruleDefinite : InsightConfidence.ruleWeak)
        }
        if idle < runningWindow, status == .open {
            return verdict(.running, InsightConfidence.ruleDefinite)
        }
        if idle >= endedAfter {
            return verdict(signals.lastActionFailed && status != .completed ? .error : .ended, InsightConfidence.ruleDefinite)
        }
        switch status {
        case .open:
            if signals.pendingActions > 0 { return verdict(.waitingApproval, InsightConfidence.ruleLikely) }
            if signals.lastActionFailed { return verdict(.error, InsightConfidence.ruleLikely) }
            if signals.lastMessageTail != nil { return messageVerdict(signals, verdict: verdict) }
            // Stopped mid-turn with nothing pending and nothing said.
            return verdict(.ended, InsightConfidence.ruleWeak)
        case .aborted:
            return verdict(signals.lastActionFailed ? .error : .ended, InsightConfidence.ruleDefinite)
        case .abandoned:
            return verdict(.ended, InsightConfidence.ruleLikely)
        case .completed:
            return messageVerdict(signals, verdict: verdict)
        }
    }

    private static func messageVerdict(
        _ signals: SessionAttentionSignals,
        verdict: (SessionAttentionState, Double, Bool) -> Outcome
    ) -> Outcome {
        let tail = (signals.lastMessageTail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if endsWithQuestion(tail) { return verdict(.waitingReply, InsightConfidence.ruleDefinite - 0.05, false) }
        guard !tail.isEmpty else { return verdict(.waitingReply, InsightConfidence.ruleWeak, false) }
        // The turn is back with the user, but whether they are being asked
        // something or told the work is done is in the words, not the shape.
        return verdict(.waitingReply, InsightConfidence.ruleWeak, true)
    }

    static func endsWithQuestion(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_`)\"'”）")))
        guard let last = trimmed.last else { return false }
        return last == "?" || last == "？"
    }
}

/// The one model question status asks, batched across sessions.
public enum SessionAttentionModel {
    public static let batchSize = 8
    static let optionWaiting = "waiting_for_user"
    static let optionFinished = "finished"

    public struct Item: Equatable, Sendable {
        public var id: String
        public var excerpt: String

        public init(id: String, excerpt: String) {
            self.id = id
            self.excerpt = excerpt
        }
    }

    /// One state with an excerpt per item (`m0`, `m1`, …), one Choice each.
    /// Each excerpt has already been through `InsightText.excerpt`.
    public static func request(for items: [Item]) -> DecisionRequest {
        var state: [String: JSONValue] = [:]
        var questions: [DecisionQuestion] = []
        for (offset, item) in items.enumerated() {
            let field = "m\(offset)"
            state[field] = .string(item.excerpt)
            questions.append(.choice(
                field,
                "`\(field)` is the end of the last message an AI coding agent sent its user. Is the agent now waiting for the user — asking a question, offering options, or requesting a decision or a check — or has it finished and simply reported what it did?",
                options: [
                    DecisionOption(optionWaiting, description: "The message asks the user something or waits for their input or decision."),
                    DecisionOption(optionFinished, description: "The message reports finished work and asks nothing."),
                ]
            ))
        }
        return DecisionRequest(state: .object(state), questions: questions)
    }

    /// Folds the model's answer for `index` into the rule verdict. A low
    /// probability keeps the rule's state at the rule's confidence, so it
    /// stays uncertain.
    public static func apply(
        _ response: DecisionResponse,
        index: Int,
        to verdict: SessionAttentionVerdict
    ) -> SessionAttentionVerdict {
        guard let answer = response.choice("m\(index)"), answer.probability >= InsightConfidence.modelAnswer else {
            return verdict
        }
        var out = verdict
        out.state = answer.option == optionFinished ? .ended : .waitingReply
        out.confidence = answer.probability
        out.source = .model
        return out
    }
}

/// Which turn ends were already announced, and what each tracked session
/// looked like last time. A session is announced when it moves from
/// `running` to a state that needs the user, once per turn.
public struct SessionTurnNotificationGate: Codable, Equatable, Sendable {
    /// Last announced turn per session key.
    public var announcedTurns: [String: Int]
    /// The last state seen per session key (not persisted across a long
    /// gap: entries older than a day are dropped by `prune`).
    public var lastStates: [String: SessionAttentionState]
    public var lastSeen: [String: Date]

    public init(
        announcedTurns: [String: Int] = [:],
        lastStates: [String: SessionAttentionState] = [:],
        lastSeen: [String: Date] = [:]
    ) {
        self.announcedTurns = announcedTurns
        self.lastStates = lastStates
        self.lastSeen = lastSeen
    }

    public enum Decision: Equatable, Sendable {
        case notify
        /// A turn ended but the user is looking at that session already.
        case suppressed
        case none
    }

    /// Records `verdict` for `key` and says whether it is a turn end worth
    /// a notification. A suppressed turn end counts as announced, so it is
    /// not announced later either.
    ///
    /// `lastStates` keeps the last *certain* state: an uncertain verdict —
    /// typically a finished turn the rules hand to the model — does not
    /// replace `.running`, so the model's confirmation on a later pass is
    /// still read as the turn ending.
    public mutating func observe(
        key: String,
        verdict: SessionAttentionVerdict,
        isBeingViewed: Bool,
        now: Date
    ) -> Decision {
        lastSeen[key] = now
        guard !verdict.isUncertain else { return .none }
        let previous = lastStates[key]
        lastStates[key] = verdict.state
        guard previous == .running, verdict.state.needsUser else { return .none }
        let turn = verdict.turnIndex ?? -1
        guard announcedTurns[key] != turn else { return .none }
        announcedTurns[key] = turn
        return isBeingViewed ? .suppressed : .notify
    }

    /// Forgets sessions not seen for `age` seconds.
    public mutating func prune(olderThan age: TimeInterval, now: Date) {
        let cutoff = now.addingTimeInterval(-age)
        let stale = lastSeen.filter { $0.value < cutoff }.map(\.key)
        for key in stale {
            lastSeen[key] = nil
            lastStates[key] = nil
            announcedTurns[key] = nil
        }
    }
}

/// What one status pass evaluates, what it publishes to the Sessions page,
/// and what it hands to turn-end notifications. The page's statuses cover
/// exactly the page's rows; the sessions tracked for notifications are
/// evaluated with them but never shown in the page's counts or group.
/// While the Sessions page is shown, its recent rows also feed the
/// notification gate, so a session on screen is seen running before it
/// starts waiting (whether that notifies is still the viewing rule's call).
public struct SessionStatusPassPlan: Equatable, Sendable {
    /// Evaluated once, page rows first, without duplicates.
    public var evaluate: [SessionSummary]
    /// The page's rows to publish statuses for — possibly none, which
    /// publishes an empty state; `nil` leaves the page's published statuses
    /// as they are (the page is not on screen, or status is off).
    public var publish: [SessionSummary]?
    /// Sessions whose verdicts feed the notification gate.
    public var notify: [SessionSummary]

    public static func make(
        pageRows: [SessionSummary],
        pageVisible: Bool,
        statusEnabled: Bool,
        tracked: [SessionSummary],
        notificationsEnabled: Bool,
        sessionsPageShown: Bool = false,
        now: Date = Date()
    ) -> SessionStatusPassPlan {
        let publish = statusEnabled && pageVisible ? pageRows : nil
        var notify: [SessionSummary] = []
        if notificationsEnabled {
            var seen = Set<String>()
            // Only rows recent enough to still be in a turn; the gate
            // remembers what it saw, and old rows would only grow it.
            let cutoff = now.addingTimeInterval(-SessionAttentionRules.endedAfter)
            let fromPage = (pageVisible || sessionsPageShown)
                ? pageRows.filter { ($0.lastActiveAt ?? now) >= cutoff }
                : []
            for summary in tracked + fromPage where seen.insert(summary.id).inserted { notify.append(summary) }
        }
        var seen = Set<String>()
        var evaluate: [SessionSummary] = []
        for summary in (publish ?? []) + notify where seen.insert(summary.id).inserted {
            evaluate.append(summary)
        }
        return SessionStatusPassPlan(evaluate: evaluate, publish: publish, notify: notify)
    }

    /// What the page shows for `verdicts`, or `nil` when the page is left
    /// alone. An empty page publishes an empty board, so sessions from an
    /// earlier filter never linger in the counts or the group.
    public func board(from verdicts: [String: SessionAttentionVerdict]) -> SessionAttentionBoard? {
        publish.map { SessionAttentionBoard(verdicts: verdicts, rows: $0) }
    }
}

/// The Sessions page's status state for one set of rows: verdicts limited
/// to those rows, counts per state, and the "Waiting for me" group, newest
/// first.
public struct SessionAttentionBoard: Equatable, Sendable {
    public var verdicts: [String: SessionAttentionVerdict]
    public var counts: [SessionAttentionState: Int]
    public var needsUser: Int
    public var uncertain: Int
    public var waiting: [SessionSummary]

    public init(verdicts all: [String: SessionAttentionVerdict], rows: [SessionSummary]) {
        var verdicts: [String: SessionAttentionVerdict] = [:]
        var counts: [SessionAttentionState: Int] = [:]
        var needsUser = 0
        var uncertain = 0
        var waiting: [SessionSummary] = []
        for row in rows {
            guard let verdict = all[row.id] else { continue }
            verdicts[row.id] = verdict
            if verdict.isUncertain {
                uncertain += 1
                continue
            }
            counts[verdict.state, default: 0] += 1
            if verdict.state.needsUser {
                needsUser += 1
                waiting.append(row)
            }
        }
        waiting.sort { ($0.lastActiveAt ?? .distantPast) > ($1.lastActiveAt ?? .distantPast) }
        self.verdicts = verdicts
        self.counts = counts
        self.needsUser = needsUser
        self.uncertain = uncertain
        self.waiting = waiting
    }
}

/// Which listed sessions a work-category pass has to look at: ones with
/// stats it has not judged yet, or whose log changed since — and, whenever
/// the model can be asked, ones it so far only estimated by rule (the model
/// was off, cooling down or over its cap). Lets the pass re-run whenever the
/// list's stats fill in or the model becomes available, without judging
/// anything twice.
public struct WorkCategoryCoverage: Equatable, Sendable {
    private struct Seen: Equatable, Sendable {
        var fingerprint: String
        var modelChecked: Bool
    }

    private var seen: [String: Seen] = [:]

    public init() {}

    /// Keys of `items` that need a pass. `modelAvailable` adds the ones
    /// recorded as rule-only estimates.
    public func pending(_ items: [SessionWorkMetadata], modelAvailable: Bool) -> [String] {
        items.filter { item in
            guard let entry = seen[item.key], entry.fingerprint == item.fingerprint else { return true }
            return modelAvailable && !entry.modelChecked
        }.map(\.key)
    }

    /// Records what a pass produced; `verdicts` says which the model saw.
    public mutating func record(_ items: [SessionWorkMetadata], verdicts: [String: SessionWorkCategoryVerdict]) {
        for item in items {
            seen[item.key] = Seen(fingerprint: item.fingerprint, modelChecked: verdicts[item.key]?.modelChecked ?? false)
        }
    }
}

/// Turn-end announcements, committed only while notifications are on: a
/// pass that started with the switch on and finished after it was turned
/// off records nothing and announces nothing.
public enum SessionTurnAnnouncements {
    public struct Observation: Equatable, Sendable {
        public var key: String
        public var verdict: SessionAttentionVerdict
        public var isBeingViewed: Bool

        public init(key: String, verdict: SessionAttentionVerdict, isBeingViewed: Bool) {
            self.key = key
            self.verdict = verdict
            self.isBeingViewed = isBeingViewed
        }
    }

    /// Indices of `observations` to deliver. With `notificationsEnabled`
    /// false the gate is left untouched.
    public static func commit(
        _ observations: [Observation],
        gate: inout SessionTurnNotificationGate,
        notificationsEnabled: Bool,
        now: Date
    ) -> [Int] {
        guard notificationsEnabled else { return [] }
        var deliver: [Int] = []
        for (index, observation) in observations.enumerated() {
            let decision = gate.observe(key: observation.key, verdict: observation.verdict, isBeingViewed: observation.isBeingViewed, now: now)
            if decision == .notify { deliver.append(index) }
        }
        gate.prune(olderThan: 2 * 86_400, now: now)
        return deliver
    }
}

/// Which background pass may still publish. Each kind of pass (status,
/// categories, suggestions) holds one: `begin` hands out a ticket,
/// `invalidate` (a cleared result, a user's decision, a switch turned off)
/// makes every earlier ticket stale, and a pass publishes only while its
/// ticket is current.
public struct InsightPassTicket: Equatable, Sendable {
    private var generation: UInt64 = 0

    public init() {}

    public mutating func begin() -> UInt64 {
        generation &+= 1
        return generation
    }

    public mutating func invalidate() {
        generation &+= 1
    }

    public func isCurrent(_ ticket: UInt64) -> Bool {
        ticket == generation
    }
}

/// The status filter applied to one thread tree, row by row: every row whose
/// own status matches is shown, with its ancestors as context (marked, so
/// the list does not pretend they match); rows that do not match and lead
/// to no match are left out. A filtered tree is shown unfolded, so the list
/// holds exactly the rows the counts count.
public enum SessionStatusFilterProjection {
    public struct Row: Equatable, Sendable {
        public var id: String
        public var depth: Int
        /// Shown only as an ancestor of a matching row.
        public var isContext: Bool

        public init(id: String, depth: Int, isContext: Bool) {
            self.id = id
            self.depth = depth
            self.isContext = isContext
        }
    }

    /// `descendants` in the tree's depth-first order, with their depths.
    public static func rows(
        root: String,
        descendants: [(id: String, depth: Int)],
        allowed: Set<String>
    ) -> [Row] {
        var keep = Set<Int>()
        var context = Set<Int>()
        // Ancestors of position i: the nearest earlier positions at each
        // smaller depth (index -1 is the root).
        for (index, entry) in descendants.enumerated() where allowed.contains(entry.id) {
            keep.insert(index)
            var depth = entry.depth
            var cursor = index - 1
            while depth > 1, cursor >= 0 {
                if descendants[cursor].depth == depth - 1 {
                    if !allowed.contains(descendants[cursor].id) { context.insert(cursor) }
                    depth -= 1
                }
                cursor -= 1
            }
        }
        let rootMatches = allowed.contains(root)
        guard rootMatches || !keep.isEmpty else { return [] }
        var out = [Row(id: root, depth: 0, isContext: !rootMatches)]
        for (index, entry) in descendants.enumerated() where keep.contains(index) || context.contains(index) {
            out.append(Row(id: entry.id, depth: entry.depth, isContext: !keep.contains(index)))
        }
        return out
    }
}

/// Whether the user is looking at a session right now: the app is active,
/// the Workbench window is on screen, its Sessions page is the one shown,
/// and that page shows this session. A session left open on the Sessions
/// page while the user moved to Skills or Settings is not being viewed.
public enum SessionViewing {
    public static func isViewing(
        sessionID: String,
        displayedID: String?,
        appActive: Bool,
        windowOnScreen: Bool,
        sessionsPageShown: Bool
    ) -> Bool {
        appActive && windowOnScreen && sessionsPageShown && displayedID == sessionID
    }
}
