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
    case share(SharedUsageState.Machine, Bool)
    case answer(SharedUsageState.Question, sameMachine: Bool)

    /// The machine whose switch is busy.
    public var machineID: String? {
        if case let .share(machine, _) = self { return machine.id }
        return nil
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
        case .price: L10n.Settings.DeviceSync.Unified.Price.title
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
    public var lines: [String] {
        switch self {
        case let .price(_, price):
            let change = price.proposedMicros.subtractingReportingOverflow(price.previousMicros).partialValue
            var lines = [L10n.Settings.DeviceSync.Unified.Price.detail(
                before: UsageFormatting.formatMicroUSD(price.previousMicros),
                after: UsageFormatting.formatMicroUSD(price.proposedMicros),
                change: Self.signed(change))]
            // An effect that could not be told apart is unknown, never zero.
            if let effect = price.priceEffect {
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

    static func signed(_ micros: Int64) -> String {
        (micros > 0 ? "+" : "") + UsageFormatting.formatMicroUSD(micros)
    }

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

/// What the App does with an answer from the service. "Catching up" means
/// either that another request held the lane and this one was not taken, or
/// that it was taken and is still settling. Only a change since the request
/// tells the second from the first, so anything else is asked again.
public enum SharedUsageStep: Sendable, Equatable {
    case finished, wait, failed
    case ask(SharedUsagePrompt)

    public init(_ result: SharedUsageResult, for operation: SharedUsageOperation,
                before: SharedUsageState, state: SharedUsageState) {
        switch result {
        case .completed: self = .finished
        case let .confirmPrice(id, price): self = .ask(.price(id, price))
        case let .confirmLoss(id, through): self = .ask(.loss(id, through: through))
        case let .failed(code):
            // Another request took the lane; this one did not run.
            if code == "cancelled" { self = .wait; return }
            // The service already shows this failure on the row.
            let shown = switch state.notice?.problem {
            case nil, .decision, .price, .loss, .removed: false
            default: true
            }
            self = shown && operation.machineID == nil && operation.question == nil ? .finished : .failed
        case .catchingUp:
            // A withdrawal is latched on this Mac before it is sent.
            if case .share(_, false) = operation { self = .finished; return }
            let settled = Self.holds(operation, in: state) && !Self.holds(operation, in: before)
            self = settled ? .finished : .wait
        }
    }

    /// The end of the wait: what was asked for may be in place anyway, and
    /// a retry goes on in the service, whose state says how it does.
    public init(givingUpOn operation: SharedUsageOperation, state: SharedUsageState) {
        self = operation == .retry || Self.holds(operation, in: state) ? .finished : .failed
    }

    /// Whether what the request asks for is in place.
    private static func holds(_ operation: SharedUsageOperation, in state: SharedUsageState) -> Bool {
        switch operation {
        case .enable: state.enabled
        case .disable: !state.enabled
        case .takeOver, .recount, .confirm: state.isPublisher
        case .retry: false
        case let .share(machine, on): (state.machines.first { $0.id == machine.id }?.sharing == .sharing) == on
        case let .answer(question, _): !state.questions.contains(question)
        }
    }
}

/// What this window is doing about the shared totals: at most one request.
public struct SharedUsageActivity: Sendable, Equatable {
    public var running: SharedUsageOperation?
    public var failed: SharedUsageOperation?
    public var prompt: SharedUsagePrompt?

    public init(running: SharedUsageOperation? = nil, failed: SharedUsageOperation? = nil, prompt: SharedUsagePrompt? = nil) {
        self.running = running
        self.failed = failed
        self.prompt = prompt
    }
}

public struct SharedUsageSurface: Sendable, Equatable {
    /// Something to read, and one thing to do about it.
    public struct Notice: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            case storage, conflict, lost, update, price, failed
            case removed(String)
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

        /// A request that failed, to be asked again as it was.
        public init(retrying operation: SharedUsageOperation) {
            self.init(kind: .failed, action: .run(operation))
        }

        public var text: String {
            switch kind {
            case .storage: L10n.Settings.DeviceSync.Range.Error.storage
            case .conflict: L10n.Settings.DeviceSync.Unified.conflict
            case .lost: L10n.Settings.DeviceSync.Unified.Lost.title
            case .update: L10n.Settings.DeviceSync.Unified.update
            case .price: L10n.Settings.DeviceSync.Unified.Price.title
            case .failed: L10n.Settings.DeviceSync.Error.unexpected
            case let .removed(device): L10n.Settings.DeviceSync.Unified.removed(device: device)
            case let .questions(count): L10n.Settings.DeviceSync.Attention.title(count: count)
            }
        }

        public var buttonTitle: String {
            if kind == .failed || kind == .storage { return L10n.Common.retryNow }
            return title(action)
        }

        private func title(_ action: Action) -> String {
            switch action {
            case .review: L10n.Settings.DeviceSync.Attention.review
            case .checkForUpdates: L10n.Settings.checkForUpdates
            case let .run(operation):
                switch operation {
                case .disable: L10n.Settings.DeviceSync.Unified.useLocal
                case .recount: L10n.Settings.DeviceSync.Unified.Lost.confirm
                case .takeOver:
                    kind == .price ? L10n.Settings.DeviceSync.Attention.openItem : L10n.Settings.DeviceSync.Unified.countHere
                default: L10n.Common.retryNow
                }
            }
        }
    }

    public struct Machine: Sendable, Equatable, Identifiable {
        public let source: SharedUsageState.Machine
        /// The other Mac that shares it.
        public let sharedFrom: String?
        public let isIncomplete: Bool
        /// Only the Mac that holds the history can start sharing it; any
        /// full Mac can stop.
        public let canChange: Bool

        public var id: String { source.id }
        public var name: String { source.name }
        /// A paused share still has copies in the group, so it stays on
        /// until the person turns it off.
        public var isShared: Bool { source.sharing == .sharing || source.sharing == .paused }
        public var needsAttention: Bool { source.sharing == .paused }

        public var detail: String? {
            if let sharedFrom { return L10n.Settings.DeviceSync.fromDevice(device: sharedFrom) }
            return nil
        }
    }

    public let isOn: Bool
    public let badge: SharedUsageState.Badge
    /// Who counts, once somebody does.
    public let publisher: String?
    public let isPublisher: Bool
    public let generatedAt: Date?
    public let canCountHere: Bool
    public let notice: Notice?
    /// The Mac where a question waits, when that is not this one.
    public let answerOn: String?
    public let machines: [Machine]
    /// Devices whose history has holes.
    public let incomplete: [String]

    /// `nil` hides everything about shared totals.
    public init?(_ presentation: DeviceSyncPresentation, names: [String: String]) {
        self.init(presentation.sharedUsage,
                  isActive: presentation.isMember && presentation.preferences.syncUsage, names: names)
    }

    public init?(_ state: SharedUsageState, isActive: Bool = true, names: [String: String]) {
        guard state.available, isActive else { return nil }
        func name(_ id: String) -> String {
            names[id] ?? L10n.Settings.DeviceSync.unnamedDevice(id: String(id.prefix(4)).uppercased())
        }
        isOn = state.enabled
        badge = state.badge
        let publisher = state.publisherName ?? state.publisher.map(name)
        self.publisher = publisher
        isPublisher = state.isPublisher
        generatedAt = state.generatedAt

        var answerOn: String?
        if case let .waitForOwner(id)? = state.notice?.action { answerOn = names[id] ?? publisher ?? name(id) }
        notice = answerOn != nil ? nil : state.notice.map { notice in
            let action: Notice.Action = switch notice.action {
            case .retry: .run(.retry)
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
            case .decision: .questions(state.questions.count)
            case .removed: .removed(publisher ?? L10n.Settings.DeviceSync.Kind.mac)
            case .failure: .failed
            }
            return Notice(kind: kind, action: action)
        }
        self.answerOn = answerOn
        canCountHere = state.enabled && !state.isPublisher && state.publisher != nil && notice == nil

        machines = state.enabled ? state.machines.map { machine in
            let isElsewhere = machine.importer != nil && machine.importer != state.localDevice
            let isShared = machine.sharing == .sharing || machine.sharing == .paused
            return Machine(source: machine, sharedFrom: isElsewhere ? machine.importer.map(name) : nil,
                           isIncomplete: isShared && state.incomplete.contains(machine.id),
                           canChange: isShared || !isElsewhere)
        } : []
        let machineNames = Dictionary(state.machines.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        incomplete = state.enabled ? state.incomplete.map { machineNames[$0] ?? name($0) }.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        } : []
    }

    public var chip: (label: String, tone: DeviceSyncTone) {
        guard isOn else { return (L10n.Common.off, .quiet) }
        // Someone else has to act: worth saying, not worth alarming.
        if answerOn != nil { return (L10n.Status.Overview.needsAttention, .quiet) }
        return switch badge {
        case .current: (L10n.Settings.DeviceSync.State.current, .good)
        case .catchingUp: (L10n.Settings.DeviceSync.State.incomplete, .active)
        case .offline: (L10n.Settings.DeviceSync.State.offline, .quiet)
        case .attention: (L10n.Status.Overview.needsAttention, .attention)
        case .failed: (L10n.Settings.DeviceSync.Range.State.failed, .attention)
        }
    }

    /// "Counted by Studio · Updated 3 minutes ago"; `nil` until somebody counts.
    public func countedBy(now: Date) -> String? {
        guard isOn, let publisher else { return nil }
        var parts = [L10n.Settings.DeviceSync.Unified.countedBy(device: publisher)]
        if let generatedAt { parts.append(ResetCountdownFormatter.updatedAgo(from: generatedAt, now: now)) }
        return parts.joined(separator: " · ")
    }

    /// The totals on show are the group's.
    public var showsGroupTotals: Bool { isOn && generatedAt != nil }

    /// Under the overview's device list.
    public var overviewNotes: [String] {
        guard showsGroupTotals else { return [L10n.Popover.Overview.Devices.note] }
        return [L10n.Popover.Overview.Devices.unifiedNote]
            + incomplete.map { L10n.Popover.Overview.Devices.incomplete(device: $0) }
    }
}

extension DeviceSyncPresentation {
    /// Questions only the counting Mac can answer.
    var sharedUsageAttention: [DeviceSyncAttentionItem] {
        guard sharedUsage.enabled, sharedUsage.isPublisher, preferences.syncUsage else { return [] }
        return sharedUsage.questions.map { question in
            let machine = sharedUsage.machines.first { $0.id == question.subject }?.name
                ?? L10n.Settings.DeviceSync.unnamedDevice(id: String(question.subject.prefix(6)).uppercased())
            return DeviceSyncAttentionItem(id: "shared-usage/\(question.subject)/\(question.writer)",
                destination: .sharedUsage(machine: machine), problem: .sameMachine(from: question.from),
                deviceIDs: [question.writer],
                actions: [.answerSharedUsage(question, sameMachine: true), .answerSharedUsage(question, sameMachine: false)])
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
                     machines: [Machine] = [], questions: [Question] = [], incomplete: Set<String> = []) -> Self {
        var state = Self(available: true)
        state.enabled = enabled
        state.localDevice = local
        state.publisher = publisher
        state.publisherName = name
        state.isPublisher = isPublisher
        state.generatedAt = generatedAt
        state.badge = badge
        state.notice = notice
        state.machines = machines
        state.questions = questions
        state.incomplete = incomplete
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
    static func demo(subject: String, writer: String, from: Int64) -> Self {
        .init(subject: subject, writer: writer, from: from)
    }
}

public extension SharedUsageResult.Price {
    static func demo(previous: Int64, proposed: Int64, effect: Int64?, other: Int64) -> Self {
        .init(from: nil, previousMicros: previous, proposedMicros: proposed, priceEffect: effect, otherEffect: other)
    }
}
#endif
