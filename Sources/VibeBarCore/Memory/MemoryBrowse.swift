import Foundation

// The Workbench's "browse all memory" view, read side only.
//
// The page draws a grouped summary first (one line per hub, with counts and
// the latest update) and asks for a group's rows only when it is expanded.
// Both answers come from a catalog built once per index revision, off the
// main actor, from the index's records — never from a note body — and the
// filtered view of it is kept for the last filter, so expanding a group or
// paging through it is a slice. Cold folders are catalogued only when the
// page opens their section.

/// What the browse view narrows by. `text` matches titles, scopes and file
/// names (and a hub's title opens the hub's whole group); `kind` and
/// `status` are quick filters, `nil` for all.
public struct MemoryBrowseFilter: Hashable, Sendable {
    public var text: String
    public var kind: MemoryNoteKind?
    public var status: MemoryNoteStatus?
    public var sort: MemoryBrowseSort

    public init(text: String = "", kind: MemoryNoteKind? = nil, status: MemoryNoteStatus? = nil, sort: MemoryBrowseSort = .recent) {
        self.text = text
        self.kind = kind
        self.status = status
        self.sort = sort
    }

    /// The text as matched: trimmed and lowercased.
    public var needle: String { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    public var isNarrowing: Bool { !needle.isEmpty || kind != nil || status != nil }
}

/// How groups are ordered within a section (rows follow: newest first, or
/// by title for `.title`).
public enum MemoryBrowseSort: String, CaseIterable, Hashable, Sendable {
    case recent, title, size
}

/// A top-level part of the browse view. A segregated domain is its own
/// section and never shares a group with the rest (§ 7); cold folders are
/// another, loaded only when opened.
public enum MemoryBrowseSection: Hashable, Sendable, Identifiable {
    case main
    case domain(String)
    case cold

    public var id: String {
        switch self {
        case .main: "main"
        case let .domain(name): "domain:" + name
        case .cold: "cold"
        }
    }

    fileprivate var order: Int {
        switch self {
        case .main: 0
        case .domain: 1
        case .cold: 2
        }
    }
}

public struct MemoryBrowseGroupID: Hashable, Sendable {
    public let section: MemoryBrowseSection
    /// A hub's vault path, a folder path in the cold section, or
    /// `MemoryBrowseGroupID.unfiledKey`.
    public let key: String

    public static let unfiledKey = "~unfiled"

    public init(section: MemoryBrowseSection, key: String) {
        self.section = section
        self.key = key
    }
}

/// One group's heading line.
public struct MemoryBrowseGroup: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// Notes filed under a hub; the hub itself is the group's first row.
        case hub
        /// Notes that name no hub of their section.
        case unfiled
        /// A folder of the cold section.
        case folder
    }

    public let id: MemoryBrowseGroupID
    public let kind: Kind
    public let title: String
    /// What the hub stands for, from its scope: `project`, `host`,
    /// `service`, `harness`, or `user` for the user hub. `nil` otherwise.
    public let hubKind: String?
    /// The hub's handle, to open it in the preview.
    public let hubHandle: String?
    /// Rows the filter keeps (the hub included).
    public let shown: Int
    /// Rows in the group without a filter.
    public let total: Int
    /// The newest `updated` among the rows the filter keeps.
    public let latestUpdated: Date?
}

public struct MemoryBrowseSectionSummary: Identifiable, Hashable, Sendable {
    public let section: MemoryBrowseSection
    public let groups: [MemoryBrowseGroup]
    public let shown: Int
    public let total: Int
    /// `false` for the cold section until it is opened: `total` is then a
    /// count from the index and `groups` is empty.
    public let isLoaded: Bool

    public var id: String { section.id }
}

/// Identifies the index state a browse answer was computed from.
public struct MemoryBrowseRevision: Hashable, Sendable {
    public let epoch: UInt64
    public let revision: UInt64
    /// Staleness of a volatile note moves with the day, not the index.
    public let day: String
}

public struct MemoryBrowseSummary: Equatable, Sendable {
    public let revision: MemoryBrowseRevision
    public let filter: MemoryBrowseFilter
    public let sections: [MemoryBrowseSectionSummary]

    public var shown: Int { sections.reduce(0) { $0 + $1.shown } }
    public var total: Int { sections.reduce(0) { $0 + $1.total } }
}

