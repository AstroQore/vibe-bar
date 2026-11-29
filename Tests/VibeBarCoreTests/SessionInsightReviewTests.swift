import Foundation
import XCTest
@testable import VibeBarCore

// Review follow-ups for session intelligence: home paths never leave the
// Mac, the state file survives damage and quit, and turn-end notifications
// fire when they should. Temporary directories and fake gateways only.

private let reviewNow = Date(timeIntervalSince1970: 1_800_000_000)

private func everythingOn() -> ModelInsightSettings {
    ModelInsightSettings(
        sessionStatusEnabled: true, turnEndNotificationsEnabled: true, workCategoriesEnabled: true,
        skillDiagnosticsEnabled: true, projectAttributionEnabled: true, memoryModelEnabled: true
    )
}

private func reviewClient(_ gateway: InsightDecisionGateway, home: String = RealHomeDirectory.path) -> InsightModelClient {
    InsightModelClient(
        gateway: gateway, settings: { everythingOn() }, store: SessionInsightStore(url: nil),
        now: { reviewNow }, timeZone: TimeZone(identifier: "UTC")!, home: home
    )
}

/// Every string a request carries: state, instructions, option ids and
/// descriptions.
private func allText(_ request: DecisionRequest) -> String {
    func walk(_ value: JSONValue) -> [String] {
        switch value {
        case let .string(text): [text]
        case let .array(items): items.flatMap(walk)
        case let .object(fields): fields.keys.map { $0 } + fields.values.flatMap(walk)
        default: []
        }
    }
    var parts = walk(request.state)
    for question in request.questions {
        parts.append(question.instructions)
        if case let .choice(options) = question.kind {
            for option in options { parts.append(option.id); parts.append(option.description ?? "") }
        }
    }
    return parts.joined(separator: "\n")
}

final class InsightHomeRedactionTests: XCTestCase {
    func testHomeRedactionRespectsPathBoundariesAndMasksOtherUsers() {
        let home = "/Users/alice"
        XCTAssertEqual(InsightText.redactingHomePaths("open /Users/alice/code/app now", home: home), "open ~/code/app now")
        XCTAssertEqual(InsightText.redactingHomePaths("cd /Users/alice", home: home), "cd ~")
        XCTAssertEqual(InsightText.redactingHomePaths("/Users/alice2/x", home: home), "/Users/<user>/x")
        XCTAssertEqual(InsightText.redactingHomePaths("/Users/alices-projects/y", home: home), "/Users/<user>/y")
        XCTAssertEqual(InsightText.redactingHomePaths("(/Users/bob/w) and /home/carol/z", home: home), "(/Users/<user>/w) and /home/<user>/z")
        XCTAssertEqual(InsightText.redactingHomePaths("/Users/Shared/tmp", home: home), "/Users/Shared/tmp")
        XCTAssertEqual(InsightText.redactingHomePaths("/opt/Users/alice/x", home: home), "/opt/Users/alice/x")
        let once = InsightText.redactingHomePaths("/Users/bob/a ~/b", home: home)
        XCTAssertEqual(InsightText.redactingHomePaths(once, home: home), once, "idempotent")
    }

    func testSessionExcerptsNeverCarryTheRealHome() async {
        let home = RealHomeDirectory.path
        let gateway = FakeInsightGateway.choosing("finished", probability: 0.9)
        let print = SessionFileFingerprint(mtimeNs: Int64((reviewNow.timeIntervalSince1970 - 600) * 1_000_000_000), size: 1)
        let evaluator = SessionAttentionEvaluator(client: reviewClient(gateway), fingerprint: { _ in print }) { _, idle in
            SessionAttentionSignals(
                lastTurnIndex: 1, lastTurnStatus: .completed,
                lastMessageTail: "I wrote \(home)/code/app/report.md and left notes there.",
                secondsSinceWrite: idle
            )
        }
        let summary = SessionSummary(
            provider: .claude, sessionID: "s", providerVariant: nil, harness: nil, model: nil, title: nil, summary: nil,
            projectDir: nil, createdAt: nil, lastActiveAt: nil, sourcePath: "/tmp/s.jsonl", sizeBytes: 0, messageCount: -1
        )
        _ = await evaluator.evaluate([summary], now: reviewNow)
        XCTAssertEqual(gateway.requests.count, 1)
        let sent = allText(gateway.requests[0].0)
        XCTAssertFalse(sent.contains(home), "the user's home must not reach a model endpoint")
        XCTAssertTrue(sent.contains("~/code/app/report.md"))
    }

