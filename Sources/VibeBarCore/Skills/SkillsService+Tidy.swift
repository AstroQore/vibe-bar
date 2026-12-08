import Foundation

extension SkillsService {
    /// Reads disk without reconciling the registry, and performs the tree
    /// comparisons off the service actor. Cancel the awaiting task to stop.
    public nonisolated func tidyPlan(syncMethod: SkillSyncMethod = .auto) async throws -> SkillTidyPlan {
        let skills = try await store.tidySkills()
        let home = homeDirectory
        let task = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try SkillTidyPlanner(
                homeDirectory: home, skills: skills, syncMethod: syncMethod,
                keepBoth: SkillTidyDecisions(homeDirectory: home).read()
            ).plan()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Process the confirmed items independently. A winning copy for an
    /// unshared name is installed before any useShared choices for that name.
    /// Results follow the input order. Use useCopy to promote onlyInApp,
    /// removeBrokenLink to clean up a dangling link, and mergeIntoShared for
    /// file-by-file merge.
    public func applyTidy(_ selections: [SkillTidySelection]) async throws -> SkillTidyBatchResult {
        guard !tidyMutationInProgress else { throw SkillTidyFailure.busy }
        tidyMutationInProgress = true
        defer { tidyMutationInProgress = false }
        let worker = SkillTidyWorker(homeDirectory: homeDirectory)
        let id = UUID()
        guard !selections.isEmpty else { return .init(batchID: id, items: []) }
        try worker.journal.create(id: id)
        let counts = Dictionary(grouping: selections, by: \.item.id).mapValues(\.count)
        let ordered = selections.enumerated().sorted { left, right in
            func priority(_ selection: SkillTidySelection) -> Int {
                selection.item.shared == nil && selection.choice == .useCopy ? 0 : 1
            }
            return (priority(left.element), left.offset) < (priority(right.element), right.offset)
        }
        var results: [Int: SkillTidyItemResult] = [:]
        for (index, selection) in ordered {
            let item = selection.item
            let status: SkillTidyItemResult.Status
            if counts[item.id] == 1 {
                if let copy = item.copy, (try? validatedCopySource(copy)) == nil {
                    status = .changed
                } else {
                    status = await worker.apply(selection, batch: id, store: store)
                }
            } else {
                status = .failed(.invalidSelection)
            }
            results[index] = .init(id: item.id, status: status)
        }
        try worker.finish(id)
        tidyRecoveryDirectories = worker.interruptedDirectories()
        return .init(batchID: id, items: selections.indices.compactMap { results[$0] })
    }

    /// Newest first, including interrupted batches the user can recover.
    public nonisolated func tidyBatches() -> [SkillTidyBatch] {
        SkillTidyJournal(homeDirectory: homeDirectory).manifests().map {
            SkillTidyBatch(
                id: $0.id, createdAt: $0.createdAt,
                itemCount: $0.entries.count { $0.phase != .undone }, interrupted: $0.interrupted
            )
        }.filter { $0.itemCount != 0 }
    }

    /// Undo in reverse application order. Committed paths must still match
    /// the batch's output; prepared entries also admit interrupted states.
    public func undoTidy(_ batchID: UUID) async throws -> SkillTidyBatchResult {
        guard !tidyMutationInProgress else { throw SkillTidyFailure.busy }
        tidyMutationInProgress = true
        defer { tidyMutationInProgress = false }
        let worker = SkillTidyWorker(homeDirectory: homeDirectory)
        let manifest = try worker.journal.load(batchID)
        var results: [SkillTidyItemResult] = []
        for entry in manifest.entries.reversed() {
            let status = await worker.undo(entry, batch: batchID, store: store)
            results.append(.init(id: entry.id, status: status))
        }
        try worker.finish(batchID)
        tidyRecoveryDirectories = worker.interruptedDirectories()
        return .init(batchID: batchID, items: results)
    }

    func tidyRegistryIsProtected(_ directory: String) -> Bool {
        if tidyMutationInProgress { return true }
        if tidyRecoveryDirectories == nil {
            tidyRecoveryDirectories = SkillTidyWorker(homeDirectory: homeDirectory).interruptedDirectories()
        }
        return tidyRecoveryDirectories?.contains(directory) == true
    }
}

private struct SkillTidyWorker: Sendable {
    typealias Entry = SkillTidyJournal.Entry
    typealias Step = SkillTidyJournal.Step
    typealias State = SkillTidyPathState
    typealias Status = SkillTidyItemResult.Status

