import Foundation

// What the shared totals look like on a Mac: one row in "What syncs", the
// Linux machines whose history can be shared, and the lines under the
// overview's device list. Pure words over `SharedUsageState`; the App derives
// it once per change and only lays it out. `nil` while the service is
// unavailable, which leaves every surface exactly as it was.

/// What a control asks the service to do.
public enum SharedUsageOperation: Sendable, Equatable {
    case enable, disable, takeOver, recount, retry
    case confirm(UUID)
    /// Shares a machine's history, or resumes a paused share.
    case share(SharedUsageState.Machine)
    /// Withdraws it. Independent of the switch and of privacy mode.
    case stopSharing(SharedUsageState.Machine)
    case answer(SharedUsageState.Question, sameMachine: Bool)

    /// The machine whose switch is busy.
    public var machineID: String? {
        switch self {
        case let .share(machine), let .stopSharing(machine): machine.id
        default: nil
        }
    }

    public var question: SharedUsageState.Question? {
        if case let .answer(question, _) = self { return question }
        return nil
    }
}

/// A question the service asks before it goes on.
public enum SharedUsagePrompt: Sendable, Equatable {
    case price(UUID, SharedUsageResult.Price)
    case loss(UUID, through: String?)

    public var id: UUID {
        switch self {
        case let .price(id, _), let .loss(id, _): id
        }
    }

    public var title: String {
        switch self {
        // "Totals will change" is untrue here; the body says what does.
        case .price: isSameTotal ? L10n.Onboarding.Step.Pricing.title : L10n.Settings.DeviceSync.Unified.Price.title
        case .loss: L10n.Settings.DeviceSync.Unified.Lost.title
        }
    }

    public var confirm: String {
        switch self {
        case .price: L10n.Settings.DeviceSync.Unified.Price.confirm
        case .loss: L10n.Settings.DeviceSync.Unified.Lost.confirm
        }
    }

    /// The first line is the question; the rest is smaller print.
    /// `waitingFor` names the device whose usage is still on its way.
    public func lines(waitingFor device: String?) -> [String] {
        switch self {
        case let .price(_, price):
            let change = price.proposedMicros.subtractingReportingOverflow(price.previousMicros).partialValue
            var lines = [isSameTotal
                ? L10n.Settings.DeviceSync.Unified.Price.sameTotal(total: Self.money(price.proposedMicros))
                : L10n.Settings.DeviceSync.Unified.Price.detail(
                    before: Self.money(price.previousMicros), after: Self.money(price.proposedMicros),
                    change: Self.signed(change))]
            if let device { lines.append(L10n.Settings.DeviceSync.Unified.Price.waiting(device: device)) }
            // An effect that could not be told apart is unknown, never zero.
            if price.partial {
                lines.append(L10n.Settings.DeviceSync.Unified.Price.partial)
            } else if let effect = price.priceEffect, !isSameTotal {
                lines.append(L10n.Settings.DeviceSync.Unified.Price.split(
                    price: Self.signed(effect), other: Self.signed(price.otherEffect)))
            }
            return lines
        case let .loss(_, through):
            var lines = [L10n.Settings.DeviceSync.Unified.Lost.detail]
            if let through { lines.append(L10n.Settings.DeviceSync.Unified.Lost.through(day: Self.day(through))) }
            return lines
        }
    }

    /// The amounts agree as shown, and only their spread over the days moves.
    private var isSameTotal: Bool {
        guard case let .price(_, price) = self else { return false }
        return price.dailyAmountsChanged && Self.money(price.previousMicros) == Self.money(price.proposedMicros)
    }

    /// Dollars and cents with the app language's grouping.
    static func money(_ micros: Int64) -> String {
        guard micros == 0 || micros.magnitude >= 5_000 else { return UsageFormatting.formatMicroUSD(micros) }
        return (micros < 0 ? "-$" : "$") + AppLocale.decimal(Double(micros.magnitude) / 1_000_000, fractionDigits: 2)
    }

    static func signed(_ micros: Int64) -> String { (micros > 0 ? "+" : "") + money(micros) }

