import Foundation

/// "Use this agent's version everywhere" for one server that several agents
/// define under the same name and endpoint with different settings. Planned
/// first, shown to the user, and applied only as confirmed: the apply plans
/// again and refuses unless nothing changed. A matching endpoint never
/// implies the credentials are the same, so nothing here merges on its own.
public struct AgentMCPAlignmentPlan: Sendable, Identifiable {
    public struct Item: Sendable, Identifiable {
        public enum Action: String, Sendable {
            /// The target's entry is replaced by the source's, converted.
            case replace
            /// Already equal; nothing is written.
            case unchanged
            /// Not written: another server under this name, or settings the
            /// target cannot carry (`blockers`).
            case refused
        }
        public let target: AgentLibraryTarget
        public let path: String
        public let revision: String
        public let action: Action
        /// What the write changes in the target, relative to what it holds
        /// now (names only; `.added` comes from the source, `.missing` goes).
        public let changes: [AgentMCPSettingDifference]
        public let blockers: [AgentMCPShareBlocker]
        public let code: String?
        public var id: String { target.rawValue }
    }
    public let source: AgentLibraryTarget
    /// Opaque lookup token accepted by read, share and delete.
    public let operationName: String
    public let sourceRevision: String
    public let items: [Item]
    let digest: String
    public var id: String { digest }
}

extension AgentLibraryService {
    /// Every other agent that defines `name` with the same endpoint: what
    /// writing `source`'s version there would change, or why it cannot.
    public func planMCPAlignment(source: AgentLibraryTarget, name: String,
                                 sourceRevision: String) throws -> AgentMCPAlignmentPlan {
        let sourceDocument = try readMCPDefinition(target: source, name: name, expectedRevision: sourceRevision)
        let definition = sourceDocument.definition
        if let error = Self.validationError(definition, target: source) { throw error }
        let endpoint = AgentMCPEndpoint.of(definition)
        var items: [AgentMCPAlignmentPlan.Item] = []
        var digestParts = [source.rawValue, sourceRevision, Self.definitionFingerprint(definition.rawFields)]
        for target in AgentLibraryTarget.allCases where target != source {
            guard let document = try? mcpFile(target), let old = document.entries[definition.name] else { continue }
            let current = Self.decode(name: definition.name, fields: old, target: target)
            let revision = document.snapshot.revision
            let path = document.snapshot.logical.path
            let item: AgentMCPAlignmentPlan.Item
            if Self.same(definition, current) {
                item = .init(target: target, path: path, revision: revision, action: .unchanged, changes: [],
                             blockers: [], code: nil)
            } else if !endpoint.matches(AgentMCPEndpoint.of(current)) {
                // Two different servers under one name, or one whose endpoint
                // cannot be told: never overwritten.
                item = .init(target: target, path: path, revision: revision, action: .refused, changes: [],
                             blockers: [], code: AgentLibraryError.sameNameConflict.code)
            } else {
                let blockers = Self.shareBlockers(definition, to: target)
                if let first = blockers.first {
                    item = .init(target: target, path: path, revision: revision, action: .refused, changes: [],
                                 blockers: blockers, code: first.code)
                } else {
                    do {
                        // Replacement: what the target alone holds goes, so the
                        // preview below is exactly what is written.
                        let desired = try Self.fields(definition, target: target,
                                                      existing: Self.replacementBase(target)(old))
                        let written = Self.decode(name: definition.name, fields: desired, target: target)
                        item = .init(target: target, path: path, revision: revision,
                                     action: desired == old ? .unchanged : .replace,
                                     changes: Self.differences(base: current, compared: written), blockers: [], code: nil)
                    } catch {
                        item = .init(target: target, path: path, revision: revision, action: .refused, changes: [],
                                     blockers: [], code: Self.code(error))
                    }
                }
            }
            items.append(item)
            digestParts += [target.rawValue, revision, item.action.rawValue, Self.definitionFingerprint(old)]
        }
        return .init(source: source, operationName: Self.operationToken(target: source, name: definition.name),
                     sourceRevision: sourceRevision, items: items,
                     digest: AgentLibraryFiles.digest(Data(digestParts.joined(separator: "\n").utf8)))
    }