/// One note as a one-line row.
public struct MemoryBrowseRow: Identifiable, Hashable, Sendable {
    /// The vault path: unique.
    public let id: String
    /// What `memory.read` and the preview take.
    public let handle: String
    public let title: String
    public let kind: String?
    public let status: MemoryNoteStatus
    public let scope: String
    public let isHub: Bool
    public let pinned: Bool
    /// The § 6 trust tag, as agents see it.
    public let trust: String
    public let stale: Bool
    public let volatility: MemoryVolatility?
    public let sourceVerified: Bool
    public let updated: Date?
    public let characterCount: Int
    public let link: String
}

public struct MemoryBrowsePage: Hashable, Sendable {
    public let group: MemoryBrowseGroupID
    public let rows: [MemoryBrowseRow]
    /// Rows the filter keeps in the group; `rows` is its first `limit`.
    public let total: Int
    public var hasMore: Bool { rows.count < total }
}

/// The browse view of a set of records: rows grouped once, searchable keys
/// precomputed. Pure, so it is tested without an engine.
struct MemoryBrowseCatalog: Sendable {
    struct Entry: Sendable {
        let row: MemoryBrowseRow
        let group: MemoryBrowseGroupID
        let searchKey: String
        let titleKey: String
    }

    struct GroupInfo: Sendable {
        let id: MemoryBrowseGroupID
        let kind: MemoryBrowseGroup.Kind
        let title: String
        let hubKind: String?
        let hubHandle: String?
        /// The hub's title and file name, lowercased: a match opens the group.
        let hubSearchKey: String?
        let entries: [Int]
    }

    let entries: [Entry]
    let groups: [MemoryBrowseGroupID: GroupInfo]
    let sections: [MemoryBrowseSection]

    /// Notes of `.normal` and `.segregated` folders are grouped by hub
    /// within their section; `.cold` notes by folder. `.system` never.
    static func build(records: [MemoryNoteRecord], clock: MemoryClock, link: (String) -> String) -> MemoryBrowseCatalog {
        func section(of record: MemoryNoteRecord) -> MemoryBrowseSection? {
            switch record.folderClass {
            case .normal: .main
            case .segregated: record.domain.map(MemoryBrowseSection.domain) ?? .main
            case .cold: .cold
            case .system: nil
            }
        }
        // Hubs by link key, per section: a note is filed only under a hub of
        // its own section, so no group crosses a domain boundary.
        var hubs: [MemoryBrowseSection: [String: MemoryNoteRecord]] = [:]
        for record in records where record.isHub && record.folderClass != .cold {
            guard let section = section(of: record) else { continue }
            let key = MemoryMarkdown.linkKey(record.basename)
            if let existing = hubs[section]?[key], existing.path < record.path { continue }
            hubs[section, default: [:]][key] = record
        }

        var entries: [Entry] = []
        entries.reserveCapacity(records.count)
        var members: [MemoryBrowseGroupID: [Int]] = [:]
        var infos: [MemoryBrowseGroupID: (kind: MemoryBrowseGroup.Kind, title: String, hubKind: String?, hubHandle: String?, hubKey: String?)] = [:]

        for record in records {
            guard let section = section(of: record) else { continue }
            let groupID: MemoryBrowseGroupID
            if section == .cold {
                let folder = (record.path as NSString).deletingLastPathComponent
                groupID = MemoryBrowseGroupID(section: .cold, key: folder.isEmpty ? "/" : folder)
                if infos[groupID] == nil { infos[groupID] = (.folder, groupID.key, nil, nil, nil) }
            } else if record.isHub, hubs[section]?[MemoryMarkdown.linkKey(record.basename)]?.path == record.path {
                groupID = MemoryBrowseGroupID(section: section, key: record.path)
            } else {
                let table = hubs[section] ?? [:]
                let candidates = [record.scopeValue.slug].compactMap { $0 } + record.entityKeys
                let hub = candidates.lazy.compactMap { table[MemoryMarkdown.linkKey($0)] }.first
                groupID = MemoryBrowseGroupID(section: section, key: hub?.path ?? MemoryBrowseGroupID.unfiledKey)
                if hub == nil, infos[groupID] == nil { infos[groupID] = (.unfiled, "", nil, nil, nil) }
            }
            let trust = MemoryFormatting.trust(for: record, clock: clock)
            let row = MemoryBrowseRow(
                id: record.path, handle: record.handle, title: record.title, kind: record.kind,
                status: record.statusValue, scope: record.scope, isHub: record.isHub, pinned: record.pinned,
                trust: trust.tag, stale: trust.stale,
                volatility: record.volatility.flatMap(MemoryVolatility.init(rawValue:)),
                sourceVerified: record.source == MemorySource.verified.rawValue,
                updated: clock.parse(record.updated) ?? clock.parse(record.created),
                characterCount: record.characterCount, link: link(record.path)
            )
            let titleKey = record.title.lowercased()
            entries.append(Entry(
                row: row, group: groupID,
                searchKey: titleKey + "\n" + record.scope.lowercased() + "\n" + record.basename.lowercased(),
                titleKey: titleKey
            ))
            members[groupID, default: []].append(entries.count - 1)
        }
        // Hub groups take their heading from the hub record.
        for (section, table) in hubs {
            for hub in table.values {
                let id = MemoryBrowseGroupID(section: section, key: hub.path)
                guard members[id] != nil else { continue }
                let hubKind = hub.scopeValue.prefix?.rawValue ?? (hub.isUserHub ? "user" : nil)
                infos[id] = (.hub, hub.title, hubKind, hub.handle,
                             hub.title.lowercased() + "\n" + hub.basename.lowercased())
            }
        }
        var groups: [MemoryBrowseGroupID: GroupInfo] = [:]
        for (id, indices) in members {
            guard let info = infos[id] else { continue }
            groups[id] = GroupInfo(
                id: id, kind: info.kind, title: info.title, hubKind: info.hubKind,
                hubHandle: info.hubHandle, hubSearchKey: info.hubKey, entries: indices
            )
        }
        let sections = Set(groups.keys.map(\.section)).sorted {
            ($0.order, $0.id) < ($1.order, $1.id)
        }
        return MemoryBrowseCatalog(entries: entries, groups: groups, sections: sections)
    }

