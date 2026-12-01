import XCTest
@testable import VibeBarCore

final class MemoryEngineTests: XCTestCase {
    private typealias V = MemoryTestVault

    private func populated() throws -> MemoryTestVault {
        let vault = try V()
        try vault.write("hubs/vibe-bar.md", V.note(
            id: V.ulid(1), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar",
            entities: ["vibe-bar"],
            body: "# Vibe Bar\n\n\(MemoryMarkdown.managedBlockBegin)\nold state\n\(MemoryMarkdown.managedBlockEnd)\n\nUser text.\n\n- [ ] ship the memory page\n"
        ))
        try vault.write("notes/2026/2026-11-01-home-a1b2.md", V.note(
            id: V.ulid(2), title: "Real home routing", scope: "project:vibe-bar", entities: ["vibe-bar"],
            body: "Every home path goes through RealHomeDirectory, never NSHomeDirectory.\n"
        ))
        try vault.write("notes/2026/2026-11-02-zh-c3d4.md", V.note(
            id: V.ulid(3), title: "中文笔记", body: "共享长期记忆的检索支持中文子串匹配。\n"
        ))
        try vault.write("notes/2026/2026-11-03-pinned-e5f6.md", V.note(
            id: V.ulid(4), title: "Pinned preference", kind: "preference", extra: ["pinned: true"],
            body: "Reply in Chinese; keep code and commits in English.\n"
        ))
        try vault.write("archive/old.md", V.note(id: V.ulid(5), title: "Old socket design", body: "The socket server once used TCP.\n"))
        try vault.write("company/notes/2026/secret-plan-0001.md", V.note(
            id: V.ulid(6), title: "Company socket plan", scope: "company", body: "Company socket server roadmap.\n"
        ))
        try vault.write("notes/2026/2026-11-04-socket-0002.md", V.note(
            id: V.ulid(7), title: "Socket server", scope: "project:vibe-bar", entities: ["vibe-bar"],
            body: "The MCP socket server listens on a Unix domain socket.\n"
        ))
        try vault.write(".obsidian/hidden.md", "socket socket socket")
        try vault.write("_system/BRIEF.md", "socket in the brief")
        return vault
    }

    func testIndexSkipsDotFoldersAndSystemAndFindsChineseSubstrings() async throws {
        let vault = try populated()
        let engine = try vault.engine()
        let report = await engine.reconcile()
        XCTAssertEqual(report.scanned, 7)
        XCTAssertEqual(report.parsed, 7)
        let chinese = await engine.search(MemorySearchRequest(query: "中文子串"))
        XCTAssertEqual(chinese.items.first?.id, V.ulid(3))
        let short = await engine.search(MemorySearchRequest(query: "中文"))
        XCTAssertEqual(short.items.map(\.id), [V.ulid(3)], "under three characters matches titles only")
        let none = await engine.search(MemorySearchRequest(query: "zz"))
        XCTAssertTrue(none.items.isEmpty)
        XCTAssertNotNil(none.notice)
    }

    func testIncrementalIndexTracksAddModifyDeleteRenameAndMatchesRebuild() async throws {
        let vault = try populated()
        let engine = try vault.engine()
        await engine.reconcile()
        let second = await engine.reconcile()
        XCTAssertEqual(second.parsed, 0, "unchanged files are not re-parsed")

        try vault.write("notes/2026/new.md", V.note(id: V.ulid(20), title: "Fresh", body: "brand new quokka fact\n"))
        try vault.write("notes/2026/2026-11-04-socket-0002.md", V.note(
            id: V.ulid(7), title: "Socket server", body: "The socket server now speaks narwhal protocol and more.\n"
        ))
        try FileManager.default.removeItem(at: vault.url("notes/2026/2026-11-02-zh-c3d4.md"))
        try FileManager.default.moveItem(at: vault.url("notes/2026/2026-11-03-pinned-e5f6.md"), to: vault.url("notes/2026/renamed.md"))
        let third = await engine.reconcile()
        XCTAssertEqual(third.parsed, 3)
        XCTAssertEqual(third.removed, 2)

        let quokka = await engine.search(MemorySearchRequest(query: "quokka"))
        XCTAssertEqual(quokka.items.first?.id, V.ulid(20))
        let narwhal = await engine.search(MemorySearchRequest(query: "narwhal"))
        XCTAssertEqual(narwhal.items.first?.id, V.ulid(7))
        let unix = await engine.search(MemorySearchRequest(query: "Unix domain"))
        XCTAssertTrue(unix.items.isEmpty)
        let gone = await engine.search(MemorySearchRequest(query: "中文子串"))
        XCTAssertTrue(gone.items.isEmpty)
        let renamed = await engine.search(MemorySearchRequest(query: "Reply in Chinese"))
        XCTAssertEqual(renamed.items.first?.path, "notes/2026/renamed.md")

        let incremental = await engine.records().map { $0.path + ($0.id ?? "") }.sorted()
        await engine.rebuildIndex()
        let rebuilt = await engine.records().map { $0.path + ($0.id ?? "") }.sorted()
        XCTAssertEqual(incremental, rebuilt)
    }