    func testNoPurposeSendsTheHomePath() async throws {
        let home = "/Users/alice"
        let path = "\(home)/code/vibe/src/app.swift"
        var sent: [String] = []

        // Session status, built by hand with the raw path in the state.
        let status = FakeInsightGateway.choosing("finished", probability: 0.9)
        _ = await reviewClient(status, home: home).decide(
            SessionAttentionModel.request(for: [.init(id: "a", excerpt: "edited \(path)")]), purpose: .sessionStatus
        )
        sent += status.requests.map { allText($0.0) }

        // Work categories: a title quoting a path.
        let category = FakeInsightGateway.choosing(SessionWorkCategory.bugFix.rawValue, probability: 0.9)
        let evaluator = SessionWorkCategoryEvaluator(client: reviewClient(category, home: home), store: SessionInsightStore(url: nil))
        _ = await evaluator.categorize([SessionWorkMetadata(
            key: "k", fingerprint: "1", title: "Fix \(path)", project: "vibe", gitBranch: nil,
            prompts: 1, toolCalls: 1, commands: 0, mcpCalls: 0, subagents: 0, failedActions: 0, durationMinutes: 1
        )], now: reviewNow)
        sent += category.requests.map { allText($0.0) }

        // Skill descriptions that mention a path.
        let skills = FakeInsightGateway.noul(0.9)
        _ = await SkillDiagnosticsRunner.run(skills: [
            SkillDiagnosticSubject(id: "1", name: "deploy-web", description: "Use when shipping the website from \(home)/sites: build static pages and upload them."),
            SkillDiagnosticSubject(id: "2", name: "publish-site", description: "Use when the user wants the website live: build pages, upload to hosting, purge cache."),
        ], usage: nil, client: reviewClient(skills, home: home), now: reviewNow)
        XCTAssertFalse(skills.requests.isEmpty)
        sent += skills.requests.map { allText($0.0) }

        // Project attribution, with the runner told the wrong home on purpose:
        // the client's own pass still catches it.
        let project = FakeInsightGateway.choosing("none_of_these", probability: 0.9)
        _ = await ProjectAttributionRunner.suggest(
            [ProjectAttributionEvidence(key: "k", title: "look at \(home)/scratch/draft.txt", mentionedPaths: ["/elsewhere/x"], texts: [])],
            candidates: [ProjectCandidate(path: "\(home)/code/vibe"), ProjectCandidate(path: "\(home)/code/notes")],
            client: reviewClient(project, home: home), homeDirectory: "/nowhere"
        )
        XCTAssertFalse(project.requests.isEmpty)
        sent += project.requests.map { allText($0.0) }

        // The memory judge.
        let memory = FakeInsightGateway.choosing(MemoryRelation.update.rawValue, probability: 0.9)
        let judge = ModelGatewayMemoryJudge(client: reviewClient(memory, home: home)) { true }
        _ = try await judge.relate("Config lives in \(path)", to: [
            MemoryJudgeCandidate(handle: "h", title: "\(home)/notes", kind: nil, scope: "global", text: "See \(home)/x"),
        ])
        sent += memory.requests.map { allText($0.0) }

        XCTAssertEqual(sent.count, 5)
        for text in sent { XCTAssertFalse(text.contains(home), text) }
    }
}

final class SessionInsightStoreDurabilityTests: XCTestCase {
    private func temporaryStoreURL() throws -> URL {
        let home = try makeTemporaryModelHome()
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return VibeBarLocalStore.sessionInsightsURL(homeDirectory: home.path)
    }

    private func accepted() -> ProjectAttributionDecision {
        ProjectAttributionDecision(choice: .accepted, projectPath: "/Users/example/code/app", decidedAt: reviewNow)
    }

    func testUnreadableFileIsUnknownAndNeverOverwritten() throws {
        let url = try temporaryStoreURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data("{not json".utf8)
        try garbage.write(to: url)
        let store = SessionInsightStore(url: url, flushDelay: 3_600)
        XCTAssertTrue(store.snapshot().attributions.isEmpty)
        XCTAssertTrue(store.isWriteSuspended)
        store.update { $0.attributions["claude:x"] = self.accepted() }
        store.flush()
        XCTAssertEqual(try Data(contentsOf: url), garbage, "an unknown file is left exactly as it is")
        XCTAssertEqual(store.writeCount, 0)
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertTrue(names.contains { $0.hasPrefix("session_insights.json.bad-") }, "the damage is kept aside")
    }

    func testDamagedFileFallsBackToItsLastGoodGeneration() throws {
        let url = try temporaryStoreURL()
        let first = SessionInsightStore(url: url, flushDelay: 3_600)
        first.update { $0.attributions["claude:x"] = self.accepted() }
        first.flush()
        first.update { $0.budgetCounts["insights.sessionStatus"] = 1 }
        first.flush()
        try Data("garbage".utf8).write(to: url)
        let reopened = SessionInsightStore(url: url, flushDelay: 3_600)
        XCTAssertEqual(reopened.snapshot().attributions["claude:x"], accepted())
        XCTAssertFalse(reopened.isWriteSuspended)
    }

