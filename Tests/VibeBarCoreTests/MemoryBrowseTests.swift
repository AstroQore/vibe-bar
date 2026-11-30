import Foundation
import XCTest
@testable import VibeBarCore

/// The Workbench's browse read API: grouping by hub within a section, the
/// segregated domain kept apart, cold folders only on request, filters,
/// paging, the per-revision cache — and its cost on a vault larger than
/// the one it is designed for.
final class MemoryBrowseTests: XCTestCase {
    private func hub(_ vault: MemoryTestVault, _ path: String, id: Int, title: String, scope: String) throws {
        try vault.write(path, MemoryTestVault.note(
            id: MemoryTestVault.ulid(id), title: title, kind: "hub", scope: scope, body: "# \(title)\n"
        ))
    }

    private func note(
        _ vault: MemoryTestVault, _ path: String, id: Int, title: String, kind: String = "fact",
        status: String = "active", scope: String = "global", entities: [String] = [], updated: String? = nil
    ) throws {
        var extra: [String] = []
        if status == "superseded" { extra.append("superseded_by: [\"x\"]") }
        var text = MemoryTestVault.note(
            id: MemoryTestVault.ulid(id), title: title, kind: kind, status: status, scope: scope,
            entities: entities, extra: extra, body: "Body of \(title).\n"
        )
        if let updated {
            text = text.replacingOccurrences(of: "updated: 2026-11-01T09:00:00+08:00", with: "updated: \(updated)")
        }
        try vault.write(path, text)
    }

    private func smallVault() throws -> MemoryTestVault {
        let vault = try MemoryTestVault()
        try hub(vault, "hubs/demo-app.md", id: 1, title: "Demo App", scope: "project:demo-app")
        try hub(vault, "hubs/build-host.md", id: 2, title: "Build Host", scope: "host:build-host")
        try note(vault, "notes/2026/a.md", id: 10, title: "Release checklist", kind: "runbook",
                 scope: "project:demo-app", entities: ["demo-app"], updated: "2026-11-20T09:00:00+08:00")
        try note(vault, "notes/2026/b.md", id: 11, title: "Cache decision", kind: "decision",
                 status: "candidate", scope: "global", entities: ["demo-app"])
        try note(vault, "notes/2026/c.md", id: 12, title: "Disk layout", scope: "host:build-host")
        try note(vault, "notes/2026/d.md", id: 13, title: "Loose fact", scope: "global")
        try note(vault, "notes/2026/e.md", id: 14, title: "Old plan", kind: "decision", status: "superseded",
                 scope: "project:demo-app")
        try hub(vault, "company/hubs/widget.md", id: 20, title: "Widget", scope: "project:widget")
        try note(vault, "company/notes/w1.md", id: 21, title: "Widget fact", scope: "project:widget")
        // Names a hub outside its domain: it must not be filed there.
        try note(vault, "company/notes/w2.md", id: 22, title: "Cross note", scope: "company", entities: ["demo-app"])
        try note(vault, "archive/2025/old-a.md", id: 30, title: "Archived thing", scope: "global")
        try note(vault, "archive/2025/old-b.md", id: 31, title: "Archived other", scope: "global")
        return vault
    }

