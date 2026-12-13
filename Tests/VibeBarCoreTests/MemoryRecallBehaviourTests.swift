import SQLite3
import XCTest
@testable import VibeBarCore

/// Query analysis, the relevance floor, matched terms, the archive (cold)
/// fallback, cwd → project mapping, `memory.save` names, `memory.tag`, the
/// weakly-linked review category, the schema rebuild and query cost. Every
/// vault and directory here is temporary and synthetic.
final class MemoryRecallBehaviourTests: XCTestCase {
    private typealias V = MemoryTestVault
    private typealias T = MCPTestSupport

    private func ready(_ vault: MemoryTestVault) async throws -> MemoryEngine {
        let engine = try vault.engine()
        await engine.reconcile()
        return engine
    }

    // MARK: Query analysis

    func testQueryAnalysisCutsCJKAtFunctionWordsAndKeepsProtectedWords() {
        func terms(_ query: String) -> [String] { MemoryQueryAnalyzer.analyze(query).terms.map(\.text) }
        let sentence = terms("盘点本地所有 harness 的 headless session，检查 Claude 派发 Codex 的实际启动方式")
        XCTAssertFalse(sentence.contains { $0.contains("的") }, "\(sentence)")
        XCTAssertFalse(sentence.contains("检查"), "fillers are dropped")
        XCTAssertTrue(Set(["harness", "headless", "session", "claude", "派发", "codex", "实际", "启动", "方式"]).isSubset(of: Set(sentence)), "\(sentence)")
        let visibility = terms("派工会话在桌面端不可见")
        XCTAssertTrue(Set(["派工", "会话", "桌面端", "可见"]).isSubset(of: Set(visibility)), "\(visibility)")
        XCTAssertEqual(terms("记忆 召回"), ["记忆", "召回"])
        XCTAssertEqual(terms("Why does the CI fail, please check"), ["ci", "fail"])
        XCTAssertEqual(terms("re-login"), ["re-login", "login"])
        XCTAssertEqual(terms("看看为什么"), [], "a filler-only query has no terms")
        XCTAssertEqual(MemoryQueryAnalyzer.display(matched: ["墨水", "水屏"], analysis: MemoryQueryAnalyzer.analyze("墨水屏同步")), ["墨水屏"])
        XCTAssertEqual(MemoryQueryAnalyzer.bigramDocument("记忆召回 for CI, re-login"), "记忆 忆召 召回 for ci re login")
        XCTAssertEqual(MemoryQueryAnalyzer.analyze("dot").terms[0].matchExpression, "\"dot\"*")
        XCTAssertEqual(MemoryQueryAnalyzer.analyze("ci").terms[0].matchExpression, "\"ci\"")
        XCTAssertEqual(MemoryQueryAnalyzer.analyze("re-login").terms[0].matchExpression, "\"re login\"*")
    }

    func testLatinTermsMatchAtWordStartsAndTwoLetterTermsAsWholeWords() {
        let ci = MemoryQueryAnalyzer.analyze("ci").terms[0]
        XCTAssertTrue(MemoryQueryAnalyzer.matches(ci, in: "github ci runs"))
        XCTAssertFalse(MemoryQueryAnalyzer.matches(ci, in: "a decision"))
        let dot = MemoryQueryAnalyzer.analyze("dot").terms[0]
        XCTAssertTrue(MemoryQueryAnalyzer.matches(dot, in: "dot. quote/0"))
        XCTAssertTrue(MemoryQueryAnalyzer.matches(dot, in: "dotfiles"))
        XCTAssertFalse(MemoryQueryAnalyzer.matches(dot, in: "an anecdote"))
    }

    // MARK: Floor and matched terms

    func testSearchNamesMatchedTermsAndOrdersByCoverage() async throws {
        let vault = try MemoryRecallSuiteTests.buildVault()
        let engine = try await ready(vault)
        let result = await engine.search(MemorySearchRequest(query: "Grok 登录过期"))
        let first = try XCTUnwrap(result.items.first)
        XCTAssertEqual(first.path, "hubs/xai-grok-cli-auth.md")
        XCTAssertTrue(first.matched.contains("grok"), "\(first.matched)")
        XCTAssertTrue(MemoryFormatting.text(result).contains("  matched: grok"), MemoryFormatting.text(result))
        let json = try JSONEncoder().encode(result)
        XCTAssertTrue(String(decoding: json, as: UTF8.self).contains("\"matched\""))
    }

    func testContextSaysSoWhenNothingPassesTheFloor() async throws {
        let vault = try MemoryRecallSuiteTests.buildVault()
        let engine = try await ready(vault)
        let result = await engine.context(cwd: MemoryRecallSuiteTests.scratchCwd, task: "keeps 的周报模板")
        XCTAssertNil(result.project, "a parent folder named like a hub is not the project")
        XCTAssertFalse(result.sections.contains { $0.title == "Relevant to the task" || $0.title == "Open workstreams" })
        let notice = try XCTUnwrap(result.notice)
        XCTAssertTrue(notice.contains("memory.search"), notice)
        let noTask = await engine.context(cwd: MemoryRecallSuiteTests.scratchCwd, task: nil)
        XCTAssertEqual(result.omitted, noTask.omitted, "nothing below the floor counts as omitted")

        XCTAssertFalse(noTask.sections.contains { $0.title == "Open workstreams" }, "no hub and no task: no workstreams")
        let withTask = await engine.context(cwd: MemoryRecallSuiteTests.scratchCwd, task: "记忆召回质量")
        let workstreams = withTask.sections.first { $0.title == "Open workstreams" }?.items.map(\.path) ?? []
        XCTAssertEqual(workstreams, ["notes/2026/recall-workstream.md"])
        let task = withTask.sections.first { $0.title == "Relevant to the task" }?.items ?? []
        XCTAssertLessThanOrEqual(task.count, MemoryRetrievalOptions.contextTaskItems)
        XCTAssertTrue(task.allSatisfy { !$0.matched.isEmpty })
    }