    func testFlushWritesSynchronouslyForQuit() throws {
        let url = try temporaryStoreURL()
        let store = SessionInsightStore(url: url, flushDelay: 3_600)
        store.update { state in
            state.budgetDay = "2027-01-15"
            state.budgetCounts["insights.workCategory"] = 7
            _ = state.notifications.observe(
                key: "codex:a", verdict: SessionAttentionVerdict(state: .running, confidence: 0.9, source: .rule, turnIndex: 2),
                isBeingViewed: false, now: reviewNow
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "coalesced: not written yet")
        store.flush()
        let reread = SessionInsightStore(url: url).snapshot()
        XCTAssertEqual(reread.budgetCounts["insights.workCategory"], 7)
        XCTAssertEqual(reread.notifications.lastStates["codex:a"], .running)
    }
}

final class SessionTurnNotificationReviewTests: XCTestCase {
    func testUncertainVerdictDoesNotHideTheRunningState() {
        var gate = SessionTurnNotificationGate()
        let running = SessionAttentionVerdict(state: .running, confidence: 0.9, source: .rule, turnIndex: 5)
        let unsure = SessionAttentionVerdict(state: .waitingReply, confidence: 0.45, source: .rule, turnIndex: 5)
        let confirmed = SessionAttentionVerdict(state: .waitingReply, confidence: 0.85, source: .model, turnIndex: 5)
        XCTAssertEqual(gate.observe(key: "k", verdict: running, isBeingViewed: false, now: reviewNow), .none)
        XCTAssertEqual(gate.observe(key: "k", verdict: unsure, isBeingViewed: false, now: reviewNow), .none)
        XCTAssertEqual(gate.lastStates["k"], .running)
        XCTAssertEqual(gate.observe(key: "k", verdict: confirmed, isBeingViewed: false, now: reviewNow), .notify)
    }

    func testViewingNeedsTheSessionsPageOnScreen() {
        func viewing(active: Bool = true, onScreen: Bool = true, shown: Bool = true, displayed: String? = "a") -> Bool {
            SessionViewing.isViewing(sessionID: "a", displayedID: displayed, appActive: active, windowOnScreen: onScreen, sessionsPageShown: shown)
        }
        XCTAssertTrue(viewing())
        XCTAssertFalse(viewing(shown: false), "left open on Sessions, user is on Skills or Settings")
        XCTAssertFalse(viewing(onScreen: false), "window closed or miniaturized")
        XCTAssertFalse(viewing(active: false))
        XCTAssertFalse(viewing(displayed: "b"))
    }

    func testPagePublishesOnlyItsOwnRows() {
        func summary(_ id: String) -> SessionSummary {
            SessionSummary(
                provider: .codex, sessionID: id, providerVariant: nil, harness: nil, model: nil, title: nil, summary: nil,
                projectDir: nil, createdAt: nil, lastActiveAt: nil, sourcePath: "/tmp/\(id).jsonl", sizeBytes: 0, messageCount: -1
            )
        }
        let page = [summary("p1"), summary("shared")]
        let tracked = [summary("shared"), summary("t1")]
        let both = SessionStatusPassPlan.make(pageRows: page, pageVisible: true, statusEnabled: true, tracked: tracked, notificationsEnabled: true)
        XCTAssertEqual(both.evaluate.map(\.sessionID), ["p1", "shared", "t1"])
        XCTAssertEqual(both.publish?.map(\.sessionID), ["p1", "shared"])
        XCTAssertEqual(both.notify.map(\.sessionID), ["shared", "t1"])
        let hidden = SessionStatusPassPlan.make(pageRows: page, pageVisible: false, statusEnabled: true, tracked: tracked, notificationsEnabled: true)
        XCTAssertNil(hidden.publish, "an off-screen page keeps what it last showed")
        XCTAssertEqual(hidden.evaluate.map(\.sessionID), ["shared", "t1"])
        let statusOnly = SessionStatusPassPlan.make(pageRows: page, pageVisible: true, statusEnabled: true, tracked: tracked, notificationsEnabled: false)
        XCTAssertTrue(statusOnly.notify.isEmpty)
        XCTAssertEqual(statusOnly.evaluate.map(\.sessionID), ["p1", "shared"])
    }
}

@MainActor
final class SessionIndexNotificationDiscoveryTests: XCTestCase {
    private actor Passes {
        private(set) var observed: [SessionIndexRefreshCoordinator.Pass] = []
        func run(_ pass: SessionIndexRefreshCoordinator.Pass) -> SessionIndexRefreshCoordinator.Report {
            observed.append(pass)
            return .init(changed: true, completedDiscovery: pass == .discovery)
        }
    }

    func testNotificationsConsumerStartsBudgetedDiscovery() async {
        let passes = Passes()
        let coordinator = SessionIndexRefreshCoordinator(
            gate: SessionIndexMaintenanceGate(), backgroundAllowed: { true }
        ) { pass, _ in await passes.run(pass) }
        defer { coordinator.stop() }
        let discovered = expectation(description: "a background discovery pass ran")
        let subscription = coordinator.$state.map(\.generation).removeDuplicates().sink { if $0 >= 1 { discovered.fulfill() } }
        defer { subscription.cancel() }
        coordinator.setVisible(.notifications, true)
        await fulfillment(of: [discovered], timeout: 6)
        let observed = await passes.observed
        XCTAssertEqual(observed.first, .discovery)
    }
}