    func testGroupsByHubKeepsDomainApartAndColdUnloaded() async throws {
        let vault = try smallVault()
        let engine = try vault.engine()
        await engine.reconcile()

        let summary = await engine.browseSummary(filter: MemoryBrowseFilter(), includeCold: false)
        XCTAssertEqual(summary.sections.map(\.section), [.main, .domain("company"), .cold])

        let main = try XCTUnwrap(summary.sections.first)
        let demo = try XCTUnwrap(main.groups.first { $0.title == "Demo App" })
        XCTAssertEqual(demo.kind, .hub)
        XCTAssertEqual(demo.hubKind, "project")
        XCTAssertEqual(demo.shown, 4, "the hub, the scoped note, the linked note and the superseded one")
        let host = try XCTUnwrap(main.groups.first { $0.title == "Build Host" })
        XCTAssertEqual(host.hubKind, "host")
        XCTAssertEqual(host.shown, 2)
        XCTAssertEqual(main.groups.last?.kind, .unfiled, "Unfiled closes the section")
        XCTAssertEqual(main.groups.last?.shown, 1)
        XCTAssertEqual(main.total, 7)

        let company = summary.sections[1]
        XCTAssertEqual(company.total, 3)
        XCTAssertEqual(company.groups.first { $0.title == "Widget" }?.shown, 2)
        XCTAssertEqual(company.groups.first { $0.kind == .unfiled }?.shown, 1,
                       "a domain note naming an outside hub stays unfiled in its domain")

        let cold = summary.sections[2]
        XCTAssertFalse(cold.isLoaded)
        XCTAssertEqual(cold.total, 2)
        XCTAssertTrue(cold.groups.isEmpty)

        let withCold = await engine.browseSummary(filter: MemoryBrowseFilter(), includeCold: true)
        let loaded = try XCTUnwrap(withCold.sections.last)
        XCTAssertTrue(loaded.isLoaded)
        XCTAssertEqual(loaded.groups.map(\.id.key), ["archive/2025"])
        XCTAssertEqual(loaded.groups.first?.kind, .folder)

        // Rows: hub first, then newest first.
        let pages = await engine.browseRows([demo.id: 10], filter: MemoryBrowseFilter())
        let rows = try XCTUnwrap(pages[demo.id]).rows
        XCTAssertTrue(rows.first?.isHub ?? false)
        XCTAssertEqual(rows.dropFirst().first?.title, "Release checklist")
        XCTAssertEqual(rows.first { $0.title == "Old plan" }?.status, .superseded)
        XCTAssertTrue(rows.allSatisfy { $0.link.hasPrefix("obsidian://open?vault=") })
    }

    func testFiltersNarrowCountsAndAHubTitleOpensItsGroup() async throws {
        let vault = try smallVault()
        let engine = try vault.engine()
        await engine.reconcile()

        let byHub = await engine.browseSummary(filter: MemoryBrowseFilter(text: "demo app"), includeCold: false)
        let main = try XCTUnwrap(byHub.sections.first { $0.section == .main })
        XCTAssertEqual(main.groups.map(\.title), ["Demo App"])
        XCTAssertEqual(main.groups.first?.shown, 4)
        XCTAssertEqual(main.groups.first?.total, 4)

        let byScope = await engine.browseSummary(filter: MemoryBrowseFilter(text: "host:build"), includeCold: false)
        XCTAssertEqual(byScope.shown, 2)

        let candidates = await engine.browseSummary(filter: MemoryBrowseFilter(status: .candidate), includeCold: false)
        XCTAssertEqual(candidates.shown, 1)
        XCTAssertEqual(candidates.sections.first?.groups.first?.title, "Demo App")

        let decisions = await engine.browseSummary(filter: MemoryBrowseFilter(kind: .decision), includeCold: false)
        XCTAssertEqual(decisions.shown, 2)

        let none = await engine.browseSummary(filter: MemoryBrowseFilter(text: "zzz-nothing"), includeCold: true)
        XCTAssertEqual(none.shown, 0)
        XCTAssertTrue(none.sections.allSatisfy { $0.groups.isEmpty })
    }

    func testCacheFollowsTheIndexRevision() async throws {
        let vault = try smallVault()
        let engine = try vault.engine()
        await engine.reconcile()
        let before = await engine.browseSummary(filter: MemoryBrowseFilter(), includeCold: false)
        let again = await engine.browseSummary(filter: MemoryBrowseFilter(), includeCold: false)
        XCTAssertEqual(before, again)

        try note(vault, "notes/2026/f.md", id: 15, title: "New demo note", scope: "project:demo-app")
        await engine.reconcile()
        let after = await engine.browseSummary(filter: MemoryBrowseFilter(), includeCold: false)
        XCTAssertNotEqual(before.revision, after.revision)
        XCTAssertEqual(after.sections.first?.groups.first { $0.title == "Demo App" }?.shown, 5)

        await engine.rebuildIndex()
        let rebuilt = await engine.browseSummary(filter: MemoryBrowseFilter(), includeCold: false)
        XCTAssertNotEqual(after.revision.epoch, rebuilt.revision.epoch)
        XCTAssertEqual(rebuilt.sections.first?.total, after.sections.first?.total)
    }

