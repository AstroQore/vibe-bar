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
        {"cursor_version":"headless","input_tokens":99898,"output_tokens":839,"cache_read_tokens":70272,"cache_write_tokens":10,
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
        XCTAssertTrue(GrokDesktopHook.records(GrokDesktopHook.pending(home: home.path)).isEmpty)
        let valid = try invoke(payload())
        try invoke(payload(event: "afterAgentResponse"))
        XCTAssertLessThan(max(malformed, oversized), 0.1 + 20 * valid)
        XCTAssertEqual(GrokDesktopHook.records(GrokDesktopHook.pending(home: home.path)).count, 1)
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

    private func enable(_ sessions: [String] = ["desktop"], privacy: Bool = false) throws {
        var settings = AppSettings.default
        settings.grokDesktopHookEnabled = true
        settings.costData.privacyModeEnabled = privacy
        try JSONEncoder().encode(settings).write(to: base.appendingPathComponent("settings.json"))
        for id in sessions {
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent(".grok/agent-host-daemon/sessions/" + id),
                withIntermediateDirectories: true)
        }
    }

    func testCursorAppAndAgentAndUnverifiedHeadless() async throws {
        try enable([])
        for version in ["2.3.1", "2026.12.01", "1.0.0"] {
            try invoke(Data(String(decoding: payload(), as: UTF8.self)
                .replacingOccurrences(of: "headless", with: version).utf8))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent(GrokDesktopHook.file).path))
        try invoke(payload())
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let result = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(result?.allTimeTokens, 0)
    }

    func testPrivacyAndModelAllowlist() throws {
        try enable()
        for model in ["/private/foo", "user@example.org", "a\\\\b", String(repeating: "a", count: 97)] {
            try invoke(Data(String(decoding: payload(), as: UTF8.self)
                .replacingOccurrences(of: "unknown-test", with: model).utf8))
        }
        let segment = try XCTUnwrap(GrokDesktopHook.pending(home: home.path).first)
        XCTAssertFalse(String(decoding: segment.bytes, as: UTF8.self).contains("model_id"))
        let row = try XCTUnwrap(GrokDesktopHook.records([segment]).first)
        XCTAssertNil(row.turn.event(at: Date()).nativeIdentity)
        XCTAssertEqual(row.turn.event(at: Date()).model, "unknown")
        try segment.bytes.write(to: base.appendingPathComponent(GrokDesktopHook.previous))
        try enable(privacy: true)
        GrokDesktopHook.erase(home: home.path)
        try invoke(payload())
        XCTAssertTrue(GrokDesktopHook.pending(home: home.path).isEmpty)
    }

    func testFullOutputPipeAndDelayedLock() throws {
        let pipe = Pipe()
        let fd = pipe.fileHandleForWriting.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while Darwin.write(fd, &buffer, 4096) > 0 {}
        _ = fcntl(fd, F_SETFL, flags)
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(GrokDesktopHook.run(home: home.path, input: FileHandle.nullDevice.fileDescriptor, output: fd), 0)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1)
        try enable()
        let lock = open(base.appendingPathComponent(GrokDesktopHook.file + ".lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertEqual(flock(lock, LOCK_EX), 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) { close(lock) }
        try invoke(payload())
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).count, 1)
    }

    func testCommittedDrainAndDisjointHistory() async throws {
        try enable()
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let history = CostHistoryStore(fileURL: base.appendingPathComponent("history.json"))
        try invoke(payload("a"))
        let read = GrokDesktopHook.pending(home: home.path)
        try invoke(payload("b"))
        GrokDesktopHook.acknowledge(read, home: home.path)
        for expected in [201474, 302211] {
            if expected == 302211 { try invoke(payload("c")) }
            let scan = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
            let merged = await history.mergeAndAugment(try XCTUnwrap(scan))
            XCTAssertEqual(merged.allTimeTokens, expected)
            XCTAssertEqual(merged.dailyHistory.map(\.totalTokens).reduce(0, +), expected)
            XCTAssertTrue(GrokDesktopHook.pending(home: home.path).isEmpty)
        }
    }

    func testFollowUpLastStopAndCrossDayReplay() async throws {
        try enable()
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
        GrokDesktopHook.append(try turn(), home: home.path, date: yesterday)
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        try invoke(payload())
        try invoke(Data(String(decoding: payload(), as: UTF8.self)
            .replacingOccurrences(of: "839", with: "9")
            .replacingOccurrences(of: "\"loop_count\":1", with: "\"loop_count\":2").utf8))
        let result = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(result?.allTimeTokens, 99907)
        XCTAssertEqual(result?.dailyHistory.first(where: { Calendar.current.isDate($0.date, inSameDayAs: yesterday) })?.totalTokens, 99907)
    }

    func testFoldedReplayAndLateCLIOnlyReplaceMatchingTurn() async throws {
        try enable()
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let now = Date()
        let old = Calendar.current.date(byAdding: .day, value: -4, to: now)!
        for id in ["a", "b"] { GrokDesktopHook.append(try turn(id), home: home.path, date: old) }
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        try await ledger.rollupAndPrune(now: now, detailDays: 1, retentionDays: 30)
        try invoke(payload("b"))
        let cli = home.appendingPathComponent(".grok/agent-host/sessions/desktop")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: old)
        try Data(#"""
        {"sessionId":"desktop","turns":[{"turnId":"a","endedAt":"\#(stamp)",
         "primaryModelId":"grok-build","inputTokens":50,"outputTokens":10}]}
        """#.utf8).write(to: cli.appendingPathComponent("usage.json"))
        for _ in 0..<2 {
            let result = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
            XCTAssertEqual(result?.allTimeTokens, 100797)
            XCTAssertEqual(result?.todayTokens, 0)
        }
    }

    func testShellArgvAndAbsentExecutable() async throws {
        let path = home.appendingPathComponent("A ' $HOME ; $(false) & *.app")
        try FileManager.default.createSymbolicLink(atPath: path.path, withDestinationPath: "/bin/echo")
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: path.path)
        let plan = try await service.desktopPlan()
        let command = try XCTUnwrap(plan.items.first?.command)
        for expected in ["--cursor-hook\n", "{}\n"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(pipe.fileHandleForReading.readDataToEndOfFile(), Data(expected.utf8))
            if expected != "{}\n" { try FileManager.default.removeItem(at: path) }
        }
    }

    func testAmbiguousCopyAndDevelopmentRelocation() async throws {
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/bin/sh")
        let plan = try await service.desktopPlan()
        _ = try await service.applyHookPlan(plan)
        let url = home.appendingPathComponent(".cursor/hooks.json")
        let original = try Data(contentsOf: url)
        for path in ["/tmp/.build/Vibe Bar.app/VibeBar", "/tmp/VibeBar"] {
            let dev = try AgentLibraryService(homeDirectory: home, desktopExecutable: path)
            let status = try await dev.reconcileDesktopHook(enabled: true)
            XCTAssertEqual(status, .registered)
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        let entries = try XCTUnwrap((json["hooks"] as? [String: Any])?["stop"] as? [Any])
        json["hooks"] = ["stop": entries + entries]
        let copied = try JSONSerialization.data(withJSONObject: json)
        try copied.write(to: url)
        let result = try await service.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(result, .invalid)
        XCTAssertEqual(try Data(contentsOf: url), copied)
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
        XCTAssertEqual(id, SyncUsage.id(harness: "grokBuild", native: UsageNativeIdentity("event-model", "turn", "unknown-test")))
    }

    func testLedgerIdempotenceUnpricedAndUnifiedCLI() async throws {
        try enable(["desktop", "cli"])
        let history = CostHistoryStore(fileURL: base.appendingPathComponent("history.json"))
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
        _ = await history.mergeAndAugment(try XCTUnwrap(early))
        for data in ["{", #"{"sessionId":"cli","turns":[]}"#] {
            try Data(data.utf8).write(to: cli.appendingPathComponent("usage.json"))
            let incomplete = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
            XCTAssertEqual(incomplete?.allTimeTokens, 201474)
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        try Data(#"""
        {"sessionId":"cli","turns":[{"turnId":"cli-turn","endedAt":"\#(stamp)",
         "primaryModelId":"grok-build","inputTokens":50,"outputTokens":10}]}
        """#.utf8).write(to: cli.appendingPathComponent("usage.json"))
        let snapshot = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(snapshot?.allTimeTokens, 100797)
        let merged = await history.mergeAndAugment(try XCTUnwrap(snapshot))
        XCTAssertEqual(merged.dailyHistory.map(\.totalTokens).reduce(0, +), 100797)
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
