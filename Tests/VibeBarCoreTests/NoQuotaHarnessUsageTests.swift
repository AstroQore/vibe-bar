import CryptoKit
import XCTest
@testable import VibeBarCore

/// Usage of the harnesses that draw on no tracked quota (DeepSeek Harness,
/// OpenCode, WorkBuddy, CodeBuddy Code) and of Mistral Vibe's unified store:
/// read through agent-session-kit's `SessionUsageReporting`, stored under
/// `ToolType.noQuotaHarness` / `.mistralVibe`, priced by the model each
/// record names.
final class NoQuotaHarnessUsageTests: XCTestCase {
    private var home: URL!
    private let scanNow = Date(timeIntervalSince1970: 1_780_100_000)

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarNoQuota-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        PricingResolver.testOverride = nil
        try? FileManager.default.removeItem(at: home)
    }

    private func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func line(_ object: [String: Any]) -> String {
        String(decoding: json(object), as: UTF8.self)
    }

    // MARK: - Pricing

    private func pinPricing() {
        let base = PricingHardcoded.fallback
        var claude = base.providers.claude.models
        claude["claude-test-4"] = .init(input: 3e-6, output: 15e-6, cacheCreation: 3.75e-6, cacheRead: 0.3e-6)
        var mistral = base.providers.mistral.models
        mistral["mistral-test-medium"] = .init(input: 1e-6, output: 2e-6, cacheRead: 0.1e-6)
        PricingResolver.testOverride = PricingDataSet(
            schemaVersion: base.schemaVersion,
            updatedAt: "test-no-quota",
            calculationVersion: base.calculationVersion,
            providers: .init(
                codex: base.providers.codex,
                claude: .init(displayName: "Anthropic", models: claude),
                gemini: base.providers.gemini,
                grok: base.providers.grok,
                antigravity: base.providers.antigravity,
                muse: base.providers.muse,
                mistral: .init(displayName: "Mistral AI", models: mistral),
                cognition: base.providers.cognition
            )
        )
    }

    /// A first-party provider is looked up in its own table only; a provider
    /// with no table stays unpriced; a gateway is peeled off down to the
    /// model id's family; an unknown model is never priced.
    func testModelLabelsResolveByProviderThenModelFamily() {
        pinPricing()
        func resolves(_ label: String) -> Bool { CostUsagePricing.noQuotaHarnessPricing(for: label) != nil }
        XCTAssertTrue(resolves("anthropic/claude-test-4"))
        XCTAssertTrue(resolves("claude-test-4"))
        XCTAssertTrue(resolves("my-proxy/claude-test-4"), "a gateway serves the model's own family")
        XCTAssertTrue(resolves("my-proxy/anthropic/claude-test-4"))
        XCTAssertTrue(resolves("mistral/mistral-test-medium"))
        XCTAssertFalse(resolves("anthropic/claude-not-listed"))
        XCTAssertFalse(resolves("deepseek/claude-test-4"), "a table-less first party never borrows rates")
        XCTAssertFalse(resolves("deepseek/deepseek-v9"))
        XCTAssertFalse(resolves("minimax/MiniMax-M9"))
        XCTAssertFalse(resolves("my-proxy/ollama/qwen9-coder"))
        XCTAssertFalse(resolves("deepSeekHarness-unknown"))

        // Cache writes are billed as writes for Claude; output includes reasoning.
        let cost = CostUsagePricing.noQuotaHarnessCostUSD(
            model: "anthropic/claude-test-4", inputTokens: 1_000, cacheReadTokens: 2_000,
            cacheWriteTokens: 100, outputTokens: 50
        )
        XCTAssertEqual(try XCTUnwrap(cost), 1_000 * 3e-6 + 2_000 * 0.3e-6 + 100 * 3.75e-6 + 50 * 15e-6, accuracy: 1e-12)
        XCTAssertTrue(CostUsagePricing.canRepriceAggregate(tool: .noQuotaHarness, model: "anthropic/claude-test-4"))
        XCTAssertFalse(CostUsagePricing.canRepriceAggregate(tool: .noQuotaHarness, model: "deepseek/deepseek-v9"))
    }

    func testModelLabelCarriesTheProviderOnce() {
        XCTAssertEqual(CostUsageScanner.noQuotaHarnessModelLabel(provider: "anthropic", model: "claude-x", harness: .openCode),
                       "anthropic/claude-x")
        XCTAssertEqual(CostUsageScanner.noQuotaHarnessModelLabel(provider: "cpa", model: "cpa/claude-x", harness: .openCode),
                       "cpa/claude-x")
        XCTAssertEqual(CostUsageScanner.noQuotaHarnessModelLabel(provider: nil, model: "claude-x", harness: .openCode),
                       "claude-x")
        XCTAssertEqual(CostUsageScanner.noQuotaHarnessModelLabel(provider: "deepseek", model: nil, harness: .deepSeekHarness),
                       "deepSeekHarness-unknown")
    }

    // MARK: - WorkBuddy / CodeBuddy Code

    @discardableResult
    private func codeBuddyLog(id: String, lines: [String]) throws -> URL {
        let directory = home.appendingPathComponent(".codebuddy/projects/Users-example-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(id).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func reply(_ id: String, at seconds: Double, input: Int, output: Int, cached: Int = 0,
                       written: Int = 0, total: Int? = nil, sessionID: String) -> String {
        var usage: [String: Any] = ["inputTokens": input, "outputTokens": output,
                                    "inputTokensDetails": [["cached_tokens": cached]]]
        if written > 0 { usage["cacheCreationTokens"] = written }
        if let total { usage["totalTokens"] = total }
        return line([
            "sessionId": sessionID, "cwd": "/Users/example/proj", "type": "message", "role": "assistant",
            "timestamp": seconds * 1_000, "content": [["type": "output_text", "text": "done"]],
            "providerData": ["messageId": id, "model": "anthropic/claude-test-4", "usage": usage]
        ])
    }

    /// A CodeBuddy Code reply is a `.noQuotaHarness` row under its own
    /// harness, keyed by its session; a reply whose raw usage cannot be a
    /// real bill is left out rather than counted wrong.
    func testCodeBuddyRepliesReachTheLedgerAndImplausibleShapesAreSkipped() async throws {
        pinPricing()
        let session = "0c0debdd-0000-4000-8000-00000000c0de"
        let start = scanNow.timeIntervalSince1970 - 3_600
        try codeBuddyLog(id: session, lines: [
            line(["sessionId": session, "cwd": "/Users/example/proj", "type": "message", "role": "user",
                  "timestamp": start * 1_000, "content": [["type": "input_text", "text": "hello"]]]),
            reply("m1", at: start + 10, input: 1_200, output: 80, cached: 700, written: 100, total: 1_280, sessionID: session),
            // Cached plus written above the whole input: not a real bill.
            reply("m2", at: start + 20, input: 100, output: 5, cached: 90, written: 50, sessionID: session),
            // A total that matches neither convention.
            reply("m3", at: start + 30, input: 500, output: 5, total: 9_999, sessionID: session),
        ])
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("NoQuotaCodeBuddy")
        defer { try? FileManager.default.removeItem(at: directory) }

        let snapshot = await CostUsageScanner.scan(tool: .noQuotaHarness, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        XCTAssertEqual(snapshot?.scanCoverage?.isComplete, true)

        var filter = UsageLedgerFixtures.wideFilter(around: scanNow)
        filter.harnesses = [.codeBuddy]
        let summary = try await ledger.summary(filter)
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.freshInput, 400)
        XCTAssertEqual(summary.cacheRead, 700)
        XCTAssertEqual(summary.cacheCreation, 100)
        XCTAssertEqual(summary.output, 80)
        XCTAssertEqual(summary.unpricedRequests, 0)
        XCTAssertGreaterThan(summary.costMicros ?? 0, 0)

        let rows = try await ledger.requestPage(filter, pageSize: 10).rows
        XCTAssertEqual(rows.map(\.tool), [.noQuotaHarness])
        XCTAssertEqual(rows.map(\.harness), [.codeBuddy])
        XCTAssertEqual(rows.map(\.model), ["anthropic/claude-test-4"])

        // Filtering by a quota tool never reaches these rows.
        var byTool = UsageLedgerFixtures.wideFilter(around: scanNow)
        byTool.tools = [.claude]
        let claudeOnly = try await ledger.summary(byTool)
        XCTAssertEqual(claudeOnly.requests, 0)
    }

    func testWorkBuddyPlausibilityRules() {
        XCTAssertTrue(CostUsageScanner.workBuddyUsageIsPlausible(["inputTokens": 10, "outputTokens": 1]))
        XCTAssertTrue(CostUsageScanner.workBuddyUsageIsPlausible([
            "inputTokens": 1_000, "outputTokens": 10, "totalTokens": 1_010,
            "inputTokensDetails": [["cached_tokens": 600]]
        ]))
        XCTAssertFalse(CostUsageScanner.workBuddyUsageIsPlausible([
            "inputTokens": 100, "outputTokens": 1, "inputTokensDetails": [["cached_tokens": 200]]
        ]))
        XCTAssertFalse(CostUsageScanner.workBuddyUsageIsPlausible(["inputTokens": 100, "outputTokens": 1, "totalTokens": 50]))
        XCTAssertFalse(CostUsageScanner.workBuddyUsageIsPlausible(["inputTokens": -1, "outputTokens": 1]))
    }

    /// A session that cannot be read leaves its rows alone and marks the
    /// pass incomplete; once it is readable again its rows are replaced as a
    /// set, never added to.
    func testRereadSessionReplacesItsRows() async throws {
        let session = "1c0debdd-0000-4000-8000-00000000c0de"
        let start = scanNow.timeIntervalSince1970 - 3_600
        let log = try codeBuddyLog(id: session, lines: [
            reply("m1", at: start, input: 100, output: 10, sessionID: session)
        ])
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("NoQuotaReread")
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = await CostUsageScanner.scan(tool: .noQuotaHarness, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        try (([reply("m1", at: start, input: 100, output: 10, sessionID: session),
               reply("m2", at: start + 5, input: 300, output: 30, sessionID: session)]
              .joined(separator: "\n")) + "\n").write(to: log, atomically: true, encoding: .utf8)
        _ = await CostUsageScanner.scan(tool: .noQuotaHarness, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.freshInput, 400)
    }

    /// A session re-read with nothing left to count — its replies removed,
    /// or every one now implausible — empties its rows: the empty batch
    /// still names the session's source.
    func testSessionWithNothingLeftToCountEmptiesItsRows() async throws {
        let session = "2c0debdd-0000-4000-8000-00000000c0de"
        let start = scanNow.timeIntervalSince1970 - 3_600
        let log = try codeBuddyLog(id: session, lines: [
            reply("m1", at: start, input: 100, output: 10, sessionID: session)
        ])
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("NoQuotaEmptied")
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = await CostUsageScanner.scan(tool: .noQuotaHarness, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        var summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 1)

        try ([reply("m1", at: start, input: 10, output: 1, cached: 50, sessionID: session)]
            .joined(separator: "\n") + "\n").write(to: log, atomically: true, encoding: .utf8)
        let snapshot = await CostUsageScanner.scan(tool: .noQuotaHarness, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        XCTAssertEqual(snapshot?.scanCoverage?.isComplete, true)
        summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 0, "the stale reply is replaced by nothing")
        XCTAssertEqual(summary.realTotalTokens, 0)
    }

    // MARK: - Mistral Vibe unified store

    private var vibeRoot: URL { home.appendingPathComponent(".vibe/logs/session", isDirectory: true) }

    @discardableResult
    private func unifiedSession(id: String, input: Int, cached: Int, output: Int,
                                createdAt: Double, updatedAt: Double, model: String? = nil) throws -> URL {
        let directory = vibeRoot.appendingPathComponent("unified/\(id)", isDirectory: true)
        let generation = directory.appendingPathComponent("generations/0000000000000020", isDirectory: true)
        let chunks = directory.appendingPathComponent("chunks", isDirectory: true)
        for url in [generation, chunks, directory.appendingPathComponent("journal", isDirectory: true)] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let entries = json([["id": "e1", "type": "message", "role": "user", "createdAt": createdAt * 1_000,
                             "content": [["type": "text", "text": "hi"]]]])
        let reference = SHA256.hash(data: entries).map { String(format: "%02x", $0) }.joined()
        try entries.write(to: chunks.appendingPathComponent("\(reference).json"))
        try json([
            "session_id": id, "generation": "0000000000000020", "snapshot_sequence": 20,
            "manifest_version": 1, "created_at": "2026-06-01T00:00:00Z", "execution_state": "quiescent",
            "projection_state": ["path": "generations/0000000000000020/projection-state.json", "sha256": "x",
                                 "chunks": [reference]],
            "checkpoint": ["path": "generations/0000000000000020/checkpoint.json", "sha256": "x", "chunks": []],
            "runtime_state": ["path": "generations/0000000000000020/runtime-state.json", "sha256": "x", "chunks": NSNull()],
            "recovery_journal_segment": ["path": "journal/0000000000000021.jsonl", "first_sequence": 21]
        ]).write(to: generation.appendingPathComponent("manifest.json"))
        try json([
            "projection_state_version": 1, "session_id": id,
            "snapshot": [
                "format": "harness.public-session-state/v1",
                "history": ["entries": [], "range": "latest"],
                "session": [
                    "id": id, "title": NSNull(), "titleSource": "auto", "preview": "hi",
                    "createdAt": createdAt * 1_000, "updatedAt": updatedAt * 1_000,
                    "parentSessionId": NSNull(), "rootSessionId": id, "status": ["type": "idle"],
                    "tokenUsage": ["inputTokens": input, "cachedInputTokens": cached, "outputTokens": output,
                                   "totalTokens": input + output]
                ]
            ]
        ]).write(to: generation.appendingPathComponent("projection-state.json"))
        try json([
            "runtime_state_version": 3, "session_id": id,
            "identity": ["session_id": id, "depth": 0, "kind": "root"],
            "session_metadata": ["cwd": "/Users/example/proj", "active_model": "an-alias"]
        ]).write(to: generation.appendingPathComponent("runtime-state.json"))
        try "".write(to: directory.appendingPathComponent("journal/0000000000000021.jsonl"), atomically: true, encoding: .utf8)
        if let model {
            try json(["config": ["model_name": model]]).write(to: directory.appendingPathComponent("meta.json"))
        }
        let current = directory.appendingPathComponent("CURRENT")
        try json([
            "store_format": "mistral.vibe.unified-session-store/v1", "store_format_minor": 4, "session_id": id,
            "generation": "0000000000000020", "snapshot_sequence": 20, "manifest_sha256": "x"
        ]).write(to: current)
        return current
    }

    private func legacySession(directoryName: String, sessionID: String, prompt: Int, start: String) throws -> URL {
        let directory = vibeRoot.appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let meta: [String: Any] = [
            "session_id": sessionID, "start_time": start, "end_time": start,
            "config": ["active_model": "m", "models": ["m": ["name": "mistral-test-medium"]]],
            "stats": ["session_prompt_tokens": prompt, "session_cached_tokens": 0, "session_completion_tokens": 10]
        ]
        let url = directory.appendingPathComponent("meta.json")
        try json(meta).write(to: url)
        try "".write(to: directory.appendingPathComponent("messages.jsonl"), atomically: true, encoding: .utf8)
        return url
    }

    /// A unified session's running total is one row dated at the session's
    /// start, replaced (never added to) as it grows; without a model id it
    /// stays unpriced, with one it is priced at Mistral's rates.
    func testUnifiedSessionsAreCountedOnceAndDatedAtTheirStart() async throws {
        pinPricing()
        let created = scanNow.timeIntervalSince1970 - 2 * 86_400
        let first = "7e57ab1e-0000-4000-8000-00000000c0de"
        let second = "7e57ab1e-0000-4000-8000-00000000beef"
        try unifiedSession(id: first, input: 1_000, cached: 400, output: 50, createdAt: created, updatedAt: created + 60)
        try unifiedSession(id: second, input: 2_000, cached: 0, output: 20, createdAt: created, updatedAt: created + 60,
                           model: "mistral-test-medium")
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("VibeUnified")
        defer { try? FileManager.default.removeItem(at: directory) }

        let snapshot = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        XCTAssertEqual(snapshot?.scanCoverage?.isComplete, true)
        var summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.freshInput, 600 + 2_000)
        XCTAssertEqual(summary.cacheRead, 400)
        XCTAssertEqual(summary.unpricedRequests, 1, "an alias is not a model id")
        let rows = try await ledger.requestPage(UsageLedgerFixtures.wideFilter(around: scanNow), pageSize: 10).rows
        XCTAssertEqual(Set(rows.map(\.model)), ["mistral-vibe-unknown", "mistral-test-medium"])
        XCTAssertEqual(Set(rows.map { Int($0.date.timeIntervalSince1970) }), [Int(created)])

        // The session grows: its one row takes the new total.
        let current = try unifiedSession(id: first, input: 5_000, cached: 400, output: 500,
                                         createdAt: created, updatedAt: created + 600)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(120)],
            ofItemAtPath: current.deletingLastPathComponent()
                .appendingPathComponent("generations/0000000000000020/projection-state.json").path
        )
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: current.path)
        _ = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.freshInput, 4_600 + 2_000)
        XCTAssertEqual(summary.output, 500 + 20)
    }

    /// A unified session whose usage is gone on a re-read empties its row:
    /// the empty batch names the session by its directory.
    func testUnifiedSessionWithNoUsageLeftEmptiesItsRow() async throws {
        let id = "7e57ab1e-0000-4000-8000-0000000000aa"
        let created = scanNow.timeIntervalSince1970 - 86_400
        let current = try unifiedSession(id: id, input: 1_000, cached: 0, output: 10, createdAt: created, updatedAt: created + 60)
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("VibeUnifiedEmptied")
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        var summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 1)

        try unifiedSession(id: id, input: 0, cached: 0, output: 0, createdAt: created, updatedAt: created + 600)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(180)], ofItemAtPath: current.path)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(180)],
            ofItemAtPath: current.deletingLastPathComponent()
                .appendingPathComponent("generations/0000000000000020/projection-state.json").path
        )
        _ = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 0)
    }

    /// A moved session whose unified copy is found but cannot be read keeps
    /// its legacy rows and its usage, and the pass is incomplete; once the
    /// copy reads, it takes over.
    func testUnreadableUnifiedCopyLeavesTheLegacySessionCounted() async throws {
        pinPricing()
        let id = "cccc3333-0000-4000-8000-000000000003"
        let created = scanNow.timeIntervalSince1970 - 86_400
        let startISO = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: created))
        try legacySession(directoryName: "session_20260528_000000_cccc3333", sessionID: id, prompt: 3_000, start: startISO)
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("VibeUnreadableUnified")
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)

        // The unified copy appears, but its projection is not readable yet.
        let current = try unifiedSession(id: id, input: 3_500, cached: 0, output: 15, createdAt: created, updatedAt: created + 60)
        let projection = current.deletingLastPathComponent()
            .appendingPathComponent("generations/0000000000000020/projection-state.json")
        try Data("{torn".utf8).write(to: projection)
        let snapshot = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        XCTAssertEqual(snapshot?.scanCoverage?.isComplete, false)
        XCTAssertEqual(snapshot?.allTimeRequests, 1, "the legacy copy still counts")
        var summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.freshInput, 3_000)

        // Readable now: the unified copy replaces the legacy one.
        try unifiedSession(id: id, input: 3_500, cached: 0, output: 15, createdAt: created, updatedAt: created + 60)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(180)], ofItemAtPath: projection.path)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(180)], ofItemAtPath: current.path)
        _ = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.freshInput, 3_500)
    }

    /// A legacy session Vibe carried into the unified store is counted from
    /// the unified copy only, and the rows its legacy `meta.json` wrote
    /// before the move are cleared.
    func testLegacySessionMovedToUnifiedIsNotCountedTwice() async throws {
        pinPricing()
        let id = "aaaa1111-0000-4000-8000-000000000001"
        let created = scanNow.timeIntervalSince1970 - 86_400
        let startISO = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: created))
        try legacySession(directoryName: "session_20260528_000000_aaaa1111", sessionID: id, prompt: 3_000, start: startISO)
        try legacySession(directoryName: "session_20260528_000000_bbbb2222", sessionID: "bbbb2222-0000-4000-8000-000000000002",
                          prompt: 700, start: startISO)
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("VibeMoved")
        defer { try? FileManager.default.removeItem(at: directory) }

        _ = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        var summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 2)

        // Vibe moves the first session into the unified store.
        try unifiedSession(id: id, input: 3_500, cached: 0, output: 15, createdAt: created, updatedAt: created + 60)
        let snapshot = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(summary.requests, 2, "one row for the moved session, one for the other")
        XCTAssertEqual(summary.freshInput, 3_500 + 700)
        XCTAssertEqual(snapshot?.allTimeRequests, 2)
        // A later pass changes nothing.
        _ = await CostUsageScanner.scan(tool: .mistralVibe, homeDirectory: home.path, now: scanNow, eventSink: ledger)
        let again = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: scanNow))
        XCTAssertEqual(again.requests, 2)
        XCTAssertEqual(again.freshInput, 3_500 + 700)
    }
}