    /// A published civil label, spelled for the reader. Labels carry no time
    /// zone, so they are read and written in the same one.
    static func day(_ label: String) -> String {
        let parts = label.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard parts.count == 3,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
        else { return label }
        return AppLocale.string(date, dateStyle: .long, timeStyle: .none)
    }
}

/// Why a request did not go through.
public enum SharedUsageRefusal: Sendable, Equatable {
    /// The service is on something else, or waits for another device.
    case busy
    /// Usage sync is off.
    case needsUsage
    /// A paused share whose withdrawal is not on record yet.
    case paused
    case failed
}

/// What the App does with an answer from the service. A request the service
/// did not take is offered again, never repeated behind the person's back.
public enum SharedUsageStep: Sendable, Equatable {
    case finished
    case refused(SharedUsageRefusal)
    case ask(SharedUsagePrompt)

    public init(_ result: SharedUsageResult, for operation: SharedUsageOperation, state: SharedUsageState) {
        switch result {
        case .completed: self = .finished
        case .busy: self = .refused(.busy)
        case let .confirmPrice(id, price): self = .ask(.price(id, price))
        case let .confirmLoss(id, through): self = .ask(.loss(id, through: through))
        case .catchingUp:
            // Accepted, and the state goes on telling; except that these end
            // here when the evidence for them is still on its way.
            let taken = switch operation {
            case .takeOver, .recount, .confirm: state.isPublisher
            case let .share(machine): state.machines.contains { $0.id == machine.id && $0.sharing == .sharing }
            case let .answer(question, _): !state.questions.contains(question)
            case .enable, .disable, .retry, .stopSharing: true
            }
            self = taken ? .finished : .refused(.busy)
        case .failed("cancelled"): self = .refused(.busy)
        case .failed("usage_sync_disabled"): self = .refused(.needsUsage)
        case .failed("usage_sharing_paused"): self = .refused(.paused)
        case .failed:
            // The service already shows this failure on the row.
            let shown = switch state.notice?.problem {
            case nil, .decision, .price, .loss, .removed: false
            default: true
            }
            self = shown && operation.machineID == nil && operation.question == nil ? .finished : .refused(.failed)
        }
    }
}

/// What this window is doing about the shared totals: at most one request.
public struct SharedUsageActivity: Sendable, Equatable {
    /// A request that did not go through, and what to ask again.
    public struct Failure: Sendable, Equatable {
        public let operation: SharedUsageOperation
        public let reason: SharedUsageRefusal
        /// This Mac counted already when the request failed, so counting is
        /// no sign that it went through.
        private let wasPublisher: Bool

        public init(_ operation: SharedUsageOperation, _ reason: SharedUsageRefusal, wasPublisher: Bool = false) {
            self.operation = operation
            self.reason = reason
            self.wasPublisher = wasPublisher
        }

        public var text: String {
            switch reason {
            case .busy: L10n.Settings.DeviceSync.Issue.Incomplete.title
            case .needsUsage: SharedUsageSurface.needsUsage
            case .paused, .failed: L10n.Settings.DeviceSync.Error.unexpected
            }
        }

        /// Whether what was asked for came about anyway, or no longer
        /// applies. Any other news leaves the retry where it is.
        public func isMoot(in state: SharedUsageState, hasUsage: Bool) -> Bool {
            if reason == .needsUsage { return hasUsage }
            return switch operation {
            case .enable: state.enabled
            case .disable: !state.enabled
            case .takeOver, .recount, .confirm:
                !state.enabled || (state.isPublisher && (!wasPublisher || state.notice == nil && state.badge == .current))
            case .retry: state.notice == nil
            case let .share(machine): state.machines.contains { $0.id == machine.id && $0.sharing == .sharing }
            case let .stopSharing(machine): !state.machines.contains { $0.id == machine.id && $0.sharing == .sharing }
            case let .answer(question, _): !state.questions.contains(question)
            }
        }

        /// Finishing the withdrawal is what lets a paused share start again.
        public var stopsSharing: Bool { reason == .paused }
        public var canRetry: Bool { reason != .needsUsage && !stopsSharing }
    }

    public var running: SharedUsageOperation?
    public var failed: Failure?
    public var prompt: SharedUsagePrompt?

