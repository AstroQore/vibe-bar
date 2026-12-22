import XCTest
@testable import VibeBarCore

/// The Sessions page's per-session numbers come from the structure parse;
/// the Usage page's from the cost scanner's ledger rows. These tests feed
/// one synthetic log to both and expect the same bill. Every id, path and
/// number is made up.
final class SessionStructureUsageAccuracyTests: XCTestCase {
    private var home: URL!
    private let now = ISO8601DateFormatter().date(from: "2026-05-01T12:00:00Z")!

    override func setUpWithError() throws {
        home = try SessionStructureFixtures.temporaryDirectory("usage-accuracy")
        PricingResolver.testOverride = PricingHardcoded.fallback
    }

    override func tearDownWithError() throws {
        PricingResolver.testOverride = nil
        try? FileManager.default.removeItem(at: home)
    }

    private func stamp(_ second: Int) -> String { SessionStructureFixtures.stamp(second) }

    private func line(_ second: Int, _ type: String, _ payload: [String: Any]) -> String {
        SessionStructureFixtures.jsonLine(["timestamp": stamp(second), "type": type, "payload": payload])
    }

    private func usage(_ input: Int, _ cached: Int, _ output: Int, tier: String? = nil) -> [String: Any] {
        var value: [String: Any] = ["input_tokens": input, "cached_input_tokens": cached, "output_tokens": output]
        if let tier { value["service_tier"] = tier }
        return value
    }

    private func codexCost(_ model: String, _ input: Int, _ cached: Int, _ output: Int, tier: String) -> Double {
        let entry = CostPricingContext().codexEntry(for: model, serviceTier: tier)!
        return CostUsagePricing.codexCostUSD(pricing: entry, inputTokens: input, cachedInputTokens: cached,
                                             outputTokens: output, serviceTier: tier)!
    }

    // MARK: - S1: Codex service tier

    /// A rollout whose tier is only in `thread_settings_applied` and changes
    /// mid-session; an auxiliary model with no Ultrafast price; a record that
    /// takes its paired `token_count`'s tier; and a record naming its own.
    private func tieredRollout() -> [String] {
        let thread = SessionStructureFixtures.codexThreadID
        var total = (input: 0, cached: 0, output: 0)
        func tokenCount(_ second: Int, _ input: Int, _ cached: Int, _ output: Int, tier: String? = nil) -> String {
            total = (total.input + input, total.cached + cached, total.output + output)
            var info: [String: Any] = [
                "total_token_usage": usage(total.input, total.cached, total.output),
                "last_token_usage": usage(input, cached, output)
            ]
            if let tier { info["service_tier"] = tier }
            return line(second, "event_msg", ["type": "token_count", "info": info])
        }
        func record(_ second: Int, _ id: String, _ model: String, _ value: [String: Any]) -> String {
            line(second, "token_usage_record", ["thread_id": thread, "response_id": id, "model": model, "usage": value])
        }
        func settings(_ second: Int, _ tier: String) -> String {
            line(second, "event_msg", ["type": "thread_settings_applied", "thread_id": thread,
                                       "thread_settings": ["model": "gpt-6-astra", "service_tier": tier]])
        }
        return [
            line(0, "session_meta", ["id": thread, "cwd": "/Users/example/project", "originator": "codex_cli_rs"]),
            settings(1, "ultrafast"),
            line(2, "event_msg", ["type": "task_started", "turn_id": "turn-1"]),
            line(3, "turn_context", ["turn_id": "turn-1", "model": "gpt-6-astra"]),
            record(4, "resp-1", "gpt-6-astra", usage(1_000, 200, 50)),
            tokenCount(5, 1_000, 200, 50),
            // An auxiliary request on a model without an Ultrafast price.
            record(6, "resp-2", "gpt-6.3-astra", usage(500, 0, 20)),
            line(7, "event_msg", ["type": "task_complete", "turn_id": "turn-1"]),
            settings(8, "priority"),
            line(9, "event_msg", ["type": "task_started", "turn_id": "turn-2"]),
            // A turn that names no tier keeps the thread's.
            line(10, "turn_context", ["turn_id": "turn-2", "model": "gpt-6-astra"]),
            record(11, "resp-3", "gpt-6-astra", usage(2_000, 0, 100)),
            // Its snapshot names a tier: the record is billed at it.
            tokenCount(12, 2_000, 0, 100, tier: "ultrafast"),
            record(13, "resp-4", "gpt-6-astra", usage(300, 0, 10, tier: "default")),
            record(14, "resp-5", "gpt-6-astra", usage(400, 100, 10)),
            line(15, "event_msg", ["type": "task_complete", "turn_id": "turn-2"])
        ]
    }

