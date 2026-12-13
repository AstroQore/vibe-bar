import XCTest
@testable import VibeBarCore

final class MemoryContextMapTests: XCTestCase {
    private typealias V = MemoryTestVault

    func testThreeHanPiecesRetrieveTitleEvenWhenTheWholeAppearsInAnUnrelatedBody() async throws {
        let vault = try V()
        try vault.write("notes/workflow.md", V.note(
            id: V.ulid(1), title: "IM 操作手册，优先用 CLI，MCP 兜底", body: "先加载对应技能。"
        ))
        try vault.write("notes/whole.md", V.note(
            id: V.ulid(2), title: "仪表设置", body: "该操作用于调校温度传感器。"
        ))
        try vault.write("notes/noise-piece.md", V.note(
            id: V.ulid(3), title: "天气预报", body: "暖空气具有保温作用。"
        ))
        try vault.write("notes/noise-title.md", V.note(
            id: V.ulid(27), title: "MCP 作用域说明", body: "权限说明。"
        ))
        try vault.write("notes/storage.md", V.note(
            id: V.ulid(28), title: "磁盘容量操作", body: "读出存储余量。"
        ))
        for offset in 4...26 {
            try vault.write("notes/noise-\(offset).md", V.note(
                id: V.ulid(offset), title: "通讯速记 \(offset)", body: "IM CLI MCP"
            ))
        }
        let engine = try vault.engine()
        await engine.reconcile()
        let query = MemorySearchRequest(query: "IM 操作用 CLI 还是 MCP")
        let result = await engine.searchForTool(query, client: "fixture")
        XCTAssertEqual(result.items.first?.id, V.ulid(1))
        XCTAssertTrue(result.items.first?.matched.contains("操作") ?? false)
        XCTAssertFalse(result.items.contains { [V.ulid(3), V.ulid(27)].contains($0.id) })
        let disk = await engine.searchForTool(.init(query: "磁盘满"), client: "fixture")
        XCTAssertEqual(disk.items.first?.id, V.ulid(28))

        let (ranking, _) = await engine.searchRanking(query)
        let concept = try XCTUnwrap(ranking.statistics.terms.first { $0.text == "操作用" }?.concept)
        XCTAssertEqual(Set(ranking.statistics.conceptTerms[concept, default: []].map(\.text)), ["操作用", "操作", "作用"])
        let title = try XCTUnwrap(ranking.coverage["notes/workflow.md"])
        XCTAssertEqual(title.matchedConcepts, 3, "操作 contributes one concept beside CLI and MCP")
        let whole = try XCTUnwrap(ranking.coverage["notes/whole.md"])
        XCTAssertEqual(whole.matchedTerms, ["操作用"])
        XCTAssertEqual(whole.matchedConcepts, 1, "the whole and its pieces do not stack")
    }

