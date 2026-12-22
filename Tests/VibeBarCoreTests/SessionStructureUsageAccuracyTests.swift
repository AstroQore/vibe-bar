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

    /// A record first billed at a tier its model has no price for, then
    /// re-priced at the tier its paired `token_count` names, is a priced
    /// request: the session reports no unpriced usage.
    func testRecordRepricedFromItsSnapshotIsNoLongerUnpriced() async throws {
        XCTAssertNil(PricingHardcoded.fallback.providers.codex.models["gpt-5"]?.ultrafast)
        let thread = SessionStructureFixtures.codexThreadID
        let lines = [
            line(0, "session_meta", ["id": thread, "cwd": "/Users/example/project", "originator": "codex_cli_rs"]),
            line(1, "event_msg", ["type": "thread_settings_applied", "thread_id": thread,
                                  "thread_settings": ["model": "gpt-5", "service_tier": "ultrafast"]]),
            line(2, "event_msg", ["type": "task_started", "turn_id": "turn-1"]),
            line(3, "turn_context", ["turn_id": "turn-1", "model": "gpt-5"]),
            line(4, "token_usage_record", ["thread_id": thread, "response_id": "resp-1", "model": "gpt-5",
                                           "usage": usage(1_000, 200, 50)]),
            line(5, "event_msg", ["type": "token_count", "info": [
                "total_token_usage": usage(1_000, 200, 50), "last_token_usage": usage(1_000, 200, 50),
                "service_tier": "priority"
            ]]),
            line(6, "event_msg", ["type": "task_complete", "turn_id": "turn-1"])
        ]
        let url = try SessionStructureFixtures.write(
            lines, to: home.appendingPathComponent(".codex/sessions/2026/05/01/rollout-2026-05-01T10-00-00-\(thread).jsonl")
        )
        let structure = try XCTUnwrap(CodexSessionStructureParser.parse(fileURL: url))
        let expected = codexCost("gpt-5", 1_000, 200, 50, tier: "priority")
        XCTAssertFalse(structure.stats.hasUnpricedUsage)
        XCTAssertEqual(try XCTUnwrap(structure.stats.estimatedCostUSD), expected, accuracy: 1e-12)
        XCTAssertNotNil(structure.stats.modelUsage.first { $0.model == "gpt-5" }?.costUSD)
        let scanned = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now)
        XCTAssertEqual(try XCTUnwrap(scanned?.allTimeCostUSD), expected, accuracy: 1e-12)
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
            if passes < 4 {
                // One new transcript per pass, then the model-calls record
                // on a pass of its own (it spends the same budget): the
                // rest wait, and say so.
                XCTAssertTrue(stats.isIncompleteSubagentFold, "pass \(passes)")
                XCTAssertTrue(stats.hasUnpricedUsage, "pass \(passes)")
                XCTAssertLessThan(try XCTUnwrap(stats.estimatedCostUSD), fullBill)
            }
        } while stats.isIncompleteSubagentFold && passes < 10
        XCTAssertEqual(passes, 4)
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

    // MARK: - S7b: an agent transcript that cannot be read yet

    /// A transcript with a fingerprint that the parser cannot read leaves
    /// the fold a lower bound that later checks retry; restoring access
    /// (size and mtime unchanged) then completes it.
    func testUnreadableAgentTranscriptKeepsTheFoldIncompleteUntilItCanBeRead() async throws {
        try writeSessionWithAgents()
        let agent = subagentsDir.appendingPathComponent("agent-a0000000000000001.jsonl")
        let before = try XCTUnwrap(SessionFileFingerprint.of(path: agent.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: agent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: agent.path) }
        try XCTSkipIf(FileManager.default.isReadableFile(atPath: agent.path), "permissions are not enforced here")

        let store = makeStore()
        var partial = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &partial, parentLog: mainLog.path, store: store)
        XCTAssertTrue(partial.stats.isIncompleteSubagentFold)
        XCTAssertTrue(partial.stats.hasUnpricedUsage)
        XCTAssertLessThan(try XCTUnwrap(partial.stats.estimatedCostUSD), fullBill)
        let mainFingerprint = try XCTUnwrap(SessionFileFingerprint.of(path: mainLog.path))
        XCTAssertTrue(ClaudeSubagentUsage.needsRefold(
            stats: partial.stats, parentLog: mainLog.path, fingerprint: mainFingerprint,
            now: now.addingTimeInterval(30 * 24 * 3_600)
        ), "an idle session is still retried")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: agent.path)
        XCTAssertEqual(SessionFileFingerprint.of(path: agent.path), before)
        var complete = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &complete, parentLog: mainLog.path, store: store)
        XCTAssertFalse(complete.stats.isIncompleteSubagentFold)
        XCTAssertFalse(complete.stats.hasUnpricedUsage)
        XCTAssertEqual(try XCTUnwrap(complete.stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
    }

    /// The model-calls record that cannot be read is not an empty record:
    /// the fold stays a lower bound and is retried.
    func testUnreadableModelCallsRecordKeepsTheFoldIncomplete() async throws {
        try writeSessionWithAgents()
        let calls = subagentsDir.appendingPathComponent("model-calls/calls.jsonl.record")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: calls.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: calls.path) }
        try XCTSkipIf(FileManager.default.isReadableFile(atPath: calls.path), "permissions are not enforced here")

        let store = makeStore()
        var partial = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &partial, parentLog: mainLog.path, store: store)
        XCTAssertTrue(partial.stats.isIncompleteSubagentFold)
        XCTAssertTrue(partial.stats.hasUnpricedUsage)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: calls.path)
        var complete = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &complete, parentLog: mainLog.path, store: store)
        XCTAssertFalse(complete.stats.isIncompleteSubagentFold)
        XCTAssertEqual(try XCTUnwrap(complete.stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
    }

    /// Past `maxFiles` transcripts the rest are never read: the total is
    /// marked a lower bound, and the fold is not retried for it.
    func testMoreTranscriptsThanTheFoldReadsIsALowerBound() async throws {
        try writeSessionWithAgents()
        let present = ClaudeSubagentUsage.files(parentLog: mainLog.path).transcripts.count
        for index in 0...(ClaudeSubagentUsage.maxFiles - present) {
            let name = String(format: "agent-b%015d.jsonl", index)
            FileManager.default.createFile(atPath: subagentsDir.appendingPathComponent(name).path, contents: Data())
        }
        let files = ClaudeSubagentUsage.files(parentLog: mainLog.path)
        XCTAssertTrue(files.truncated)
        XCTAssertEqual(files.transcripts.count, ClaudeSubagentUsage.maxFiles)

        var folded = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &folded, parentLog: mainLog.path, store: makeStore())
        XCTAssertTrue(folded.stats.hasUnpricedUsage)
        XCTAssertFalse(folded.stats.isIncompleteSubagentFold)
    }

    /// A session folded at exactly `maxFiles` transcripts that then gets
    /// one more: the signature counts every transcript, so the fold is
    /// redone and the total becomes a lower bound the list marks — and is
    /// then left alone, because nothing later completes it.
    func testATranscriptAddedPastTheCutIsNoticedAndMarkedWithoutEndlessRefolds() async throws {
        try writeSessionWithAgents()
        let present = ClaudeSubagentUsage.files(parentLog: mainLog.path).transcripts.count
        func addEmpty(_ index: Int) {
            let name = String(format: "agent-b%015d.jsonl", index)
            FileManager.default.createFile(atPath: subagentsDir.appendingPathComponent(name).path, contents: Data())
        }
        for index in 0..<(ClaudeSubagentUsage.maxFiles - present) { addEmpty(index) }
        XCTAssertFalse(ClaudeSubagentUsage.files(parentLog: mainLog.path).truncated)

        let store = makeStore()
        var exact = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &exact, parentLog: mainLog.path, store: store)
        XCTAssertFalse(exact.stats.isIncompleteSubagentFold)
        XCTAssertNil(exact.stats.subagentFoldTruncated)
        XCTAssertFalse(SessionStructureListing(structure: exact).isLowerBound)

        let readBefore = ClaudeSubagentUsage.files(parentLog: mainLog.path).transcripts
        // Listed last (a later workflow run), so every file the fold reads
        // stays the same.
        let lateRun = subagentsDir.appendingPathComponent("workflows/wf_99999999-999", isDirectory: true)
        try FileManager.default.createDirectory(at: lateRun, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: lateRun.appendingPathComponent("agent-c000000000000001.jsonl").path,
                                       contents: Data())
        XCTAssertEqual(ClaudeSubagentUsage.files(parentLog: mainLog.path).transcripts, readBefore)
        XCTAssertTrue(ClaudeSubagentUsage.files(parentLog: mainLog.path).truncated)
        let mainFingerprint = try XCTUnwrap(SessionFileFingerprint.of(path: mainLog.path))
        let clock = Date()
        XCTAssertTrue(ClaudeSubagentUsage.needsRefold(
            stats: exact.stats, parentLog: mainLog.path, fingerprint: mainFingerprint, now: clock
        ), "a transcript past the cut changes the signature")

        var refolded = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &refolded, parentLog: mainLog.path, store: store)
        XCTAssertEqual(refolded.stats.subagentFoldTruncated, true)
        XCTAssertTrue(refolded.stats.hasUnpricedUsage)
        let listing = SessionStructureListing(structure: refolded)
        XCTAssertTrue(listing.isLowerBound, "the list marks the tokens with +")
        XCTAssertFalse(listing.isIncomplete)
        XCTAssertFalse(listing.wantsRefresh)
        XCTAssertFalse(ClaudeSubagentUsage.needsRefold(
            stats: refolded.stats, parentLog: mainLog.path, fingerprint: mainFingerprint, now: clock
        ), "a truncated fold is not redone while nothing changes")
    }

    /// An agent folder that is there but cannot be listed is not an empty
    /// one: the fold stays a lower bound and is retried — idle or not —
    /// until the folder can be read, then completes.
    func testAnUnlistableAgentFolderKeepsTheFoldIncompleteUntilItCanBeListed() async throws {
        try writeSessionWithAgents()
        let run = subagentsDir.appendingPathComponent("workflows/wf_00000000-001")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: run.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: run.path) }
        try XCTSkipIf((try? FileManager.default.contentsOfDirectory(atPath: run.path)) != nil,
                      "permissions are not enforced here")

        let snapshot = try XCTUnwrap(ClaudeSubagentUsage.snapshot(parentLog: mainLog.path))
        XCTAssertFalse(snapshot.complete)
        XCTAssertEqual(snapshot.transcripts.count, 1, "the direct agent is still seen")

        let store = makeStore()
        var partial = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &partial, parentLog: mainLog.path, store: store)
        XCTAssertTrue(partial.stats.isIncompleteSubagentFold)
        XCTAssertTrue(partial.stats.hasUnpricedUsage)
        XCTAssertLessThan(try XCTUnwrap(partial.stats.estimatedCostUSD), fullBill)
        let mainFingerprint = try XCTUnwrap(SessionFileFingerprint.of(path: mainLog.path))
        XCTAssertTrue(ClaudeSubagentUsage.needsRefold(
            stats: partial.stats, parentLog: mainLog.path, fingerprint: mainFingerprint,
            now: Date().addingTimeInterval(30 * 24 * 3_600)
        ), "an idle session is still retried")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: run.path)
        var complete = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &complete, parentLog: mainLog.path, store: store)
        XCTAssertFalse(complete.stats.isIncompleteSubagentFold)
        XCTAssertFalse(complete.stats.hasUnpricedUsage)
        XCTAssertEqual(try XCTUnwrap(complete.stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
    }

    /// The same for `subagents/` itself when it holds nothing listable, and
    /// a session with no agent folder at all stays complete and empty.
    func testAnUnlistableSubagentsFolderIsNotAnEmptyOne() async throws {
        try SessionStructureFixtures.write([
            claudePrompt(0, "Audit the tools"),
            claudeAssistant(1, message: "msg_main", request: "req_main",
                            usage: oneHourUsage(20, read: 2_000, write: 1_000, oneHour: 600, output: 100))
        ], to: mainLog)
        let none = try XCTUnwrap(ClaudeSubagentUsage.snapshot(parentLog: mainLog.path))
        XCTAssertTrue(none.complete, "no folder: nothing to read, and that is known")
        var plain = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &plain, parentLog: mainLog.path, store: makeStore())
        XCTAssertEqual(plain.stats.subagentFoldSignature, 0)

        try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: subagentsDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: subagentsDir.path) }
        try XCTSkipIf((try? FileManager.default.contentsOfDirectory(atPath: subagentsDir.path)) != nil,
                      "permissions are not enforced here")
        // The row folded before the folder appeared has the same signature
        // (nothing listed, then and now): it must still be folded again.
        let mainFingerprint = try XCTUnwrap(SessionFileFingerprint.of(path: mainLog.path))
        XCTAssertTrue(ClaudeSubagentUsage.needsRefold(
            stats: plain.stats, parentLog: mainLog.path, fingerprint: mainFingerprint, now: Date()
        ))
        var blocked = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: mainLog))
        await SessionStructureService.foldClaudeSubagentUsage(into: &blocked, parentLog: mainLog.path, store: makeStore())
        XCTAssertTrue(blocked.stats.isIncompleteSubagentFold)
        XCTAssertTrue(blocked.stats.hasUnpricedUsage)
    }

    // MARK: - S7c: one response in the main log and in an agent file

    /// Older Claude Code wrote a sidechain inline in the main log and to
    /// its agent file. The cost scanner keeps the main log's copy of a
    /// response both carry; the session total keeps the same one.
    func testResponseInInlineSidechainAndAgentFileCountsOnceLikeTheCostScanner() async throws {
        let agentID = "a0000000000000001"
        try SessionStructureFixtures.write([
            claudePrompt(0, "Audit the tools"),
            claudeAssistant(1, message: "msg_main", request: "req_main",
                            usage: oneHourUsage(20, read: 2_000, write: 1_000, oneHour: 600, output: 100)),
            claudePrompt(2, "Task", sidechain: true, agentID: agentID),
            claudeAssistant(3, message: "msg_dup", request: "req_dup",
                            usage: oneHourUsage(5, read: 100, write: 50, oneHour: 50, output: 10),
                            sidechain: true, agentID: agentID)
        ], to: mainLog)
        try SessionStructureFixtures.write([
            claudePrompt(2, "Task", sidechain: true, agentID: agentID),
            claudeAssistant(3, message: "msg_dup", request: "req_dup",
                            usage: oneHourUsage(500, read: 900, write: 0, oneHour: 0, output: 900),
                            sidechain: true, agentID: agentID),
            claudeAssistant(4, message: "msg_own", request: "req_own",
                            usage: oneHourUsage(9, read: 0, write: 200, oneHour: 100, output: 40),
                            sidechain: true, agentID: agentID)
        ], to: subagentsDir.appendingPathComponent("agent-\(agentID).jsonl"))

        let store = makeStore()
        let fetched = await SessionStructureService(store: store).stats(for: mainSummary)
        let stats = try XCTUnwrap(fetched)
        let expected = claudeCost(20, read: 2_000, write: 1_000, oneHour: 600, output: 100)
            + claudeCost(5, read: 100, write: 50, oneHour: 50, output: 10)
            + claudeCost(9, read: 0, write: 200, oneHour: 100, output: 40)
        let scanned = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now)
        XCTAssertEqual(try XCTUnwrap(scanned?.allTimeCostUSD), expected, accuracy: 1e-12, "the ledger")
        XCTAssertEqual(try XCTUnwrap(stats.estimatedCostUSD), expected, accuracy: 1e-12, "the session")
        XCTAssertEqual(stats.totalTokens, scanned?.allTimeTokens)
        XCTAssertFalse(stats.isIncompleteSubagentFold)

        // The agent's own row, when listed, still reads its whole file.
        let agentPath = subagentsDir.appendingPathComponent("agent-\(agentID).jsonl")
        let child = try XCTUnwrap(ClaudeSessionStructureParser.parse(fileURL: agentPath))
        XCTAssertEqual(child.stats.totalUsage.output, 900 + 40)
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
        // A row the agents moved past still shows what was folded, and is
        // asked for again.
        XCTAssertEqual(stale[mainLog.path]?.needsRefresh, true)
        XCTAssertEqual(try XCTUnwrap(stale[mainLog.path]?.stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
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

// MARK: - Review fixes

extension SessionStructureUsageAccuracyTests {
    // MARK: R2: a fold the agents moved past keeps answering

    /// Agents keep writing between every refresh and the list's next look —
    /// what an active Workflow session does. The row keeps its last folded
    /// total each time (never vanishes), and settles on the exact total
    /// once the agents stop.
    func testListingKeepsTheLastTotalWhileAgentsWriteAndConverges() async throws {
        try writeSessionWithAgents()
        let service = SessionStructureService(store: makeStore())
        var expected = fullBill
        var lastShown = 0.0
        for round in 0..<3 {
            _ = await service.refresh(summaries: [mainSummary])
            // An agent writes after the fold took its snapshot.
            let run = subagentsDir.appendingPathComponent("workflows/wf_00000000-1\(round)0")
            try writeAgent(run, id: "a00000000000001\(round)0", meta: ["agentType": "workflow-subagent"],
                           second: 40 + round * 4, message: "msg_r\(round)",
                           usage: oneHourUsage(1, read: 0, write: 0, oneHour: 0, output: 10))
            let listed = await service.listings(for: [mainSummary])
            let shown = try XCTUnwrap(listed[mainLog.path], "round \(round): the row keeps its total")
            let cost = try XCTUnwrap(shown.stats.estimatedCostUSD)
            XCTAssertEqual(cost, expected, accuracy: 1e-12, "round \(round): the last fold's total")
            XCTAssertGreaterThanOrEqual(cost, lastShown)
            XCTAssertTrue(shown.wantsRefresh, "round \(round): asked for again")
            lastShown = cost
            expected += claudeCost(1, read: 0, write: 0, oneHour: 0, output: 10)
        }
        _ = await service.refresh(summaries: [mainSummary])
        let settled = await service.listings(for: [mainSummary])
        let final = try XCTUnwrap(settled[mainLog.path])
        XCTAssertFalse(final.wantsRefresh)
        XCTAssertEqual(try XCTUnwrap(final.stats.estimatedCostUSD), expected, accuracy: 1e-12)
    }

    /// The detail view's reads answer at once with what is on hand and fold
    /// the agents' newer writes in behind it, for the sidecar row and for a
    /// full structure kept in memory alike.
    func testDetailReadsPickUpAgentWritesBehindAFreshMainLog() async throws {
        try writeSessionWithAgents()
        let service = SessionStructureService(store: makeStore())
        let first = await service.structure(for: mainSummary, detail: .full)
        XCTAssertEqual(try XCTUnwrap(first?.stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
        let firstOutline = await service.outline(for: mainSummary)
        XCTAssertEqual(try XCTUnwrap(firstOutline?.stats.estimatedCostUSD), fullBill, accuracy: 1e-12)
        await service.waitForScheduledRefolds()

        try writeAgent(subagentsDir.appendingPathComponent("workflows/wf_00000000-002"), id: "a0000000000000004",
                       meta: ["agentType": "workflow-subagent"], second: 30, message: "msg_w3",
                       usage: oneHourUsage(11, read: 0, write: 0, oneHour: 0, output: 70))
        let updatedBill = fullBill + claudeCost(11, read: 0, write: 0, oneHour: 0, output: 70)

        // Answered right away from memory; the refold runs behind it.
        let cached = await service.structure(for: mainSummary, detail: .full)
        XCTAssertNotNil(cached?.stats.estimatedCostUSD)
        await service.waitForScheduledRefolds()
        let full = await service.structure(for: mainSummary, detail: .full)
        XCTAssertEqual(try XCTUnwrap(full?.stats.estimatedCostUSD), updatedBill, accuracy: 1e-12)
        XCTAssertEqual(full?.turns.count, first?.turns.count, "the fold never changes the main log's turns")
        let outline = await service.outline(for: mainSummary)
        XCTAssertEqual(try XCTUnwrap(outline?.stats.estimatedCostUSD), updatedBill, accuracy: 1e-12)

        // A second service (nothing in memory) reads the refolded row.
        let fresh = await SessionStructureService(store: makeStore()).outline(for: mainSummary)
        XCTAssertEqual(try XCTUnwrap(fresh?.stats.estimatedCostUSD), updatedBill, accuracy: 1e-12)
    }

    // MARK: R4: no link is followed on the way down

    private var callsBill: Double { claudeCost(3, read: 0, write: 0, oneHour: 0, output: 300) }
    private var workflowBill: Double {
        claudeCost(7, read: 300, write: 0, oneHour: 0, output: 30, fast: true)
            + claudeCost(9, read: 0, write: 200, oneHour: 100, output: 40)
    }

    /// Move `subagents/<name>` out of the session and link it back.
    private func relinkOutside(_ name: String) throws {
        let inside = subagentsDir.appendingPathComponent(name)
        let outside = home.appendingPathComponent("elsewhere/\(name)")
        try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: inside, to: outside)
        try FileManager.default.createSymbolicLink(at: inside, withDestinationURL: outside)
    }

    func testLinkedWorkflowsFolderIsNeitherListedNorCounted() async throws {
        try writeSessionWithAgents()
        try relinkOutside("workflows")
        XCTAssertEqual(ClaudeSubagentFiles.list(parentLog: mainLog.path).map(\.agentID), ["a0000000000000001"])
        XCTAssertEqual(ClaudeSubagentUsage.files(parentLog: mainLog.path).transcripts.count, 1)
        XCTAssertNil(ClaudeSubagentFiles.path(agentID: "a0000000000000002", parentLog: mainLog.path))
        let fetched = await SessionStructureService(store: makeStore()).stats(for: mainSummary)
        let cost = try XCTUnwrap(fetched?.estimatedCostUSD)
        XCTAssertEqual(cost, fullBill - workflowBill, accuracy: 1e-12)
        // The ledger's walk does not descend through the link either.
        let scanned = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now)
        XCTAssertEqual(try XCTUnwrap(scanned?.allTimeCostUSD), cost, accuracy: 1e-12)
    }

    func testLinkedModelCallsFolderIsNotCounted() async throws {
        try writeSessionWithAgents()
        try relinkOutside("model-calls")
        XCTAssertNil(ClaudeSubagentUsage.files(parentLog: mainLog.path).modelCalls)
        let fetched = await SessionStructureService(store: makeStore()).stats(for: mainSummary)
        let cost = try XCTUnwrap(fetched?.estimatedCostUSD)
        XCTAssertEqual(cost, fullBill - callsBill, accuracy: 1e-12)
        let scanned = await CostUsageScanner.scan(tool: .claude, homeDirectory: home.path, now: now)
        XCTAssertEqual(try XCTUnwrap(scanned?.allTimeCostUSD), cost, accuracy: 1e-12)
    }

    func testLinkedSubagentFolderIsNotWalked() throws {
        try writeSessionWithAgents()
        let sessionFolder = subagentsDir.deletingLastPathComponent()
        let outside = home.appendingPathComponent("elsewhere/session")
        try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: sessionFolder, to: outside)
        try FileManager.default.createSymbolicLink(at: sessionFolder, withDestinationURL: outside)
        XCTAssertTrue(ClaudeSubagentFiles.list(parentLog: mainLog.path).isEmpty)
        let files = ClaudeSubagentUsage.files(parentLog: mainLog.path)
        XCTAssertTrue(files.transcripts.isEmpty)
        XCTAssertNil(files.modelCalls)
        XCTAssertNil(ClaudeSubagentFiles.path(agentID: "a0000000000000001", parentLog: mainLog.path))
    }

    // MARK: R3: a Codex rollout's carried-in snapshot

    private func codexLine(_ second: Int, _ type: String, _ payload: [String: Any]) -> String {
        line(second, type, payload)
    }

    private func tokenCount(_ second: Int, total: (Int, Int, Int), last: (Int, Int, Int)) -> String {
        line(second, "event_msg", ["type": "token_count", "info": [
            "total_token_usage": usage(total.0, total.1, total.2),
            "last_token_usage": usage(last.0, last.1, last.2)
        ]])
    }

    /// A resumed / compacted thread: its first `token_count` — written
    /// before the first `task_started` — carries the previous thread's last
    /// request. With `records`, the file's own request also has a
    /// `token_usage_record`; the carried-in snapshot has none.
    private func inheritedSnapshotRollout(records: Bool, taskEvents: Bool = true) -> [String] {
        let thread = SessionStructureFixtures.codexThreadID
        var lines = [
            codexLine(0, "session_meta", ["id": thread, "cwd": "/Users/example/project", "originator": "codex_cli_rs"]),
            codexLine(1, "turn_context", ["turn_id": "turn-0", "model": "gpt-6-astra"]),
            // The carried-in state: a big counter, and its last request.
            tokenCount(2, total: (50_000, 10_000, 2_000), last: (8_000, 1_000, 500))
        ]
        if taskEvents { lines.append(codexLine(3, "event_msg", ["type": "task_started", "turn_id": "turn-1"])) }
        lines.append(codexLine(4, "turn_context", ["turn_id": "turn-1", "model": "gpt-6-astra"]))
        if records {
            lines.append(codexLine(5, "token_usage_record", ["thread_id": thread, "response_id": "resp-1",
                                                             "model": "gpt-6-astra", "usage": usage(1_000, 200, 60)]))
        }
        lines.append(tokenCount(6, total: (51_000, 10_200, 2_060), last: (1_000, 200, 60)))
        if taskEvents { lines.append(codexLine(7, "event_msg", ["type": "task_complete", "turn_id": "turn-1"])) }
        return lines
    }

    private func reconcileCodex(_ lines: [String], expected: Double, file: StaticString = #filePath, line: UInt = #line) async throws {
        let url = try SessionStructureFixtures.write(
            lines, to: home.appendingPathComponent(".codex/sessions/2026/05/01/rollout-2026-05-01T10-00-00-\(SessionStructureFixtures.codexThreadID).jsonl")
        )
        let structure = try XCTUnwrap(CodexSessionStructureParser.parse(fileURL: url))
        let scanned = await CostUsageScanner.scan(tool: .codex, homeDirectory: home.path, now: now)
        let scannerCost = try XCTUnwrap(scanned?.allTimeCostUSD)
        XCTAssertEqual(scannerCost, expected, accuracy: 1e-12, "the ledger", file: file, line: line)
        XCTAssertEqual(try XCTUnwrap(structure.stats.estimatedCostUSD), scannerCost, accuracy: 1e-12,
                       "the session structure", file: file, line: line)
    }

    func testCarriedInSnapshotIsLeftOutLikeTheLedgerWithoutRecords() async throws {
        try await reconcileCodex(inheritedSnapshotRollout(records: false),
                                 expected: codexCost("gpt-6-astra", 1_000, 200, 60, tier: "default"))
    }

    func testCarriedInSnapshotIsLeftOutLikeTheLedgerWithRecords() async throws {
        try await reconcileCodex(inheritedSnapshotRollout(records: true),
                                 expected: codexCost("gpt-6-astra", 1_000, 200, 60, tier: "default"))
    }

    /// The oldest format — no turn ever starts, nothing is recorded per
    /// response — has nothing to tell a carried-in snapshot apart by: both
    /// readings count it.
    func testRolloutWithoutTurnsOrRecordsStillCountsItsFirstSnapshot() async throws {
        try await reconcileCodex(inheritedSnapshotRollout(records: false, taskEvents: false),
                                 expected: codexCost("gpt-6-astra", 8_000, 1_000, 500, tier: "default")
                                    + codexCost("gpt-6-astra", 1_000, 200, 60, tier: "default"))
    }
}
