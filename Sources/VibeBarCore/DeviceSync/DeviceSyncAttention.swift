import Foundation

/// A destination the UI can open directly from a pending decision.
public enum DeviceSyncAttentionDestination: Equatable, Sendable {
    case range(DeviceSyncRange)
    case library(DeviceSyncLibraryItemID)
    /// A question about the shared totals, with the machine it is about.
    case sharedUsage(machine: SharedUsageSurface.Label)

    public var range: DeviceSyncRange {
        switch self {
        case let .range(range): range
        case let .library(item): item.scope.range
        case .sharedUsage: .usage
        }
    }
}

/// Actions use the same selections and revision guards as the library pages.
public enum DeviceSyncAttentionAction: Equatable, Sendable {
    case library(DeviceSyncLibraryAction)
    case reviewInstructions(DeviceSyncLibrarySelection, expectedLocalHash: String?)
    case retrySync
    case answerSharedUsage(SharedUsageState.Question, sameMachine: Bool)
}

public struct DeviceSyncAttentionItem: Identifiable, Equatable, Sendable {
    public enum Problem: Equatable, Sendable {
        case newSkill, conflict, removed, updateAvailable
        case itemError(DeviceSyncLibraryError)
        case rangeError(DeviceSyncFailure)
        /// The reporting device says it took over from the machine then.
        case sameMachine(SharedUsageState.Question)
        /// The same, when no answer the person could give is a legal one.
        case unmatchedMachine(SharedUsageState.Question)
    }

    public let id: String
    public let destination: DeviceSyncAttentionDestination
    public let problem: Problem
    /// Peer device IDs, including the devices reporting removal.
    public let deviceIDs: [String]
    public let localDeviceID: String?
    public let localModifiedAt: Date?
    public let unrelatedDeviceIDs: Set<String>
    /// File changes relative to this Mac, both setting values, and
    /// instruction section conflicts are attached to their peer selections.
    public let candidates: [DeviceSyncLibraryCandidate]
    public let actions: [DeviceSyncAttentionAction]

    public var category: DeviceSyncRange { destination.range }

    public var objectName: String {
        switch destination {
        case let .range(range): DeviceSyncRangeRow.title(range)
        case let .library(item): DeviceSyncActivityRow.itemName(item)
        case let .sharedUsage(machine): machine.text
        }
    }

    public init(id: String, destination: DeviceSyncAttentionDestination, problem: Problem,
                deviceIDs: [String] = [], localDeviceID: String? = nil, localModifiedAt: Date? = nil,
                candidates: [DeviceSyncLibraryCandidate] = [], actions: [DeviceSyncAttentionAction] = [],
                unrelatedDeviceIDs: Set<String> = []) {
        self.id = id
        self.destination = destination
        self.problem = problem
        self.deviceIDs = deviceIDs
        self.localDeviceID = localDeviceID
        self.localModifiedAt = localModifiedAt
        self.candidates = candidates
        self.actions = actions
        self.unrelatedDeviceIDs = unrelatedDeviceIDs
    }

    func identifyingLocalDevice(_ device: String?) -> Self {
        .init(id: id, destination: destination, problem: problem, deviceIDs: deviceIDs,
              localDeviceID: device, localModifiedAt: localModifiedAt, candidates: candidates, actions: actions,
              unrelatedDeviceIDs: unrelatedDeviceIDs)
    }

    static func rangeError(_ range: DeviceSyncRange, _ failure: DeviceSyncFailure) -> Self {
        .init(id: "range/\(range.rawValue)/error", destination: .range(range), problem: .rangeError(failure),
              actions: [.retrySync])
    }
}