    /// 3,000 notes: 100 hubs and 1,300 notes outside every domain, a domain
    /// of 20 hubs and 280 notes, and 1,300 cold notes. The first summary
    /// (which builds the catalog), a filtered summary and one group page
    /// stay within budgets that keep the page's first paint instant.
    func testSyntheticThreeThousandNoteVaultStaysWithinBudget() async throws {
        let vault = try MemoryTestVault()
        var id = 1_000
        func next() -> Int { id += 1; return id }
        let kinds = ["fact", "decision", "runbook", "incident", "reference", "workstream", "preference", "capability"]
        for h in 0..<100 {
            let prefix = ["project", "host", "service", "harness"][h % 4]
            try hub(vault, "hubs/hub-\(h).md", id: next(), title: "Hub \(h)", scope: "\(prefix):hub-\(h)")
        }
        for n in 0..<1_300 {
            let h = n % 110 // a tenth of them name no hub that exists
            try note(vault, "notes/2026/n-\(n).md", id: next(), title: "Note \(n) about topic \(n % 37)",
                     kind: kinds[n % kinds.count], status: n % 17 == 0 ? "candidate" : "active",
                     scope: h < 100 ? "project:hub-\(h)" : "global",
                     updated: String(format: "2026-%02d-%02dT09:00:00+08:00", 1 + n % 11, 1 + n % 28))
        }
        for h in 0..<20 {
            try hub(vault, "company/hubs/domain-hub-\(h).md", id: next(), title: "Domain hub \(h)", scope: "project:domain-hub-\(h)")
        }
        for n in 0..<280 {
            try note(vault, "company/notes/c-\(n).md", id: next(), title: "Domain note \(n)",
                     scope: "project:domain-hub-\(n % 20)")
        }
        for n in 0..<1_300 {
            try note(vault, "archive/folder-\(n % 12)/a-\(n).md", id: next(), title: "Cold note \(n)")
        }
        let engine = try vault.engine(batchSize: 256)
        let indexed = await engine.reconcile()
        XCTAssertEqual(indexed.parsed, 3_000)

        let clock = ContinuousClock()
        var summary: MemoryBrowseSummary?
        let first = await clock.measure {
            summary = await engine.browseSummary(filter: MemoryBrowseFilter(), includeCold: false)
        }
        let main = try XCTUnwrap(summary?.sections.first)
        XCTAssertEqual(main.groups.count, 101, "100 hubs and Unfiled")
        XCTAssertEqual(summary?.total, 3_000)

        let cached = await clock.measure {
            _ = await engine.browseSummary(filter: MemoryBrowseFilter(), includeCold: false)
        }
        let filtered = await clock.measure {
            summary = await engine.browseSummary(filter: MemoryBrowseFilter(text: "topic 3", kind: .fact), includeCold: false)
        }
        XCTAssertGreaterThan(summary?.shown ?? 0, 0)

        let unfiled = try XCTUnwrap(main.groups.last)
        XCTAssertEqual(unfiled.kind, .unfiled)
        var page: MemoryBrowsePage?
        let pageTime = await clock.measure {
            page = await engine.browseRows([unfiled.id: MemoryEngine.browsePageSize], filter: MemoryBrowseFilter())[unfiled.id]
        }
        XCTAssertEqual(page?.rows.count, min(MemoryEngine.browsePageSize, unfiled.shown))

        let cold = await clock.measure {
            summary = await engine.browseSummary(filter: MemoryBrowseFilter(), includeCold: true)
        }
        XCTAssertEqual(summary?.sections.last?.groups.count, 12)

        func ms(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
        }
        print(String(
            format: "MemoryBrowse 3000 notes: first summary %.1f ms, cached %.2f ms, filtered %.2f ms, page %.2f ms, cold open %.1f ms",
            ms(first), ms(cached), ms(filtered), ms(pageTime), ms(cold)
        ))
        // Debug builds, shared CI machines: generous ceilings, an order of
        // magnitude above what a release build takes.
        XCTAssertLessThan(ms(first), 1_500)
        XCTAssertLessThan(ms(cached), 100)
        XCTAssertLessThan(ms(filtered), 250)
        XCTAssertLessThan(ms(pageTime), 50)
        XCTAssertLessThan(ms(cold), 1_500)
    }

    // MARK: Outline (open groups, pages, requests)

    private func group(_ key: String, section: MemoryBrowseSection = .main) -> MemoryBrowseGroupID {
        MemoryBrowseGroupID(section: section, key: key)
    }

    private func summary(_ keys: [String], filter: MemoryBrowseFilter = MemoryBrowseFilter(), revision: UInt64 = 1) -> MemoryBrowseSummary {
        let groups = keys.map { key in
            MemoryBrowseGroup(id: group(key), kind: .hub, title: key, hubKind: nil, hubHandle: nil, shown: 1, total: 1, latestUpdated: nil)
        }
        return MemoryBrowseSummary(
            revision: MemoryBrowseRevision(epoch: 0, revision: revision, day: "2026-11-30"),
            filter: filter,
            sections: [MemoryBrowseSectionSummary(section: .main, groups: groups, shown: groups.count, total: groups.count, isLoaded: true)]
        )
    }