    let homeDirectory: String
    var journal: SkillTidyJournal { SkillTidyJournal(homeDirectory: homeDirectory) }
    var decisions: SkillTidyDecisions { SkillTidyDecisions(homeDirectory: homeDirectory) }
    var engine: SkillSyncEngine { SkillSyncEngine(homeDirectory: homeDirectory) }

    func finish(_ id: UUID) throws {
        var manifest = try journal.load(id)
        guard !manifest.entries.isEmpty else {
            // A stale or invalid selection cannot consume an undo slot.
            try FileManager.default.removeItem(at: journal.batch(id))
            return
        }
        manifest.finished = true
        try journal.save(manifest)
        journal.prune()
    }

    func interruptedDirectories() -> Set<String> {
        Set(journal.manifests().flatMap(\.entries).filter { $0.phase == .prepared || $0.phase == .undoing }.map(\.id.directoryName))
    }

    func apply(_ selection: SkillTidySelection, batch: UUID, store: SkillsStore) async -> Status {
        do {
            let entry = try await store.tidyMutation(directory: selection.item.directoryName) { current in
                let manifest = try journal.load(batch)
                let entry = try prepare(selection, current: current, manifest: manifest)
                try update(entry, batch: batch, insert: true)
                try execute(entry, batch: batch)
                return (entry, entry.afterSkill)
            }
            var committed = entry
            committed.phase = .committed
            try update(committed, batch: batch)
            return .applied
        } catch {
            // If an ordinary error interrupted the write, try to put the
            // item back. An unrepairable entry remains discoverable in the
            // manifest and retains its originals for an explicit retry.
            if let entry = try? journal.load(batch).entries.last(where: {
                $0.id == selection.item.id && $0.phase == .prepared
            }) {
                _ = await undo(entry, batch: batch, store: store)
            }
            return status(for: error)
        }
    }

    func undo(_ entry: Entry, batch: UUID, store: SkillsStore) async -> Status {
        guard entry.phase != .undone else { return .undone }
        do {
            _ = try await store.tidyMutation(directory: entry.id.directoryName) { current in
                let restored = try restoredRegistry(entry, current: current)
                try validateUndo(entry, batch: batch)
                var undoing = entry
                undoing.phase = .undoing
                try update(undoing, batch: batch)
                try restorePaths(entry, batch: batch)
                return (true, restored)
            }
            var undone = entry
            undone.phase = .undone
            try update(undone, batch: batch)
            return .undone
        } catch {
            return status(for: error)
        }
    }

    private func status(for error: Error) -> Status {
        if (error as? SkillResolutionError) == .contentChanged { return .changed }
        return .failed(error as? SkillTidyFailure ?? .filesystem)
    }

    private func update(_ entry: Entry, batch: UUID, insert: Bool = false) throws {
        var manifest = try journal.load(batch)
        if insert {
            manifest.entries.append(entry)
        } else {
            guard let index = manifest.entries.firstIndex(where: { $0.token == entry.token }) else {
                throw SkillTidyFailure.unavailable
            }
            manifest.entries[index] = entry
        }
        try journal.save(manifest)
    }

