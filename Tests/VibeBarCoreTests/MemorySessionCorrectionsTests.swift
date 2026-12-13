import SQLite3
import XCTest
@testable import VibeBarCore

final class MemorySessionCorrectionsTests: XCTestCase {
    private typealias V = MemoryTestVault
    private typealias T = MCPTestSupport
    private static let project = "/Users/example/work/orbit"
    private static let bridge = [MCPToolNameTagger.sessionMetaKey: MCPJSON.string("fixture-bridge")]

    private static func server(_ engine: MemoryEngine, writes: Bool = false) -> MCPServer {
        let server = MCPServer(dataSource: FakeMCPDataSource(), now: { FakeMCPDataSource.epoch })
        server.memory = MemoryMCPSurface { .ready(engine, MemoryMCPPolicy(allowWriteTools: writes)) }
        return server
    }

    private static func call(
        _ server: MCPServer, _ tool: String, _ arguments: [String: MCPJSON] = [:],
        cwd: String? = project, meta: [String: MCPJSON] = bridge, json: Bool = true
    ) async throws -> MCPJSON {
        var args = arguments
        args["cwd"] = cwd.map(MCPJSON.string)
        if json { args["format"] = .string("json") }
        var params: [String: MCPJSON] = ["name": .string(tool), "arguments": .object(args)]
        if !meta.isEmpty { params["_meta"] = .object(meta) }
        let line = T.line(id: 1, method: "tools/call", params: .object(params))
        return try T.decode(await server.handle(line: line))
    }

    private static func record(
        _ server: MCPServer, _ text: String, replaces: String? = nil, cwd: String = project, meta: [String: MCPJSON] = bridge
    ) async throws -> (id: String, count: Int?) {
        var args: [String: MCPJSON] = ["text": .string(text)]
        if let replaces { args["replaces"] = .string(replaces) }
        let result = try await call(server, "memory.correction", args, cwd: cwd, meta: meta)
        XCTAssertFalse(T.isError(result), answerText(result))
        let receipt = try T.structured(result)
        XCTAssertTrue(receipt["next"]?.stringValue?.contains("memory.save") == true)
        if let replaces { XCTAssertEqual(receipt["replaces"], .string(replaces)) }
        return (try XCTUnwrap(receipt["id"]?.stringValue), receipt["activeCount"]?.intValue)
    }

    private static func answerText(_ response: MCPJSON) -> String {
        response["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
    }

    private static func listed(
        _ response: MCPJSON, key: String = "corrections", field: String = "text"
    ) throws -> [String] {
        let payload = try T.structured(response)
        return payload[key]?.arrayValue?.compactMap { $0[field]?.stringValue } ?? []
    }

    private static func files(in root: URL) throws -> [String: Data] {
        try FileManager.default.subpathsOfDirectory(atPath: root.path).reduce(into: [:]) { snapshot, path in
            let file = root.appendingPathComponent(path)
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                snapshot[path] = try Data(contentsOf: file)
            }
        }
    }

    private static let points: [String: MCPJSON] = ["points": .array([.string("Record the choice of local typography.")])]