    private func page(_ id: MemoryBrowseGroupID, rows: Int, total: Int? = nil) -> MemoryBrowsePage {
        let made = (0..<rows).map { n in
            MemoryBrowseRow(
                id: "\(id.key)/\(n).md", handle: "\(id.key)-\(n)", title: "\(n)", kind: "fact", status: .active,
                scope: "global", isHub: false, pinned: false, trust: "[verified]", stale: false, volatility: nil,
                sourceVerified: true, updated: nil, characterCount: 10, link: "obsidian://open"
            )
        }
        return MemoryBrowsePage(group: id, rows: made, total: total ?? rows)
    }

    /// The reviewed race: a group opened while a summary is in flight keeps
    /// its rows (or gets a request) when that summary lands.
    func testGroupOpenedDuringASummaryIsNeitherDroppedNorStranded() {
        var outline = MemoryBrowseOutline(pageSize: 10)
        let a = group("a"), b = group("b")
        XCTAssertTrue(outline.applySummary(summary(["a", "b"]), autoExpand: []).isEmpty)

        // A summary refresh starts; meanwhile the user opens `a`, whose rows land first.
        let opened = outline.toggle(a)
        XCTAssertEqual(opened.map(\.group), [a])
        XCTAssertTrue(outline.accept(page(a, rows: 3), for: opened[0]))

        // The refresh lands: `a` keeps its rows and is asked again; nothing is stranded.
        let again = outline.applySummary(summary(["a", "b"], revision: 2), autoExpand: [])
        XCTAssertEqual(again.map(\.group), [a])
        XCTAssertEqual(outline.pages[a]?.rows.count, 3)
        XCTAssertTrue(outline.stranded.isEmpty)

        // Opened while the refresh was in flight and before it published:
        // the refresh's adoption asks for it.
        _ = outline.toggle(b)
        let refreshed = outline.applySummary(summary(["a", "b"], revision: 3), autoExpand: [])
        XCTAssertEqual(Set(refreshed.map(\.group)), [a, b])
        XCTAssertTrue(outline.stranded.isEmpty)
    }

    func testOnlyTheLatestRequestForAGroupPublishes() {
        var outline = MemoryBrowseOutline(pageSize: 10)
        let a = group("a")
        _ = outline.applySummary(summary(["a"]), autoExpand: [])
        let first = outline.toggle(a)[0]
        let more = outline.showMore(a)[0]
        XCTAssertEqual(more.limit, 20)
        // The newer, larger page lands first; the older one is refused after it.
        XCTAssertTrue(outline.accept(page(a, rows: 20, total: 25), for: more))
        XCTAssertFalse(outline.accept(page(a, rows: 10, total: 25), for: first))
        XCTAssertEqual(outline.pages[a]?.rows.count, 20)
        // And the other order: the older answer is refused while the newer is pending.
        let next = outline.showMore(a)[0]
        XCTAssertFalse(outline.accept(page(a, rows: 10), for: first))
        XCTAssertTrue(outline.accept(page(a, rows: 25, total: 25), for: next))
    }

    func testAnswersForAnOldFilterOrAClosedGroupAreRefused() {
        var outline = MemoryBrowseOutline(pageSize: 10)
        let a = group("a")
        _ = outline.applySummary(summary(["a"]), autoExpand: [])
        let request = outline.toggle(a)[0]
        outline.setFilter(MemoryBrowseFilter(text: "x"))
        XCTAssertFalse(outline.accept(page(a, rows: 1), for: request))
        // The old filter's summary is ignored; the new one asks again.
        XCTAssertTrue(outline.applySummary(summary(["a"]), autoExpand: []).isEmpty)
        let renewed = outline.applySummary(summary(["a"], filter: MemoryBrowseFilter(text: "x")), autoExpand: [])
        XCTAssertEqual(renewed.first?.filter.text, "x")

        _ = outline.toggle(a) // closed
        XCTAssertFalse(outline.accept(page(a, rows: 1), for: renewed[0]))
        XCTAssertNil(outline.pages[a])
    }

