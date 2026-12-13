import XCTest
@testable import VibeBarCore

final class MemoryContextMapTests: XCTestCase {
    private typealias V = MemoryTestVault

    func testMissingThreeHanConceptUsesBigramsButExactHitDisablesFallback() async throws {
        let vault = try V()
        try vault.write("notes/workflow.md", V.note(
            id: V.ulid(1), title: "消息操作手册", body: "消息通过统一入口处理。"
        ))
        for offset in 2...25 {
            try vault.write("notes/noise-\(offset).md", V.note(
                id: V.ulid(offset), title: "通讯速记 \(offset)", body: "IM CLI MCP"
            ))
        }
        let engine = try vault.engine()
        await engine.reconcile()
        let query = MemorySearchRequest(query: "IM 操作用 CLI 还是 MCP")
        let first = await engine.searchForTool(query, client: "fixture")
        XCTAssertEqual(first.items.first?.id, V.ulid(1))
        XCTAssertTrue(first.items.first?.matched.contains("操作") ?? false)

        try vault.write("notes/whole.md", V.note(id: V.ulid(30), title: "交互操作用法", body: "消息交互另有说明。"))
        await engine.reconcile()
        let after = await engine.searchForTool(query, client: "fixture")
        XCTAssertEqual(after.items.first?.id, V.ulid(30))
        XCTAssertFalse(after.items.contains { $0.id == V.ulid(1) })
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
        // Every component is common and the query's own word boundary is
        // missing in the name. This can only pass by verified containment.
        try vault.write("notes/latin-noise.md", V.note(id: V.ulid(26), title: "Solar system", body: "Solar-Grid Protocol"))
        let engine = try vault.engine()
        await engine.reconcile()
        for query in ["出一个文档", "帮我出一个文档吧", "solar grid protocol!", "olar-grid", "c++内存"] {
            let result = await engine.searchForTool(.init(query: query), client: "fixture")
            XCTAssertEqual(result.items.first?.id, V.ulid(1), query)
            XCTAssertFalse(result.items.contains { (2...25).map(V.ulid).contains($0.id) }, query)
        }
        XCTAssertFalse(MemoryQueryAnalyzer.isNamePhrase("abc"))
        XCTAssertFalse(MemoryQueryAnalyzer.isNamePhrase("文档"))
        XCTAssertTrue(MemoryQueryAnalyzer.isNamePhrase("交付件"))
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
        XCTAssertEqual(context.relatedHubs.map(\.id), [V.ulid(2), V.ulid(3), V.ulid(4)])
        XCTAssertEqual(context.relatedSkills, ["Orbital helper", "Document helper"])
        let rendered = MemoryFormatting.text(context)
        XCTAssertTrue(rendered.contains("- Delivery guide · 出一个文档 · id \(V.ulid(2))"), rendered)
        XCTAssertFalse(rendered.contains("Hidden entry"), rendered)
        XCTAssertFalse(context.relatedHubs.contains { $0.id == V.ulid(6) })
        XCTAssertLessThanOrEqual(MemoryContextMap(hubs: context.relatedHubs, skills: context.relatedSkills).cost, 600)

        try skill("orbit-extra", name: "Late skill", description: "Orbit")
        let cached = await engine.context(cwd: "/Users/example/projects/orbit", task: "帮我出一个文档吧")
        XCTAssertEqual(cached.relatedSkills, context.relatedSkills)
        let empty = await engine.context(cwd: nil, task: nil)
        XCTAssertFalse(MemoryFormatting.text(empty).contains("## Related"))
    }
}
