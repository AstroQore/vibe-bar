import XCTest
@testable import VibeBarCore

final class GrokDesktopHookTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var base: URL { VibeBarLocalStore.baseDirectory(homeDirectory: home.path) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    private func payload(_ id: String = "turn", event: String = "stop") -> Data {
        Data(#"""
        {"input_tokens":99898,"output_tokens":839,"cache_read_tokens":70272,"cache_write_tokens":10,
         "model_id":"unknown-test","conversation_id":"desktop","generation_id":"\#(id)",
         "hook_event_name":"\#(event)","status":"completed","loop_count":1,
         "text":"private","transcript_path":"private","user_email":"private",
         "workspace_roots":["private"],"model_params":{"a":"private"}}
        """#.utf8)
    }

    private func turn(_ id: String = "turn") throws -> GrokDesktopTurn {
        try JSONDecoder().decode(GrokDesktopTurn.self, from: payload(id))
    }

    @discardableResult
    private func invoke(_ data: Data) throws -> TimeInterval {
        let url = home.appendingPathComponent("stdin")
        try data.write(to: url)
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let out = Pipe()
        let start = ProcessInfo.processInfo.systemUptime
        let code = GrokDesktopHook.run(home: home.path, input: input.fileDescriptor,
                                       output: out.fileHandleForWriting.fileDescriptor)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        try out.fileHandleForWriting.close()
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out.fileHandleForReading.readDataToEndOfFile(), Data("{}\n".utf8))
        return elapsed
    }

    func testReceiverConsentBoundsPrivacyAndDuplicates() throws {
        XCTAssertFalse(AppSettings.default.grokDesktopHookEnabled)
        var settings = AppSettings.default
        settings.grokDesktopHookEnabled = true
        let encoded = try JSONEncoder().encode(settings)
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: encoded).grokDesktopHookEnabled)
        try invoke(payload())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: base.path).isEmpty)
        try encoded.write(to: base.appendingPathComponent("settings.json"))
        let malformed = try invoke(Data("[".utf8))
        try invoke(Data("{}".utf8))
        let oversized = try invoke(Data(repeating: 32, count: GrokDesktopHook.limit + 1))
        XCTAssertTrue(GrokDesktopHook.records(home: home.path).isEmpty)
        let valid = try invoke(payload())
        try invoke(payload(event: "afterAgentResponse"))
        XCTAssertLessThan(max(malformed, oversized), 0.1 + 20 * valid)
        XCTAssertEqual(GrokDesktopHook.records(home: home.path).count, 1)
        let log = base.appendingPathComponent(GrokDesktopHook.file)
        XCTAssertFalse(try String(contentsOf: log, encoding: .utf8).contains("private"))
        let attrs = try FileManager.default.attributesOfItem(atPath: log.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
    }

    func testIncompletePipeHasDeadline() throws {
        let input = Pipe()
        let output = Pipe()
        let start = ProcessInfo.processInfo.systemUptime
        let code = GrokDesktopHook.run(home: home.path, input: input.fileHandleForReading.fileDescriptor,
                                       output: output.fileHandleForWriting.fileDescriptor)
        XCTAssertEqual(code, 0)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1)
        try output.fileHandleForWriting.close()
        XCTAssertEqual(output.fileHandleForReading.readDataToEndOfFile(), Data("{}\n".utf8))
        try input.fileHandleForWriting.close()
    }

    func testRotationAndReplayAcrossBoundary() throws {
        for id in ["a", "b", "c", "b"] {
            GrokDesktopHook.append(try turn(id), home: home.path, capacity: 500)
        }
        XCTAssertEqual(GrokDesktopHook.records(home: home.path).map { $0.turn.generation_id }, ["b", "c"])
        for file in [GrokDesktopHook.file, GrokDesktopHook.previous] {
            XCTAssertLessThanOrEqual(try Data(contentsOf: base.appendingPathComponent(file)).count, 500)
        }
    }

    func testMappingAndPortableGeneration() throws {
        let value = try turn()
        let inclusive = value.event(at: Date())
        let exclusive = value.event(at: Date(), inputIncludesCacheRead: false)
        XCTAssertEqual(inclusive.input, 29616)
        XCTAssertEqual(exclusive.input, 99888)
        XCTAssertEqual(inclusive.cache, 70282)
        XCTAssertEqual(inclusive.cacheCreation, 10)
        XCTAssertEqual(inclusive.sessionId, "desktop")
        XCTAssertEqual(inclusive.harness, .grokBuild)
        let id = try XCTUnwrap(SyncUsage.id(harness: "grokBuild", native: inclusive.nativeIdentity))
        XCTAssertEqual(id, SyncUsage.id(harness: "grokBuild", native: exclusive.nativeIdentity))
        XCTAssertNotEqual(id, SyncUsage.id(harness: "grokBuild", native: UsageNativeIdentity("event-model", "turn", "unknown-test")))
    }

    func testLedgerIdempotenceUnpricedAndUnifiedCLI() async throws {
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        GrokDesktopHook.append(try turn(), home: home.path)
        let filter = UsageLedgerFixtures.wideFilter(around: Date())
        for _ in 0..<2 {
            let snapshot = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
            XCTAssertEqual(snapshot?.allTimeTokens, 100737)
            let summary = try await ledger.summary(filter)
            XCTAssertEqual(summary.requests, 1)
            XCTAssertEqual(summary.unpricedRequests, 1)
            XCTAssertNil(summary.costMicros)
        }
        let session = SessionSummary(provider: .cursor, sessionID: "desktop", providerVariant: "grok-host:active",
                                     lastActiveAt: Date(), sourcePath: home.appendingPathComponent("missing").path)
        let stats = await SessionDetailStatsService.live(ledger: ledger).stats(for: session)
        XCTAssertEqual(stats?.totalTokens, 100737)
        let duplicate = String(decoding: payload("cli-turn"), as: UTF8.self)
            .replacingOccurrences(of: "desktop", with: "cli")
        GrokDesktopHook.append(try JSONDecoder().decode(GrokDesktopTurn.self, from: Data(duplicate.utf8)), home: home.path)
        let early = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(early?.allTimeTokens, 201474)
        let cli = home.appendingPathComponent(".grok/agent-host/sessions/cli")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
        try Data(#"""
        {"sessionId":"cli","turns":[{"turnId":"cli-turn","endedAt":"\#(stamp)",
         "primaryModelId":"grok-build","inputTokens":50,"outputTokens":10}]}
        """#.utf8).write(to: cli.appendingPathComponent("usage.json"))
        let snapshot = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(snapshot?.allTimeTokens, 100797)
        let summary = try await ledger.summary(filter)
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.unpricedRequests, 1)
    }

    func testConfirmationRelocationAndWithdrawal() async throws {
        let url = home.appendingPathComponent(".cursor/hooks.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = #"{"version":1,"extra":42,"hooks":{"stop":[{"command":"theirs"}],"future":[]}}"#
        try Data(original.utf8).write(to: url)
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/Old App/VibeBar")
        let plan = try await service.desktopPlan()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
        XCTAssertEqual(plan.items.first?.action, .add)
        let result = try await service.applyHookPlan(plan)
        XCTAssertEqual(result.backups.count, 1)
        let moved = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/New App/VibeBar")
        let status = try await moved.reconcileDesktopHook(enabled: true)
        XCTAssertEqual(status, .registered)
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(content.contains("New App"))
        XCTAssertFalse(content.contains("Old App"))
        let off = try await moved.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(off, .absent)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: Data(original.utf8)) as? NSDictionary)
    }

    func testSymlinkAndStaleConfirmationFailClosed() async throws {
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/App/VibeBar")
        let plan = try await service.desktopPlan()
        let url = home.appendingPathComponent(".cursor/hooks.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let target = home.appendingPathComponent("other.json")
        let original = Data(#"{"version":1}"#.utf8)
        try original.write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        do {
            _ = try await service.applyHookPlan(plan)
            XCTFail("stale plan accepted")
        } catch AgentLibraryError.confirmationMismatch {}
        let refused = try await service.desktopPlan()
        XCTAssertTrue(refused.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func testEditedEntryIsNeverRepairedOrRemoved() async throws {
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/Old/VibeBar")
        let plan = try await service.desktopPlan()
        let url = home.appendingPathComponent(".cursor/hooks.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        _ = try await service.applyHookPlan(plan)
        let changed = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "Old", with: "User")
        try Data(changed.utf8).write(to: url)
        let state = try await service.reconcileDesktopHook(enabled: true)
        XCTAssertEqual(state, .invalid)
        _ = try await service.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), changed)
    }
}