    private func prepare(
        _ selection: SkillTidySelection, current: Skill?, manifest: SkillTidyJournal.Manifest
    ) throws -> Entry {
        let item = selection.item
        let name = item.directoryName
        let app = item.app
        guard let source = try? journal.path(for: item.id, app: app),
              let shared = try? journal.path(for: item.id, app: nil) else {
            throw SkillResolutionError.contentChanged
        }
        let token = UUID()
        guard current?.isLinked != true else { throw SkillResolutionError.contentChanged }

        if item.kind == .brokenLink {
            guard selection.choice == .removeBrokenLink, let target = item.brokenLinkTarget else {
                throw SkillTidyFailure.invalidSelection
            }
            let planner = SkillTidyPlanner(homeDirectory: homeDirectory, skills: [], syncMethod: .auto, keepBoth: [])
            guard planner.brokenTarget(of: source) == target, current?.id == item.sharedSkillID else {
                throw SkillResolutionError.contentChanged
            }
            var after = current
            after?.apps[app] = nil
            return Entry(
                token: token, id: item.id, phase: .prepared,
                steps: [.init(app: app, before: .link(target), after: .missing)],
                sharedGuard: nil, beforeSkill: current, afterSkill: after, suppression: nil
            )
        }

        guard selection.choice != .removeBrokenLink, let copyHash = item.copyFingerprint else {
            throw SkillTidyFailure.invalidSelection
        }
        guard item.copy?.url.standardizedFileURL == source.standardizedFileURL,
              SkillFileSystem.kind(of: source.appendingPathComponent("SKILL.md")) == .regularFile else {
            throw SkillResolutionError.contentChanged
        }
        let copyState = State.directory(copyHash)
        guard try State.inspect(source) == copyState else { throw SkillResolutionError.contentChanged }
        let sharedState = try State.inspect(shared)
        let planned = item.sharedFingerprint.map(State.directory) ?? .missing
        let seededHere = planned == .missing && sharedState != .missing && manifest.entries.contains {
            $0.id.directoryName == name && $0.phase == .committed
                && $0.steps.contains { $0.app == nil && $0.before == .missing && $0.after == sharedState }
        }
        guard sharedState == planned || seededHere,
              current?.id == item.sharedSkillID || (current?.id == .local(directory: name)
                && manifest.entries.contains { $0.id.directoryName == name && $0.phase == .committed && $0.beforeSkill == nil }) else {
            throw SkillResolutionError.contentChanged
        }
        if planned == .missing {
            try validatePeers(item, manifest: manifest)
        }

        if selection.choice == .keepBoth {
            guard item.kind == .differs else { throw SkillTidyFailure.invalidSelection }
            let suppression: SkillTidyKeepBoth?
            if case let .directory(sharedHash) = sharedState, sharedHash != copyHash {
                suppression = .init(id: item.id, copyHash: copyHash, sharedHash: sharedHash)
                if let suppression, try decisions.snapshot().contains(suppression) {
                    throw SkillResolutionError.contentChanged
                }
            } else {
                // Two unshared versions can be left where they are. A
                // suppression requires an actual pair with a shared copy.
                suppression = nil
            }
            return Entry(
                token: token, id: item.id, phase: .prepared, steps: [],
                sharedGuard: sharedState, beforeSkill: current, afterSkill: current, suppression: suppression
            )
        }

        let useCopy = selection.choice == .useCopy
        guard sharedState != .missing || useCopy else { throw SkillTidyFailure.invalidSelection }
        if seededHere, useCopy, sharedState != copyState { throw SkillResolutionError.contentChanged }
        let replacesShared = useCopy && sharedState != copyState
        var row: Skill
        var steps: [Step] = []
        if replacesShared {
            row = try SkillsService.sharedContentRecord(
                current, directoryName: name, from: source, legacyHash: item.copy?.contentHash
            )
            // A shared replacement also refreshes the other copy
            // projections, but only while they match both their receipt
            // and the strict previous shared fingerprint.
            if let current, sharedState != .missing {
                for (other, receipt) in current.apps.sorted(by: { $0.key.rawValue < $1.key.rawValue })
                where other != app && other.supportsProjection && receipt.method == .copy {
                    let path = try journal.path(for: item.id, app: other)
                    guard receipt.contentHashAtCopy == item.shared?.contentHash,
                          try State.inspect(path) == sharedState else { throw SkillResolutionError.contentChanged }
                    steps.append(.init(app: other, before: sharedState, after: copyState))
                    row.apps[other] = .init(method: .copy, contentHashAtCopy: row.contentHash)
                }
            }
            steps.insert(.init(app: nil, before: sharedState, after: copyState), at: 0)
        } else if let current {
            row = current
        } else {
            row = try SkillsService.sharedContentRecord(
                nil, directoryName: name, from: shared, legacyHash: item.shared?.contentHash
            )
        }
        row.apps[app] = .init(method: .symlink)
        row.retiredCopyHashes[app] = nil
        steps.append(.init(app: app, before: copyState, after: .link(shared.path)))
        return Entry(
            token: token, id: item.id, phase: .prepared, steps: steps,
            sharedGuard: replacesShared ? nil : sharedState,
            beforeSkill: current, afterSkill: row, suppression: nil
        )
    }

