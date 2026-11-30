import Foundation
import VibeBarCore

struct LibraryHookDraft: Identifiable {
    let id = UUID()
    let isNew: Bool
    let definition: AgentHookDefinition
    let storeRevision: String
}

struct LibraryBlockDraft: Identifiable {
    let id = UUID()
    let isNew: Bool
    let blockID: String
    let content: String
    /// Files that hold the block now, with the revision each was read at.
    let current: [AgentInstructionFile: String]
    /// Every file a block can go into, with its revision and the agents a
    /// write there reaches.
    let files: [AgentManagedBlockFile]
}

/// Hooks and managed instruction blocks. A hook reaches an agent only through
/// a plan the user confirmed on screen; every other write goes through
/// `AgentLibraryService` with the revisions the page last read.
extension AgentLibraryManagerModel {
    // MARK: Hooks

    func beginNewHook() {
        message = nil
        hookEditor = .init(isNew: true, definition: .init(name: "", event: .portable(.turnEnd), command: ""),
                           storeRevision: hookLibrary?.storeRevision ?? "missing")
    }

    func editHook(_ group: AgentHookGroup) {
        message = nil
        hookEditor = .init(isNew: false, definition: group.definition, storeRevision: hookLibrary?.storeRevision ?? "missing")
    }

    /// Saves the definition only; agents keep what they have until a
    /// confirmed share updates them.
    func saveHook(_ draft: LibraryHookDraft, definition: AgentHookDefinition) {
        perform {
            _ = try await self.service.saveHook(definition, expectedStoreRevision: draft.storeRevision, isNew: draft.isNew)
            self.hookEditor = nil
            await self.refresh(.hookLibrary)
            if !draft.isNew { self.message = L10n.Workbench.Library.Hook.savedReshare }
        }
    }

    func deleteHook(_ group: AgentHookGroup) {
        guard let store = hookLibrary?.storeRevision else { return }
        perform {
            _ = try await self.service.deleteHook(id: group.id, storeRevision: store)
            self.pendingHookDelete = nil
            await self.refresh(.hookLibrary)
        }
    }

    /// One click on a hook circle never writes: it plans the change and the
    /// confirmation sheet shows exactly what would go into the agent's file.
    func toggleHook(_ group: AgentHookGroup, target: AgentLibraryTarget) {
        guard let status = group.targets[target] else { return }
        // The user's entry now: withdrawing only lets go of the Library's receipt.
        if status.modified { plan { try await self.service.planHookWithdrawal(id: group.id, target: target) }; return }
        switch status.share {
        case .off, .differs:
            plan { try await self.service.planHookShare(id: group.id, targets: [target]) }
        case .shared(managed: true):
            plan { try await self.service.planHookWithdrawal(id: group.id, target: target) }
        case .shared(managed: false), .linked:
            explain(code: AgentLibraryError.notOwnedProjection.code)
        case .unavailable(let code):
            explain(code: code)
        }
    }

    /// Plans sharing with every supported agent at once.
    func planShareAll(_ group: AgentHookGroup) {
        let targets = AgentHookFormat.targets.filter {
            guard let status = group.targets[$0], !status.modified else { return false }
            if case .unavailable = status.share { return false }
            return true
        }
        plan { try await self.service.planHookShare(id: group.id, targets: targets) }
    }

    private func plan(_ make: @escaping @MainActor () async throws -> AgentHookPlan) {
        perform {
            let plan = try await make()
            if plan.items.contains(where: \.acts) {
                self.hookPlan = plan
            } else {
                self.report(.init(unchanged: plan.items.map(\.target), problems: plan.problems))
            }
        }
    }

    /// The user confirmed this exact plan; Core re-plans and refuses on any difference.
    func confirmHookPlan(_ plan: AgentHookPlan) {
        perform {
            let result = try await self.service.applyHookPlan(plan)
            self.hookPlan = nil
            await self.refresh(.hookLibrary)
            await self.refresh(.hooks)
            self.report(result)
        }
    }

    // MARK: Managed blocks

    func beginNewBlock() {
        message = nil
        blockEditor = .init(isNew: true, blockID: "", content: "", current: [:], files: blockFiles)
    }

    func editBlock(id: String) {
        guard let files = blockGroups.first(where: { $0.id == id })?.files else { return }
        let current = Dictionary(uniqueKeysWithValues: files.map { ($0.file, $0.revision) })
        guard let source = files.first(where: { file in file.blocks.contains { $0.blockID == id && $0.owned } }) ?? files.first else { return }
        perform {
            let text = try await self.service.readManagedBlock(file: source.file, id: id, expectedRevision: source.revision)
            self.blockEditor = .init(isNew: false, blockID: id, content: text, current: current, files: self.blockFiles)
        }
    }

    /// Writes the block into each selected file and removes it from files
    /// that held a Library copy and were deselected. Files that resolve to
    /// the same shared source are written once.
    func saveBlock(_ draft: LibraryBlockDraft, id: String, content: String, selected: Set<AgentInstructionFile>) {
        perform {
            var result = AgentLibraryMutationResult()
            let changes = AgentManagedBlockChange.plan(files: draft.files, selected: selected, present: Set(draft.current.keys))
            for planned in changes {
                let file = planned.file
                do {
                    // The revision the editor was opened with, never a fresh
                    // read: a file that changed meanwhile is refused as
                    // `staleRevision` and reported, not overwritten. The plan
                    // writes each shared destination once, so no earlier
                    // write in this loop moves a later row's revision.
                    let revision = planned.expectedRevision
                    let change = planned.upsert
                        ? try await self.service.upsertManagedBlock(file: file, id: id, content: content, expectedRevision: revision)
                        : try await self.service.removeManagedBlock(file: file, id: id, expectedRevision: revision)
                    result.changed += change.changed; result.unchanged += change.unchanged; result.backups += change.backups
                } catch {
                    result.problems.append(.init(target: file.libraryTarget,
                                                 code: (error as? AgentLibraryError)?.code ?? AgentLibraryError.ioFailure.code))
                }
            }
            await self.refresh(.blocks)
            self.report(result)
            if result.problems.isEmpty { self.blockEditor = nil }
        }
    }

    func removeBlock(id: String, from file: AgentManagedBlockFile) {
        perform {
            let result = try await self.service.removeManagedBlock(file: file.file, id: id, expectedRevision: file.revision)
            await self.refresh(.blocks)
            self.report(result)
        }
    }
}

extension AgentInstructionFile {
    var libraryTarget: AgentLibraryTarget? { if case .agent(let target) = self { target } else { nil } }
    var libraryDisplayName: String {
        switch self {
        case .canonical: L10n.Workbench.Library.canonical
        case .agent(let target): target.libraryDisplayName
        }
    }
}