    public init(running: SharedUsageOperation? = nil, failed: Failure? = nil, prompt: SharedUsagePrompt? = nil) {
        self.running = running
        self.failed = failed
        self.prompt = prompt
    }
}

public struct SharedUsageSurface: Sendable, Equatable {
    /// A device by its own name, or by what the app calls one that has none
    /// in the language in force when it is read.
    public struct Label: Sendable, Equatable {
        let name: String?
        let id: String?

        public init(name: String?, id: String? = nil) {
            self.name = name
            self.id = id
        }

        public var text: String {
            name ?? id.map { L10n.Settings.DeviceSync.unnamedDevice(id: String($0.prefix(4)).uppercased()) }
                ?? L10n.Settings.DeviceSync.Kind.mac
        }
    }

    private struct Gap: Sendable, Equatable {
        let device: Label
        let history: SharedUsageState.History
    }

    /// Something to read, and one thing to do about it.
    public struct Notice: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            case storage, conflict, lost, update, price, failed
            /// A request made here, with what came of it.
            case refused(SharedUsageRefusal)
            case removed(Label)
            case questions(Int)
        }
        public enum Action: Sendable, Equatable {
            case run(SharedUsageOperation)
            /// The list of what waits on the person.
            case review
            case checkForUpdates
        }
        public let kind: Kind
        public let action: Action

        init(kind: Kind, action: Action) {
            self.kind = kind
            self.action = action
        }

        public init(_ failure: SharedUsageActivity.Failure) {
            self.init(kind: .refused(failure.reason), action: .run(failure.operation))
        }

        /// Usage sync has its switch right above; there is nothing to press.
        public var hasButton: Bool { kind != .refused(.needsUsage) }

        public var text: String {
            switch kind {
            case .storage: L10n.Settings.DeviceSync.Range.Error.storage
            case .conflict: L10n.Settings.DeviceSync.Unified.conflict
            case .lost: L10n.Settings.DeviceSync.Unified.Lost.title
            case .update: L10n.Settings.DeviceSync.Unified.update
            case .price: L10n.Settings.DeviceSync.Unified.Price.title
            case .failed: L10n.Settings.DeviceSync.Error.unexpected
            case let .refused(reason): SharedUsageActivity.Failure(.retry, reason).text
            case let .removed(device): L10n.Settings.DeviceSync.Unified.removed(device: device.text)
            case let .questions(count): L10n.Settings.DeviceSync.Attention.title(count: count)
            }
        }

        public var buttonTitle: String {
            switch kind {
            case .failed, .storage, .refused: L10n.Common.retryNow
            default: title(action)
            }
        }

        private func title(_ action: Action) -> String {
            switch action {
            case .review: L10n.Settings.DeviceSync.Attention.review
            case .checkForUpdates: L10n.Settings.checkForUpdates
            case let .run(operation):
                switch operation {
                case .disable: L10n.Settings.DeviceSync.Unified.useLocal
                case .recount: L10n.Settings.DeviceSync.Unified.Lost.confirm
                case .takeOver, .enable:
                    kind == .price ? L10n.Settings.DeviceSync.Attention.openItem : L10n.Settings.DeviceSync.Unified.countHere
                default: L10n.Common.retryNow
                }
            }
        }
    }

    public struct Machine: Sendable, Equatable, Identifiable {
        public let source: SharedUsageState.Machine
        /// The other Mac that shares it.
        let sharer: Label?
        public var sharedFrom: String? { sharer?.text }
        public let history: SharedUsageState.History?
        /// Only the Mac that holds the history can start sharing it; any
        /// full Mac can stop.
        public let canChange: Bool

        public var id: String { source.id }
        public var name: String { source.name }
        /// A paused share counts nowhere; turning it on resumes it.
        public var isShared: Bool { source.sharing == .sharing }
        public var needsAttention: Bool { source.sharing == .paused }

        /// What its history lacks, in words.
        public var gap: String? { history.map { SharedUsageSurface.gap($0, of: name) } }

        public var detail: String? {
            if let sharedFrom { return L10n.Settings.DeviceSync.fromDevice(device: sharedFrom) }
            return nil
        }
    }

    public let isOn: Bool
    /// Usage sync carries the figures, so the switch waits for it.
    public let hasUsage: Bool
    public let badge: SharedUsageState.Badge
    /// Who counts, once somebody does.
    public let publisherLabel: Label?
    public var publisher: String? { publisherLabel?.text }
    public let isPublisher: Bool
    public let generatedAt: Date?
    /// When the figures on show were made. A newer publication counts only
    /// once its figures are the ones on show.
    public let shownAsOf: Date?
    /// Whose calculation is behind the figures on show right now. A Mac that
    /// follows by itself goes back to its own while the group's lag behind.
    public let basis: SharedUsageState.Basis
    public let canCountHere: Bool
    public let notice: Notice?
    /// The Mac where a question waits, when that is not this one.
    public var answerOn: String? { answerLabel?.text }
    private let answerLabel: Label?
    /// The device whose usage taking over waits for.
    public var waitingFor: String? { waitingLabel?.text }
    private let waitingLabel: Label?
    public let machines: [Machine]
    /// What the histories lack, one line each.
    public var gaps: [String] { gapList.map { Self.gap($0.history, of: $0.device.text) } }
    private let gapList: [Gap]
    /// Nobody counts yet and nobody chose not to.
    private let suggestsMac: Bool

    /// `nil` hides everything about shared totals. `lastPublisher` names the
    /// Mac that counted before it left the group.
    public init?(_ presentation: DeviceSyncPresentation, names: [String: String], lastPublisher: Label? = nil) {
        guard presentation.isMember else { return nil }
        self.init(presentation.sharedUsage, hasUsage: presentation.preferences.syncUsage, names: names,
                  lastPublisher: lastPublisher)
    }

    public init?(_ state: SharedUsageState, hasUsage: Bool = true, names: [String: String], lastPublisher: Label? = nil) {
        guard state.available else { return nil }
        func label(_ id: String) -> Label { Label(name: names[id], id: id) }
        // A Mac that follows by itself looks like one that was turned on.
        let isOn = state.enabled && hasUsage
        self.isOn = isOn
        self.hasUsage = hasUsage
        let publisher = state.publisher.map { Label(name: state.publisherName ?? names[$0], id: $0) }
        publisherLabel = publisher
        isPublisher = state.isPublisher
        generatedAt = state.generatedAt
        basis = state.basis
        shownAsOf = state.basis == .shared ? state.asOf ?? state.generatedAt : nil
        waitingLabel = isOn ? state.waitingForPriceInput.map(label) : nil

        let answerable = state.questions.count(where: \.isAnswerable)
        var answerOn: Label?
        if case let .waitForOwner(id)? = state.notice?.action {
            answerOn = names[id] == nil && id == state.publisher ? publisher : label(id)
        }
        // A question nobody can answer yet settles once more data arrives.
        let settles = state.notice?.action == .answer && answerable == 0
        badge = settles ? .catchingUp : state.badge
        notice = !hasUsage || answerOn != nil || settles ? nil : state.notice.map { notice in
            let action: Notice.Action = switch notice.action {
            case .retry: .run(.retry)
            case .enable: .run(.enable)
            case .useLocal: .run(.disable)
            case .updateApp: .checkForUpdates
            case .answer, .waitForOwner: .review
            case .reviewLoss: .run(.recount)
            case .reviewPrice: .run(.takeOver)
            case .takeOver:
                notice.problem == .loss || notice.problem == .missingEvidence ? .run(.recount) : .run(.takeOver)
            }
            let kind: Notice.Kind = switch notice.problem {
            case .storage: .storage
            case .conflict: .conflict
            case .missingEvidence, .loss: .lost
            case .unsupported: .update
            case .price: .price
            case .decision: .questions(answerable)
            case .removed: .removed(publisher ?? lastPublisher ?? Label(name: nil))
            case .failure: .failed
            }
            return Notice(kind: kind, action: action)
        }
        answerLabel = isOn ? answerOn : nil
        canCountHere = isOn && !state.isPublisher && state.publisher != nil && notice == nil
        suggestsMac = !isOn && state.publisher == nil

        machines = isOn ? state.machines.map { machine in
            let isElsewhere = machine.importer != nil && machine.importer != state.localDevice
            return Machine(source: machine, sharer: isElsewhere ? machine.importer.map(label) : nil,
                           history: machine.sharing == .sharing ? state.history(of: machine.id) : nil,
                           canChange: machine.sharing == .sharing || !isElsewhere)
        } : []
        let machineNames = Dictionary(state.machines.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        gapList = isOn ? state.incomplete.compactMap { id in
            state.history(of: id).map { Gap(device: Label(name: machineNames[id] ?? names[id], id: id), history: $0) }
        }.sorted { $0.device.text.localizedStandardCompare($1.device.text) == .orderedAscending } : []
    }

    static func gap(_ history: SharedUsageState.History, of device: String) -> String {
        switch history {
        case .importing: L10n.Settings.DeviceSync.Unified.importing(device: device)
        case .missing, .unverified: L10n.Popover.Overview.Devices.incomplete(device: device)
        }
    }

    static var needsUsage: String {
        L10n.Settings.DeviceSync.Unified.needsUsage(range: L10n.Settings.DeviceSync.Range.Usage.title)
    }

    public var chip: (label: String, tone: DeviceSyncTone) {
        guard isOn || notice != nil else { return (L10n.Common.off, .quiet) }
        // Someone else has to act: worth saying, not worth alarming.
        if answerOn != nil { return (L10n.Status.Overview.needsAttention, .quiet) }
        return switch badge {
        case .current: (L10n.Settings.DeviceSync.State.current, .good)
        case .catchingUp: (L10n.Settings.DeviceSync.State.incomplete, .active)
        case .asleep: (L10n.Settings.DeviceSync.State.asleep, .quiet)
        case .offline: (L10n.Settings.DeviceSync.State.offline, .quiet)
        case .attention: (L10n.Status.Overview.needsAttention, .attention)
        case .failed: (L10n.Settings.DeviceSync.Range.State.failed, .attention)
        }
    }

    /// Lines under the row that ask for nothing.
    public var hints: [String] {
        if !hasUsage { return [Self.needsUsage] }
        var hints: [String] = []
        if suggestsMac, notice == nil { hints.append(L10n.Settings.DeviceSync.Unified.pick) }
        if let answerOn { hints.append(L10n.Settings.DeviceSync.Unified.elsewhere(device: answerOn)) }
        if let waitingFor { hints.append(L10n.Settings.DeviceSync.Unified.Price.waiting(device: waitingFor)) }
        return hints
    }

    /// "Counted by Studio · Updated 3 minutes ago"; `nil` until somebody counts.
    /// Beside the figures it gives the time of the figures.
    public func countedBy(now: Date, besideFigures: Bool = false) -> String? {
        guard isOn, let publisher else { return nil }
        var parts = [L10n.Settings.DeviceSync.Unified.countedBy(device: publisher)]
        if let generatedAt = besideFigures ? shownAsOf : generatedAt { parts.append(ResetCountdownFormatter.updatedAgo(from: generatedAt, now: now)) }
        return parts.joined(separator: " · ")
    }

    /// Whether the figures on show are the group's. The row in Settings says
    /// who counts either way.
    public var showsGroupTotals: Bool { isOn && basis == .shared && generatedAt != nil }

    /// Under the overview's device list.
    public var overviewNotes: [String] {
        guard showsGroupTotals else { return [L10n.Popover.Overview.Devices.note] }
        return [L10n.Popover.Overview.Devices.unifiedNote] + gaps
    }

    /// The switches to show, with this Mac's own machines that the service
    /// lists only once the person turned the totals on here.
    public func machines(adding local: [RemoteMachineSummary]) -> [Machine] {
        let known = Set(machines.map(\.id))
        return machines + local.filter { $0.platform.lowercased().contains("linux") }.map(SharedUsageState.Machine.init(local:))
            .filter { !known.contains($0.id) }
            .map { Machine(source: $0, sharer: nil, history: nil, canChange: true) }
    }
}