    private func validatePeers(_ item: SkillTidyItem, manifest: SkillTidyJournal.Manifest) throws {
        for app in SkillAppTarget.managedHarnesses where app.supportsProjection {
            let path = engine.destination(for: item.directoryName, app: app)
            // An unrelated symlinked harness root was never a candidate.
            guard (try? SkillFileSystem.validateExistingDirectoryAncestors(path, homeDirectory: homeDirectory)) != nil else {
                if item.unsharedPeers[app] != nil { throw SkillResolutionError.contentChanged }
                continue
            }
            if let expected = item.unsharedPeers[app] {
                let actual = try State.inspect(path)
                if actual == .directory(expected) { continue }
                guard manifest.entries.contains(where: {
                    $0.id.directoryName == item.directoryName && $0.id.app == app && $0.phase == .committed
                        && $0.steps.contains { $0.app == app && $0.before == .directory(expected) && $0.after == actual }
                }) else { throw SkillResolutionError.contentChanged }
            } else if SkillFileSystem.kind(of: path) == .directory,
                      SkillFileSystem.kind(of: path.appendingPathComponent("SKILL.md")) == .regularFile {
                throw SkillResolutionError.contentChanged
            }
        }
    }

    private func execute(_ entry: Entry, batch: UUID) throws {
        try validateSharedGuard(entry)
        if let suppression = entry.suppression {
            let copy = try journal.path(for: entry.id, app: entry.id.app)
            guard try State.inspect(copy) == .directory(suppression.copyHash) else {
                throw SkillResolutionError.contentChanged
            }
            try decisions.set(suppression, present: true)
        }
        let source = try journal.path(for: entry.id, app: entry.id.app)
        for (index, step) in entry.steps.enumerated() {
            let destination = try journal.path(for: entry.id, app: step.app)
            switch step.before {
            case .directory:
                try journal.evacuate(destination, to: journal.payload(batch, entry: entry, index: index), expected: step.before)
            case .link: try journal.remove(destination, expected: step.before)
            case .missing:
                guard try State.inspect(destination) == .missing else { throw SkillResolutionError.contentChanged }
            }
            switch step.after {
            case .directory:
                try journal.installCopy(source, at: destination, expected: step.after, durable: true)
            case .link:
                guard let app = step.app, try State.inspect(destination) == .missing else {
                    throw SkillResolutionError.contentChanged
                }
                try validateSharedGuard(entry)
                if let replacement = entry.steps.first(where: { $0.app == nil }),
                   try State.inspect(journal.path(for: entry.id, app: nil)) != replacement.after {
                    throw SkillResolutionError.contentChanged
                }
                try engine.materializeNewSymlink(skillDirectoryName: entry.id.directoryName, into: app)
                try journal.sync(destination.deletingLastPathComponent())
            case .missing: break
            }
        }
    }

    private func validateSharedGuard(_ entry: Entry) throws {
        if let expected = entry.sharedGuard,
           try State.inspect(journal.path(for: entry.id, app: nil)) != expected {
            throw SkillResolutionError.contentChanged
        }
    }

    private func validateUndo(_ entry: Entry, batch: UUID) throws {
        try validateSharedGuard(entry)
        let partial = entry.phase != .committed
        for (index, step) in entry.steps.enumerated() {
            let path = try journal.path(for: entry.id, app: step.app)
            let actual = try State.inspect(path)
            if partial && actual == step.before { continue }
            guard actual == step.after || (partial && actual == .missing) else {
                throw SkillResolutionError.contentChanged
            }
            if case let .link(target) = step.before {
                try validateDanglingTarget(target, of: path)
            }
            if case .directory = step.before {
                let backup = journal.payload(batch, entry: entry, index: index)
                try SkillFileSystem.validateDirectoryAncestors(backup, homeDirectory: homeDirectory)
                guard try State.inspect(backup) == step.before else { throw SkillTidyFailure.unavailable }
            }
        }
        if let suppression = entry.suppression {
            let copy = try journal.path(for: entry.id, app: entry.id.app)
            guard try State.inspect(copy) == .directory(suppression.copyHash),
                  partial || decisions.read().contains(suppression) else {
                throw SkillResolutionError.contentChanged
            }
        }
    }

