import Foundation

/// A tidy plan with the user's picks on it: which items to include, and what
/// to do with the ones whose content differs. Pure values, so the Tidy Up
/// sheet only draws it and `SkillsService.applyTidy` only receives its
/// `selections`.
public struct SkillTidyDraft: Equatable, Sendable {
    /// The groups with one outcome, included or not per item. Everything in
    /// them starts included.
    public enum Section: CaseIterable, Hashable, Sendable {
        case identical, onlyInApp, brokenLinks
    }

    /// One name that several harnesses hold with different content while the
    /// shared library has none. One harness's version wins for all of them.
    public struct Contest: Identifiable, Equatable, Sendable {
        public let directoryName: String
        public let items: [SkillTidyItem]

        public var id: String { directoryName }
        public var name: String { items.first?.displayName ?? directoryName }
    }

    public let identical: [SkillTidyItem]
    /// Copies that differ from an existing shared copy.
    public let conflicts: [SkillTidyItem]
    public let contests: [Contest]
    public let onlyInApp: [SkillTidyItem]
    public let brokenLinks: [SkillTidyItem]

    public private(set) var excluded: Set<SkillTidyItem.ID> = []
    /// No entry means "decide later".
    public private(set) var choices: [SkillTidyItem.ID: SkillTidyChoice] = [:]
    public private(set) var winners: [String: SkillAppTarget] = [:]

    /// What applying would do, in the order it has to happen. Rebuilt when a
    /// pick changes, so reading it is free.
    public private(set) var selections: [SkillTidySelection] = []
    private var includedCounts: [Section: Int] = [:]
    private let names: [SkillTidyItem.ID: String]

    /// A re-read plan keeps what the user already picked in `previous`: an
    /// unchecked item stays unchecked, and a choice survives only while the
    /// versions it was made between are still the same.
    public init(plan: SkillTidyPlan, keeping previous: SkillTidyDraft? = nil) {
        identical = plan.identical
        conflicts = plan.differs.filter { $0.shared != nil }
        onlyInApp = plan.onlyInApp
        brokenLinks = plan.brokenLinks
        contests = Dictionary(grouping: plan.differs.filter { $0.shared == nil }, by: \.directoryName)
            .map { Contest(directoryName: $0.key, items: $0.value) }
            .sorted { $0.directoryName < $1.directoryName }
        let all = plan.identical + plan.differs + plan.onlyInApp + plan.brokenLinks
        names = Dictionary(all.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })

        if let previous {
            excluded = previous.excluded.intersection(names.keys)
            let before = Set(previous.conflicts)
            for item in conflicts where before.contains(item) {
                choices[item.id] = previous.choices[item.id]
            }
            for contest in contests where previous.contests.contains(contest) {
                winners[contest.id] = previous.winners[contest.id]
            }
        }
        refresh()
    }

    public var isEmpty: Bool { names.isEmpty }
    public var selectedCount: Int { selections.count }

    public func items(in section: Section) -> [SkillTidyItem] {
        switch section {
        case .identical: identical
        case .onlyInApp: onlyInApp
        case .brokenLinks: brokenLinks
        }
    }

    public func includedCount(in section: Section) -> Int { includedCounts[section] ?? 0 }

    public func isIncluded(_ item: SkillTidyItem) -> Bool { !excluded.contains(item.id) }

    /// The skill's own name where the plan read one, else its folder name.
    public func name(for id: SkillTidyItem.ID) -> String { names[id] ?? id.directoryName }

    // MARK: - Picks

    public mutating func setIncluded(_ included: Bool, _ item: SkillTidyItem) {
        if included { excluded.remove(item.id) } else { excluded.insert(item.id) }
        refresh()
    }

    public mutating func setIncluded(_ included: Bool, section: Section) {
        let ids = items(in: section).map(\.id)
        if included { excluded.subtract(ids) } else { excluded.formUnion(ids) }
        refresh()
    }

    /// Only one copy of a name can become the shared one, so picking
    /// `useCopy` takes it back from any other copy of that name.
    public mutating func setChoice(_ choice: SkillTidyChoice?, for item: SkillTidyItem) {
        if choice == .useCopy {
            for other in conflicts
            where other.directoryName == item.directoryName && choices[other.id] == .useCopy {
                choices[other.id] = nil
            }
        }
        choices[item.id] = choice
        refresh()
    }

    public mutating func setWinner(_ app: SkillAppTarget?, in contest: Contest) {
        winners[contest.id] = contest.items.contains { $0.app == app } ? app : nil
        refresh()
    }

    private mutating func refresh() {
        func included(_ section: Section) -> [SkillTidyItem] { items(in: section).filter(isIncluded) }
        let byChoice = Dictionary(grouping: conflicts.filter { choices[$0.id] != nil }, by: { choices[$0.id] })
        let contested = contests.flatMap { contest -> [SkillTidySelection] in
            guard let winner = winners[contest.id] else { return [] }
            return contest.items.map { .init($0, choice: $0.app == winner ? .useCopy : .useShared) }
        }
        // Each item is checked against the shared copy the plan saw, so the
        // ones that replace a shared copy come after everything else that
        // was compared with it.
        selections = included(.identical).map { .init($0, choice: .useShared) }
            + contested
            + included(.onlyInApp).map { .init($0, choice: .useCopy) }
            + included(.brokenLinks).map { .init($0, choice: .removeBrokenLink) }
            + [SkillTidyChoice.useShared, .keepBoth, .useCopy].flatMap { choice in
                (byChoice[choice] ?? []).map { .init($0, choice: choice) }
            }
        includedCounts = Dictionary(uniqueKeysWithValues: Section.allCases.map { ($0, included($0).count) })
    }
}

extension SkillTidyItem {
    public var displayName: String { copy?.name ?? directoryName }
}

/// What a finished tidy-up, or its undo, did.
public struct SkillTidyReport: Sendable {
    public enum Action: Hashable, Sendable { case apply, undo }

    public struct Failure: Identifiable, Sendable {
        public let id: SkillTidyItem.ID
        public let reason: SkillTidyFailure
    }

    public let action: Action
    public let batchID: UUID
    public let doneCount: Int
    /// Left alone because the files changed in the meantime.
    public let changed: [SkillTidyItem.ID]
    public let failed: [Failure]
    /// Whether an apply left anything an undo could put back.
    public let canUndo: Bool

    /// `batch` is the batch as listed after an apply, or just before an undo.
    /// An undo reports every entry as undone, including ones rolled back
    /// while the batch ran, so what it restored is counted from the batch.
    public init(action: Action, result: SkillTidyBatchResult, batch: SkillTidyBatch?) {
        self.action = action
        batchID = result.batchID
        changed = result.items.filter { $0.status == .changed }.map(\.id)
        failed = result.items.compactMap { item in
            if case let .failed(reason) = item.status { Failure(id: item.id, reason: reason) } else { nil }
        }
        switch action {
        case .apply:
            doneCount = result.items.count { $0.status == .applied }
            canUndo = batch != nil
        case .undo:
            let undone = result.items.count { $0.status == .undone }
            let left = changed.count + failed.count
            doneCount = batch.map { max(0, min(undone, $0.itemCount - left)) } ?? undone
            canUndo = false
        }
    }
}