    func testContextReadsAnotherProjectsNotesAndRanksTheCwdProjectFirst() async throws {
        let vault = try V()
        try vault.write("hubs/isp-bot.md", V.note(id: V.ulid(1), title: "ISP Bot", kind: "hub", scope: "project:isp-bot",
            body: "# ISP Bot\n\nHome broadband bot.\n"))
        try vault.write("hubs/aq-bot.md", V.note(id: V.ulid(2), title: "AQ Bot", kind: "hub", scope: "project:aq-bot",
            body: "# AQ Bot\n\nDrawing bot.\n"))
        // Recorded while working on another project, and matching the task
        // better than the cwd's own note.
        try vault.write("notes/2026/aq-bot-decisions.md", V.note(id: V.ulid(3), title: "Typed judgements use the Luna Decisions API",
            kind: "decision", scope: "project:aq-bot", entities: ["aq-bot"],
            body: "Typed judgements call the Luna Decisions API first and fall back to another classifier.\n"))
        try vault.write("notes/2026/isp-bot-decisions.md", V.note(id: V.ulid(4), title: "Dashboard alerts may use the Decisions API",
            scope: "project:isp-bot", entities: ["isp-bot"],
            body: "Dashboard alert triage could call the Decisions API.\n"))
        // Matching the task equally well, from another project.
        try vault.write("notes/2026/aq-bot-alerts.md", V.note(id: V.ulid(5), title: "Dashboard alerts may use the Decisions API",
            scope: "project:aq-bot", entities: ["aq-bot"],
            body: "Dashboard alert triage could call the Decisions API.\n"))
        let engine = try await ready(vault)

        let result = await engine.context(cwd: "/Users/example/Coding/Gits/isp-bot", task: "Luna Decisions API dashboard alerts")
        XCTAssertEqual(result.project, "isp-bot")
        let ids = try XCTUnwrap(result.sections.first { $0.title == "Relevant to the task" }).items.map(\.id)
        XCTAssertTrue(ids.contains(V.ulid(3)), "another project's note is read: \(ids)")
        let own = try XCTUnwrap(ids.firstIndex(of: V.ulid(4)), "\(ids)")
        let twin = try XCTUnwrap(ids.firstIndex(of: V.ulid(5)), "an equal match from another project still enters: \(ids)")
        XCTAssertLessThan(own, twin, "the cwd's project ranks first on an equal match")
    }

    func testOneItemPerNoteWithTheSecondChunkAppendedWhenItFits() async throws {
        let vault = try MemoryRecallSuiteTests.buildVault()
        let engine = try await ready(vault)
        let result = await engine.search(MemorySearchRequest(query: "quota card header footer"))
        XCTAssertEqual(result.items.count, Set(result.items.map(\.path)).count, "one item per note")
        let item = try XCTUnwrap(result.items.first { $0.path == "notes/2026/long-quota.md" })
        XCTAssertTrue(item.text.contains("header") && item.text.contains("footer"), item.text)
    }

    func testContextKeepsSegregatedNotesToTheirOwnDomainAndAHubPastTheRelativeFloor() async throws {
        let vault = try MemoryRecallSuiteTests.buildVault()
        let engine = try await ready(vault)
        let outside = await engine.context(cwd: "/tmp/example-scratch", task: "看看为什么记忆系统召回了无关的内容")
        XCTAssertFalse(outside.sections.flatMap(\.items).contains { $0.path.hasPrefix("company/") })
        let search = await engine.search(MemorySearchRequest(query: "记忆系统 召回 无关"))
        XCTAssertTrue(search.items.contains { $0.path == "company/notes/2026/company-memory.md" }, "search still finds it, tagged")

        let quota = await engine.context(cwd: "/Users/example/Code/vibe-bar", task: "Claude 额度显示 Needs re-login，检查 cookie 读取")
        let task = quota.sections.first { $0.title == "Relevant to the task" }?.items.map(\.path) ?? []
        XCTAssertTrue(task.contains("hubs/provider-web-session-contracts.md"), "\(task)")
        XCTAssertTrue(task.contains("notes/2026/claude-relogin-fix.md"), "\(task)")
        let hubItem = try XCTUnwrap(quota.sections.flatMap(\.items).first { $0.path == "hubs/provider-web-session-contracts.md" })
        XCTAssertTrue(hubItem.text.hasSuffix(MemoryEngine.contextPointer), "a long item is an excerpt")
    }

    func testArchiveCopiesOfWarmNotesAreSkipped() async throws {
        let vault = try MemoryRecallSuiteTests.buildVault()
        let engine = try await ready(vault)
        let result = await engine.search(MemorySearchRequest(query: "xAI Grok Build CLI 登录凭据 续期"))
        XCTAssertTrue(result.items.contains { $0.path == "hubs/xai-grok-cli-auth.md" })
        XCTAssertFalse(result.items.contains { $0.path == "archive/grok-old.md" }, "\(result.items.map(\.path))")
        let mixed = await engine.search(MemorySearchRequest(query: "xAI Grok Build CLI 登录凭据 续期", includeCold: true))
        XCTAssertTrue(mixed.items.contains { $0.path == "archive/grok-old.md" }, "includeCold still shows every cold note")
    }

    // MARK: Archive (cold) fallback

    func testArchiveFallbackFindsColdOnlyKnowledgeFlaggedAndStaysOutOfStrongAnswers() async throws {
        let vault = try MemoryRecallSuiteTests.buildVault()
        let engine = try await ready(vault)
        let cold = await engine.search(MemorySearchRequest(query: "SwiftPM build cache gotcha"))
        let archived = try XCTUnwrap(cold.items.first { $0.path == "archive/build-cache.md" }, "\(cold.items.map(\.path))")
        XCTAssertTrue(archived.trust.hasPrefix("[archive · "), archived.trust)
        XCTAssertTrue(archived.flags.contains("archive"))
        XCTAssertLessThanOrEqual(cold.items.filter { $0.path.hasPrefix("archive/") }.count, MemoryRetrievalOptions.coldSearchItems)

        let strong = await engine.search(MemorySearchRequest(query: "记忆 召回"))
        XCTAssertFalse(strong.items.contains { $0.path.hasPrefix("archive/") }, "enough warm notes: no archive")
        let off = await engine.search(MemorySearchRequest(query: "SwiftPM build cache gotcha", coldFallback: false))
        XCTAssertFalse(off.items.contains { $0.path.hasPrefix("archive/") })
        let domain = await engine.search(MemorySearchRequest(query: "build cache", scope: "company"))
        XCTAssertEqual(Set(domain.items.map(\.path)), ["company/notes/2026/acme-cache.md"], "a domain search never reaches the archive")

        let context = await engine.context(cwd: MemoryRecallSuiteTests.scratchCwd, task: "SwiftPM build cache 链接错误")
        let task = context.sections.first { $0.title == "Relevant to the task" }?.items ?? []
        XCTAssertTrue(task.contains { $0.path == "archive/build-cache.md" && $0.trust.hasPrefix("[archive") }, "\(task.map(\.path))")
        XCTAssertLessThanOrEqual(task.filter { $0.path.hasPrefix("archive/") }.count, MemoryRetrievalOptions.coldContextItems)
    }