    func testRecordReplaceWithdrawAndWrapupWithoutChangingVault() async throws {
        let vault = try V()
        try vault.write("hubs/orbit.md", V.note(id: V.ulid(1), title: "Orbit", kind: "hub", body: "Orbit project state."))
        let engine = try vault.engine()
        await engine.reconcile()
        let server = Self.server(engine)
        let before = try Self.files(in: vault.root)
        let first = try await Self.record(server, "For Orbit use the menu command.")
        let second = try await Self.record(server, "For release notes use Chinese.")
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(second.count, 2)
        let brief = try await Self.call(server, "memory.context")
        XCTAssertEqual(try Self.listed(brief), ["For release notes use Chinese.", "For Orbit use the menu command."])
        let text = try await Self.call(server, "memory.context", json: false)
        XCTAssertTrue(Self.answerText(text).hasPrefix("## Recent corrections on this connection"))

        let replacement = try await Self.record(server, "For Orbit use the CLI.", replaces: first.id)
        XCTAssertNotEqual(replacement.id, first.id)
        XCTAssertEqual(replacement.count, 2)
        let revised = try await Self.call(server, "memory.context")
        XCTAssertEqual(try Self.listed(revised), ["For Orbit use the CLI.", "For release notes use Chinese."])
        let wrapup = try await Self.call(server, "memory.wrapup", Self.points, json: false)
        XCTAssertTrue(Self.answerText(wrapup).contains("For Orbit use the CLI. · id \(replacement.id)"))
        XCTAssertTrue(Self.answerText(wrapup).contains("Use memory.save"))
        XCTAssertFalse(Self.answerText(wrapup).contains(first.id))

        for id in [replacement.id, second.id] {
            let withdrawal = try await Self.call(server, "memory.correction", ["withdraw": .string(id)])
            XCTAssertEqual(try T.structured(withdrawal)["id"], .string(id))
        }
        let empty = try await Self.call(server, "memory.context")
        XCTAssertNil(try T.structured(empty)["corrections"])
        let finished = try await Self.call(server, "memory.wrapup", Self.points)
        XCTAssertNil(try T.structured(finished)["pendingCorrections"])
        let db = try Self.openSidecar(vault)
        defer { db.close() }
        XCTAssertNil(try Self.lastActivity(db))
        XCTAssertEqual(try Self.files(in: vault.root), before)
    }

    func testThreadIDsBeatSharedSessionAndBridgeDuringConcurrentCalls() async throws {
        let vault = try V()
        let server = Self.server(try vault.engine())
        let shared = Self.bridge.merging(["sessionId": .string("shared-client-session")]) { _, new in new }
        let firstThread = shared.merging(["threadId": .string("thread-a")]) { _, new in new }
        let secondThread = shared.merging(["threadId": .string("thread-b")]) { _, new in new }
        async let first = Self.record(server, "Thread A uses the editor.", meta: firstThread)
        async let second = Self.record(server, "Thread B uses the terminal.", meta: secondThread)
        let (a, b) = try await (first, second)
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(b.count, 1)
        let newBridge: [String: MCPJSON] = ["threadId": .string("thread-a"), MCPToolNameTagger.sessionMetaKey: .string("another-bridge")]
        let readA = try await Self.call(server, "memory.context", meta: newBridge)
        let readB = try await Self.call(server, "memory.context", meta: secondThread)
        XCTAssertEqual(try Self.listed(readA, field: "id"), [a.id])
        XCTAssertEqual(try Self.listed(readB, field: "id"), [b.id])
        let cross = try await Self.call(server, "memory.correction", ["withdraw": .string(a.id)], meta: secondThread)
        XCTAssertTrue(T.isError(cross))

        let bySession = try await Self.record(server, "This client only sends a session ID.", meta: shared)
        let sameSession = try await Self.call(server, "memory.context", meta: ["sessionId": .string("shared-client-session")])
        XCTAssertEqual(try Self.listed(sameSession, field: "id"), [bySession.id])
        let bridgeOnly = try await Self.call(server, "memory.context")
        XCTAssertTrue(try Self.listed(bridgeOnly).isEmpty)
    }