    func testColdFoldersNeedIncludeColdAndDomainsAreSearchedWithTags() async throws {
        let vault = try populated()
        let engine = try vault.engine()
        await engine.reconcile()
        // Without the archive fallback (the MCP tool's includeCold: false).
        let normal = await engine.search(MemorySearchRequest(query: "socket server", coldFallback: false))
        XCTAssertFalse(normal.items.contains { $0.path.hasPrefix("archive/") })
        let company = try XCTUnwrap(normal.items.first { $0.id == V.ulid(6) })
        XCTAssertTrue(company.trust.hasPrefix("[company · "), company.trust)
        XCTAssertTrue(normal.items.filter { $0.id != V.ulid(6) }.allSatisfy { !$0.trust.contains("company") })

        let cold = await engine.search(MemorySearchRequest(query: "socket server", includeCold: true))
        XCTAssertTrue(cold.items.contains { $0.path.hasPrefix("archive/") })
        let only = await engine.search(MemorySearchRequest(query: "socket server", scope: "company"))
        XCTAssertEqual(only.items.map(\.id), [V.ulid(6)])
        let excluded = await engine.search(MemorySearchRequest(query: "socket server", scope: "-company"))
        XCTAssertFalse(excluded.items.contains { $0.id == V.ulid(6) })
        let read = await engine.read(handle: V.ulid(6), section: nil)
        XCTAssertTrue(read?.trust.hasPrefix("[company") ?? false)
    }

    func testGraphExpansionAndCwdMapping() async throws {
        let vault = try populated()
        let engine = try vault.engine()
        await engine.reconcile()
        let result = await engine.search(MemorySearchRequest(query: "RealHomeDirectory"))
        XCTAssertEqual(result.items.first?.id, V.ulid(2))
        let hub = try XCTUnwrap(result.items.first { $0.id == V.ulid(1) })
        XCTAssertTrue(hub.flags.contains("graph"))
        XCTAssertEqual(hub.text, "old state")

        let mapped = await engine.projectHub(forWorkingDirectory: "/Users/example/Code/vibe-bar/.agents/worktrees/feature-x")
        XCTAssertEqual(mapped?.id, V.ulid(1))
        let context = await engine.context(cwd: "/Users/example/Code/vibe-bar", task: "socket server work")
        XCTAssertEqual(context.project, "vibe-bar")
        XCTAssertEqual(context.sections.map(\.title).first, "Preferences")
        XCTAssertTrue(context.sections.contains { $0.title == "Project" && $0.items.first?.text == "old state" })
        XCTAssertTrue(context.sections.flatMap(\.items).contains { $0.id == V.ulid(7) })
    }

    func testRankingRulesAndTrustTags() async throws {
        let vault = try V()
        let base = "zebra crossing guidance"
        try vault.write("notes/a.md", V.note(id: V.ulid(1), title: "A", body: "\(base) plain\n"))
        try vault.write("notes/b.md", V.note(id: V.ulid(2), title: "B", extra: ["pinned: true"], body: "\(base) pinned\n"))
        try vault.write("notes/c.md", V.note(id: V.ulid(3), title: "C", status: "candidate", body: "\(base) candidate\n"))
        try vault.write("notes/d.md", V.note(
            id: V.ulid(4), title: "D", extra: ["verified: 2026-09-01"], body: "\(base) volatile\n"
        ).replacingOccurrences(of: "volatility: stable", with: "volatility: volatile"))
        try vault.write("notes/e.md", V.note(
            id: V.ulid(5), title: "E", extra: ["verified: 2026-11-20"], body: "\(base) verified\n"
        ).replacingOccurrences(of: "source: user-stated", with: "source: verified"))
        let engine = try vault.engine()
        await engine.reconcile()
        let result = await engine.search(MemorySearchRequest(query: base))
        let order = result.items.map(\.id)
        XCTAssertEqual(order.first, V.ulid(2), "pinned goes up")
        XCTAssertEqual(order.last, V.ulid(3), "candidate goes down")
        let byID = Dictionary(uniqueKeysWithValues: result.items.map { ($0.id, $0) })
        XCTAssertEqual(byID[V.ulid(4)]?.trust, "[volatile · verified 2026-09-01 · re-check before relying on it]")
        XCTAssertTrue(byID[V.ulid(4)]?.flags.contains("stale") ?? false)
        XCTAssertEqual(byID[V.ulid(5)]?.trust, "[verified 2026-11-20]")
        XCTAssertEqual(byID[V.ulid(1)]?.trust, "[user-stated]")
        XCTAssertEqual(byID[V.ulid(3)]?.trust, "[candidate · user-stated]")
        XCTAssertEqual(byID[V.ulid(1)]?.link, "obsidian://open?vault=\(vault.vaultID)&file=notes%2Fa.md")
    }