    private func restorePaths(_ entry: Entry, batch: UUID) throws {
        if let suppression = entry.suppression {
            try decisions.set(suppression, present: false)
        }
        for (index, step) in entry.steps.enumerated().reversed() {
            let path = try journal.path(for: entry.id, app: step.app)
            let actual = try State.inspect(path)
            if actual == step.before { continue }
            if actual != .missing {
                try journal.remove(path, expected: step.after)
            }
            switch step.before {
            case .directory:
                // Keep the undo source until the batch ages out, including
                // if the process exits before the registry save.
                try journal.installCopy(journal.payload(batch, entry: entry, index: index), at: path, expected: step.before, durable: true)
            case let .link(target):
                let parent = path.deletingLastPathComponent()
                try SkillFileSystem.ensureDirectory(parent, stopAt: journal.home)
                try SkillFileSystem.validateDirectoryAncestors(path, homeDirectory: homeDirectory)
                try validateDanglingTarget(target, of: path)
                try FileManager.default.createSymbolicLink(atPath: path.path, withDestinationPath: target)
                try journal.sync(parent)
            case .missing: break
            }
        }
    }

    private func validateDanglingTarget(_ target: String, of path: URL) throws {
        let root = SkillAppCatalog.ssotDirectory(homeDirectory: homeDirectory)
        guard let lexical = SkillFileSystem.lexicalSymlinkTarget(target, relativeTo: path),
              SkillAppCatalog.isPath(lexical, under: root),
              lexical.path != root.standardizedFileURL.path,
              (try? SkillFileSystem.validateExistingDirectoryAncestors(lexical, homeDirectory: homeDirectory)) != nil,
              SkillFileSystem.presence(of: lexical) == .absent else {
            throw SkillResolutionError.contentChanged
        }
    }

    private func restoredRegistry(_ entry: Entry, current: Skill?) throws -> Skill? {
        let partial = entry.phase != .committed
        guard let before = entry.beforeSkill, let after = entry.afterSkill else {
            guard current == entry.afterSkill || (partial && current == entry.beforeSkill) else {
                throw SkillResolutionError.contentChanged
            }
            return entry.beforeSkill
        }
        guard var live = current, live.id == after.id, live.directory == after.directory, !live.isLinked else {
            throw SkillResolutionError.contentChanged
        }
        func withoutProjections(_ skill: Skill) -> Skill {
            var copy = skill
            copy.apps = [:]
            copy.retiredCopyHashes = [:]
            return copy
        }
        if withoutProjections(before) != withoutProjections(after) {
            let liveFields = withoutProjections(live)
            guard liveFields == withoutProjections(after) || (partial && liveFields == withoutProjections(before)) else {
                throw SkillResolutionError.contentChanged
            }
            let apps = live.apps
            let retired = live.retiredCopyHashes
            live = before
            live.apps = apps
            live.retiredCopyHashes = retired
        }
        for app in SkillAppTarget.allCases {
            if before.apps[app] != after.apps[app] {
                guard live.apps[app] == after.apps[app] || (partial && live.apps[app] == before.apps[app]) else {
                    throw SkillResolutionError.contentChanged
                }
                live.apps[app] = before.apps[app]
            }
            if before.retiredCopyHashes[app] != after.retiredCopyHashes[app] {
                guard live.retiredCopyHashes[app] == after.retiredCopyHashes[app]
                        || (partial && live.retiredCopyHashes[app] == before.retiredCopyHashes[app]) else {
                    throw SkillResolutionError.contentChanged
                }
                live.retiredCopyHashes[app] = before.retiredCopyHashes[app]
            }
        }
        return live
    }
}
