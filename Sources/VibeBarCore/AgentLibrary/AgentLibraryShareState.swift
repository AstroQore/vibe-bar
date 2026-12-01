import Foundation

/// What one harness switch says about a Library resource, derived from
/// inventory alone so the views never compute it in a body. Holds codes,
/// never localized text.
public enum AgentLibraryShareState: Equatable, Sendable {
    /// Present and equal (MCP) or reading the shared file (instructions).
    /// `managed` means Vibe Bar's own receipt still covers it.
    case shared(managed: Bool)
    /// Reading the shared instructions through a link Vibe Bar did not make.
    case linked
    /// Present under the same name with different content, or linked to a
    /// different source.
    case differs
    case off
    case unavailable(code: String)

    public var isOn: Bool {
        switch self {
        case .shared, .linked, .differs: true
        case .off, .unavailable: false
        }
    }
}

/// How the agents' entries in one MCP row relate. Within a row they always
/// share an endpoint; whether other agents hold a different server under
/// the same name is `AgentMCPGroup.isNameClash`, independently.
public enum AgentMCPGroupIdentity: Equatable, Sendable {
    /// Only one agent defines it.
    case single
    /// Same name, same endpoint, equal settings after normalisation.
    case inSync
    /// Same name, same endpoint, different settings (`AgentMCPGroup.differences`).
    case differentSettings
}

/// One MCP server across every harness that defines it: one name, and —
/// when that name reaches different servers — one endpoint.
public struct AgentMCPGroup: Identifiable, Sendable {
    public let id: String
    public let rows: [AgentLibraryTarget: AgentMCPDefinitionSummary]
    /// The definition a new share copies: the receipt's source while a
    /// managed copy exists, otherwise the first readable row.
    public let primary: AgentMCPDefinitionSummary
    public let states: [AgentLibraryTarget: AgentLibraryShareState]
    public let identity: AgentMCPGroupIdentity
    /// Same name, a different server elsewhere: this row is one of several,
    /// each labelled by its endpoint, and none is offered as an overwrite of
    /// another. Alignment within the row (`identity`) is still offered.
    public let isNameClash: Bool
    /// Per agent whose copy is not equal to `primary`'s: which settings
    /// differ (`.added`: only that agent has it; `.missing`: only primary).
    public let differences: [AgentLibraryTarget: [AgentMCPSettingDifference]]
    /// Host or command label of this row's endpoint, nil when unknown.
    public let endpointLabel: String?
    /// Other names (redacted) under which agents reach the same endpoint:
    /// the same server twice. A hint only; nothing is merged.
    public let sameServerNames: [String]
    /// Why sharing `primary` into an agent is refused, itemised.
    public let blockers: [AgentLibraryTarget: [AgentMCPShareBlocker]]

    public var name: String { primary.name }

    public static func groups(_ inventory: AgentMCPInventory) -> [AgentMCPGroup] {
        let files = Dictionary(uniqueKeysWithValues: inventory.files.map { ($0.target, $0) })
        var order: [String] = []
        var grouped: [String: [AgentLibraryTarget: AgentMCPDefinitionSummary]] = [:]
        for row in inventory.definitions {
            if grouped[row.groupID] == nil { order.append(row.groupID) }
            grouped[row.groupID, default: [:]][row.target] = row
        }
        return order.flatMap { id -> [AgentMCPGroup] in
            guard let rows = grouped[id] else { return [] }
            let partitions = partition(AgentLibraryTarget.allCases.compactMap { rows[$0] })
            if partitions.count <= 1 {
                return group(id: id, rows: rows, others: [], clash: false, files: files).map { [$0] } ?? []
            }
            return partitions.compactMap { part in
                let own = Dictionary(uniqueKeysWithValues: part.map { ($0.target, $0) })
                let others = Set(rows.keys).subtracting(own.keys)
                let suffix = part.first?.endpointID ?? part.first?.id ?? ""
                return group(id: id + "|" + suffix, rows: own, others: others, clash: true, files: files)
            }
        }
    }