    private var expectedTieredCost: Double {
        codexCost("gpt-6-astra", 1_000, 200, 50, tier: "ultrafast")
            + codexCost("gpt-6.3-astra", 500, 0, 20, tier: "default")
            + codexCost("gpt-6-astra", 2_000, 0, 100, tier: "ultrafast")
            + codexCost("gpt-6-astra", 300, 0, 10, tier: "default")
            + codexCost("gpt-6-astra", 400, 100, 10, tier: "priority")
    }

    func testCodexStructureBillsTheThreadSettingsTier() throws {
        let models = PricingHardcoded.fallback.providers.codex.models
        XCTAssertNotNil(models["gpt-6-astra"]?.ultrafast)
        XCTAssertNotNil(models["gpt-6.3-astra"])
        XCTAssertNil(models["gpt-6.3-astra"]?.ultrafast)
        let url = try SessionStructureFixtures.write(
            tieredRollout(), to: home.appendingPathComponent("rollout-2026-05-01T10-00-00-\(SessionStructureFixtures.codexThreadID).jsonl")
        )
        let structure = try XCTUnwrap(CodexSessionStructureParser.parse(fileURL: url))
        XCTAssertEqual(structure.stats.usageSource, .responseRecords)
        XCTAssertEqual(try XCTUnwrap(structure.stats.estimatedCostUSD), expectedTieredCost, accuracy: 1e-12)
        XCTAssertFalse(structure.stats.hasUnpricedUsage)
        // The auxiliary request is priced under its own model.
        let auxiliary = try XCTUnwrap(structure.stats.modelUsage.first { $0.model == "gpt-6.3-astra" })
        XCTAssertEqual(try XCTUnwrap(auxiliary.costUSD), codexCost("gpt-6.3-astra", 500, 0, 20, tier: "default"), accuracy: 1e-12)
    }