extension SharedUsageState {
    func history(of subject: String) -> History? {
        history[subject] ?? (incomplete.contains(subject) ? .unverified : nil)
    }
}

extension SharedUsageState.Question {
    var isAnswerable: Bool { canAnswerSame || canAnswerDifferent }
}

extension SharedUsageState.Machine {
    init(local machine: RemoteMachineSummary) {
        self.init(id: UsageSummaryInput.subjectID(workspace: machine.workspaceID.uuidString.lowercased(),
                                                  producer: machine.producerID.uuidString.lowercased()),
                  workspace: machine.workspaceID, producer: machine.producerID, name: machine.alias,
                  importer: nil, sharing: .localOnly)
    }
}

public extension SyncProtocolError {
    /// A reader's answer that the group's figures cannot be shown for a range.
    var isUnreadableUsageHistory: Bool {
        ["usage_waiting_for_republication", "usage_custom_history_expired",
         "usage_history_unrecoverable", "usage_summary_unavailable"].contains(code)
    }
}

extension DeviceSyncPresentation {
    /// Questions only the counting Mac can answer.
    var sharedUsageAttention: [DeviceSyncAttentionItem] {
        guard sharedUsage.enabled, sharedUsage.isPublisher, preferences.syncUsage else { return [] }
        return sharedUsage.questions.filter(\.isAnswerable).map { question in
            let machine = SharedUsageSurface.Label(
                name: sharedUsage.machines.first { $0.id == question.subject }?.name, id: question.subject)
            return DeviceSyncAttentionItem(id: "shared-usage/\(question.subject)/\(question.writer)",
                destination: .sharedUsage(machine: machine), problem: .sameMachine(question),
                deviceIDs: [question.writer],
                actions: [(true, question.canAnswerSame), (false, question.canAnswerDifferent)].filter(\.1)
                    .map { .answerSharedUsage(question, sameMachine: $0.0) })
        }
    }
}