    func testBudgetNeverCutsAChunk() async throws {
        let vault = try V()
        for n in 1...6 {
            try vault.write("notes/n\(n).md", V.note(
                id: V.ulid(n), title: "Note \(n)", body: "giraffe " + String(repeating: "lorem ipsum ", count: 40) + "\n"
            ))
        }
        let engine = try vault.engine()
        await engine.reconcile()
        let full = await engine.search(MemorySearchRequest(query: "giraffe", maxChars: 40_000))
        XCTAssertEqual(full.items.count, 6)
        let tight = await engine.search(MemorySearchRequest(query: "giraffe", maxChars: 1_200))
        XCTAssertLessThan(tight.items.count, 6)
        XCTAssertEqual(tight.omitted, 6 - tight.items.count)
        let originals = Dictionary(uniqueKeysWithValues: full.items.map { ($0.id, $0.text) })
        for item in tight.items { XCTAssertEqual(item.text, originals[item.id]) }
        XCTAssertLessThanOrEqual(MemoryFormatting.text(tight).count, 1_200 + 80)
    }

    func testReadSectionsAndTruncation() async throws {
        let vault = try populated()
        let body = "# Runbook\n\n## Steps\n\n" + (1...200).map { "line \($0)" }.joined(separator: "\n") + "\n\n## After\n\ndone\n"
        try vault.write("notes/runbook.md", V.note(id: V.ulid(30), title: "Runbook", kind: "runbook", body: body))
        let engine = try vault.engine()
        await engine.reconcile()
        let section = await engine.read(handle: V.ulid(30), section: "After")
        XCTAssertEqual(section?.text, "## After\n\ndone")
        let maybeCut = await engine.read(handle: V.ulid(30), section: nil, maxChars: 300)
        let cut = try XCTUnwrap(maybeCut)
        XCTAssertTrue(cut.truncated)
        XCTAssertLessThanOrEqual(cut.text.count, 300)
        XCTAssertTrue(cut.text.hasSuffix("0") || cut.text.last?.isNumber == true, "cut on a line boundary")
        let missing = await engine.read(handle: "01JD0000000000000000009999", section: nil)
        XCTAssertNil(missing)
        let byBasename = await engine.read(handle: "runbook", section: nil)
        XCTAssertEqual(byBasename?.id, V.ulid(30))
    }

    func testReviewQueue() async throws {
        let vault = try populated()
        try vault.write("notes/oversized.md", V.note(id: V.ulid(40), title: "Big", body: String(repeating: "x", count: 13_000)))
        try vault.write("notes/loose.md", "no front matter")
        try vault.write("notes/cand.md", V.note(id: V.ulid(41), title: "Cand", status: "candidate", body: "maybe\n"))
        try vault.write("notes/copy (conflict 2026-11-30).md", V.note(id: V.ulid(42), title: "Copy", body: "dup\n"))
        let engine = try vault.engine()
        await engine.reconcile()
        let review = await engine.review()
        let categories = Set(review.entries.map(\.category))
        XCTAssertTrue(categories.isSuperset(of: [.candidate, .oversized, .nonconforming, .conflict]))
        XCTAssertTrue(MemoryFormatting.text(review).hasPrefix("Review queue: "))
        let company = await engine.review(scope: "company")
        XCTAssertTrue(company.entries.allSatisfy { $0.path.hasPrefix("company/") })
    }