    func testExplicitIncludeColdFalseTurnsTheFallbackOffOverMCP() async throws {
        let vault = try MemoryRecallSuiteTests.buildVault()
        let engine = try await ready(vault)
        let server = MCPServer(dataSource: FakeMCPDataSource(), now: { FakeMCPDataSource.epoch })
        server.memory = MemoryMCPSurface { .ready(engine, MemoryMCPPolicy(allowWriteTools: true)) }
        func text(_ response: MCPJSON) -> String { response["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "" }
        let absent = try T.decode(await server.handle(line: T.call(id: 1, tool: "memory.search", arguments: .object([
            "query": .string("SwiftPM build cache gotcha")
        ]))))
        XCTAssertTrue(text(absent).contains("[archive · "), text(absent))
        let off = try T.decode(await server.handle(line: T.call(id: 2, tool: "memory.search", arguments: .object([
            "query": .string("SwiftPM build cache gotcha"), "includeCold": .bool(false)
        ]))))
        XCTAssertFalse(text(off).contains("[archive"), text(off))
    }

    func testSearchToolLeavesDomainsOutUnlessScopeNamesOne() async throws {
        let vault = try MemoryRecallSuiteTests.buildVault()
        let engine = try await ready(vault)
        let server = MCPServer(dataSource: FakeMCPDataSource(), now: { FakeMCPDataSource.epoch })
        server.memory = MemoryMCPSurface { .ready(engine, MemoryMCPPolicy(allowWriteTools: false)) }
        func text(_ response: MCPJSON) -> String { response["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "" }
        func search(_ id: Int, _ arguments: [String: MCPJSON]) async throws -> String {
            text(try T.decode(await server.handle(line: T.call(id: id, tool: "memory.search", arguments: .object(arguments)))))
        }
        let plain = try await search(1, ["query": .string("记忆系统 召回 无关")])
        XCTAssertFalse(plain.contains("公司记忆规范"), plain)
        XCTAssertFalse(plain.contains("[company"), plain)
        let cache = try await search(2, ["query": .string("build cache")])
        XCTAssertFalse(cache.contains("Acme build cache policy"), "nor through the archive fallback: \(cache)")
        let only = try await search(3, ["query": .string("记忆系统 召回 无关"), "scope": .string("company")])
        XCTAssertTrue(only.contains("公司记忆规范") && only.contains("[company"), only)
        XCTAssertFalse(only.contains("记忆召回的相关性下限"), only)
        let excluded = try await search(4, ["query": .string("记忆系统 召回 无关"), "scope": .string("-company")])
        XCTAssertFalse(excluded.contains("公司记忆规范"), excluded)
        XCTAssertTrue(excluded.contains("记忆召回"), excluded)
    }

    // MARK: Review follow-ups (PR #507)

    func testNoFloorNoticeWhenTheRelevantNotesAreShownAbove() async throws {
        let vault = try V()
        try vault.write("notes/2026/pelican.md", V.note(id: V.ulid(1), title: "Pelican migration plan", kind: "workstream",
                                                       body: "Pelican migration moves the importer.\n"))
        let engine = try await ready(vault)
        let result = await engine.context(cwd: "/Users/example/scratch", task: "pelican migration")
        XCTAssertEqual(result.sections.first { $0.title == "Open workstreams" }?.items.map(\.id), [V.ulid(1)])
        XCTAssertFalse(result.sections.contains { $0.title == "Relevant to the task" })
        XCTAssertNil(result.notice, "the relevant note is shown above; nothing to apologise for")
        let none = await engine.context(cwd: "/Users/example/scratch", task: "quokka telemetry")
        XCTAssertNotNil(none.notice)
    }

    func testContextLeavesOtherDomainsOutBeforeTheMeasuringCap() async throws {
        let vault = try V()
        for n in 0..<60 {
            try vault.write("company/notes/c\(n).md", V.note(id: V.ulid(100 + n), title: "Quota refresh cookie \(n)", scope: "company",
                                                         body: "Quota refresh reads the cookie; quota refresh cookie again.\n"))
        }
        // Unrelated notes, so the three words stay informative (under 15 %).
        for n in 0..<400 {
            try vault.write("notes/2026/f\(n).md", V.note(id: V.ulid(1_000 + n), title: "Filler \(n)", extra: ["tags: [filler]"],
                                                          body: "Nothing about it here, entry \(n).\n"))
        }
        try vault.write("notes/2026/outside.md", V.note(id: V.ulid(1), title: "Notes on the refresh loop", extra: ["tags: [loop]"],
                                                       body: "The quota refresh reads the session cookie once a minute.\n"))
        let engine = try await ready(vault)
        let result = await engine.context(cwd: "/Users/example/scratch", task: "quota refresh cookie")
        let task = result.sections.first { $0.title == "Relevant to the task" }?.items.map(\.path) ?? []
        XCTAssertEqual(task, ["notes/2026/outside.md"])
    }

    func testFiltersApplyBeforeTheCommonTermCap() async throws {
        let vault = try V()
        try vault.write("hubs/alpha.md", V.note(id: V.ulid(1), title: "Alpha", kind: "hub", scope: "project:alpha",
                                                entities: ["alpha"], body: "# Alpha\n"))
        for n in 0..<28 {
            try vault.write("notes/2026/a\(n).md", V.note(id: V.ulid(100 + n), title: "Topic \(n)", extra: ["tags: [misc]"],
                                                          body: "We deploy topic \(n) every week.\n"))
        }
        for n in 0..<2 {
            try vault.write("notes/2026/zz\(n).md", V.note(id: V.ulid(200 + n), title: "Alpha step \(n)", scope: "project:alpha",
                                                           entities: ["alpha"], body: "Alpha uses a blue-green deploy, step \(n).\n"))
        }
        let engine = try await ready(vault)
        // The project's hub may join through graph expansion; the matches are the two notes.
        let scoped = await engine.search(MemorySearchRequest(query: "deploy", project: "alpha"))
        XCTAssertEqual(Set(scoped.items.filter { !$0.flags.contains("graph") }.map(\.id)), [V.ulid(200), V.ulid(201)])
        let byScope = await engine.search(MemorySearchRequest(query: "deploy", scope: "project:alpha"))
        XCTAssertEqual(Set(byScope.items.filter { !$0.flags.contains("graph") }.map(\.id)), [V.ulid(200), V.ulid(201)])
        let byKind = await engine.search(MemorySearchRequest(query: "deploy", kind: .hub))
        XCTAssertTrue(byKind.items.isEmpty)
    }

    func testTagKeepsLongEvidenceWhole() async throws {
        let vault = try taggingVault()
        let engine = try await ready(vault)
        let long = "https://example.org/runs/" + String(repeating: "a1b2c3", count: 30) + "?step=verify"
        let result = await engine.tag(MemoryTagRequest(handle: V.ulid(4), addTags: ["ops"], evidence: [" \(long) ", long]))
        XCTAssertEqual(result.action, .tagged, result.message)
        XCTAssertTrue(vault.read("notes/2026/plain.md").contains(long))
        XCTAssertTrue(result.message.contains("evidence +1"), result.message)
    }

    func testDocumentFrequencyCountsWordStartsOnly() async throws {
        let vault = try V()
        for n in 0..<19 {
            try vault.write("notes/2026/a\(n).md", V.note(id: V.ulid(100 + n), title: "Story \(n)", extra: ["tags: [story]"],
                                                          body: "An anecdote about trip \(n).\n"))
        }
        try vault.write("notes/2026/dot.md", V.note(id: V.ulid(1), title: "Dot configuration", extra: ["tags: [panel]"],
                                                   body: "The Dot panel reads its configuration once a day.\n"))
        let engine = try await ready(vault)
        let search = await engine.search(MemorySearchRequest(query: "dot"))
        XCTAssertEqual(search.items.map(\.id), [V.ulid(1)], "anecdote is no word starting with dot")
        let context = await engine.context(cwd: "/Users/example/scratch", task: "Dot")
        XCTAssertEqual(context.sections.first { $0.title == "Relevant to the task" }?.items.map(\.id), [V.ulid(1)])
    }

    func testCompoundTermsWithOneCharacterPartsMatch() async throws {
        let vault = try V()
        try vault.write("notes/2026/version.md", V.note(id: V.ulid(1), title: "Release notes", extra: ["tags: [release]"],
                                                       body: "The importer moved to v2.0 and rounds to 3.14 in i.py.\n"))
        try vault.write("notes/2026/other.md", V.note(id: V.ulid(2), title: "Other", extra: ["tags: [other]"],
                                                     body: "Version 2 rounds to 14 places.\n"))
        let engine = try await ready(vault)
        for query in ["v2.0", "3.14", "i.py"] {
            let result = await engine.search(MemorySearchRequest(query: query))
            XCTAssertEqual(result.items.map(\.id), [V.ulid(1)], query)
        }
        XCTAssertEqual(MemoryQueryAnalyzer.bigramDocument("v2.0 3.14 i.py"), "v2 0 3 14 i py")
        XCTAssertEqual(MemoryQueryAnalyzer.analyze("a").terms, [], "a one-character query term stays out")
    }

    func testCompoundTermsCountOnlyLiteralMatches() async throws {
        let vault = try V()
        for n in 0..<19 {
            try vault.write("notes/2026/q\(n).md", V.note(id: V.ulid(100 + n), title: "Queue \(n)", extra: ["tags: [queue]"],
                                                          body: "Status v2: 0 pending jobs on queue \(n).\n"))
        }
        try vault.write("notes/2026/real.md", V.note(id: V.ulid(1), title: "Importer upgrade", extra: ["tags: [importer]"],
                                                    body: "The importer moved to v2.0 last week.\n"))
        let engine = try await ready(vault)
        let search = await engine.search(MemorySearchRequest(query: "v2.0"))
        XCTAssertEqual(search.items.first?.id, V.ulid(1))
        let context = await engine.context(cwd: "/Users/example/scratch", task: "v2.0")
        XCTAssertEqual(context.sections.first { $0.title == "Relevant to the task" }?.items.map(\.id), [V.ulid(1)],
                       "the decoys do not make v2.0 common")
    }

    func testCompoundVerificationIsBoundedAndThenCommon() async throws {
        let vault = try V()
        for n in 0..<30 {
            try vault.write("notes/2026/q\(n).md", V.note(id: V.ulid(100 + n), title: "Queue \(n)", body: "Status v2: 0 pending, queue \(n).\n"))
        }
        let engine = try await ready(vault)
        _ = await engine.noteCount()
        let db = try XCTUnwrap(MemoryIndexDatabase(url: vault.sidecar.appendingPathComponent("index.sqlite3")))
        let term = try XCTUnwrap(MemoryQueryAnalyzer.analyze("v2.0").terms.first)
        let bounded = db.notesMatching(term: term, classes: [.normal], statuses: [.active], kind: nil, cap: 5, compoundRowBound: 10)
        XCTAssertTrue(bounded.common, "ten unverified rows and no end: common")
        XCTAssertTrue(bounded.all.isEmpty)
        let unbounded = db.notesMatching(term: term, classes: [.normal], statuses: [.active], kind: nil, cap: 5, compoundRowBound: 1_000)
        XCTAssertFalse(unbounded.common, "every row read, none verified")
    }

    func testWeakWarmHitsDoNotCrowdOutTheArchiveFallback() async throws {
        let vault = try V()
        for n in 0..<25 {
            try vault.write("notes/2026/alpha\(n).md", V.note(id: V.ulid(100 + n), title: "Alpha \(n)", extra: ["tags: [alpha]"],
                                                              body: "Alpha entry \(n).\n"))
        }
        try vault.write("archive/zebra.md", V.note(id: V.ulid(1), title: "Alpha zebra crossing", body: "The alpha zebra crossing rule.\n"))
        let engine = try await ready(vault)
        let result = await engine.search(MemorySearchRequest(query: "alpha zebra", limit: 2))
        XCTAssertEqual(result.items.first?.path, "archive/zebra.md", "\(result.items.map(\.path))")
    }

    func testProjectFilterAcceptsBareEntitySlugs() async throws {
        let vault = try V()
        try vault.write("hubs/alpha.md", V.note(id: V.ulid(1), title: "Alpha", kind: "hub", scope: "project:alpha",
                                                entities: ["alpha"], body: "# Alpha\n"))
        try vault.write("notes/2026/bare.md", """
            ---
            id: \(V.ulid(2))
            kind: fact
            title: Rollout plan
            status: active
            scope: global
            entities: [alpha]
            origin: user
            author: tester
            created: 2026-11-01T09:00:00+08:00
            updated: 2026-11-01T09:00:00+08:00
            volatility: stable
            confidence: high
            source: user-stated
            ---
            The kiwi rollout goes region by region.
            """)
        let engine = try await ready(vault)
        let found = await engine.search(MemorySearchRequest(query: "kiwi", project: "alpha"))
        XCTAssertEqual(found.items.first?.id, V.ulid(2), "\(found.items.map(\.path))")
    }

    // MARK: cwd → project

    func testProjectSlugsComeFromTheRepositoryOrTheCwdItself() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibebar-cwd-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let repo = base.appendingPathComponent("Code/vibe-bar")
        try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repo.appendingPathComponent("Sources/Core"), withIntermediateDirectories: true)
        let worktree = repo.appendingPathComponent(".agents/worktrees/memory-recall")
        try fm.createDirectory(at: worktree, withIntermediateDirectories: true)
        try Data("gitdir: elsewhere\n".utf8).write(to: worktree.appendingPathComponent(".git"))
        let scratch = base.appendingPathComponent("Documents/Codex/2026-12-01/some-task")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let standalone = base.appendingPathComponent("elsewhere/worktrees/abc/xiaoq")
        try fm.createDirectory(at: standalone, withIntermediateDirectories: true)
        try Data("gitdir: elsewhere\n".utf8).write(to: standalone.appendingPathComponent(".git"))

        XCTAssertEqual(MemoryVaultPaths.candidateSlugs(forWorkingDirectory: repo.path), ["vibe-bar"])
        XCTAssertEqual(MemoryVaultPaths.candidateSlugs(forWorkingDirectory: repo.appendingPathComponent("Sources/Core").path),
                       ["core", "sources", "vibe-bar"])
        XCTAssertEqual(MemoryVaultPaths.candidateSlugs(forWorkingDirectory: worktree.path), ["memory-recall", "vibe-bar"])
        XCTAssertEqual(MemoryVaultPaths.candidateSlugs(forWorkingDirectory: scratch.path), ["some-task"])
        XCTAssertEqual(MemoryVaultPaths.candidateSlugs(forWorkingDirectory: standalone.path), ["xiaoq"])
        XCTAssertEqual(MemoryVaultPaths.candidateSlugs(forWorkingDirectory: "/Users/example/Code/vibe-bar/.claude/worktrees/x"),
                       ["x", "vibe-bar"], "a worktree path resolves lexically when it is not on disk")
    }

    func testShallowCheckoutsCountAndOnlyHomeLevelRootsAreSkipped() {
        func probe(_ repos: Set<String>) -> (String) -> MemoryVaultPaths.GitMarker? {
            { repos.contains($0) ? .directory : nil }
        }
        let home = "/Users/example"
        XCTAssertEqual(MemoryVaultPaths.candidateSlugs(
            forWorkingDirectory: "/opt/my-project/src", gitMarker: probe(["/opt/my-project"]), home: home
        ), ["src", "my-project"])
        XCTAssertEqual(MemoryVaultPaths.candidateSlugs(
            forWorkingDirectory: "/Users/example/Documents/Codex/task", gitMarker: probe(["/Users/example"]), home: home
        ), ["task"], "a dotfiles repository in the home folder is no project")
        XCTAssertEqual(MemoryVaultPaths.candidateSlugs(
            forWorkingDirectory: "/srv/home/me/notes/x", gitMarker: probe(["/srv/home/me"]), home: "/srv/home/me"
        ), ["x"], "the home directory, wherever it is")
        XCTAssertEqual(MemoryVaultPaths.candidateSlugs(
            forWorkingDirectory: "/x/y", gitMarker: probe(["/"]), home: home
        ), ["y"])
    }

    // MARK: memory.save names and memory.tag

    private func taggingVault() throws -> MemoryTestVault {
        let vault = try V()
        try vault.write("hubs/alpha.md", V.note(id: V.ulid(1), title: "Alpha", kind: "hub", scope: "project:alpha",
                                                entities: ["alpha"], body: "# Alpha\n"))
        try vault.write("hubs/beta.md", V.note(id: V.ulid(2), title: "Beta", kind: "hub", scope: "service:beta",
                                               entities: ["beta"], body: "# Beta\n"))
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(3), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        try vault.write("notes/2026/plain.md", """
            ---
            id: \(V.ulid(4))
            kind: fact
            title: Plain note
            status: active
            scope: project:alpha
            entities: ["[[alpha]]"]
            origin: user
            author: tester
            created: 2026-11-01T09:00:00+08:00
            updated: 2026-11-01T09:00:00+08:00
            volatility: stable
            confidence: high
            source: user-stated
            custom_key:   'kept as written'   # a comment
            ---
            # Plain note

            Body text that must not change.
            """)
        try vault.write("archive/old.md", V.note(id: V.ulid(5), title: "Old", body: "old\n"))
        try vault.write("notes/2026/gone.md", V.note(id: V.ulid(6), title: "Gone", status: "archived", body: "gone\n"))
        return vault
    }

    func testSaveWritesTagsEntitiesAndAliasesAndRefusesUnknownOrForeignHubs() async throws {
        let vault = try taggingVault()
        let engine = try await ready(vault)
        let saved = await engine.save(MemorySaveRequest(
            text: "The panel refreshes every ten minutes.", project: "alpha",
            tags: ["#panel", "panel", " refresh rate "], entities: ["beta", "alpha"], aliases: ["刷新间隔", "refresh interval"]
        ))
        XCTAssertEqual(saved.action, .created, saved.message)
        let text = vault.read(try XCTUnwrap(saved.path))
        XCTAssertTrue(text.contains("entities: [\"[[alpha]]\", \"[[beta]]\"]"), text)
        XCTAssertTrue(text.contains("tags: [panel, refresh-rate]"), text)
        XCTAssertTrue(text.contains("aliases: [刷新间隔, refresh interval]"), text)
        let found = await engine.search(MemorySearchRequest(query: "刷新间隔"))
        XCTAssertEqual(found.items.first?.path, saved.path, "an alias is searchable with title weight")

        let unknown = await engine.save(MemorySaveRequest(text: "Something else entirely.", entities: ["nope"]))
        XCTAssertEqual(unknown.action, .refused)
        XCTAssertTrue(unknown.message.contains("no hub named nope"), unknown.message)
        let foreign = await engine.save(MemorySaveRequest(text: "Outside fact.", scope: "global", entities: ["acme"]))
        XCTAssertEqual(foreign.action, .refused)
        XCTAssertTrue(foreign.message.contains("domain boundary"), foreign.message)
    }

    func testTagChangesOnlyTheNamedKeysAndRefusesWhatItMayNotTouch() async throws {
        let vault = try taggingVault()
        let engine = try await ready(vault)
        let before = vault.read("notes/2026/plain.md")
        let tagged = await engine.tag(MemoryTagRequest(
            handle: V.ulid(4), addTags: ["ops", "#ops"], addEntities: ["beta"], addAliases: ["明文笔记"]
        ))
        XCTAssertEqual(tagged.action, .tagged, tagged.message)
        XCTAssertTrue(tagged.message.contains("tags +ops") && tagged.message.contains("entities +[[beta]]"), tagged.message)
        let after = vault.read("notes/2026/plain.md")
        let changedKeys: Set<String> = ["tags", "entities", "aliases", "updated"]
        let kept = { (text: String) in
            text.components(separatedBy: "\n").filter { line in !changedKeys.contains { line.hasPrefix($0 + ":") } }
        }
        XCTAssertEqual(kept(before), kept(after), "every other line is byte for byte the same")
        XCTAssertTrue(after.contains("custom_key:   'kept as written'   # a comment"))
        XCTAssertTrue(after.contains("entities: [\"[[alpha]]\", \"[[beta]]\"]"), after)
        let byAlias = await engine.search(MemorySearchRequest(query: "明文笔记"))
        XCTAssertEqual(byAlias.items.first?.id, V.ulid(4))

        let removed = await engine.tag(MemoryTagRequest(handle: V.ulid(4), removeTags: ["OPS"], removeEntities: ["beta"]))
        XCTAssertEqual(removed.action, .tagged, removed.message)
        let final = vault.read("notes/2026/plain.md")
        XCTAssertTrue(final.contains("tags: []") && final.contains("entities: [\"[[alpha]]\"]"), final)

        let scopeHub = await engine.tag(MemoryTagRequest(handle: V.ulid(4), removeEntities: ["alpha"]))
        XCTAssertEqual(scopeHub.action, .refused)
        XCTAssertTrue(scopeHub.message.contains("memory.rehome"), scopeHub.message)
        let foreign = await engine.tag(MemoryTagRequest(handle: V.ulid(4), addEntities: ["acme"]))
        XCTAssertEqual(foreign.action, .refused)
        let unknown = await engine.tag(MemoryTagRequest(handle: V.ulid(4), addEntities: ["ghost"]))
        XCTAssertEqual(unknown.action, .refused)
        let cold = await engine.tag(MemoryTagRequest(handle: V.ulid(5), addTags: ["x"]))
        XCTAssertEqual(cold.action, .refused)
        XCTAssertTrue(vault.read("archive/old.md").contains("title: Old") && !vault.read("archive/old.md").contains("tags"))
        let archived = await engine.tag(MemoryTagRequest(handle: V.ulid(6), addTags: ["x"]))
        XCTAssertEqual(archived.action, .refused)
        let empty = await engine.tag(MemoryTagRequest(handle: V.ulid(4)))
        XCTAssertEqual(empty.action, .refused)
        XCTAssertEqual(vault.read("notes/2026/plain.md"), final, "refusals write nothing")
    }

    func testTagStartsFromTheFrontMatterOnDiskNotTheIndex() async throws {
        let vault = try taggingVault()
        let engine = try await ready(vault)
        let first = await engine.tag(MemoryTagRequest(handle: V.ulid(4), addTags: ["a"], addAliases: ["one"]))
        XCTAssertEqual(first.action, .tagged, first.message)
        // Obsidian adds a tag and an alias; the index has not seen it yet.
        let edited = vault.read("notes/2026/plain.md")
            .replacingOccurrences(of: "tags: [a]", with: "tags: [a, b]")
            .replacingOccurrences(of: "aliases: [one]", with: "aliases: [one, two]")
        XCTAssertNotEqual(edited, vault.read("notes/2026/plain.md"))
        try vault.write("notes/2026/plain.md", edited)
        let second = await engine.tag(MemoryTagRequest(handle: V.ulid(4), addTags: ["c"], removeAliases: ["one"]))
        XCTAssertEqual(second.action, .tagged, second.message)
        let after = vault.read("notes/2026/plain.md")
        XCTAssertTrue(after.contains("tags: [a, b, c]"), after)
        XCTAssertTrue(after.contains("aliases: [two]"), after)
    }

    func testTagRefusesAKeyItCannotReadAsAList() async throws {
        let vault = try taggingVault()
        let wrapped = vault.read("notes/2026/plain.md")
            .replacingOccurrences(of: "source: user-stated\n", with: "source: user-stated\ntags: [infra,\n  deploy]\n")
        try vault.write("notes/2026/plain.md", wrapped)
        let engine = try await ready(vault)
        let result = await engine.tag(MemoryTagRequest(handle: V.ulid(4), addTags: ["ops"]))
        XCTAssertEqual(result.action, .refused, result.message)
        XCTAssertTrue(result.message.contains("'tags'") && result.message.contains("Nothing was changed"), result.message)
        XCTAssertEqual(vault.read("notes/2026/plain.md"), wrapped, "the wrapped list is left as written")
        let aliases = await engine.tag(MemoryTagRequest(handle: V.ulid(4), addAliases: ["x"]))
        XCTAssertEqual(aliases.action, .tagged, "a key the call does not touch does not block it: \(aliases.message)")
        XCTAssertTrue(vault.read("notes/2026/plain.md").contains("tags: [infra,\n  deploy]"))
    }

    func testTagToolIsAWriteToolUnderBothSpellingsAndReviewNamesIt() async throws {
        let vault = try taggingVault()
        try vault.write("notes/2026/loose.md", V.note(id: V.ulid(7), title: "Loose fact", body: "Nothing links this.\n"))
        let engine = try await ready(vault)
        let server = MCPServer(dataSource: FakeMCPDataSource(), now: { FakeMCPDataSource.epoch })
        server.memory = MemoryMCPSurface { .ready(engine, MemoryMCPPolicy(allowWriteTools: false)) }
        func text(_ response: MCPJSON) -> String { response["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "" }
        XCTAssertEqual(MCPToolNaming.canonicalName(for: "memory_tag"), "memory.tag")
        let refused = try T.decode(await server.handle(line: T.call(id: 1, tool: "memory_tag", arguments: .object([
            "id": .string(V.ulid(7)), "addTags": .array([.string("x")])
        ]))))
        XCTAssertTrue(T.isError(refused), "write tools off")

        let review = try T.decode(await server.handle(line: T.call(id: 2, tool: "memory.review")))
        XCTAssertTrue(text(review).contains("[weakly-linked] Loose fact"), text(review))
        XCTAssertTrue(text(review).contains("weakly-linked: memory.tag"), text(review))
        let workbench = await engine.review()
        XCTAssertFalse(workbench.entries.contains { $0.category == .weaklyLinked }, "the Workbench queue leaves it out")

        server.memory = MemoryMCPSurface { .ready(engine, MemoryMCPPolicy(allowWriteTools: true)) }
        let tagged = try T.decode(await server.handle(line: T.call(id: 3, tool: "memory.tag", arguments: .object([
            "id": .string(V.ulid(7)), "addTags": .array([.string("loose")])
        ]))))
        XCTAssertTrue(text(tagged).hasPrefix("tagged:"), text(tagged))
        let again = await engine.review(includeWeaklyLinked: true)
        XCTAssertFalse(again.entries.contains { $0.category == .weaklyLinked && $0.id == V.ulid(7) })
    }

    // MARK: Joined CJK

    func testJoinedCJKSpansDropQuoteMarksAndSpacesBetweenCJKOnly() {
        let spans: (String) -> String = MemoryQueryAnalyzer.cjkJoinedSpans
        XCTAssertEqual(spans("微信「家里」群（wxId 0000@chatroom）称呼"), "微信家里群")
        XCTAssertEqual(spans("读《三体》书"), "读三体书")
        XCTAssertEqual(spans("“小Q”网关"), "", "Q is no CJK character: nothing joins")
        XCTAssertEqual(spans("家里 群"), "家里群")
        XCTAssertEqual(spans("家里\u{3000}「群」聊"), "家里群聊")
        XCTAssertEqual(spans("在家里，群主说"), "", "a comma stays a boundary")
        XCTAssertEqual(spans("家里\n群"), "", "a line break stays a boundary")
        XCTAssertEqual(spans("家里。群"), "")
        XCTAssertEqual(spans("甲乙丙丁「戊己」庚辛壬癸"), "丙丁戊己庚辛", "two characters each side, touching windows merged")
        XCTAssertEqual(spans("甲乙「丙」丁戊己庚辛「壬」癸"), "甲乙丙丁戊\n庚辛壬癸")
        XCTAssertEqual(spans("Release \"v2.0\" (ci) re-login"), "", "Latin text is never joined")
        XCTAssertEqual(MemoryQueryAnalyzer.withCJKJoinedSpans("no cjk here"), "no cjk here")
    }

    func testCJKTermsMatchAcrossQuoteMarksAndSpacesButNotSentencePunctuation() {
        func matches(_ query: String, _ text: String) -> Bool {
            let analysis = MemoryQueryAnalyzer.analyze(query)
            let bytes = MemoryEngine.matchBytes(text.lowercased())
            return !analysis.terms.isEmpty && analysis.terms.allSatisfy { MemoryQueryAnalyzer.matches($0, inUTF8: bytes) }
        }
        XCTAssertTrue(matches("家里群", "微信「家里」群（wxId 0000@chatroom）称呼"))
        XCTAssertTrue(matches("三体书", "他借走了《三体》书"))
        XCTAssertTrue(matches("家里群", "这是 **家里**群 的规则"))
        XCTAssertTrue(matches("家里群", "用 `家里`群 的称呼"))
        XCTAssertTrue(matches("小q网关", "“小Q”网关的配置"))
        XCTAssertTrue(matches("家里群", "家里 群的称呼"))
        XCTAssertTrue(matches("网关助手", "“网关”助手"), "a bigram piece across a join")
        XCTAssertTrue(matches("家里", "「家」里"))
        XCTAssertFalse(matches("家里群", "在家里，群主说"))
        XCTAssertFalse(matches("家里群", "在家里、群主说"))
        XCTAssertFalse(matches("家里群", "在家里;群主说"))
        XCTAssertFalse(matches("家里群", "在家里\n群主说"))
        // Latin matching is unchanged next to joined CJK text.
        let ci = MemoryQueryAnalyzer.analyze("ci").terms[0]
        XCTAssertFalse(MemoryQueryAnalyzer.matches(ci, inUTF8: MemoryEngine.matchBytes("a decision 「家」里")))
        XCTAssertTrue(MemoryQueryAnalyzer.matches(ci, inUTF8: MemoryEngine.matchBytes("「家」里 ci")))
        let dot = MemoryQueryAnalyzer.analyze("dot").terms[0]
        XCTAssertFalse(MemoryQueryAnalyzer.matches(dot, inUTF8: MemoryEngine.matchBytes("an anecdote 「家」里")))
    }

    func testSearchFindsCJKTermsAcrossQuoteMarksAndReportsTheQueryWord() async throws {
        let vault = try V()
        try vault.write("notes/2026/family.md", V.note(
            id: V.ulid(1), title: "微信「家里」群（wxId 0000@chatroom）称呼", extra: ["tags: [wechat]"],
            body: "微信「家里」群（wxId 0000@chatroom）称呼：甲=「夫人」，乙=「老爷」。\n"
        ))
        try vault.write("notes/2026/book.md", V.note(
            id: V.ulid(2), title: "借书记录", extra: ["tags: [reading]"], body: "同事借走了《三体》书，下月归还。\n"
        ))
        try vault.write("notes/2026/gateway.md", V.note(
            id: V.ulid(3), title: "网关部署", extra: ["tags: [ops]"], body: "“小Q”网关跑在家里的服务器上，“网关”助手负责重启。\n"
        ))
        try vault.write("notes/2026/spaced.md", V.note(
            id: V.ulid(4), title: "称呼备忘", extra: ["tags: [memo]"], body: "家里 群的称呼另记。\n"
        ))
        try vault.write("notes/2026/comma.md", V.note(
            id: V.ulid(5), title: "旧聊天", extra: ["tags: [chat]"], body: "那天在家里，群主说周末聚餐。\n"
        ))
        let engine = try await ready(vault)

        let family = await engine.search(MemorySearchRequest(query: "家里群"))
        let ids = family.items.map(\.id)
        XCTAssertEqual(ids.first, V.ulid(1), "the note named 「家里」群 leads: \(ids)")
        XCTAssertTrue(ids.contains(V.ulid(4)), "a space between the words joins too: \(ids)")
        XCTAssertFalse(ids.contains(V.ulid(5)), "a comma is a boundary: \(ids)")
        XCTAssertEqual(family.items.first?.matched, ["家里群"], "matched names the query word")

        let book = await engine.search(MemorySearchRequest(query: "三体书"))
        XCTAssertEqual(book.items.map(\.id), [V.ulid(2)])
        let gateway = await engine.search(MemorySearchRequest(query: "小q网关"))
        XCTAssertEqual(gateway.items.first?.id, V.ulid(3))
        let helper = await engine.search(MemorySearchRequest(query: "网关助手"))
        XCTAssertEqual(helper.items.first?.id, V.ulid(3), "bigrams across a join come from the word index")
        XCTAssertEqual(helper.items.first?.matched, ["网关助手"])
    }

    // MARK: Index schema

    func testAnOlderIndexSchemaIsRebuiltFromTheVault() async throws {
        let vault = try MemoryRecallSuiteTests.buildVault()
        do {
            let engine = try await ready(vault)
            _ = await engine.noteCount()
        }
        let url = vault.sidecar.appendingPathComponent("index.sqlite3")
        let old = try XCTUnwrap(TimelineSQLite(url: url))
        old.exec("DROP TABLE chunk_bigram")
        old.userVersion = 1
        old.close()
        let engine = try vault.engine()
        let report = await engine.reconcile()
        XCTAssertGreaterThan(report.parsed, 40, "every note is parsed again")
        let found = await engine.search(MemorySearchRequest(query: "记忆 召回"))
        XCTAssertFalse(found.items.isEmpty, "two-character terms work after the rebuild")
    }

    // MARK: Cost

    func testContextAndSearchStayFastOnAThreeThousandNoteVault() async throws {
        let vault = try V()
        let words = ["召回", "记忆", "派发", "会话", "排版", "额度", "cookie", "codex", "claude", "harness", "headless", "release",
                     "墨水屏", "同步", "桌面端", "可见", "缓存", "链接", "session", "panel", "deploy", "runbook", "ssh", "ci"]
        for n in 0..<3_000 {
            let a = words[n % words.count], b = words[(n * 7 + 3) % words.count], c = words[(n * 13 + 5) % words.count]
            let body = "Note \(n) 关于\(a)和\(b)。It covers \(c) and codex in detail. " + String(repeating: "填充文字 filler text ", count: 40)
            try vault.write("notes/2026/n\(n).md", V.note(
                id: V.ulid(10_000 + n), title: "\(a) \(b) note \(n)", scope: n % 5 == 0 ? "project:p\(n % 7)" : "global",
                extra: n % 3 == 0 ? ["tags: [\(c)]"] : [], body: body + "\n"
            ))
        }
        for p in 0..<7 {
            try vault.write("hubs/p\(p).md", V.note(id: V.ulid(20_000 + p), title: "P\(p)", kind: "hub", scope: "project:p\(p)", body: "# P\(p)\n"))
        }
        let engine = try vault.engine(batchSize: 256)
        await engine.reconcile()
        let tasks = [
            "盘点本地所有 harness 的 headless session，检查 Claude 派发 Codex 的实际启动方式",
            "看看为什么记忆系统召回了无关的内容", "改 Dot 墨水屏同步的排版", "release runbook deploy ssh"
        ]
        _ = await engine.context(cwd: "/Users/example/Code/p1", task: tasks[0])  // warm the caches
        var worst = 0.0
        var total = 0.0
        for task in tasks {
            let start = Date()
            _ = await engine.context(cwd: "/Users/example/Code/p1", task: task)
            let elapsed = Date().timeIntervalSince(start)
            worst = max(worst, elapsed)
            total += elapsed
        }
        let searchStart = Date()
        for task in tasks { _ = await engine.search(MemorySearchRequest(query: task)) }
        let search = Date().timeIntervalSince(searchStart) / Double(tasks.count)
        print(String(format: "RECALL-PERF context mean=%.1fms worst=%.1fms search mean=%.1fms (3000 notes)",
                     total / Double(tasks.count) * 1000, worst * 1000, search * 1000))
        XCTAssertLessThan(worst, 0.6, "generous ceiling for CI machines; see RECALL-PERF for the measured figure")
    }
}