    /// Writes exactly the confirmed plan's replacements, each with a backup,
    /// and records them as Vibe Bar's copies of the source (as a share does),
    /// so later edits of the source can follow. Refuses the whole plan
    /// (`confirmationMismatch`) when anything changed since it was shown.
    public func applyMCPAlignment(_ plan: AgentMCPAlignmentPlan) throws -> AgentLibraryMutationResult {
        let current = try planMCPAlignment(source: plan.source, name: plan.operationName, sourceRevision: plan.sourceRevision)
        guard current.digest == plan.digest else { throw AgentLibraryError.confirmationMismatch }
        let definition = try readMCPDefinition(target: plan.source, name: plan.operationName,
                                               expectedRevision: plan.sourceRevision).definition
        var result = AgentLibraryMutationResult()
        for item in current.items {
            switch item.action {
            case .unchanged: result.unchanged.append(item.target); continue
            case .refused:
                result.problems.append(.init(target: item.target, code: item.code ?? AgentLibraryError.unsupportedConversion.code,
                                             blockers: item.blockers))
                continue
            case .replace: break
            }
            do {
                _ = try files.guarded(plan.source.mcpRelativePath, revision: plan.sourceRevision)
                let change = try writeMCPDefinition(target: item.target, definition: definition,
                                                    expectedRevision: item.revision, replaceExisting: true,
                                                    replaceSettings: true)
                result.changed += change.changed; result.unchanged += change.unchanged; result.backups += change.backups
                let written = try mcpFile(item.target)
                guard let fields = written.entries[definition.name] else { throw AgentLibraryError.ioFailure }
                var receipts = try mcpReceipts()
                receipts[Self.operationToken(target: item.target, name: definition.name)] = .init(
                    source: plan.source, target: item.target, name: definition.name,
                    fingerprint: Self.definitionFingerprint(fields))
                try saveMCPReceipts(receipts)
            } catch {
                result.problems.append(.init(target: item.target, code: Self.code(error)))
            }
        }
        return result
    }

    /// Renames one agent's server in place: one write of that file, which
    /// keeps every other byte; the entry moves to the end of the servers.
    /// For two different servers that share a name. Withdraws the Library's
    /// receipt for the old name first, as any direct edit does.
    public func renameMCPDefinition(target: AgentLibraryTarget, name: String, newName: String,
                                    expectedRevision: String) throws -> AgentLibraryMutationResult {
        let document = try mcpFile(target, expectedRevision: expectedRevision)
        let actualName = try Self.lookup(name, target: target, entries: document.entries)
        guard newName != actualName else { return .init(unchanged: [target]) }
        guard document.entries[newName] == nil else { throw AgentLibraryError.sameNameConflict }
        guard let fields = document.entries[actualName] else { throw AgentLibraryError.notFound }
        if Self.nameError(newName, target: target) { throw AgentLibraryError.invalidDefinition }
        let data: Data
        if let toml = document.toml {
            let removed = try toml.replacing(actualName, fields: nil, multilineArrays: target == .grok)
            let next = try AgentLibraryTOML(removed, arrayTables: target.tomlArrayTables)
            data = try next.replacing(newName, fields: fields, multilineArrays: target == .grok)
        } else {
            var root = document.json?.value ?? [:]
            var servers = document.entries.mapValues(AgentLibraryValue.object)
            servers.removeValue(forKey: actualName)
            servers[newName] = .object(fields)
            root["mcpServers"] = .object(servers)
            data = try document.json?.patched(root) ?? AgentLibraryJSONText.render(root)
        }
        _ = try files.prepareWrite(target.mcpRelativePath, data: data, expectedRevision: expectedRevision)
        try revokeMCPReceipts(target: target, name: actualName)
        let backup = try files.write(target.mcpRelativePath, data: data, expectedRevision: expectedRevision)
        return .init(changed: [target], backups: [backup])
    }
}
