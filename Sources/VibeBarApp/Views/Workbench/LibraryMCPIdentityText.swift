import VibeBarCore

/// The MCP page's words for share refusals and setting differences, built
/// from the Core's structured data. Every sentence comes from `L10n`; key
/// names, agent names and `${…}` are identifiers and stay as written.
/// Values (headers, environment, helper output) never reach this file.
///
/// Dedicated catalogue keys are pending (listed in the change's notes);
/// until they land, the closest existing keys stand in.
@MainActor
enum LibraryMCPIdentityText {
    /// One agent's view of one server row, derived once per inventory.
    struct Notes: Sendable {
        /// An extra tooltip line per agent circle.
        var chipDetail: [AgentLibraryTarget: String] = [:]
        /// The detail disclosure: one line per agent, differences first.
        var lines: [Line] = []
    }
    struct Line: Sendable, Identifiable {
        let target: AgentLibraryTarget
        let text: String
        /// Leaving the setting out would change how the server signs in.
        let affectsAuthentication: Bool
        let isDifference: Bool
        var id: String { target.rawValue + (isDifference ? "|d" : "|b") }
    }

    static func notes(_ group: AgentMCPGroup) -> Notes {
        var notes = Notes()
        for target in AgentLibraryTarget.allCases {
            if let changes = group.differences[target], !changes.isEmpty {
                let text = differences(changes, base: group.primary.target, compared: target)
                notes.lines.append(.init(target: target, text: text, affectsAuthentication: false, isDifference: true))
                notes.chipDetail[target] = text
            }
        }
        let otherServer = AgentLibraryShareState.unavailable(code: AgentLibraryError.sameNameConflict.code)
        for target in AgentLibraryTarget.allCases {
            // An agent holding another server under this name is a name clash,
            // never a conversion problem.
            guard let blockers = group.blockers[target], !blockers.isEmpty, group.rows[target] == nil,
                  group.states[target] != otherServer,
                  !group.states[target, default: .off].isOn else { continue }
            let text = refusal(blockers)
            notes.lines.append(.init(target: target, text: text,
                                     affectsAuthentication: blockers.contains(where: \.affectsAuthentication),
                                     isDifference: false))
            notes.chipDetail[target] = text
        }
        if group.isNameClash {
            for target in AgentLibraryTarget.allCases where group.states[target] == otherServer {
                notes.chipDetail[target] = L10n.Workbench.Library.Error.sameNameConflict
                    + (group.endpointLabel.map { " (≠ " + $0 + ")" } ?? "")
            }
        }
        return notes
    }

    // MARK: Refusals

    /// "Not available for Cursor: http_headers_helper" — one clause per
    /// blocked setting, the setting by its key name.
    static func refusal(_ blockers: [AgentMCPShareBlocker]) -> String {
        guard let target = blockers.first?.target else { return "" }
        var parts: [String] = []
        var kept: [String] = []
        for blocker in blockers {
            let key = setting(blocker.setting, source: blocker.source)
            switch blocker.reason {
            case .unknownSetting:
                kept.append(key)
            case .nameRules:
                parts.append(L10n.Common.name + ": " + L10n.Workbench.Library.Error.invalidDefinition)
            case .unreadable, .other:
                parts.append(AgentLibraryManagerModel.message(code: blocker.code))
            case .targetLacksFeature:
                if case .transport = blocker.setting {
                    parts.append(L10n.Workbench.Library.Error.unsupportedTransport + " (" + key + ")")
                } else {
                    parts.append(L10n.Workbench.Library.notAvailableFor(agents: target.libraryDisplayName) + ": " + key)
                }
            case .targetDoesNotExpand, .targetWouldExpand, .referenceShapeUnsupported, .helperExpansionDiffers:
                parts.append(L10n.Workbench.Library.notAvailableFor(agents: target.libraryDisplayName) + ": " + key + " ${…}")
            case .helperContextDiffers, .shellCommand, .conflictingAuth:
                parts.append(L10n.Workbench.Library.notAvailableFor(agents: target.libraryDisplayName) + ": " + key)
            }
        }
        if !kept.isEmpty, let source = blockers.first?.source {
            parts.append(L10n.Workbench.Library.keptFor(agent: source.libraryDisplayName, fields: kept.joined(separator: ", ")))
        }
        return parts.joined(separator: "; ")
    }

    /// A setting by the name the source agent's file gives it.
    static func setting(_ setting: AgentMCPShareBlocker.Setting, source: AgentLibraryTarget?) -> String {
        switch setting {
        case .serverName: L10n.Common.name
        case .transport(let transport): L10n.Workbench.Library.transport + ": " + transport.rawValue
        case .definition: ""
        case .headerHelper: source?.headerHelperKey ?? "headersHelper"
        case .header(let name): (source == .codex ? "http_headers" : "headers") + "." + name
        case .environment(let name): "env." + name
        case .agentSetting(let key): key
        case .enabled: "enabled = false"
        case .command: L10n.Workbench.Library.command
        }
    }

    // MARK: Differences

    /// "headersHelper — Only in the compared version, http_headers.Authorization — Only in the base version".
    static func differences(_ changes: [AgentMCPSettingDifference], base: AgentLibraryTarget,
                            compared: AgentLibraryTarget) -> String {
        changes.map { change in
            setting(change.setting, base: base, compared: compared) + " — " + self.change(change.change)
        }.joined(separator: ", ")
    }

    static func setting(_ setting: AgentMCPSettingDifference.Setting, base: AgentLibraryTarget,
                        compared: AgentLibraryTarget) -> String {
        switch setting {
        case .transport: L10n.Workbench.Library.transport
        case .address: L10n.Workbench.Library.url + " / " + L10n.Workbench.Library.command
        case .arguments: L10n.Workbench.Library.arguments
        case .authentication: "Authorization"
        case .headerHelper: compared.headerHelperKey ?? base.headerHelperKey ?? "headersHelper"
        case .header(let name): "headers." + name
        case .environment(let name): "env." + name
        case .timeout(let key), .agentSetting(let key): key
        case .enabled: "enabled"
        }
    }

    static func change(_ change: AgentMCPSettingDifference.Change) -> String {
        switch change {
        case .added: L10n.Workbench.Skills.Copies.Diff.Change.added
        case .missing: L10n.Workbench.Skills.Copies.Diff.Change.removed
        case .value: L10n.Workbench.Skills.Copies.Diff.Change.modified
        case .kind: L10n.Workbench.Skills.Copies.Diff.Change.modified + " (${…})"
        }
    }

    /// The confirmation's body: per agent, what the write changes there.
    static func alignmentPreview(_ plan: AgentMCPAlignmentPlan) -> String {
        plan.items.map { item in
            let name = item.target.libraryDisplayName
            switch item.action {
            case .replace:
                let changes = item.changes.isEmpty ? L10n.Workbench.Skills.Copies.Diff.noDifferences
                    : differences(item.changes, base: item.target, compared: plan.source)
                return name + " (" + WorkbenchPath.abbreviated(item.path) + "): " + changes
            case .unchanged:
                return name + ": " + L10n.Workbench.Library.Hook.Action.unchanged
            case .refused:
                let reason = item.blockers.isEmpty
                    ? AgentLibraryManagerModel.message(code: item.code ?? AgentLibraryError.unsupportedConversion.code)
                    : refusal(item.blockers)
                return name + ": " + reason
            }
        }.joined(separator: "\n\n") + "\n\n" + L10n.Workbench.Skills.Copies.replaceConfirmMessage
    }
}