    func testThreeHanWholeInBodyKeepsTheLeadingBigramNameWeight() async throws {
        let vault = try V()
        try vault.write("notes/a-handbook.md", V.note(
            id: V.ulid(1), title: "操作手册", body: "该操作用于调校传感器。"
        ))
        try vault.write("notes/z-sensor.md", V.note(
            id: V.ulid(2), title: "传感器记录", body: "该操作用于测量气压。"
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let request = MemorySearchRequest(query: "操作用")
        let shortlist = await engine.rankedRetrieval(request, measuredNotes: 1)
        XCTAssertEqual(shortlist.items.first?.id, V.ulid(1), "the candidate estimate must retain the name weight")
        let cover = try XCTUnwrap(shortlist.coverage["notes/a-handbook.md"])
        XCTAssertTrue(cover.isRelevant)
        XCTAssertTrue(cover.strongInformative)
        XCTAssertEqual(cover.matchedConcepts, 1)
        XCTAssertEqual(cover.matchedTerms, ["操作用"])
        let search = await engine.searchForTool(request, client: "fixture")
        XCTAssertEqual(search.items.first?.id, V.ulid(1))
    }

    func testNamePhrasesKeepFillersAndWorkInBothDirections() async throws {
        let vault = try V()
        try vault.write("notes/delivery.md", V.note(
            id: V.ulid(1), title: "交付流程", extra: ["aliases: [出一个文档, Solar-Grid Protocol, C++内存]"],
            body: "走独立交付通道。"
        ))
        for offset in 2...25 {
            try vault.write("notes/noise-\(offset).md", V.note(
                id: V.ulid(offset), title: "例行文档 \(offset)",
                body: "这里会提到出一个文档，用来证明正文里的短语不能单独过门槛。"
            ))
        }
        // Body text cannot supply the name match across changed separators.
        try vault.write("notes/latin-noise.md", V.note(id: V.ulid(26), title: "Solar system", body: "Solar-Grid Protocol"))
        let engine = try vault.engine()
        await engine.reconcile()
        for query in ["出一个文档", "帮我出一个文档吧", "solar grid protocol!", "solar grid", "c++内存"] {
            let result = await engine.searchForTool(.init(query: query), client: "fixture")
            XCTAssertEqual(result.items.first?.id, V.ulid(1), query)
            XCTAssertFalse(result.items.contains { (2...25).map(V.ulid).contains($0.id) }, query)
        }
        XCTAssertFalse(MemoryQueryAnalyzer.isNamePhrase("abc"))
        XCTAssertFalse(MemoryQueryAnalyzer.isNamePhrase("文档"))
        XCTAssertTrue(MemoryQueryAnalyzer.isNamePhrase("交付件"))
    }

    func testNamePhrasesRespectLatinBoundariesInBothDirections() {
        func matches(_ query: String, _ name: String) -> Bool {
            MemoryQueryAnalyzer.matchedNamePhrase(
                in: [name], phrases: MemoryQueryAnalyzer.namePhrases(query), isCommon: { _ in false }
            ) != nil
        }
        for (short, longer) in [
            ("auth", "oauth 刷新失败"), ("core", "the score"), ("port", "import"),
            ("test", "latest"), ("seaport", "sea port"), ("olar grid", "Solar-Grid Protocol")
        ] {
            XCTAssertFalse(matches(short, longer), short + " / " + longer)
            XCTAssertFalse(matches(longer, short), longer + " / " + short)
        }
        XCTAssertTrue(matches("solar grid protocol", "Solar-Grid Protocol"))
        XCTAssertTrue(matches("oauth auth", "Auth"), "check later occurrences after a failed boundary")
        XCTAssertFalse(matches("++++", "++++"))
    }

    func testCommonThreeHanNameDoesNotBecomeAStrongHit() async throws {
        let vault = try V()
        try vault.write("hubs/example.md", V.note(id: V.ulid(1), title: "路由器", kind: "hub", body: "设备简介。"))
        for offset in 2...24 {
            try vault.write("notes/device-\(offset).md", V.note(
                id: V.ulid(offset), title: "设备记录 \(offset)", body: "路由器已经重启。"
            ))
        }
        let engine = try vault.engine()
        await engine.reconcile()
        let result = await engine.searchForTool(.init(query: "路由器接线图"), client: "fixture")
        XCTAssertTrue(result.items.isEmpty)
        XCTAssertNotNil(result.retryHint)
    }

    func testPhraseCandidateAndMeasurementBudgetsLeaveSpaceForLexicalHits() async throws {
        let vault = try V()
        for offset in 1...150 {
            try vault.write("notes/name-\(offset).md", V.note(
                id: V.ulid(offset), title: "Solar Grid", body: "Generic documentation."
            ))
        }
        try vault.write("notes/target.md", V.note(
            id: V.ulid(151), title: "Zephyr clock", body: "Zephyr schedule."
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let query = "Solar Grid zephyr schedule"
        let index = try XCTUnwrap(MemoryIndexDatabase(url: vault.sidecar.appendingPathComponent("index.sqlite3")))
        let candidates = index.namePhrasePaths(
            MemoryQueryAnalyzer.namePhrases(query), filter: .init(classes: [.normal], statuses: [.active])
        )
        XCTAssertEqual(candidates.count, MemoryIndexDatabase.namePhraseCandidateLimit)
        let ranking = await engine.rankedRetrieval(.init(query: query), measuredNotes: 40)
        XCTAssertTrue(ranking.items.contains { $0.id == V.ulid(151) })
        XCTAssertLessThanOrEqual(ranking.coverage.values.filter { $0.namePhrase != nil }.count, 10)
    }

    func testContextMapsNamedAndLinkedHubsAndCachesSharedSkillMetadata() async throws {
        let vault = try V()
        func hub(_ path: String, _ id: Int, _ title: String, alias: String? = nil) throws {
            try vault.write(path, V.note(
                id: V.ulid(id), title: title, kind: "hub",
                extra: alias.map { ["aliases: [\($0)]"] } ?? [], body: "Entry summary."
            ))
        }
        try hub("hubs/orbit.md", 1, "Orbit workspace")
        try hub("hubs/delivery.md", 2, "Delivery guide", alias: "出一个文档")
        try hub("hubs/bridge.md", 3, "Bridge guide", alias: "Link bridge")
        try hub("hubs/storage.md", 4, "Storage guide")
        try hub("company/hubs/hidden.md", 5, "Hidden entry", alias: "出一个文档")
        try hub("archive/hubs/old.md", 6, "Cold entry", alias: "出一个文档")
        try hub("hubs/fillers.md", 10, "Example procedure", alias: "帮我看一下")
        try vault.write("notes/orbit-a.md", V.note(
            id: V.ulid(7), title: "Routing", scope: "project:orbit", entities: ["bridge", "storage", "hidden"], body: "Route traffic."
        ))
        try vault.write("notes/orbit-b.md", V.note(
            id: V.ulid(8), title: "Routing test", entities: ["orbit", "bridge"], body: "Observe traffic."
        ))
        try vault.write("company/notes/orbit-private.md", V.note(
            id: V.ulid(9), title: "Routing", scope: "project:orbit", entities: ["hidden"], body: "Private fixture."
        ))

        let skills = vault.base.appendingPathComponent("Home/.agents/skills")
        func skill(_ directory: String, name: String, description: String, body: String = "") throws {
            let url = skills.appendingPathComponent(directory).appendingPathComponent("SKILL.md")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("---\nname: \(name)\ndescription: \(description)\n---\n\(body)".utf8).write(to: url)
        }
        try skill("orbit-tools", name: "Orbital helper", description: "Run an exercise.")
        try skill("compiler", name: "Document helper", description: "生成文档。")
        try skill("ignored", name: "Unrelated helper", description: "Local fixtures.", body: "orbit 文档")
        let engine = try vault.engine()
        await engine.reconcile()

        let context = await engine.context(cwd: "/Users/example/projects/orbit", task: "帮我出一个文档吧")
        XCTAssertEqual(context.relatedHubs.map(\.id), [V.ulid(3), V.ulid(4), V.ulid(2)])
        XCTAssertEqual(context.relatedSkills, ["Document helper", "Orbital helper"])
        let rendered = MemoryFormatting.text(context)
        XCTAssertTrue(rendered.contains("- Delivery guide · 出一个文档 · id \(V.ulid(2))"), rendered)
        XCTAssertFalse(rendered.contains("Hidden entry"), rendered)
        XCTAssertFalse(context.relatedHubs.contains { $0.id == V.ulid(6) })
        XCTAssertLessThanOrEqual(MemoryContextMap(hubs: context.relatedHubs, skills: context.relatedSkills).cost, 600)

        try skill("orbit-extra", name: "Late skill", description: "Orbit")
        let cached = await engine.context(cwd: "/Users/example/projects/orbit", task: "帮我出一个文档吧")
        XCTAssertEqual(cached.relatedSkills, context.relatedSkills)
        let phraseOnly = await engine.context(cwd: nil, task: "帮我看一下")
        XCTAssertEqual(phraseOnly.relatedHubs.map(\.id), [V.ulid(10)])
        let empty = await engine.context(cwd: nil, task: nil)
        XCTAssertFalse(MemoryFormatting.text(empty).contains("## Related"))
    }
    func testContextPrefersLinkedHubsAndSkillsWithSpecificTaskConcepts() async throws {
        let vault = try V()
        for (index, slug, title) in [
            (1, "orbit-bot", "Orbit Bot"), (2, "carrier", "Carrier directory"), (3, "relay", "Relay handbook"),
            (4, "provider", "DMIT guide"), (5, "mail", "邮箱转发"), (6, "short", "HK 01"),
            (7, "combined", "HK 转发"), (8, "chat", "消息转发")
        ] {
            try vault.write("hubs/\(slug).md", V.note(id: V.ulid(index), title: title, kind: "hub", body: "Details."))
        }
        try vault.write("notes/orbit.md", V.note(
            id: V.ulid(9), title: "Carriers", scope: "project:orbit-bot", entities: ["orbit-bot", "relay", "carrier"],
            body: "Ordinary project note."
        ))
        try vault.write("notes/orbit-relay.md", V.note(
            id: V.ulid(10), title: "Routers", entities: ["orbit-bot", "relay"], body: "节点资料。操作手册。"
        ))
        for index in 11...31 {
            try vault.write("notes/common-\(index).md", V.note(
                id: V.ulid(index), title: "Fixture \(index)", body: "这里只记录转发。"
            ))
        }
        let skills = vault.base.appendingPathComponent("Home/.agents/skills")
        for (name, description) in [
            ("orbit-bot-maintainer", "Check DMIT."),
            ("other-bot-maintainer", "Check messages."),
            ("orbit-helper", "Tools for the project."),
            ("fragment-skill", "操作"),
            ("mail-forwarder", "邮箱转发。"),
            ("dmit-auditor", "Check routes."),
            ("relay-maintainer", "处理节点的 DMIT 转发规则。")
        ] {
            let directory = skills.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let displayName = name == "orbit-bot-maintainer" ? "" : name
            try Data("---\nname: \(displayName)\ndescription: \(description)\n---\n".utf8)
                .write(to: directory.appendingPathComponent("SKILL.md"))
        }
        let engine = try vault.engine()
        await engine.reconcile()
        let context = await engine.context(cwd: "/Users/example/projects/orbit-bot", task: "给乌拉圭节点配 DMIT HK 转发")
        // Linked hubs first; of the task matches only "HK 转发" stays, its whole
        // name being in the task. One shared word ("DMIT", "转发") is not enough.
        XCTAssertEqual(context.relatedHubs.map(\.id), [3, 2, 7].map(V.ulid))
        XCTAssertEqual(context.relatedSkills, ["relay-maintainer", "orbit-bot-maintainer", "dmit-auditor"])
        let fallbackOnly = await engine.context(cwd: nil, task: "操作用")
        XCTAssertFalse(fallbackOnly.relatedSkills.contains("fragment-skill"))
    }


    func testAnIndexOfAnotherSchemaThatCannotBeRemovedIsNotStampedCurrent() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibebar-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appendingPathComponent("index.sqlite3")
        do {
            var old = try XCTUnwrap(TimelineSQLite(url: url))
            old.exec("CREATE TABLE notes (path TEXT PRIMARY KEY)")
            old.userVersion = MemoryIndexDatabase.schemaVersion - 1
            old.close()
        }
        // The file stays writable; its folder does not let it be removed.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        XCTAssertNil(MemoryIndexDatabase(url: url), "the old file must not be opened as the current schema")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var untouched = try XCTUnwrap(TimelineSQLite(url: url))
        XCTAssertEqual(untouched.userVersion, MemoryIndexDatabase.schemaVersion - 1)
        untouched.close()
        XCTAssertNotNil(MemoryIndexDatabase(url: url), "once it can be removed, the index is rebuilt")
    }
}