extension DeviceSyncLibraryItem {
    var attentionItems: [DeviceSyncAttentionItem] {
        guard notice == nil else { return [] }
        let peers = Set(candidates.map(\.selection.deviceID))
        let remoteHashes = Set(candidates.map(\.selection.hash))
        let stop: [DeviceSyncAttentionAction]
        if case let .skill(name) = id { stop = [.library(.excludeSkill(name, true))] }
        else { stop = [] }

        func row(_ suffix: String, _ problem: DeviceSyncAttentionItem.Problem, peers: Set<String>,
                 actions: [DeviceSyncAttentionAction], summaries: [DeviceSyncLibraryCandidate]) -> DeviceSyncAttentionItem {
            .init(id: "library/\(id.identifier)/\(suffix)", destination: .library(id), problem: problem,
                  deviceIDs: peers.sorted(), localModifiedAt: localModifiedAt, candidates: summaries, actions: actions,
                  unrelatedDeviceIDs: problem == .conflict ? unrelatedDeviceIDs : [])
        }

        if let issue {
            return [row("error", .itemError(issue), peers: peers, actions: [.retrySync] + stop, summaries: candidates)]
        }
        var result: [DeviceSyncAttentionItem] = []
        if let removalActions {
            result.append(row("removed", .removed, peers: removedBy,
                              actions: [.library(removalActions.remove), .library(removalActions.keep)] + stop, summaries: []))
        }
        guard !dismissed else { return result }
        if needsConfirmation {
            let install: [DeviceSyncAttentionAction] = candidates.map { .library(.confirmInstall($0.selection)) }
            let deferOffer = DeviceSyncAttentionAction.library(.deferInstall(id, remoteHashes: remoteHashes))
            result.append(row("new", .newSkill, peers: peers, actions: install + [deferOffer] + stop, summaries: candidates))
        } else if relation == .conflict || needsUpdateDecision {
            var choices: [DeviceSyncAttentionAction] = []
            if localHash != nil {
                choices.append(.library(.keepLocal(id, expectedHash: localHash, remoteHashes: remoteHashes)))
            }
            for candidate in candidates {
                choices.append(.library(.adopt(candidate.selection, expectedLocalHash: localHash)))
                if id.scope == .skills && localHash != nil && relation == .conflict {
                    choices.append(.library(.keepBoth(candidate.selection)))
                }
                if !candidate.sections.isEmpty {
                    choices.append(.reviewInstructions(candidate.selection, expectedLocalHash: localHash))
                }
            }
            let problem: DeviceSyncAttentionItem.Problem = relation == .conflict ? .conflict : .updateAvailable
            result.append(row(relation == .conflict ? "conflict" : "update", problem, peers: peers,
                              actions: choices + stop, summaries: candidates))
        }
        return result
    }
}

public extension DeviceSyncLibraryStatus {
    var attentionItems: [DeviceSyncAttentionItem] {
        DeviceSyncLibraryScope.allCases.flatMap { scope -> [DeviceSyncAttentionItem] in
            guard let state = scopes[scope], state.enabled else { return [] }
            let items = state.items.sorted { $0.id.identifier < $1.id.identifier }.flatMap(\.attentionItems)
            guard let failure = state.effectiveFailure else { return items }
            return items + [.rangeError(scope.range, failure)]
        }.map { $0.identifyingLocalDevice(localDeviceID) }
    }

    var attentionCount: Int { attentionItems.count }
}

public extension DeviceSyncPresentation {
    var attentionItems: [DeviceSyncAttentionItem] {
        let local = status.details.first(where: \.isLocal)?.id ?? library.localDeviceID
        let libraryItems = library.attentionItems.filter { ranges[$0.category]?.enabled != false }
        let listedRangeErrors = Set(libraryItems.compactMap { item -> DeviceSyncRange? in
            if case .range = item.destination { return item.category }
            return nil
        })
        let failures = ranges.compactMap { range, status -> DeviceSyncAttentionItem? in
            guard status.enabled, let failure = status.lastError,
                  !listedRangeErrors.contains(range) else { return nil }
            return .rangeError(range, failure)
        }
        let order = DeviceSyncRangeRow.order
        return (libraryItems + failures + sharedUsageAttention).map { $0.identifyingLocalDevice(local) }.sorted {
            let left = order.firstIndex(of: $0.category) ?? order.count
            let right = order.firstIndex(of: $1.category) ?? order.count
            return (left, $0.id) < (right, $1.id)
        }
    }

    var attentionCount: Int { attentionItems.count }
}