    /// Every group's matching rows, already in row order.
    func filtered(_ filter: MemoryBrowseFilter) -> [MemoryBrowseGroupID: [Int]] {
        let needle = filter.needle
        var result: [MemoryBrowseGroupID: [Int]] = [:]
        for (id, group) in groups {
            let groupMatches = !needle.isEmpty && (group.hubSearchKey?.contains(needle) ?? false)
            var kept: [Int] = []
            for index in group.entries {
                let entry = entries[index]
                if let kind = filter.kind, entry.row.kind != kind.rawValue { continue }
                if let status = filter.status, entry.row.status != status { continue }
                if !needle.isEmpty, !groupMatches, !entry.searchKey.contains(needle) { continue }
                kept.append(index)
            }
            guard !kept.isEmpty else { continue }
            result[id] = sortRows(kept, sort: filter.sort)
        }
        return result
    }

    private func sortRows(_ indices: [Int], sort: MemoryBrowseSort) -> [Int] {
        indices.sorted { lhs, rhs in
            let a = entries[lhs].row, b = entries[rhs].row
            if a.isHub != b.isHub { return a.isHub }
            switch sort {
            case .title:
                if entries[lhs].titleKey != entries[rhs].titleKey { return entries[lhs].titleKey < entries[rhs].titleKey }
            case .recent, .size:
                let da = a.updated ?? .distantPast, db = b.updated ?? .distantPast
                if da != db { return da > db }
            }
            return a.id < b.id
        }
    }

    /// The headings of `section` for `filter`, given `filtered(filter)`.
    func summary(
        of section: MemoryBrowseSection,
        filter: MemoryBrowseFilter,
        matches: [MemoryBrowseGroupID: [Int]]
    ) -> MemoryBrowseSectionSummary {
        var groupsOut: [MemoryBrowseGroup] = []
        var total = 0
        for group in groups.values where group.id.section == section {
            total += group.entries.count
            guard let kept = matches[group.id] else { continue }
            let latest = kept.lazy.compactMap { self.entries[$0].row.updated }.max()
            groupsOut.append(MemoryBrowseGroup(
                id: group.id, kind: group.kind, title: group.title, hubKind: group.hubKind,
                hubHandle: group.hubHandle, shown: kept.count, total: group.entries.count, latestUpdated: latest
            ))
        }
        groupsOut.sort { a, b in
            // Unfiled closes its section whatever the order.
            if (a.kind == .unfiled) != (b.kind == .unfiled) { return b.kind == .unfiled }
            switch filter.sort {
            case .recent:
                let da = a.latestUpdated ?? .distantPast, db = b.latestUpdated ?? .distantPast
                if da != db { return da > db }
            case .size:
                if a.shown != b.shown { return a.shown > b.shown }
            case .title:
                break
            }
            let order = a.title.localizedStandardCompare(b.title)
            if order != .orderedSame { return order == .orderedAscending }
            return a.id.key < b.id.key
        }
        return MemoryBrowseSectionSummary(
            section: section, groups: groupsOut,
            shown: groupsOut.reduce(0) { $0 + $1.shown }, total: total, isLoaded: true
        )
    }
}