    func testCodexStructureAndCostScannerAgreeOnTheBill() async throws {
        let sessions = home.appendingPathComponent(".codex/sessions/2026/05/01")
        let url = try SessionStructureFixtures.write(
            tieredRollout(),
            to: sessions.appendingPathComponent("rollout-2026-05-01T10-00-00-\(SessionStructureFixtures.codexThreadID).jsonl")
        )
        let scanned = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now)
        let scannerCost = try XCTUnwrap(scanned?.allTimeCostUSD)
        let structure = try XCTUnwrap(CodexSessionStructureParser.parse(fileURL: url))
        XCTAssertEqual(scannerCost, expectedTieredCost, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(structure.stats.estimatedCostUSD), scannerCost, accuracy: 1e-12)
    }

    func testCodexBillingTierKeepsAuxiliaryModelsUndetermined() {
        let models = PricingHardcoded.fallback.providers.codex.models
        XCTAssertEqual(CostUsagePricing.codexBillingTier(explicit: nil, inherited: "ultrafast", model: "gpt-6-astra", models: models), "ultrafast")
        XCTAssertNil(CostUsagePricing.codexBillingTier(explicit: nil, inherited: "ultrafast", model: "gpt-6.3-astra", models: models))
        XCTAssertEqual(CostUsagePricing.codexBillingTier(explicit: nil, inherited: "priority", model: "gpt-6.3-astra", models: models), "priority")
        XCTAssertEqual(CostUsagePricing.codexBillingTier(explicit: "fast", inherited: "ultrafast", model: "gpt-6.3-astra", models: models), "fast")
    }

    // MARK: - Claude fixtures

    private let sessionID = SessionStructureFixtures.claudeSessionID
    private var projectDir: URL { home.appendingPathComponent(".claude/projects/-Users-example-project") }
    private var mainLog: URL { projectDir.appendingPathComponent("\(sessionID).jsonl") }
    private var subagentsDir: URL { projectDir.appendingPathComponent("\(sessionID)/subagents") }

    private func claudeAssistant(
        _ second: Int, message: String, request: String, model: String = "claude-sonnet-4-5",
        usage: [String: Any], sidechain: Bool = false, agentID: String? = nil, blocks: [[String: Any]]? = nil
    ) -> String {
        var object: [String: Any] = [
            "type": "assistant", "uuid": "u-\(message)", "parentUuid": NSNull(), "sessionId": sessionID,
            "timestamp": stamp(second), "requestId": request, "isSidechain": sidechain,
            "cwd": "/Users/example/project",
            "message": ["id": message, "role": "assistant", "model": model, "usage": usage,
                        "content": blocks ?? [["type": "text", "text": "Done."]]]
        ]
        if let agentID { object["agentId"] = agentID }
        return SessionStructureFixtures.jsonLine(object)
    }

    private func claudePrompt(_ second: Int, _ text: String, sidechain: Bool = false, agentID: String? = nil) -> String {
        var object: [String: Any] = [
            "type": "user", "uuid": "p-\(second)", "parentUuid": NSNull(), "sessionId": sessionID,
            "timestamp": stamp(second), "isSidechain": sidechain, "cwd": "/Users/example/project",
            "message": ["role": "user", "content": text]
        ]
        if let agentID { object["agentId"] = agentID }
        return SessionStructureFixtures.jsonLine(object)
    }

    private func oneHourUsage(_ input: Int, read: Int, write: Int, oneHour: Int, output: Int, speed: String? = nil) -> [String: Any] {
        var value: [String: Any] = [
            "input_tokens": input, "cache_read_input_tokens": read, "cache_creation_input_tokens": write,
            "output_tokens": output,
            "cache_creation": ["ephemeral_1h_input_tokens": oneHour, "ephemeral_5m_input_tokens": write - oneHour]
        ]
        if let speed { value["speed"] = speed }
        return value
    }

    private func claudeCost(_ input: Int, read: Int, write: Int, oneHour: Int, output: Int, fast: Bool = false) -> Double {
        let entry = CostPricingContext().claudeEntry(for: "claude-sonnet-4-5")!
        return CostUsagePricing.claudeCostUSD(pricing: entry, inputTokens: input, cacheReadInputTokens: read,
                                              cacheCreationInputTokens: write, outputTokens: output, isFast: fast,
                                              cacheCreation1hInputTokens: oneHour)
    }

    // MARK: - S2: Claude one-hour cache writes

    func testClaudeStructurePricesOneHourCacheWrites() throws {
        try SessionStructureFixtures.write([
            claudePrompt(0, "Summarise the build log"),
            claudeAssistant(1, message: "msg_1", request: "req_1",
                            usage: oneHourUsage(10, read: 1_000, write: 4_000, oneHour: 3_000, output: 200))
        ], to: mainLog)
        let structure = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        let expected = claudeCost(10, read: 1_000, write: 4_000, oneHour: 3_000, output: 200)
        XCTAssertGreaterThan(expected, claudeCost(10, read: 1_000, write: 4_000, oneHour: 0, output: 200))
        XCTAssertEqual(try XCTUnwrap(structure.stats.estimatedCostUSD), expected, accuracy: 1e-12)
    }

    // MARK: - S3: Workflow agents

    private func writeAgent(_ folder: URL, id: String, meta: [String: Any], second: Int, message: String, usage: [String: Any]) throws {
        try SessionStructureFixtures.write([
            claudePrompt(second, "Task for \(id)", sidechain: true, agentID: id),
            claudeAssistant(second + 1, message: message, request: "req_\(message)", usage: usage, sidechain: true, agentID: id)
        ], to: folder.appendingPathComponent("agent-\(id).jsonl"))
        try SessionStructureFixtures.write([SessionStructureFixtures.jsonLine(meta)],
                                           to: folder.appendingPathComponent("agent-\(id).meta.json"))
    }

    /// Main log with an Agent call and a Workflow call; one direct agent,
    /// two workflow agents in one run, a run journal, a model-calls record.
    private func writeSessionWithAgents(decoy: Bool = false) throws {
        try SessionStructureFixtures.write([
            claudePrompt(0, "Audit the tools"),
            claudeAssistant(1, message: "msg_main", request: "req_main",
                            usage: oneHourUsage(20, read: 2_000, write: 1_000, oneHour: 600, output: 100),
                            blocks: [
                                ["type": "tool_use", "id": "toolu_agent", "name": "Agent",
                                 "input": ["description": "Scan", "subagent_type": "general-purpose"]],
                                ["type": "tool_use", "id": "toolu_wf", "name": "Workflow",
                                 "input": ["name": "audit", "args": ["scope": "tools"]]]
                            ])
        ], to: mainLog)
        try writeAgent(subagentsDir, id: "a0000000000000001",
                       meta: ["agentType": "general-purpose", "description": "Scan"],
                       second: 2, message: "msg_a1", usage: oneHourUsage(5, read: 100, write: 50, oneHour: 50, output: 10))
        let run = subagentsDir.appendingPathComponent("workflows/wf_00000000-001")
        try writeAgent(run, id: "a0000000000000002",
                       meta: ["agentType": "workflow-subagent", "description": "audit:tools", "workflowPhase": "Audit"],
                       second: 4, message: "msg_w1", usage: oneHourUsage(7, read: 300, write: 0, oneHour: 0, output: 30, speed: "fast"))
        try writeAgent(run, id: "a0000000000000003",
                       meta: ["agentType": "workflow-subagent", "description": "audit:docs"],
                       second: 6, message: "msg_w2", usage: oneHourUsage(9, read: 0, write: 200, oneHour: 100, output: 40))
        try SessionStructureFixtures.write([SessionStructureFixtures.jsonLine(["type": "phase", "name": "Audit"])],
                                           to: run.appendingPathComponent("journal.jsonl"))
        // Deeper than the one fixed workflow level: never an agent here.
        if decoy {
            try writeAgent(run.appendingPathComponent("nested"), id: "a0000000000000009",
                       meta: [:], second: 8, message: "msg_deep", usage: oneHourUsage(1, read: 0, write: 0, oneHour: 0, output: 1))
        }
        let calls = subagentsDir.appendingPathComponent("model-calls/calls.jsonl.record")
        try SessionStructureFixtures.write([
            SessionStructureFixtures.jsonLine(["type": "attachment", "sessionId": sessionID, "timestamp": stamp(10),
                                               "attachment": ["type": "model_call", "sent": ["model": "claude-sonnet-4-5"]]]),
            SessionStructureFixtures.jsonLine(["type": "attachment", "sessionId": sessionID, "timestamp": stamp(11),
                                               "attachment": ["type": "model_call",
                                                              "came": ["requestId": "req_call_1",
                                                                       "usage": oneHourUsage(3, read: 0, write: 0, oneHour: 0, output: 300)]]])
        ], to: calls)
    }

    private var mainSummary: SessionSummary {
        SessionSummary(provider: .claude, sessionID: sessionID, lastActiveAt: now, sourcePath: mainLog.path,
                       sizeBytes: SessionFileFingerprint.of(path: mainLog.path)?.size ?? 0)
    }

    func testWorkflowAgentsAreListedAsSubagents() throws {
        try writeSessionWithAgents(decoy: true)
        let entries = ClaudeSubagentFiles.list(parentLog: mainLog.path)
        XCTAssertEqual(Set(entries.map(\.agentID)), ["a0000000000000001", "a0000000000000002", "a0000000000000003"])
        let workflow = try XCTUnwrap(entries.first { $0.agentID == "a0000000000000002" })
        XCTAssertEqual(workflow.workflowRunID, "wf_00000000-001")
        XCTAssertEqual(workflow.agentType, "workflow-subagent")
        XCTAssertEqual(workflow.description, "audit:tools")
        XCTAssertNil(entries.first { $0.agentID == "a0000000000000001" }?.workflowRunID)

        // Opened by agent id, a workflow agent resolves to its run folder
        // and parses as a subagent of the session.
        let path = try XCTUnwrap(ClaudeSubagentFiles.path(agentID: "a0000000000000003", parentLog: mainLog.path))
        XCTAssertTrue(path.hasSuffix("subagents/workflows/wf_00000000-001/agent-a0000000000000003.jsonl"))
        XCTAssertNil(ClaudeSubagentFiles.path(agentID: "a0000000000000009", parentLog: mainLog.path))
        let child = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: URL(fileURLWithPath: path)))
        XCTAssertEqual(child.stats.kind, .subagent)
        XCTAssertEqual(child.stats.parentID, sessionID)
        XCTAssertEqual(child.sessionID, "a0000000000000003")
        XCTAssertGreaterThan(child.stats.totalUsage.total, 0)
        // A workflow agent's transcript is never itself a parent folder.
        XCTAssertNil(ClaudeSubagentFiles.directory(forParentLog: path))
    }

    func testWorkflowToolCallIsASubagentStep() throws {
        try writeSessionWithAgents()
        let structure = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        let steps = structure.turns.flatMap(\.steps)
        let workflow = try XCTUnwrap(steps.first { $0.name == "Workflow" })
        XCTAssertEqual(workflow.kind, .subagent)
        XCTAssertEqual(workflow.argsSummary, "audit")
        XCTAssertNil(workflow.childSessionID)
        XCTAssertEqual(structure.stats.subagentCount, 2)
    }

    // MARK: - S4: a session's total includes its agents

    func testSessionTotalsFoldInAgentFilesAndMatchTheCostScanner() async throws {
        try writeSessionWithAgents()
        let store = SessionStructureStore(url: home.appendingPathComponent("session_structure.sqlite3"))
        let service = SessionStructureService(store: store)
        let fetched = await service.stats(for: mainSummary)
        let stats = try XCTUnwrap(fetched)

        let main = claudeCost(20, read: 2_000, write: 1_000, oneHour: 600, output: 100)
        let agents = claudeCost(5, read: 100, write: 50, oneHour: 50, output: 10)
            + claudeCost(7, read: 300, write: 0, oneHour: 0, output: 30, fast: true)
            + claudeCost(9, read: 0, write: 200, oneHour: 100, output: 40)
        let calls = claudeCost(3, read: 0, write: 0, oneHour: 0, output: 300)
        XCTAssertEqual(try XCTUnwrap(stats.estimatedCostUSD), main + agents + calls, accuracy: 1e-12)
        let offMain = SessionStructure.TokenUsage(input: 5 + 7 + 9 + 3, cacheWrite: 50 + 200, cacheRead: 100 + 300, output: 10 + 30 + 40 + 300)
        XCTAssertEqual(stats.sidechainUsage, offMain)
        XCTAssertEqual(stats.totalTokens, stats.totalUsage.total)
        XCTAssertEqual(stats.totalUsage.output, 100 + offMain.output)
        // Turns stay the main log's own.
        XCTAssertEqual(stats.turnCount, 1)

        // The agents' own rows were written while folding.
        let agentPath = subagentsDir.appendingPathComponent("workflows/wf_00000000-001/agent-a0000000000000002.jsonl").path
        let agentFingerprint = try XCTUnwrap(SessionFileFingerprint.of(path: agentPath))
        let agentRecord = await store.record(forPath: agentPath, fingerprint: agentFingerprint)
        XCTAssertEqual(agentRecord?.stats.kind, .subagent)

        // The ledger's reading of the same files.
        let scanned = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now)
        XCTAssertEqual(try XCTUnwrap(scanned?.allTimeCostUSD), main + agents + calls, accuracy: 1e-12)
    }

    private var fullBill: Double {
        claudeCost(20, read: 2_000, write: 1_000, oneHour: 600, output: 100)
            + claudeCost(5, read: 100, write: 50, oneHour: 50, output: 10)
            + claudeCost(7, read: 300, write: 0, oneHour: 0, output: 30, fast: true)
            + claudeCost(9, read: 0, write: 200, oneHour: 100, output: 40)
            + claudeCost(3, read: 0, write: 0, oneHour: 0, output: 300)
    }

    private func makeStore() -> SessionStructureStore {
        SessionStructureStore(url: home.appendingPathComponent("session_structure.sqlite3"))
    }

    // MARK: - S5: workflow agents are not threads of the list

    func testWorkflowAgentRowsAreLeftOutOfThreadCounts() async throws {
        try writeSessionWithAgents()
        let store = makeStore()
        _ = await SessionStructureService(store: store).stats(for: mainSummary)
        let workflowAgent = subagentsDir.appendingPathComponent("workflows/wf_00000000-001/agent-a0000000000000002.jsonl").path
        let fingerprint = try XCTUnwrap(SessionFileFingerprint.of(path: workflowAgent))
        let agentRecord = await store.record(forPath: workflowAgent, fingerprint: fingerprint)
        XCTAssertEqual(agentRecord?.stats.kind, .subagent, "the fold wrote the workflow agent's row")
        let threads = await store.threadPaths()
        XCTAssertEqual(threads, [:])
        let counts = await store.threadKindCounts()
        XCTAssertEqual(counts.count, 0)
    }

    // MARK: - S6: one set of agent files for the total and the tree

    func testSymlinkedAgentTranscriptIsNeitherCountedNorListed() async throws {
        try writeSessionWithAgents()
        let outside = home.appendingPathComponent("elsewhere/agent-a0000000000000007.jsonl")
        try SessionStructureFixtures.write([
            claudeAssistant(20, message: "msg_link", request: "req_link", usage: oneHourUsage(50, read: 0, write: 0, oneHour: 0, output: 5_000),
                            sidechain: true, agentID: "a0000000000000007")
        ], to: outside)
        try FileManager.default.createSymbolicLink(
            at: subagentsDir.appendingPathComponent("agent-a0000000000000007.jsonl"), withDestinationURL: outside
        )
        XCTAssertFalse(ClaudeSubagentFiles.list(parentLog: mainLog.path).contains { $0.agentID == "a0000000000000007" })
        XCTAssertEqual(ClaudeSubagentUsage.files(parentLog: mainLog.path).transcripts.count, 3)
        let fetched = await SessionStructureService(store: makeStore()).stats(for: mainSummary)
        let stats = try XCTUnwrap(fetched)
        XCTAssertEqual(try XCTUnwrap(stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
    }

    // MARK: - S7: the fold's parse budget converges

    func testBudgetedFoldIsALowerBoundUntilLaterFoldsComplete() async throws {
        try writeSessionWithAgents()
        let store = makeStore()
        var passes = 0
        var stats: SessionStats
        repeat {
            var structure = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
            await SessionStructureService.foldClaudeSubagentUsage(
                into: &structure, parentLog: mainLog.path, store: store, parseByteBudget: 1
            )
            stats = structure.stats
            passes += 1
            if passes < 3 {
                // One new transcript per pass: the rest wait, and say so.
                XCTAssertTrue(stats.isIncompleteSubagentFold, "pass \(passes)")
                XCTAssertTrue(stats.hasUnpricedUsage, "pass \(passes)")
                XCTAssertLessThan(try XCTUnwrap(stats.estimatedCostUSD), fullBill)
            }
        } while stats.isIncompleteSubagentFold && passes < 10
        XCTAssertEqual(passes, 3)
        XCTAssertFalse(stats.hasUnpricedUsage)
        XCTAssertEqual(try XCTUnwrap(stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
        XCTAssertEqual(stats.subagentFoldSignature, ClaudeSubagentUsage.snapshot(parentLog: mainLog.path)?.signature)
        XCTAssertNotEqual(stats.subagentFoldSignature, 0)

        // Every transcript now answers from its row: nothing left to parse.
        var again = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &again, parentLog: mainLog.path, store: store, parseByteBudget: 0)
        XCTAssertEqual(again.stats, stats)
    }

    /// A parent row stored from a budgeted fold is listed as a lower bound,
    /// and `refresh` folds it again rather than calling it up to date.
    func testServiceRefreshesARowWhoseFoldStoppedAtTheBudget() async throws {
        try writeSessionWithAgents()
        let store = makeStore()
        var partial = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &partial, parentLog: mainLog.path, store: store, parseByteBudget: 1)
        let fingerprint = try XCTUnwrap(SessionFileFingerprint.of(path: mainLog.path))
        await store.upsert(SessionStructureRecord(structure: partial, fingerprint: fingerprint))

        let service = SessionStructureService(store: store)
        let before = await service.listings(for: [mainSummary])
        XCTAssertEqual(before[mainLog.path]?.isIncomplete, true)
        let report = await service.refresh(summaries: [mainSummary])
        XCTAssertEqual(report.parsed, 1)
        XCTAssertEqual(report.upToDate, 0)
        let afterListings = await service.listings(for: [mainSummary])
        let after = try XCTUnwrap(afterListings[mainLog.path])
        XCTAssertFalse(after.isIncomplete)
        XCTAssertEqual(try XCTUnwrap(after.stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
    }

    // MARK: - S8: agents writing while the main log is idle

    func testRecentSessionPicksUpAgentWritesWithoutAMainLogWrite() async throws {
        try writeSessionWithAgents()
        let service = SessionStructureService(store: makeStore())
        _ = await service.refresh(summaries: [mainSummary])
        let first = await service.listings(for: [mainSummary])
        XCTAssertEqual(try XCTUnwrap(first[mainLog.path]?.stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
        let mainBefore = SessionFileFingerprint.of(path: mainLog.path)

        // A new workflow run starts; the main log is not written.
        let run = subagentsDir.appendingPathComponent("workflows/wf_00000000-002")
        try writeAgent(run, id: "a0000000000000004", meta: ["agentType": "workflow-subagent"],
                       second: 30, message: "msg_w3", usage: oneHourUsage(11, read: 0, write: 0, oneHour: 0, output: 70))
        XCTAssertEqual(SessionFileFingerprint.of(path: mainLog.path), mainBefore)

        let stale = await service.listings(for: [mainSummary])
        XCTAssertNil(stale[mainLog.path], "a row the agents moved past is asked for again")
        let report = await service.refresh(summaries: [mainSummary])
        XCTAssertEqual(report.parsed, 1)
        let updatedListings = await service.listings(for: [mainSummary])
        let updated = try XCTUnwrap(updatedListings[mainLog.path])
        XCTAssertEqual(try XCTUnwrap(updated.stats.estimatedCostUSD),
                       fullBill + claudeCost(11, read: 0, write: 0, oneHour: 0, output: 70), accuracy: 1e-12)
        // Unchanged since: up to date, no further look needed.
        let settled = await service.refresh(summaries: [mainSummary])
        XCTAssertEqual(settled.upToDate, 1)
    }

    /// A session idle past the window is not looked at: its folder is not
    /// listed on every pass.
    func testIdleSessionIsNotCheckedForAgentWrites() async throws {
        try writeSessionWithAgents()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7 * 3_600)],
                                              ofItemAtPath: mainLog.path)
        let service = SessionStructureService(store: makeStore())
        _ = await service.refresh(summaries: [mainSummary])
        try writeAgent(subagentsDir.appendingPathComponent("workflows/wf_00000000-002"), id: "a0000000000000004",
                       meta: [:], second: 30, message: "msg_w3", usage: oneHourUsage(11, read: 0, write: 0, oneHour: 0, output: 70))
        let listed = await service.listings(for: [mainSummary])
        XCTAssertEqual(try XCTUnwrap(listed[mainLog.path]?.stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
        let report = await service.refresh(summaries: [mainSummary])
        XCTAssertEqual(report.upToDate, 1)
    }

    func testParserVersionInvalidatesOlderRows() {
        XCTAssertGreaterThanOrEqual(SessionStructure.parserVersion, 11)
    }
}
