import Foundation

/// The roster-extension implementation can conform after it is linked in.
public protocol DeviceSyncLibraryCollectionEnsuring: Sendable {
    func ensureCollections(_ names: Set<String>) async throws
}

public actor DeviceSyncLibraryService: DeviceSyncLibraryControlling {
    public typealias EnsureCollections = @Sendable (Set<String>) async throws -> Void

    struct Candidate {
        let device: String
        let value: SyncLibraryValue
    }

    struct Comparison {
        let item: DeviceSyncLibraryItemID
        let local: SyncLibraryValue?
        let peers: [Candidate]
        let leaders: Set<String>
        let relation: DeviceSyncLibraryRelation
        let removedBy: Set<String>
        let unrelatedDeviceIDs: Set<String>
        let issue: DeviceSyncLibraryError?
        let dismissed: Bool
        let notice: DeviceSyncLibraryNotice?

        var leader: Candidate? {
            guard leaders.count == 1 else { return nil }
            return peers.first { leaders.contains($0.value.version.hash) }
        }
    }

    struct Local {
        var values: [DeviceSyncLibraryItemID: SyncLibraryValue] = [:]
        var issues: [DeviceSyncLibraryItemID: DeviceSyncLibraryError] = [:]
        var notices: [DeviceSyncLibraryItemID: DeviceSyncLibraryNotice] = [:]
        var scopeIssues: [DeviceSyncLibraryScope: DeviceSyncLibraryError] = [:]
    }

    let engine: DeviceSyncEngine
    let skills: SkillsService
    let settings: SyncLibrarySettings
    let homeDirectory: String
    let clock: @Sendable () -> Date
    private let ensureCollections: EnsureCollections
    private let acceptInstructions: @Sendable (SyncDeviceKind, String?) -> Bool
    var journal = SyncLibraryJournal()
    var preferences: DeviceSyncLibraryPreferences
    var active: DeviceSyncEngine.LibraryMembership?
    var instructions: AgentLibraryService?
    private var busy = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var persistedJournal: SyncLibraryJournal?
    var suspended = true
    private var peers: [String: (head: Int64, view: SyncLibraryRecords)] = [:]
    private var excludedInstructions: Set<String> = []
    private var observers: [UUID: AsyncStream<DeviceSyncLibraryStatus>.Continuation] = [:]
    private(set) public var status: DeviceSyncLibraryStatus

    public init(engine: DeviceSyncEngine, skills: SkillsService? = nil,
                homeDirectory: String = RealHomeDirectory.path,
                preferences: DeviceSyncLibraryPreferences = .init(),
                ensureCollections: @escaping EnsureCollections,
                acceptInstructions: @escaping @Sendable (SyncDeviceKind, String?) -> Bool = { $0 == .full && $1 == "macos" },
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.engine = engine
        self.preferences = preferences
        self.homeDirectory = homeDirectory
        self.skills = skills ?? SkillsService(homeDirectory: homeDirectory)
        settings = SyncLibrarySettings(homeDirectory: homeDirectory)
        self.ensureCollections = ensureCollections
        self.acceptInstructions = acceptInstructions
        self.clock = clock
        status = .init(scopes: Dictionary(uniqueKeysWithValues: DeviceSyncLibraryScope.allCases.map {
            ($0, DeviceSyncLibraryScopeStatus(enabled: preferences[$0]))
        }))
    }

    public func statuses() -> AsyncStream<DeviceSyncLibraryStatus> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { observer in
            let id = UUID()
            observers[id] = observer
            observer.yield(status)
            observer.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    /// The application calls this from its existing membership refresh task.
    /// The settings file supplies saved defaults for new skill projections.
    public func refresh(preferences: DeviceSyncLibraryPreferences? = nil) async throws {
        try Task.checkCancellation()
        guard !DemoMode.isEnabled, !busy else { return }
        busy = true
        defer { endOperation() }
        suspended = false
        if let preferences { self.preferences = preferences }
        do {
            guard try await loadMembership() != nil else { return }
            try await cycle()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let issue = error as? DeviceSyncLibraryError ?? .unavailable
            let scopes = status.scopes.mapValues {
                DeviceSyncLibraryScopeStatus(enabled: $0.enabled, lastPublished: $0.lastPublished,
                    lastReceived: $0.lastReceived, items: $0.items, issue: $0.enabled ? issue : nil,
                    excludedSkills: $0.excludedSkills, failure: $0.enabled ? DeviceSyncFailure(error) : nil)
            }
            deliver(.init(scopes: scopes, activities: status.activities, canUndo: status.canUndo, localDeviceID: active?.owner))
            throw error
        }
    }

    public func suspend() async {
        suspended = true
        if busy { await withCheckedContinuation { idleWaiters.append($0) } }
        reset()
    }

    private func endOperation() {
        busy = false
        for waiter in idleWaiters { waiter.resume() }
        idleWaiters = []
    }

    private func reset() {
        active = nil
        instructions = nil
        peers = [:]
        journal = SyncLibraryJournal()
        persistedJournal = nil
        render([], scopeIssues: [:])
    }

    public func perform(_ action: DeviceSyncLibraryAction) async throws {
        try await perform(action, preferences: nil)
    }

    public func perform(_ action: DeviceSyncLibraryAction, preferences: DeviceSyncLibraryPreferences?) async throws {
        try Task.checkCancellation()
        guard !busy else { throw DeviceSyncLibraryError.busy }
        guard !suspended, !DemoMode.isEnabled else { throw DeviceSyncLibraryError.unavailable }
        busy = true
        defer { endOperation() }
        if let preferences { self.preferences = preferences }
        guard let member = try await loadMembership() else { throw DeviceSyncLibraryError.unavailable }
        switch action {
        case let .preferences(value):
            self.preferences = value
        case let .excludeSkill(name, excluded):
            try SyncLibraryArchive.validateName(name)
            if excluded { journal.excluded.insert(name) } else { journal.excluded.remove(name) }
            try await saveJournal()
        default:
            try await receive(member)
            try await resumePending()
            let local = try await inventory()
            let comparisons = compare(local)
            try await decide(action, comparisons: comparisons)
        }
        try await cycle(automatic: false)
    }

    private func loadMembership() async throws -> DeviceSyncEngine.LibraryMembership? {
        guard var member = await engine.libraryMembership() else {
            suspended = true
            reset()
            return nil
        }
        if active?.workspace != member.workspace || active?.owner != member.owner {
            let data = try await engine.libraryMetadata("journal-v1", workspace: member.workspace)
            journal = try data.map { try JSONDecoder().decode(SyncLibraryJournal.self, from: $0) } ?? SyncLibraryJournal()
            persistedJournal = data == nil ? nil : journal
            peers = [:]
            active = member
        }
        if !member.hasCollection, DeviceSyncLibraryScope.allCases.contains(where: { preferences[$0] }) {
            try await ensureCollections([SyncLibraryRecords.collection])
            try Task.checkCancellation()
            guard let expanded = await engine.libraryMembership(), expanded.workspace == member.workspace,
                  expanded.owner == member.owner, expanded.hasCollection else { throw DeviceSyncLibraryError.unavailable }
            member = expanded
        }
        active = member
        return member
    }

    func saveJournal() async throws {
        guard let active else { throw DeviceSyncLibraryError.unavailable }
        guard persistedJournal != journal else { return }
        let current = journal
        let snapshot = try JSONEncoder().encode(current)
        try await engine.writeLibraryMetadata(snapshot, key: "journal-v1", workspace: active.workspace)
        persistedJournal = current
    }

    private func cycle(automatic: Bool = true) async throws {
        guard let member = active, member.hasCollection else {
            render([], scopeIssues: [:])
            return
        }
        try await receive(member)
        try await resumePending()
        var local = try await inventory()
        var comparisons = compare(local)
        if migrateDismissals(comparisons) {
            local = try await inventory()
            comparisons = compare(local)
        }
        render(comparisons, scopeIssues: local.scopeIssues)
        try await saveJournal()
        if automatic && journal.pending == nil {
            var applied = false
            for comparison in comparisons {
                try Task.checkCancellation()
                if try await applyAutomatically(comparison) { applied = true }
            }
            if applied {
                local = try await inventory()
                comparisons = compare(local)
            }
        }
        try Task.checkCancellation()
        guard !suspended else { return }
        let published = try await SyncLibraryPublisher(engine: engine).reconcile(
            local: local.values, enabled: preferences, excluded: journal.excluded,
            blocked: Set(local.issues.keys).union(local.notices.keys), unavailable: Set(local.scopeIssues.keys),
            acceptedRemovals: journal.skillRemovalsToPublish ?? [], membership: member
        )
        if local.scopeIssues[.skills] == nil || !preferences.skills { journal.skillRemovalsToPublish = nil }
        for scope in published { journal.lastPublish[scope] = clock() }
        try await saveJournal()
        render(comparisons, scopeIssues: local.scopeIssues)
    }

    private func resumePending() async throws {
        func eligible(_ operation: SyncLibraryJournal.Pending) -> Bool {
            guard !operation.undo else { return true }
            guard preferences[operation.item.scope] else { return false }
            if case let .skill(name) = operation.item { return !journal.excluded.contains(name) }
            return true
        }
        if let pending = journal.pending, !eligible(pending) {
            journal.paused[pending.item] = pending
            journal.pending = nil
            try await saveJournal()
        }
        if journal.pending == nil,
           let waiting = journal.paused.values.filter(eligible).min(by: { $0.receipt.activity.time < $1.receipt.activity.time }) {
            journal.paused[waiting.item] = nil
            journal.pending = waiting
            try await saveJournal()
        }
        if let pending = journal.pending { try await finish(pending) }
    }

    private func receive(_ member: DeviceSyncEngine.LibraryMembership) async throws {
        let devices = await engine.devices()
        let platform = Dictionary(uniqueKeysWithValues: devices.compactMap { info in info.platform.map { (info.id, $0) } })
        let previouslyExcluded = excludedInstructions
        excludedInstructions = Set(member.peers.compactMap { acceptInstructions($0.value, platform[$0.key]) ? nil : $0.key })
        if preferences.instructions, previouslyExcluded.subtracting(excludedInstructions).contains(where: {
            peers[$0]?.view.values[.instructions] != nil
        }) { journal.lastReceive[.instructions] = clock() }
        peers = peers.filter { member.peers[$0.key] != nil }
        guard DeviceSyncLibraryScope.allCases.contains(where: { preferences[$0] }) else { return }
        for owner in member.peers.keys.sorted() {
            try Task.checkCancellation()
            guard let head = try await engine.libraryVisibleHead(owner: owner, workspace: member.workspace) else {
                peers[owner] = nil
                continue
            }
            let previous = peers[owner]?.view
            guard peers[owner]?.head != head else { continue }
            let records = try await engine.libraryPeerRecords(owner: owner, workspace: member.workspace)
            let view = SyncLibraryRecords(records)
            for (item, value) in view.values where preferences[item.scope] {
                if item == .instructions, excludedInstructions.contains(owner) { continue }
                if previous?.values[item] != value { journal.lastReceive[item.scope] = clock() }
            }
            if preferences.skills && !view.removed.isEmpty && previous?.removed != view.removed {
                journal.lastReceive[.skills] = clock()
            }
            peers[owner] = (head, view)
        }
    }

    private func inventory() async throws -> Local {
        var result = Local()
        if preferences.skills {
            do {
                let skills = try await skills.libraryInventory(excluding: journal.excluded)
                for (name, value) in skills.contents { result.values[.skill(name)] = value }
                for (name, notice) in skills.notices { result.notices[.skill(name)] = notice }
                for (name, issue) in skills.blocked { result.issues[.skill(name)] = issue }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result.scopeIssues[.skills] = error as? DeviceSyncLibraryError ?? .unavailable
            }
        }
        if preferences.instructions {
            do {
                let document = try await agentLibrary().libraryInstructions()
                if let text = document.text {
                    let contents = try SyncLibraryInstructions(text)
                    result.values[.instructions] = SyncLibraryValue(Data(contents.shared.utf8))
                }
            } catch {
                result.issues[.instructions] = error as? DeviceSyncLibraryError ?? .unavailable
            }
        }
        if preferences.settings {
            do {
                let values = try settings.read()
                for key in DeviceSyncLibrarySetting.allCases {
                    if let value = values[key] { result.values[.setting(key)] = SyncLibraryValue(value) }
                    else { result.issues[.setting(key)] = .unavailable }
                }
            } catch {
                result.scopeIssues[.settings] = error as? DeviceSyncLibraryError ?? .unavailable
            }
        }
        for (item, value) in result.values { result.values[item] = journal.localValue(value, item: item) }
        return result
    }

    private func compare(_ local: Local) -> [Comparison] {
        var candidates: [DeviceSyncLibraryItemID: [Candidate]] = [:]
        var removals: [DeviceSyncLibraryItemID: Set<String>] = [:]
        for owner in peers.keys.sorted() {
            guard let view = peers[owner]?.view else { continue }
            for (item, value) in view.values where preferences[item.scope] {
                if case let .skill(name) = item, journal.excluded.contains(name) { continue }
                if item == .instructions, excludedInstructions.contains(owner) { continue }
                candidates[item, default: []].append(Candidate(device: owner, value: value))
                journal.observe(value, item: item)
            }
            for name in view.removed where preferences.skills && !journal.excluded.contains(name) {
                removals[.skill(name), default: []].insert(owner)
            }
        }
        if let acknowledged = journal.acknowledgedRemovals, preferences.skills {
            journal.acknowledgedRemovals = [:]
            for (item, devices) in acknowledged {
                let remaining = devices.intersection(removals[item] ?? [])
                if !remaining.isEmpty { journal.acknowledgedRemovals?[item] = remaining }
            }
        }
        for (item, devices) in removals where local.values[item] == nil && local.issues[item] == nil
            && local.notices[item] == nil && local.scopeIssues[item.scope] == nil {
            journal.acknowledgeRemoval(item, devices: devices)
        }
        let all = Set(local.values.keys).union(local.issues.keys).union(local.notices.keys)
            .union(candidates.keys)
        return all.sorted { $0.identifier < $1.identifier }.map { item in
            let ours = local.values[item]
            let theirs = candidates[item] ?? []
            let hashes = Set(theirs.map { $0.value.version.hash })
            let lineage = journal.lineage[item] ?? SyncLibraryLineage()
            let leaders = lineage.leaders(hashes)
            let relation: DeviceSyncLibraryRelation
            if let ours, leaders.count > 1,
               leaders.allSatisfy({ lineage.relation(local: ours.version.hash, remote: $0) == .localAhead
                   || $0 == ours.version.hash }) {
                relation = .localAhead
            } else {
                relation = leaders.count == 1 || hashes.isEmpty
                    ? lineage.relation(local: ours?.version.hash, remote: leaders.first) : .conflict
            }
            let dismissed = journal.dismissed[item].map {
                let current = item.scope == .settings ? ours.map { SyncLibraryArchive.digest($0.content) } : ours?.version.hash
                return $0.local == current && !hashes.isEmpty && hashes.isSubset(of: $0.remotes)
            } ?? false
            let removedBy = (removals[item] ?? []).subtracting(journal.acknowledgedRemovals?[item] ?? [])
            let unrelatedDeviceIDs: Set<String>
            if relation == .conflict, let ours {
                let ancestors = Set(lineage.ancestors(of: ours.version.hash).keys)
                unrelatedDeviceIDs = Set(theirs.filter {
                    ancestors.isDisjoint(with: lineage.ancestors(of: $0.value.version.hash).keys)
                }.map(\.device))
            } else {
                unrelatedDeviceIDs = []
            }
            return Comparison(item: item, local: ours, peers: theirs, leaders: leaders, relation: relation,
                              removedBy: removedBy, unrelatedDeviceIDs: unrelatedDeviceIDs,
                              issue: local.issues[item] ?? local.scopeIssues[item.scope],
                              dismissed: dismissed, notice: local.notices[item])
        }
    }

    private func migrateDismissals(_ comparisons: [Comparison]) -> Bool {
        var migrated = false
        for row in comparisons where row.dismissed && row.relation == .conflict && row.issue == nil && row.notice == nil {
            guard let local = row.local, let dismissal = journal.dismissed[row.item],
                  !journal.receipts.contains(where: {
                      $0.undone && $0.activity.item == row.item && dismissal.remotes.contains($0.sourceHash)
                  }) else { continue }
            storeResolution(resolvedValue(local.content, comparison: row), item: row.item)
            migrated = true
        }
        return migrated
    }

    func agentLibrary() throws -> AgentLibraryService {
        if let instructions { return instructions }
        let service = try AgentLibraryService(homeDirectory: URL(fileURLWithPath: homeDirectory, isDirectory: true))
        instructions = service
        return service
    }

    private func render(_ comparisons: [Comparison], scopeIssues: [DeviceSyncLibraryScope: DeviceSyncLibraryError]) {
        let scopes = Dictionary(uniqueKeysWithValues: DeviceSyncLibraryScope.allCases.map { scope in
            let rows = comparisons.filter { $0.item.scope == scope }.map { comparison in
                let candidates = comparison.peers.map { candidate in
                    let diffs = comparison.item.scope == .skills && comparison.relation != .same
                        ? Self.fileDiff(local: comparison.local?.content, remote: candidate.value.content) : nil
                    let sections = comparison.item == .instructions && comparison.relation == .conflict
                        ? instructionMerge(comparison, candidate).conflicts : []
                    let setting: DeviceSyncLibrarySettingDiff?
                    if case let .setting(key) = comparison.item, let remote = key.libraryValue(candidate.value.content) {
                        setting = .init(local: comparison.local.flatMap { key.libraryValue($0.content) }, remote: remote)
                    } else { setting = nil }
                    let selection = DeviceSyncLibrarySelection(item: comparison.item, deviceID: candidate.device,
                                                               hash: candidate.value.version.hash)
                    let choices = comparison.item == .instructions
                        ? instructionChoices(selection, local: comparison.local?.version.hash) : [:]
                    return DeviceSyncLibraryCandidate(selection: selection,
                        isLeading: comparison.leaders.contains(candidate.value.version.hash), files: diffs, sections: sections,
                        setting: setting, modifiedAt: candidate.value.modifiedAt, sectionChoices: choices)
                }
                let requiresConfirmation = scope == .skills && comparison.local == nil && !comparison.peers.isEmpty
                let needsUpdateDecision: Bool
                if case let .skill(name) = comparison.item {
                    needsUpdateDecision = comparison.relation == .remoteAhead && !journal.confirmed.contains(name)
                        && comparison.leader?.value.version.parents == nil
                } else { needsUpdateDecision = false }
                return DeviceSyncLibraryItem(id: comparison.item, relation: comparison.relation,
                    localHash: comparison.local?.version.hash, candidates: candidates, removedBy: comparison.removedBy,
                    needsConfirmation: requiresConfirmation, dismissed: comparison.dismissed,
                    issue: scopeIssues[scope] == nil ? comparison.issue : nil, localModifiedAt: comparison.local?.modifiedAt,
                    notice: comparison.notice, needsUpdateDecision: needsUpdateDecision,
                    unrelatedDeviceIDs: comparison.unrelatedDeviceIDs)
            }
            return (scope, DeviceSyncLibraryScopeStatus(enabled: preferences[scope],
                lastPublished: journal.lastPublish[scope], lastReceived: journal.lastReceive[scope], items: rows, issue: scopeIssues[scope],
                excludedSkills: scope == .skills ? journal.excluded : []))
        })
        let activities = journal.receipts.reversed().map { receipt in
            let event = receipt.activity
            return DeviceSyncLibraryActivity(id: event.id, time: event.time, sourceDeviceID: event.sourceDeviceID,
                item: event.item, action: event.action, backupURL: event.backupURL, automatic: event.automatic, undone: receipt.undone)
        }
        let next = DeviceSyncLibraryStatus(scopes: scopes, activities: activities,
                                          canUndo: activities.contains { !$0.undone }, localDeviceID: active?.owner)
        deliver(next)
    }

    private func deliver(_ next: DeviceSyncLibraryStatus) {
        guard next != status else { return }
        status = next
        for observer in observers.values { observer.yield(next) }
    }

    private static func fileDiff(local: Data?, remote: Data) -> DeviceSyncLibraryFileDiff? {
        let previous = local.flatMap { try? SyncLibraryArchive.decode($0) } ?? []
        guard let incoming = try? SyncLibraryArchive.decode(remote) else { return nil }
        let left = Dictionary(uniqueKeysWithValues: previous.map { ($0.path, $0) })
        let right = Dictionary(uniqueKeysWithValues: incoming.map { ($0.path, $0) })
        return .init(added: right.keys.filter { left[$0] == nil }.sorted(),
                     removed: left.keys.filter { right[$0] == nil }.sorted(),
                     modified: left.keys.filter { right[$0] != nil && right[$0] != left[$0] }.sorted())
    }
}