    func testAutoExpansionAndVanishedGroups() {
        var outline = MemoryBrowseOutline(pageSize: 10)
        let a = group("a"), b = group("b")
        let requests = outline.applySummary(summary(["a", "b"]), autoExpand: [a, group("gone")])
        XCTAssertEqual(requests.map(\.group), [a])
        XCTAssertTrue(outline.isOpen(a))
        XCTAssertTrue(outline.accept(page(a, rows: 2), for: requests[0]))
        // `a` leaves the summary: its rows go, nothing is asked for it.
        _ = outline.toggle(b)
        let next = outline.applySummary(summary(["b"]), autoExpand: [])
        XCTAssertEqual(next.map(\.group), [b])
        XCTAssertNil(outline.pages[a])
        // A request that will never answer is forgotten, and the next summary repairs it.
        outline.abandon(next[0])
        XCTAssertEqual(outline.stranded, [b])
        XCTAssertEqual(outline.applySummary(summary(["b"], revision: 9), autoExpand: []).map(\.group), [b])
        XCTAssertTrue(outline.stranded.isEmpty)
    }

    /// A group opened before any summary is asked for by the first one.
    func testAGroupOpenedBeforeTheFirstSummaryIsAskedForByIt() {
        var outline = MemoryBrowseOutline(pageSize: 10)
        let a = group("a")
        XCTAssertTrue(outline.toggle(a).isEmpty)
        XCTAssertEqual(outline.applySummary(summary(["a"]), autoExpand: []).map(\.group), [a])
    }

    /// A group the user closed stays closed under the same filter text,
    /// whatever else moves; new text forgets it.
    func testAUserCollapseSurvivesSummariesUntilTheTextChanges() {
        let text = MemoryBrowseFilter(text: "cache")
        var outline = MemoryBrowseOutline(filter: text, pageSize: 10)
        let a = group("a"), b = group("b")
        let first = outline.applySummary(summary(["a", "b"], filter: text), autoExpand: [a, b])
        XCTAssertEqual(Set(first.map(\.group)), [a, b])
        _ = outline.toggle(a) // the user closes it

        // An index refresh, and a sort / kind change under the same text.
        let refreshed = outline.applySummary(summary(["a", "b"], filter: text, revision: 2), autoExpand: [a, b])
        XCTAssertFalse(outline.isOpen(a))
        XCTAssertEqual(refreshed.map(\.group), [b])
        var sorted = text
        sorted.sort = .title
        sorted.kind = .fact
        outline.setFilter(sorted)
        _ = outline.applySummary(summary(["a", "b"], filter: sorted), autoExpand: [a, b])
        XCTAssertFalse(outline.isOpen(a))
        XCTAssertTrue(outline.isOpen(b))

        // New text: the collapse is forgotten.
        let other = MemoryBrowseFilter(text: "cach", sort: .title)
        outline.setFilter(other)
        _ = outline.applySummary(summary(["a", "b"], filter: other), autoExpand: [a, b])
        XCTAssertTrue(outline.isOpen(a))
        XCTAssertTrue(outline.collapsedByUser.isEmpty)
    }

    /// Rows of another filter never show in a group opened again.
    func testAReopenedGroupShowsNoRowsFromAnotherFilter() {
        var outline = MemoryBrowseOutline(pageSize: 10)
        let a = group("a"), b = group("b")
        _ = outline.applySummary(summary(["a", "b"]), autoExpand: [])
        let request = outline.toggle(a)[0]
        XCTAssertTrue(outline.accept(page(a, rows: 10, total: 30), for: request))

        // An auto-opened group that the next summary no longer opens loses its rows.
        let text = MemoryBrowseFilter(text: "abc")
        outline.setFilter(text)
        let auto = outline.applySummary(summary(["a", "b"], filter: text), autoExpand: [b])
        let bRequest = auto.first { $0.group == b }!
        XCTAssertTrue(outline.accept(page(b, rows: 2), for: bRequest))
        let kind = MemoryBrowseFilter(text: "abd")
        outline.setFilter(kind)
        _ = outline.applySummary(summary(["a", "b"], filter: kind), autoExpand: [])
        XCTAssertFalse(outline.isOpen(b))
        XCTAssertNil(outline.pages[b])

        // Closed, the filter changes, reopened: loading, not the old rows.
        _ = outline.toggle(a)
        let sorted = MemoryBrowseFilter(text: "abd", sort: .size)
        outline.setFilter(sorted)
        _ = outline.applySummary(summary(["a", "b"], filter: sorted), autoExpand: [])
        let reopened = outline.toggle(a)
        XCTAssertNil(outline.pages[a])
        XCTAssertEqual(reopened.first?.filter, sorted)
        XCTAssertTrue(outline.stranded.isEmpty)
    }
}