#if DEBUG
public extension DeviceSyncCostOverview {
    func demoLosing(_ periods: Set<CostTimeframe>) -> Self {
        var overview = self
        overview.unavailablePeriods = periods
        return overview
    }
}

public extension SharedUsageState {
    /// An invented state for demo captures.
    static func demo(enabled: Bool = true, publisher: String? = nil, name: String? = nil, isPublisher: Bool = false,
                     local: String, generatedAt: Date? = nil, badge: Badge = .current, notice: Notice? = nil,
                     machines: [Machine] = [], questions: [Question] = [], history: [String: History] = [:],
                     following: Bool = false, waitingFor: String? = nil, fallback: FallbackReason? = nil) -> Self {
        var state = Self(available: true)
        state.basis = enabled && generatedAt != nil && fallback == nil ? .shared : .local
        state.fallbackReason = fallback
        state.enabled = enabled
        state.localDevice = local
        state.publisher = publisher
        state.publisherName = name
        state.isPublisher = isPublisher
        state.generatedAt = generatedAt
        state.asOf = generatedAt
        state.badge = badge
        state.notice = notice
        state.machines = machines
        state.questions = questions
        state.history = history
        state.incomplete = Set(history.keys)
        state.following = following
        state.preference = following ? .automatic : enabled ? .on : .off
        state.waitingForPriceInput = waitingFor
        return state
    }
}

public extension SharedUsageState.Notice {
    static func demo(_ problem: SharedUsageState.Problem, _ action: SharedUsageState.Action) -> Self {
        .init(problem: problem, action: action)
    }
}

public extension SharedUsageState.Machine {
    static func demo(id: String, name: String, importer: String? = nil, sharing: Sharing) -> Self {
        .init(id: id, workspace: UUID(), producer: UUID(), name: name, importer: importer, sharing: sharing)
    }
}

public extension SharedUsageState.Question {
    static func demo(subject: String, writer: String, from: Int64, kind: Kind = .waiting) -> Self {
        .init(subject: subject, writer: writer, from: from, kind: kind, canAnswerDifferent: kind != .confirmAgain)
    }
}

public extension SharedUsageResult.Price {
    static func demo(previous: Int64, proposed: Int64, effect: Int64?, other: Int64, partial: Bool = false,
                     daily: Bool = false) -> Self {
        .init(from: nil, previousMicros: previous, proposedMicros: proposed, priceEffect: effect, otherEffect: other,
              partial: partial, dailyAmountsChanged: daily)
    }
}
#endif