    func testLargeVaultIndexesInBatchesAndQueriesStayCheap() async throws {
        let vault = try V()
        for n in 0..<2_000 {
            try vault.write("notes/2026/n\(n).md", V.note(
                id: V.ulid(1_000 + n), title: "Synthetic note \(n)",
                body: "Topic \(n % 37) about subsystem-\(n % 101). " + String(repeating: "filler text ", count: 30) + "\n"
            ))
        }
        let engine = try vault.engine(batchSize: 128)
        let fullStart = Date()
        let full = await engine.reconcile()
        let fullTime = Date().timeIntervalSince(fullStart)
        XCTAssertEqual(full.parsed, 2_000)

        let noopStart = Date()
        let noop = await engine.reconcile()
        let noopTime = Date().timeIntervalSince(noopStart)
        XCTAssertEqual(noop.parsed, 0)
        XCTAssertLessThan(noopTime, fullTime / 2, "an unchanged vault costs a stat walk, not a re-parse")

        let queryStart = Date()
        for n in 0..<10 { _ = await engine.search(MemorySearchRequest(query: "subsystem-\(n)")) }
        let queryTime = Date().timeIntervalSince(queryStart) / 10
        XCTAssertLessThan(queryTime, fullTime / 20, "one query is far cheaper than indexing")
        let hit = await engine.search(MemorySearchRequest(query: "Synthetic note 1999"))
        XCTAssertEqual(hit.items.first?.id, V.ulid(2_999))
    }

    func testCancelledIndexResumes() async throws {
        let vault = try V()
        for n in 0..<300 {
            try vault.write("notes/n\(n).md", V.note(id: V.ulid(n + 1), title: "N\(n)", body: "resumable \(n)\n"))
        }
        let engine = try vault.engine(batchSize: 10)
        let task = Task { await engine.reconcile() }
        task.cancel()
        let first = await task.value
        let total = await engine.noteCount()
        XCTAssertLessThanOrEqual(total, 300)
        let second = await engine.reconcile()
        XCTAssertEqual(second.parsed, 300 - total, "a resumed index parses only what is missing (first: \(first.parsed))")
        let after = await engine.noteCount()
        XCTAssertEqual(after, 300)
    }

    func testContextPrefersTheCwdDomainAndAdmitsOtherDomainsOnlyNearTheTop() async throws {
        let vault = try V()
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(1), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n\nAcme hub.\n"))
        try vault.write("company/notes/w.md", V.note(id: V.ulid(2), title: "Acme rollout", kind: "workstream", scope: "company", entities: ["acme"], body: "Rollout of billing.\n"))
        for n in 0..<6 {
            try vault.write("notes/b\(n).md", V.note(id: V.ulid(10 + n), title: "Billing \(n)", body: "billing pipeline detail \(n) billing pipeline\n"))
        }
        try vault.write("company/notes/c.md", V.note(id: V.ulid(20), title: "Acme billing", scope: "company", body: "billing at acme only\n"))
        let engine = try vault.engine()
        await engine.reconcile()

        let inside = await engine.context(cwd: "/Users/example/work/acme", task: "billing pipeline")
        XCTAssertEqual(inside.project, "acme")
        let insideItems = inside.sections.flatMap(\.items)
        XCTAssertTrue(insideItems.contains { $0.id == V.ulid(2) }, "the domain's own workstreams")
        XCTAssertTrue(insideItems.filter { $0.path.hasPrefix("company/") }.allSatisfy { $0.trust.hasPrefix("[company") })

        let outside = await engine.context(cwd: "/Users/example/work/other", task: "billing pipeline detail")
        let relevant = outside.sections.first { $0.title == "Relevant to the task" }?.items ?? []
        XCTAssertFalse(outside.sections.contains { $0.title == "Open workstreams" && $0.items.contains { $0.id == V.ulid(2) } })
        if let index = relevant.firstIndex(where: { $0.id == V.ulid(20) }) {
            XCTAssertTrue(relevant[index].trust.hasPrefix("[company"))
        }
    }

