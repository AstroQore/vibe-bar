import XCTest
@testable import VibeBarCore

/// A pass whose discovery could not list a directory it walked — a
/// permission-denied date folder, an unreadable sessions root — did not read
/// the sources hidden there, so it is incomplete: no history correction is
/// consumed, no parser version is stamped, and no cache entry is pruned
/// against the partial list. A harness that is not installed (no root at
/// all) is complete.
final class ScanDiscoveryCompletenessTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_779_434_500)
    private var home: URL!
    private var locked: [URL] = []

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarDiscovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for url in locked { unlock(url) }
        try? FileManager.default.removeItem(at: home)
    }

    private func directory(_ relative: String) throws -> URL {
        let url = home.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func lock(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        locked.append(url)
    }

    private func unlock(_ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func scan(_ tool: ToolType, sink: (any CostUsageEventSink)? = nil) async throws -> CostSnapshot {
        let scanned = await CostUsageScanner.scan(tool: tool, homeDirectory: home.path, now: now, eventSink: sink)
        return try XCTUnwrap(scanned)
    }

    func testMissingRootsAreComplete() async throws {
        for tool in [ToolType.codex, .grok, .mistralVibe, .antigravity, .claude, .gemini] {
            let snapshot = try await scan(tool)
            XCTAssertEqual(snapshot.scanCoverage?.isComplete, true, "\(tool)")
        }
    }

    func testUnreadableCodexDateFolderMakesThePassIncomplete() async throws {
        _ = try directory(".codex/sessions/2026/11/29")
        let hidden = try directory(".codex/sessions/2026/11/30")
        try Data("{}\n".utf8).write(to: hidden.appendingPathComponent("rollout-2026-11-30T09-00-00-x.jsonl"))
        try lock(hidden)

        let blocked = try await scan(.codex)
        XCTAssertEqual(blocked.scanCoverage?.isComplete, false)
        XCTAssertNotEqual(
            CostUsageScanCache.load(homeDirectory: home.path, tool: .codex).codexParserVersion,
            CostUsageScanner.codexParserVersion,
            "an incomplete discovery never stamps the parser version"
        )

        unlock(hidden)
        let readable = try await scan(.codex)
        XCTAssertEqual(readable.scanCoverage?.isComplete, true)
        XCTAssertEqual(
            CostUsageScanCache.load(homeDirectory: home.path, tool: .codex).codexParserVersion,
            CostUsageScanner.codexParserVersion
        )
    }

    func testUnreadableCodexSessionsRootMakesThePassIncomplete() async throws {
        let root = try directory(".codex/sessions")
        try lock(root)
        let blocked = try await scan(.codex)
        XCTAssertEqual(blocked.scanCoverage?.isComplete, false)
    }

    /// The ledger hears the same verdict: a rollup rebuild waits too.
    func testUnreadableGrokWorkingDirectoryMakesThePassIncomplete() async throws {
        let cwd = try directory(".grok/sessions/%2FUsers%2Fexample%2Fproject")
        _ = try directory(".grok/sessions/%2FUsers%2Fexample%2Fproject/session-1")
        try lock(cwd)
        let sink = FinishedPassSink()
        let blocked = try await scan(.grok, sink: sink)
        XCTAssertEqual(blocked.scanCoverage?.isComplete, false)
        let verdicts = await sink.verdicts
        XCTAssertEqual(verdicts, [false])
        XCTAssertNil(CostUsageScanCache.load(homeDirectory: home.path, tool: .grok).parserVersion)

        unlock(cwd)
        let readable = try await scan(.grok)
        XCTAssertEqual(readable.scanCoverage?.isComplete, true)
        XCTAssertEqual(
            CostUsageScanCache.load(homeDirectory: home.path, tool: .grok).parserVersion,
            CostUsageScanner.grokParserVersion
        )
    }

    func testUnreadableMistralVibeSessionDirectoryMakesThePassIncomplete() async throws {
        let session = try directory(".vibe/logs/session/session_20261130_090000_aaaa1111")
        try lock(session)
        let blocked = try await scan(.mistralVibe)
        XCTAssertEqual(blocked.scanCoverage?.isComplete, false)
        XCTAssertNil(CostUsageScanCache.load(homeDirectory: home.path, tool: .mistralVibe).parserVersion)
    }

    func testUnreadableAntigravityConversationsMakesThePassIncomplete() async throws {
        let conversations = try directory(".gemini/antigravity/conversations")
        try lock(conversations)
        let blocked = try await scan(.antigravity)
        XCTAssertEqual(blocked.scanCoverage?.isComplete, false)
        XCTAssertNotEqual(
            CostUsageScanCache.load(homeDirectory: home.path, tool: .antigravity).antigravityDBParserVersion,
            CostUsageScanner.antigravityDBParserVersion
        )
    }

    func testUnreadableGeminiChatsDirectoryMakesThePassIncomplete() async throws {
        let chats = try directory(".gemini/tmp/project-hash/chats")
        try Data("{}\n".utf8).write(to: chats.appendingPathComponent("session-1.jsonl"))
        try lock(chats)
        let blocked = try await scan(.gemini)
        XCTAssertEqual(blocked.scanCoverage?.isComplete, false)
        unlock(chats)
        let readable = try await scan(.gemini)
        XCTAssertEqual(readable.scanCoverage?.isComplete, true)
    }

    func testUnreadableClaudeProjectDirectoryMakesThePassIncomplete() async throws {
        let project = try directory(".claude/projects/-Users-example-project")
        try Data("{}\n".utf8).write(to: project.appendingPathComponent("s.jsonl"))
        try lock(project)
        let blocked = try await scan(.claude)
        XCTAssertEqual(blocked.scanCoverage?.isComplete, false)
        unlock(project)
        let readable = try await scan(.claude)
        XCTAssertEqual(readable.scanCoverage?.isComplete, true)
    }

    /// End to end: a pending history correction is not consumed by a pass
    /// whose discovery was partial, and is by the next complete one.
    func testIncompleteDiscoveryLeavesTheHistoryCorrectionPending() async throws {
        let hidden = try directory(".codex/sessions/2026/11/30")
        try lock(hidden)
        let historyURL = try directory("history").appendingPathComponent("cost_history.json")
        // A file from before the Codex correction (v2), so it is pending.
        try #"{"schemaVersion":2,"calculationVersion":\#(CostUsagePricing.calculationVersion),"historyCorrectionVersion":2,"entries":[]}"#
            .write(to: historyURL, atomically: true, encoding: .utf8)
        let store = CostHistoryStore(fileURL: historyURL)

        _ = await store.mergeAndAugment(try await scan(.codex), retentionDays: 30)
        await store.flushPendingWrites()
        var raw = try String(contentsOf: historyURL, encoding: .utf8)
        XCTAssertTrue(raw.contains(#""pendingRecentDayReplacements":["codex""#), raw)

        unlock(hidden)
        _ = await store.mergeAndAugment(try await scan(.codex), retentionDays: 30)
        await store.flushPendingWrites()
        raw = try String(contentsOf: historyURL, encoding: .utf8)
        XCTAssertFalse(raw.contains(#""codex""#), raw)
    }
}

private actor FinishedPassSink: CostUsageEventSink {
    private(set) var verdicts: [Bool] = []

    func consume(_ batch: UsageEventFileBatch) async {}

    func scanPassFinished(tool: ToolType, complete: Bool) async {
        verdicts.append(complete)
    }
}
