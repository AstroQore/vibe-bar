import Foundation
import VibeBarCore

struct LibraryResourceDraft: Identifiable {
    let id = UUID()
    let isNew: Bool
    let definition: AgentResourceDefinition
    let storeRevision: String
}

/// Subagents, slash commands and the read-only hooks list. Every write goes
/// through `AgentLibraryService` with the revisions the page last read.
extension AgentLibraryManagerModel {
    func beginNewResource(_ kind: AgentResourceKind) {
        message = nil
        resourceEditor = .init(isNew: true, definition: .init(kind: kind, name: ""),
                               storeRevision: resources?.storeRevision ?? "missing")
    }

    func editResource(_ group: AgentResourceGroup) {
        message = nil
        resourceEditor = .init(isNew: false, definition: group.definition,
                               storeRevision: resources?.storeRevision ?? "missing")
    }

    /// Saving an edit also rewrites the copies Vibe Bar still owns; copies
    /// the user changed are reported and left alone.
    func saveResource(_ draft: LibraryResourceDraft, definition: AgentResourceDefinition) {
        perform {
            let result = try await self.service.saveResource(definition, expectedStoreRevision: draft.storeRevision,
                                                             isNew: draft.isNew)
            self.resourceEditor = nil
            await self.refresh(.resources)
            self.report(result)
        }
    }

    /// One click on a resource's harness circle: create or update a copy
    /// Vibe Bar owns, or remove it; a file the user owns is never touched.
    func toggleResource(_ group: AgentResourceGroup, target: AgentLibraryTarget) {
        guard let state = group.states[target], let store = resources?.storeRevision else { return }
        let key = Self.toggleKey(id: group.id, target)
        let file = group.files[target]
        switch state {
        case .off:
            share(group, target: target, revision: file?.revision ?? "missing", store: store, key: key)
        case .differs where file?.managed == true:
            share(group, target: target, revision: file!.revision, store: store, key: key)
        case .shared(managed: true):
            guard let file else { return }
            perform(key: key) {
                let result = try await self.service.withdrawResource(id: group.id, target: target,
                                                                    expectedRevision: file.revision)
                await self.refresh(.resources)
                return result
            }
        case .differs:
            explain(code: AgentLibraryError.sameNameConflict.code)
        case .shared(managed: false), .linked:
            explain(code: AgentLibraryError.notOwnedProjection.code)
        case .unavailable(let code):
            explain(code: code)
        }
    }

    private func share(_ group: AgentResourceGroup, target: AgentLibraryTarget, revision: String, store: String, key: String) {
        perform(key: key) {
            let result = try await self.service.shareResource(id: group.id, storeRevision: store, targets: [target: revision])
            await self.refresh(.resources)
            return result
        }
    }

    func adoptResource(_ file: AgentResourceFile) {
        guard let store = resources?.storeRevision else { return }
        perform {
            _ = try await self.service.adoptResource(kind: file.kind, target: file.target, name: file.name,
                                                     expectedRevision: file.revision, storeRevision: store)
            await self.refresh(.resources)
        }
    }

    func deleteResource(_ group: AgentResourceGroup) {
        guard let store = resources?.storeRevision else { return }
        perform {
            let result = try await self.service.deleteResource(id: group.id, storeRevision: store)
            self.pendingResourceDelete = nil
            await self.refresh(.resources)
            self.report(result)
        }
    }
}