    func testEditingRestrictedOrColdReclassifiesUnchangedNotes() async throws {
        let vault = try V()
        try vault.write("team/notes/2026/roadmap-0001.md", V.note(
            id: V.ulid(40), title: "Team roadmap", extra: ["pinned: true"], body: "Pelican launch plan for the team.\n"
        ))
        try vault.write("notes/2026/2026-11-05-old-0002.md", V.note(
            id: V.ulid(41), title: "Old wombat design", body: "The wombat importer once used polling.\n"
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let before = await engine.briefText()
        XCTAssertTrue(before.contains("Pelican launch plan"), "not yet restricted: in the brief")

        try vault.write("_system/memory.json", """
            {"format": 2, "restricted": ["company", "team"], "cold": ["archive", "notes"], \
            "timezone": "Asia/Shanghai", "generator": "\(vault.deviceID)"}
            """)
        let report = await engine.reconcile()
        XCTAssertEqual(report.parsed, 0, "reclassifying does not re-read note bodies")

        let brief = await engine.briefText()
        XCTAssertFalse(brief.contains("Pelican launch plan"), "a newly restricted folder stays out of BRIEF.md")
        let domainBrief = await engine.briefText(domain: "team")
        XCTAssertTrue(domainBrief.contains("Pelican launch plan"))
        let pelican = await engine.search(MemorySearchRequest(query: "Pelican launch"))
        let hit = try XCTUnwrap(pelican.items.first { $0.id == V.ulid(40) })
        XCTAssertTrue(hit.trust.hasPrefix("[team · "), hit.trust)
        let only = await engine.search(MemorySearchRequest(query: "Pelican launch", scope: "team"))
        XCTAssertEqual(only.items.map(\.id), [V.ulid(40)])

        let warm = await engine.search(MemorySearchRequest(query: "wombat importer", coldFallback: false))
        XCTAssertTrue(warm.items.isEmpty, "a newly cold folder needs includeCold")
        let cold = await engine.search(MemorySearchRequest(query: "wombat importer", includeCold: true))
        XCTAssertEqual(cold.items.first?.id, V.ulid(41))

        // And back: the reverse edit restores the old classes.
        try vault.write("_system/memory.json", """
            {"format": 2, "restricted": ["company"], "cold": ["archive"], \
            "timezone": "Asia/Shanghai", "generator": "\(vault.deviceID)"}
            """)
        await engine.reconcile()
        let restored = await engine.briefText()
        XCTAssertTrue(restored.contains("Pelican launch plan"))
        let warmAgain = await engine.search(MemorySearchRequest(query: "wombat importer"))
        XCTAssertEqual(warmAgain.items.first?.id, V.ulid(41))
    }

    func testPausedReconcileTakesTheToolsOfflineUntilTheVaultIsValidAgain() async throws {
        let vault = try populated()
        let engine = try vault.engine()
        let candidate = MemoryVaultCandidate(id: vault.vaultID, path: vault.root.path, lastOpened: nil, isOpen: true)
        let policy = MemoryMCPPolicy(allowWriteTools: false)
        var state = MemoryBindingEvaluator.classify(candidate)
        XCTAssertTrue(state.isReady)

        func pass() async -> MemoryIndexReport {
            let report = await engine.reconcile()
            state = MemoryEngineGate.state(after: report, current: state, engineConfig: await engine.currentVaultConfig())
            return report
        }
        func toolsReady() -> Bool {
            if case .ready = MemoryEngineGate.availability(engine: engine, state: state, policy: policy) { return true }
            return false
        }

        _ = await pass()
        XCTAssertTrue(state.isReady)
        XCTAssertTrue(toolsReady())
        let original = vault.read("_system/memory.json")

        for broken in [nil, "not json {", "{\"format\": 3}"] as [String?] {
            if let broken {
                try vault.write("_system/memory.json", broken)
            } else {
                try FileManager.default.removeItem(at: vault.url("_system/memory.json"))
            }
            let report = await pass()
            XCTAssertTrue(report.paused)
            XCTAssertFalse(state.isReady, "paused on \(broken ?? "a deleted memory.json")")
            XCTAssertFalse(toolsReady())
            guard case let .unavailable(why) = MemoryEngineGate.availability(engine: engine, state: state, policy: policy) else {
                return XCTFail("tools must be unavailable while paused")
            }
            XCTAssertTrue(why.contains("paused"), why)
            // A coalesced call says nothing about the vault and changes nothing.
            XCTAssertEqual(
                MemoryEngineGate.state(after: MemoryIndexReport(deferred: true), current: state, engineConfig: MemoryVaultConfig()),
                state
            )
            try vault.write("_system/memory.json", original)
            _ = await pass()
            XCTAssertTrue(state.isReady, "a successful pass restores the binding")
            XCTAssertTrue(toolsReady())
        }
        XCTAssertFalse(MemoryEngineGate.state(
            after: MemoryIndexReport(paused: true), current: .unbound, engineConfig: MemoryVaultConfig()
        ).isReady)
    }
}