    func testSegregatedDomainFencesContextWrapupAndMutations() async throws {
        let vault = try V()
        try vault.write("company/hubs/relay.md", V.note(
            id: V.ulid(1), title: "Private relay", kind: "hub", scope: "project:relay", body: "Project state."
        ))
        try vault.write("company/hubs/retired.md", V.note(
            id: V.ulid(2), title: "Retired relay", kind: "hub", status: "archived", body: "Former project state."
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let server = Self.server(engine)
        let relay = "/Users/example/work/relay"
        let retired = "/Users/example/work/retired"
        let company = try await Self.record(server, "The relay uses its private inventory.", cwd: relay)
        _ = try await Self.record(server, "The retired relay still has a private inventory.", cwd: retired)
        let outside = try await Self.record(server, "Orbit uses the public inventory.")
        XCTAssertEqual(outside.count, 1)
        let ordinary = try await Self.call(server, "memory.context")
        let segregated = try await Self.call(server, "memory.context", cwd: relay)
        XCTAssertEqual(try Self.listed(ordinary, field: "id"), [outside.id])
        XCTAssertEqual(try Self.listed(segregated).count, 2)
        let companyWrapup = try await Self.call(server, "memory.wrapup", Self.points, cwd: relay)
        XCTAssertEqual(try Self.listed(companyWrapup, key: "pendingCorrections").count, 2)
        let ordinaryWrapup = try await Self.call(server, "memory.wrapup", Self.points)
        XCTAssertEqual(try Self.listed(ordinaryWrapup, key: "pendingCorrections", field: "id"), [outside.id])
        let cross = try await Self.call(server, "memory.correction", ["text": .string("Incorrect replacement"), "replaces": .string(company.id)])
        XCTAssertTrue(T.isError(cross))
        let unchanged = try await Self.call(server, "memory.context", cwd: relay)
        XCTAssertEqual(try Self.listed(unchanged), try Self.listed(segregated))
    }

    func testWrapupUsesTheSameExplicitScopeForPointsAndCorrections() async throws {
        let vault = try V()
        try vault.write("company/hubs/relay.md", V.note(
            id: V.ulid(1), title: "Private relay", kind: "hub", scope: "project:relay", body: "Project state."
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let server = Self.server(engine)
        let relay = "/Users/example/work/relay"
        let company = try await Self.record(server, "The relay uses its private inventory.", cwd: relay)
        let outside = try await Self.record(server, "Orbit uses the public inventory.")

        let publicArgs = Self.points.merging(["scope": .string("global")]) { _, new in new }
        let publicWrapup = try await Self.call(server, "memory.wrapup", publicArgs, cwd: relay)
        XCTAssertEqual(try Self.listed(publicWrapup, key: "pendingCorrections", field: "id"), [outside.id])
        let publicText = try await Self.call(server, "memory.wrapup", publicArgs, cwd: relay, json: false)
        XCTAssertFalse(Self.answerText(publicText).contains(company.id))

        let companyArgs = Self.points.merging(["project": .string("relay"), "scope": .string("company")]) { _, new in new }
        for cwd in [nil, Self.project] {
            let companyWrapup = try await Self.call(server, "memory.wrapup", companyArgs, cwd: cwd)
            XCTAssertEqual(try Self.listed(companyWrapup, key: "pendingCorrections", field: "id"), [company.id])
        }

        let invalidArgs = Self.points.merging(["scope": .string("unknown-domain")]) { _, new in new }
        let invalid = try await Self.call(server, "memory.wrapup", invalidArgs, cwd: relay)
        XCTAssertEqual(try Self.listed(invalid, key: "entries", field: "outcome"), ["error"])
        XCTAssertNil(try T.structured(invalid)["pendingCorrections"])
    }

    func testSidecarReadAndUnmatchedSaveWorkWhileAWriterHoldsTheDatabase() async throws {
        let vault = try V()
        let server = Self.server(try vault.engine(), writes: true)
        let correction = try await Self.record(server, "Keep the terminal output for Orbit.")
        let db = try Self.openSidecar(vault)
        defer { db.close() }
        XCTAssertTrue(db.exec("BEGIN IMMEDIATE"))
        defer { db.exec("ROLLBACK") }

        let brief = try await Self.call(server, "memory.context")
        XCTAssertEqual(try Self.listed(brief, field: "id"), [correction.id])
        let wrapup = try await Self.call(server, "memory.wrapup", Self.points)
        XCTAssertEqual(try Self.listed(wrapup, key: "pendingCorrections", field: "id"), [correction.id])
        let saveWithoutCorrection = try await Self.call(server, "memory.save", [
            "text": .string("The release tag includes a channel suffix.")
        ], meta: ["threadId": .string("another-thread")])
        XCTAssertEqual(try T.structured(saveWithoutCorrection)["action"], .string("created"))
        let saveWithoutMatch = try await Self.call(server, "memory.save", [
            "text": .string("The package includes a configuration template.")
        ])
        XCTAssertEqual(try T.structured(saveWithoutMatch)["action"], .string("created"))
        XCTAssertEqual(try Self.lastActivity(db), V.fixedNow.timeIntervalSince1970)
    }

    func testExpiredReadsLeavePhysicalCleanupToMaintenance() throws {
        let vault = try V()
        try FileManager.default.createDirectory(at: vault.sidecar, withIntermediateDirectories: true)
        let store = try XCTUnwrap(MemoryCorrectionStore(url: Self.sidecarURL(vault)))
        let session = try XCTUnwrap(MemoryCorrectionSession(metadata: .object(Self.bridge)))
        let now = V.fixedNow
        let expiry = now.addingTimeInterval(MemoryCorrectionStore.lifetime)
        try store.update(session, at: now) { entries in
            entries.append(.init(correction: .init(id: UUID(), text: "One temporary correction."), domain: nil))
            return ((), true)
        }
        XCTAssertTrue(try store.read(session, at: expiry).isEmpty)
        let db = try Self.openSidecar(vault)
        defer { db.close() }
        XCTAssertEqual(try Self.lastActivity(db), now.timeIntervalSince1970)
        try store.maintain(at: expiry)
        XCTAssertNil(try Self.lastActivity(db))
    }

    func testCorruptSidecarIsLeftAloneUntilTheEngineReopens() async throws {
        let vault = try V()
        try FileManager.default.createDirectory(at: vault.sidecar, withIntermediateDirectories: true)
        let url = Self.sidecarURL(vault)
        let corruption = Data("Invalid SQLite fixture.".utf8)
        try corruption.write(to: url)
        let server = Self.server(try vault.engine())
        let brief = try await Self.call(server, "memory.context")
        XCTAssertTrue(try Self.listed(brief).isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), corruption)
        try FileManager.default.removeItem(at: url)

        let failed = try await Self.call(server, "memory.correction", ["text": .string("Use the CLI this round.")])
        XCTAssertTrue(T.isError(failed))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        let reopened = Self.server(try vault.engine())
        let recorded = try await Self.record(reopened, "Use the CLI this round.")
        XCTAssertEqual(recorded.count, 1)
    }

    private static func sidecarURL(_ vault: V) -> URL {
        vault.sidecar.appendingPathComponent(MemoryCorrectionStore.fileName)
    }

    private static func openSidecar(_ vault: V) throws -> TimelineSQLite {
        try XCTUnwrap(TimelineSQLite(url: sidecarURL(vault)))
    }

    private static func lastActivity(_ db: TimelineSQLite) throws -> Double? {
        let statement = try XCTUnwrap(db.prepare("SELECT MAX(last_activity) FROM correction_sessions"))
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        return db.columnOptionalDouble(statement, 0)
    }

    func testCredentialAndNoSessionRefuseWithoutCreatingSidecar() async throws {
        let vault = try V()
        let server = Self.server(try vault.engine())
        let db = vault.sidecar.appendingPathComponent(MemoryCorrectionStore.fileName)
        let synthetic = "ghp_" + String(repeating: "X", count: 36)
        let credential = try await Self.call(server, "memory.correction", ["text": .string("The token is \(synthetic).")])
        XCTAssertTrue(T.isError(credential))
        XCTAssertTrue(Self.answerText(credential).contains("credential"))
        XCTAssertFalse(Self.answerText(credential).contains(synthetic))
        XCTAssertFalse(FileManager.default.fileExists(atPath: db.path))

        let blank = try await Self.call(server, "memory.correction", ["text": .string("  ")])
        let tooLong = try await Self.call(server, "memory.correction", ["text": .string(String(repeating: "字", count: 401))])
        XCTAssertNotNil(blank["error"])
        XCTAssertNotNil(tooLong["error"])

        let direct = try await Self.call(server, "memory.correction", ["text": .string("Use the CLI.")], meta: [:])
        XCTAssertTrue(T.isError(direct))
        XCTAssertTrue(Self.answerText(direct).contains("require a session ID"))
        XCTAssertTrue(Self.answerText(direct).contains("call memory.save directly without correctionId"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: db.path))
        for (tool, args) in [("memory.context", [:]), ("memory.wrapup", Self.points)] {
            let previous = try await Self.call(server, tool, args, meta: [:])
            let previousText = try await Self.call(server, tool, args, meta: [:], json: false)
            _ = try await Self.record(server, "Only the bridge's session can read this.")
            let unchanged = try await Self.call(server, tool, args, meta: [:])
            let unchangedText = try await Self.call(server, tool, args, meta: [:], json: false)
            XCTAssertEqual(try T.structured(previous), try T.structured(unchanged))
            XCTAssertEqual(Self.answerText(previousText), Self.answerText(unchangedText))
        }
    }

    func testRetentionPersistsAcrossOpensAndCapsContextAndSessionRows() async throws {
        let vault = try V()
        let now = V.fixedNow
        let server = Self.server(try vault.engine())
        let first = try await Self.record(server, "The initial correction.")
        for n in 1...50 {
            let result = try await Self.record(server, "Correction \(n): " + String(repeating: "字", count: 370))
            XCTAssertEqual(result.count, min(50, n + 1))
        }
        let expiredMeta = ["threadId": MCPJSON.string("idle-thread")]
        _ = try await Self.record(server, "An idle session expires.", meta: expiredMeta)
        let reopenedEngine = try vault.engine(now: now.addingTimeInterval(6 * 86_400))
        let reopened = Self.server(reopenedEngine)
        let wrapup = try await Self.call(reopened, "memory.wrapup", Self.points)
        let kept = try Self.listed(wrapup, key: "pendingCorrections", field: "id")
        XCTAssertEqual(kept.count, 50)
        XCTAssertFalse(kept.contains(first.id))
        let brief = try await Self.call(reopened, "memory.context", ["maxChars": .int(2400)], json: false)
        let correctionBlock = try XCTUnwrap(Self.answerText(brief).components(separatedBy: "\n\n").dropFirst().first)
        XCTAssertTrue(correctionBlock.hasPrefix("- Correction 50:"))
        XCTAssertFalse(correctionBlock.contains("Correction 49:"))
        XCTAssertTrue(correctionBlock.contains("49 more corrections did not fit; memory.wrapup lists those not saved yet."))
        XCTAssertLessThanOrEqual(MemoryCorrectionSection.heading.count + 2 + correctionBlock.count, 600)
        let jsonBrief = try await Self.call(reopened, "memory.context")
        XCTAssertEqual(try T.structured(jsonBrief)["correctionsOmitted"], .int(49))

        let activity = try Self.openSidecar(vault)
        defer { activity.close() }
        XCTAssertEqual(try Self.lastActivity(activity), now.timeIntervalSince1970)
        await reopenedEngine.pruneCorrections()
        XCTAssertEqual(try Self.lastActivity(activity), now.addingTimeInterval(6 * 86_400).timeIntervalSince1970)

        let expiredEngine = try vault.engine(now: now.addingTimeInterval(7 * 86_400))
        let expiredServer = Self.server(expiredEngine)
        let idle = try await Self.call(expiredServer, "memory.context", meta: expiredMeta)
        XCTAssertTrue(try Self.listed(idle).isEmpty)
        let active = try await Self.call(expiredServer, "memory.wrapup", Self.points)
        XCTAssertEqual(try Self.listed(active, key: "pendingCorrections").count, 50)
        let db = try XCTUnwrap(TimelineSQLite(url: vault.sidecar.appendingPathComponent(MemoryCorrectionStore.fileName)))
        defer { db.close() }
        let count = try XCTUnwrap(db.prepare("SELECT COUNT(*) FROM correction_sessions"))
        defer { sqlite3_finalize(count) }
        XCTAssertEqual(sqlite3_step(count), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(count, 0), 1)
    }

    func testSuccessfulSaveRemovesOnlyPromotedCorrectionsFromWrapup() async throws {
        let vault = try V()
        let engine = try vault.engine()
        await engine.reconcile()
        let server = Self.server(engine, writes: true)
        let exact = "Orbit's export command renders a Markdown transcript."
        let exactID = try await Self.record(server, exact).id
        let reworded = try await Self.record(server, "Orbit's audit report is always a CSV.").id
        let pending = try await Self.record(server, "This round skip the image export.").id
        let refused = try await Self.call(server, "memory.save", [
            "text": .string("ghp_" + String(repeating: "X", count: 36)), "correctionId": .string(pending)
        ])
        XCTAssertTrue(T.isError(refused))
        let exactSave = try await Self.call(server, "memory.save", ["text": .string(exact)])
        XCTAssertEqual(try T.structured(exactSave)["action"], .string("created"))
        let rewrittenSave = try await Self.call(server, "memory.save", [
            "text": .string("The audit output for Orbit uses comma-separated values."), "correctionId": .string(reworded)
        ])
        XCTAssertEqual(try T.structured(rewrittenSave)["action"], .string("created"))
        XCTAssertNil(try T.structured(rewrittenSave)["correctionNotice"])
        let wrapup = try await Self.call(server, "memory.wrapup", Self.points)
        XCTAssertEqual(try Self.listed(wrapup, key: "pendingCorrections", field: "id"), [pending])
        let context = try await Self.call(server, "memory.context")
        XCTAssertEqual(try Self.listed(context, field: "id"), [pending, reworded, exactID])
    }

    func testCompanySaveCanPromoteDisplayedOrRewordedCorrectionsWithoutCwd() async throws {
        let vault = try V()
        try vault.write("company/hubs/relay.md", V.note(
            id: V.ulid(1), title: "Relay", kind: "hub", scope: "project:relay", body: "Project state."
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let server = Self.server(engine, writes: true)
        let relay = "/Users/example/work/relay"
        let multiline = try await Self.record(server, "The relay audit uses CSV.\n  Keep the header row.", cwd: relay)
        let reworded = try await Self.record(server, "The relay release uses the stable channel.", cwd: relay)
        let publicID = try await Self.record(server, "The relay audit uses CSV. Keep the header row.").id
        let domain: [String: MCPJSON] = ["project": .string("relay"), "scope": .string("company")]
        let points = Self.points.merging(domain) { _, new in new }
        let before = try await Self.call(server, "memory.wrapup", points, cwd: nil, json: false)
        let displayLine = try XCTUnwrap(Self.answerText(before).components(separatedBy: "\n").first {
            $0.hasSuffix(" · id \(multiline.id)")
        })
        let copy = String(displayLine.dropFirst(2).dropLast((" · id " + multiline.id).count))
        XCTAssertEqual(copy, "The relay audit uses CSV. Keep the header row.")
        let exact = try await Self.call(server, "memory.save", domain.merging(["text": .string(copy)]) { _, new in new }, cwd: nil)
        XCTAssertEqual(try T.structured(exact)["action"], .string("created"))
        let between = try await Self.call(server, "memory.wrapup", points, cwd: nil)
        XCTAssertEqual(try Self.listed(between, key: "pendingCorrections", field: "id"), [reworded.id])
        let rewritten = try await Self.call(server, "memory.save", domain.merging([
            "text": .string("Deployments of Relay go through stable."), "correctionId": .string(reworded.id)
        ]) { _, new in new }, cwd: nil)
        XCTAssertEqual(try T.structured(rewritten)["action"], .string("created"))
        XCTAssertNil(try T.structured(rewritten)["correctionNotice"])
        let after = try await Self.call(server, "memory.wrapup", points, cwd: nil)
        XCTAssertNil(try T.structured(after)["pendingCorrections"])
        let publicWrapup = try await Self.call(server, "memory.wrapup", Self.points)
        XCTAssertEqual(try Self.listed(publicWrapup, key: "pendingCorrections", field: "id"), [publicID])
    }

    func testSaveAsAnUpdatePromotesTheCorrection() async throws {
        let vault = try V()
        try vault.write("notes/release.md", V.note(
            id: V.ulid(1), title: "Release branch", body: "The release branch is called stable."
        ))
        let engine = try vault.engine(judge: ScriptedJudge(relation: .update))
        await engine.reconcile()
        let server = Self.server(engine, writes: true)
        let correction = "The release branch is called stable and tagged."
        let id = try await Self.record(server, correction).id
        let saved = try await Self.call(server, "memory.save", ["text": .string(correction)])
        XCTAssertEqual(try T.structured(saved)["action"], .string("superseded"))
        let wrapup = try await Self.call(server, "memory.wrapup", Self.points)
        XCTAssertNil(try T.structured(wrapup)["pendingCorrections"])
        let context = try await Self.call(server, "memory.context")
        XCTAssertEqual(try Self.listed(context, field: "id"), [id])
    }
}