    /// Rows of one name split by endpoint. A row joins a partition whose
    /// endpoint it matches, or whose definition it equals; an unknown
    /// endpoint matches nothing else.
    static func partition(_ ordered: [AgentMCPDefinitionSummary]) -> [[AgentMCPDefinitionSummary]] {
        var parts: [[AgentMCPDefinitionSummary]] = []
        for row in ordered {
            if let index = parts.firstIndex(where: { part in
                part.contains { other in
                    (row.endpointID != nil && row.endpointID == other.endpointID) || other.matchingTargets.contains(row.target)
                }
            }) {
                parts[index].append(row)
            } else {
                parts.append([row])
            }
        }
        return parts
    }

    static func group(id: String, rows: [AgentLibraryTarget: AgentMCPDefinitionSummary], others: Set<AgentLibraryTarget>,
                      clash: Bool, files: [AgentLibraryTarget: AgentLibraryFileSummary]) -> AgentMCPGroup? {
        let ordered = AgentLibraryTarget.allCases.compactMap { rows[$0] }
        let source = ordered.first { $0.projectionOwned }?.sharedSourceTarget.flatMap { rows[$0] }
        guard let primary = source ?? ordered.first(where: { $0.status == .ready }) ?? ordered.first else { return nil }
        var states: [AgentLibraryTarget: AgentLibraryShareState] = [:]
        for target in AgentLibraryTarget.allCases {
            if let row = rows[target] {
                if target == primary.target || primary.matchingTargets.contains(target) {
                    states[target] = .shared(managed: row.projectionOwned)
                } else {
                    states[target] = .differs
                }
            } else if others.contains(target) {
                // That agent's entry under this name is another server.
                states[target] = .unavailable(code: AgentLibraryError.sameNameConflict.code)
            } else if let file = files[target], file.status != .ready && file.status != .missing {
                states[target] = .unavailable(code: file.errorCode ?? AgentLibraryError.ioFailure.code)
            } else if primary.status != .ready {
                states[target] = .unavailable(code: primary.errorCode ?? AgentLibraryError.invalidDefinition.code)
            } else if let code = primary.unsupportedTargets[target] {
                states[target] = .unavailable(code: code)
            } else {
                states[target] = .off
            }
        }
        var differences: [AgentLibraryTarget: [AgentMCPSettingDifference]] = [:]
        for row in ordered where row.target != primary.target && !primary.matchingTargets.contains(row.target) {
            differences[row.target] = primary.differences[row.target] ?? []
        }
        let identity: AgentMCPGroupIdentity = ordered.count == 1 ? .single
            : differences.isEmpty ? .inSync : .differentSettings
        let aliases = Set(ordered.flatMap(\.sameEndpointNames)).subtracting([primary.name]).sorted()
        return AgentMCPGroup(id: id, rows: rows, primary: primary, states: states, identity: identity,
                             isNameClash: clash,
                             differences: differences, endpointLabel: primary.endpointLabel,
                             sameServerNames: aliases, blockers: primary.shareBlockers)
    }
}

extension AgentLibraryShareState {
    /// Per agent, from one instruction inventory. Agents without a
    /// supported instruction file get no entry, so they draw no circle.
    public static func instructionStates(_ rows: [AgentInstructionSummary]) -> [AgentLibraryTarget: AgentLibraryShareState] {
        let canonical = rows.first { $0.isCanonical }
        var states: [AgentLibraryTarget: AgentLibraryShareState] = [:]
        for row in rows {
            guard let target = row.target, row.status != .unsupported else { continue }
            if row.sharesCanonical {
                states[target] = row.projectionOwned ? .shared(managed: true) : .linked
            } else if row.status != .ready && row.status != .missing {
                states[target] = .unavailable(code: row.errorCode ?? AgentLibraryError.ioFailure.code)
            } else if canonical?.status != .ready {
                states[target] = .unavailable(code: canonical?.status == .missing
                    ? AgentLibraryError.missingCanonical.code
                    : canonical?.errorCode ?? AgentLibraryError.missingCanonical.code)
            } else if row.isSymlink {
                states[target] = .differs
            } else if row.status == .ready, row.contentDigest != canonical?.contentDigest {
                // A regular file whose text is not the canonical text: linking
                // would be refused as a same-name conflict, so the circle must
                // not look like an empty target.
                states[target] = .differs
            } else {
                states[target] = .off
            }
        }
        return states
    }
}
