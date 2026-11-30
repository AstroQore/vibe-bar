import Foundation

/// Where a group of installed skills on the Skills page came from.
public enum SkillListGroupKind: Hashable, Sendable {
    /// Installed from a repository; the `owner/repo` slug.
    case repository(String)
    /// Adopted links whose files live in a folder Vibe Bar does not manage.
    case linked
    /// Installed from a folder or archive on this Mac.
    case local
}

/// One source's installed skills, as the list shows them under the current
/// filter.
public struct SkillListGroup: Identifiable, Hashable, Sendable {
    public let kind: SkillListGroupKind
    /// The rows the filter keeps, sorted by name.
    public let skills: [Skill]
    /// How many skills the source has with no filter applied.
    public let totalCount: Int
    /// `https://github.com/<slug>` for a repository whose slug is a plain
    /// GitHub `owner/repo`; validated once here rather than per render.
    public let webURL: URL?
    /// Per harness, how many of the shown rows it sees (enabled, or reached
    /// through a shared or compatibility root), counted once per filter so a
    /// group heading's circles never walk the rows on a render.
    public let visibleCounts: [SkillAppTarget: Int]
    /// Shown rows a bulk change can act on: those whose folder still exists.
    public let actionableCount: Int

    public var id: String {
        switch kind {
        case let .repository(slug): "repo:" + slug.lowercased()
        case .linked: "linked"
        case .local: "local"
        }
    }
}

/// Everything the Skills list draws for one filter: installed rows grouped
/// by source, then the shared-root discoveries and the harness built-ins.
public struct SkillListSections: Hashable, Sendable {
    public let groups: [SkillListGroup]
    public let discovered: [SharedSkillDiscovery]
    public let builtIns: [SkillCopy]

    public static let empty = SkillListSections(groups: [], discovered: [], builtIns: [])

    /// Installed rows in display order, for the bulk plans and the counts.
    public var installed: [Skill] { groups.flatMap(\.skills) }
    public var installedCount: Int { groups.reduce(0) { $0 + $1.skills.count } }
    public var isEmpty: Bool { groups.isEmpty && discovered.isEmpty && builtIns.isEmpty }
}

/// The Skills page's list, prepared once per inventory change.
///
/// Built when the registry, the discoveries or the built-ins change — never
/// in a view body — it groups the installed rows by source, sorts them, and
/// lower-cases each row's searchable text once, so a keystroke in the filter
/// is a substring test per row rather than a locale-aware comparison of
/// three fields, and the result keeps the identity of every row it does not
/// drop.
public struct SkillListIndex: Sendable {
    private struct Entry<Item: Sendable>: Sendable {
        let item: Item
        let haystack: String
    }

    private struct Group: Sendable {
        let kind: SkillListGroupKind
        let webURL: URL?
        let entries: [Entry<Skill>]
    }

    private let groups: [Group]
    private let discovered: [Entry<SharedSkillDiscovery>]
    private let builtIns: [Entry<SkillCopy>]

    public static let empty = SkillListIndex(skills: [], discovered: [], builtIns: [])

    public init(skills: [Skill], discovered: [SharedSkillDiscovery], builtIns: [SkillCopy]) {
        var byKind: [SkillListGroupKind: [Entry<Skill>]] = [:]
        for skill in skills {
            let kind: SkillListGroupKind
            if skill.isLinked {
                kind = .linked
            } else if let slug = skill.id.repositorySlug {
                kind = .repository(slug)
            } else {
                kind = .local
            }
            let haystack = [skill.name, skill.description ?? "", skill.id.rawValue]
                .joined(separator: "\n")
                .lowercased()
            byKind[kind, default: []].append(Entry(item: skill, haystack: haystack))
        }
        // Repositories first, by slug; then links; then this Mac's own.
        let order: (SkillListGroupKind) -> (Int, String) = { kind in
            switch kind {
            case let .repository(slug): (0, slug.lowercased())
            case .linked: (1, "")
            case .local: (2, "")
            }
        }
        groups = byKind.keys
            .sorted { order($0) < order($1) }
            .map { kind in
                let entries = byKind[kind, default: []].sorted {
                    $0.item.name.localizedStandardCompare($1.item.name) == .orderedAscending
                }
                return Group(kind: kind, webURL: Self.webURL(for: kind), entries: entries)
            }
        self.discovered = discovered.map { entry in
            Entry(item: entry, haystack: [
                entry.name, entry.description ?? "", entry.logicalURL.path, entry.resolvedURL?.path ?? ""
            ].joined(separator: "\n").lowercased())
        }
        self.builtIns = builtIns.map { copy in
            Entry(item: copy, haystack: [
                copy.name, copy.description ?? "", copy.location.app?.displayName ?? ""
            ].joined(separator: "\n").lowercased())
        }
    }

    /// The list for `query` (trimmed; empty keeps every row). Built-ins are
    /// left out unless `includeBuiltIns`.
    public func sections(query: String, includeBuiltIns: Bool) -> SkillListSections {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        func keep<Item>(_ entries: [Entry<Item>]) -> [Item] {
            needle.isEmpty ? entries.map(\.item) : entries.compactMap { $0.haystack.contains(needle) ? $0.item : nil }
        }
        let shownGroups = groups.compactMap { group -> SkillListGroup? in
            let skills = keep(group.entries)
            guard !skills.isEmpty else { return nil }
            let actionable = skills.filter { !$0.sharedDirectoryMissing }
            var counts: [SkillAppTarget: Int] = [:]
            for app in SkillAppTarget.managedHarnesses {
                counts[app] = actionable.reduce(0) { total, skill in
                    switch skill.activationState(for: app) {
                    case .enabled, .coupled: total + 1
                    case .notProjected, .disabledInHarness, .unknown: total
                    }
                }
            }
            return SkillListGroup(
                kind: group.kind,
                skills: skills,
                totalCount: group.entries.count,
                webURL: group.webURL,
                visibleCounts: counts,
                actionableCount: actionable.count
            )
        }
        return SkillListSections(
            groups: shownGroups,
            discovered: keep(discovered),
            builtIns: includeBuiltIns ? keep(builtIns) : []
        )
    }

    private static func webURL(for kind: SkillListGroupKind) -> URL? {
        guard case let .repository(slug) = kind,
              slug.range(of: "^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", options: .regularExpression) != nil
        else { return nil }
        return URL(string: "https://github.com/" + slug)
    }
}