/// What the engine keeps between browse calls: the catalogs for the
/// current index revision and the last filter's matches.
struct MemoryBrowseCache {
    var live: (revision: MemoryBrowseRevision, catalog: MemoryBrowseCatalog)?
    var cold: (revision: MemoryBrowseRevision, catalog: MemoryBrowseCatalog)?
    var liveMatches: (revision: MemoryBrowseRevision, filter: MemoryBrowseFilter, matches: [MemoryBrowseGroupID: [Int]])?
    var coldMatches: (revision: MemoryBrowseRevision, filter: MemoryBrowseFilter, matches: [MemoryBrowseGroupID: [Int]])?
}

extension MemoryEngine {
    // MARK: Workbench browse

    /// Default rows per group page.
    public static let browsePageSize = 150

    var browseRevision: MemoryBrowseRevision {
        MemoryBrowseRevision(epoch: indexEpoch, revision: index.revision, day: clock.day())
    }

    private func liveCatalog(_ revision: MemoryBrowseRevision) -> MemoryBrowseCatalog {
        if let cached = browseCache.live, cached.revision == revision { return cached.catalog }
        let catalog = MemoryBrowseCatalog.build(
            records: index.records(classes: [.normal, .segregated]), clock: clock, link: link
        )
        browseCache.live = (revision, catalog)
        return catalog
    }

    private func coldCatalog(_ revision: MemoryBrowseRevision) -> MemoryBrowseCatalog {
        if let cached = browseCache.cold, cached.revision == revision { return cached.catalog }
        let catalog = MemoryBrowseCatalog.build(records: index.records(classes: [.cold]), clock: clock, link: link)
        browseCache.cold = (revision, catalog)
        return catalog
    }

    private func matches(cold: Bool, filter: MemoryBrowseFilter, revision: MemoryBrowseRevision) -> (MemoryBrowseCatalog, [MemoryBrowseGroupID: [Int]]) {
        if cold {
            let catalog = coldCatalog(revision)
            if let cached = browseCache.coldMatches, cached.revision == revision, cached.filter == filter {
                return (catalog, cached.matches)
            }
            let found = catalog.filtered(filter)
            browseCache.coldMatches = (revision, filter, found)
            return (catalog, found)
        }
        let catalog = liveCatalog(revision)
        if let cached = browseCache.liveMatches, cached.revision == revision, cached.filter == filter {
            return (catalog, cached.matches)
        }
        let found = catalog.filtered(filter)
        browseCache.liveMatches = (revision, filter, found)
        return (catalog, found)
    }

    /// Every section's group headings for `filter`. The cold section is
    /// catalogued only with `includeCold`; otherwise it is a count from the
    /// index (and absent when the vault has no cold notes).
    public func browseSummary(filter: MemoryBrowseFilter, includeCold: Bool) -> MemoryBrowseSummary {
        let revision = browseRevision
        let (live, liveFound) = matches(cold: false, filter: filter, revision: revision)
        var sections = live.sections.map { live.summary(of: $0, filter: filter, matches: liveFound) }
        if includeCold {
            let (cold, coldFound) = matches(cold: true, filter: filter, revision: revision)
            if cold.sections.contains(.cold) {
                sections.append(cold.summary(of: .cold, filter: filter, matches: coldFound))
            }
        } else {
            let count = index.noteCount(classes: [.cold])
            if count > 0 {
                sections.append(MemoryBrowseSectionSummary(section: .cold, groups: [], shown: 0, total: count, isLoaded: false))
            }
        }
        return MemoryBrowseSummary(revision: revision, filter: filter, sections: sections)
    }

    /// The first `limit` matching rows of each group asked for (one call for
    /// every expanded group). A group that no longer matches comes back
    /// empty.
    public func browseRows(_ limits: [MemoryBrowseGroupID: Int], filter: MemoryBrowseFilter) -> [MemoryBrowseGroupID: MemoryBrowsePage] {
        let revision = browseRevision
        var result: [MemoryBrowseGroupID: MemoryBrowsePage] = [:]
        for cold in [false, true] {
            let wanted = limits.filter { ($0.key.section == .cold) == cold }
            guard !wanted.isEmpty else { continue }
            let (catalog, found) = matches(cold: cold, filter: filter, revision: revision)
            for (id, limit) in wanted {
                let kept = found[id] ?? []
                result[id] = MemoryBrowsePage(
                    group: id,
                    rows: kept.prefix(max(0, limit)).map { catalog.entries[$0].row },
                    total: kept.count
                )
            }
        }
        return result
    }
}
