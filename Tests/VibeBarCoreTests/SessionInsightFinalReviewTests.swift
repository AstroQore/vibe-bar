import Foundation
import XCTest
@testable import VibeBarCore

// Final review round for session intelligence. Temporary directories and
// fake gateways only.

private let finalNow = Date(timeIntervalSince1970: 1_800_000_000)

private func finalClient(_ gateway: InsightDecisionGateway, cap: Int = 40) -> InsightModelClient {
    let settings = ModelInsightSettings(
        sessionStatusEnabled: true, turnEndNotificationsEnabled: true, workCategoriesEnabled: true,
        skillDiagnosticsEnabled: true, projectAttributionEnabled: true, memoryModelEnabled: true,
        dailyRequestLimitPerPurpose: cap
    )
    return InsightModelClient(
        gateway: gateway, settings: { settings }, store: SessionInsightStore(url: nil),
        now: { finalNow }, timeZone: TimeZone(identifier: "UTC")!, home: "/Users/example"
    )
}

final class SessionInsightNotificationSwitchTests: XCTestCase {
    func testNothingIsRecordedOrAnnouncedOnceNotificationsAreOff() {
        var gate = SessionTurnNotificationGate()
        let running = SessionAttentionVerdict(state: .running, confidence: 0.9, source: .rule, turnIndex: 3)
        let waiting = SessionAttentionVerdict(state: .waitingReply, confidence: 0.9, source: .rule, turnIndex: 3)
        _ = SessionTurnAnnouncements.commit([.init(key: "k", verdict: running, isBeingViewed: false)], gate: &gate, notificationsEnabled: true, now: finalNow)
        // The switch went off while the pass that saw the turn end ran.
        let off = SessionTurnAnnouncements.commit([.init(key: "k", verdict: waiting, isBeingViewed: false)], gate: &gate, notificationsEnabled: false, now: finalNow)
        XCTAssertEqual(off, [])
        XCTAssertNil(gate.announcedTurns["k"], "a turn not announced is not recorded as announced")
        XCTAssertEqual(gate.lastStates["k"], .running)
        let on = SessionTurnAnnouncements.commit([.init(key: "k", verdict: waiting, isBeingViewed: false)], gate: &gate, notificationsEnabled: true, now: finalNow)
        XCTAssertEqual(on, [0])
    }

    func testPassTicketMakesEarlierPassesStale() {
        var ticket = InsightPassTicket()
        let first = ticket.begin()
        XCTAssertTrue(ticket.isCurrent(first))
        ticket.invalidate()
        XCTAssertFalse(ticket.isCurrent(first), "a cleared result or a decision outdates a running pass")
        let second = ticket.begin()
        XCTAssertFalse(ticket.isCurrent(first))
        XCTAssertTrue(ticket.isCurrent(second))
        XCTAssertTrue(SessionWorkCategoryReport.build([]).rows.isEmpty)
    }
}

final class ProjectAttributionDecisionTests: XCTestCase {
    func testDecisionIsOnDiskBeforeTheCallReturns() throws {
        let home = try makeTemporaryModelHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = VibeBarLocalStore.sessionInsightsURL(homeDirectory: home.path)
        let store = SessionInsightStore(url: url, flushDelay: 3_600)
        let decision = ProjectAttributionDecision(choice: .ignored, projectPath: nil, decidedAt: finalNow)
        store.recordAttribution(decision, for: "codex:abc")
        XCTAssertEqual(SessionInsightStore(url: url).snapshot().attributions["codex:abc"], decision)
    }

    func testAnsweredSuggestionsAreNotPublishedAgain() {
        let project = ProjectCandidate(path: "/Users/example/code/app")
        let open = ProjectAttributionSuggestion(key: "a", project: project, confidence: 0.9, reason: .pathInside)
        let answered = ProjectAttributionSuggestion(key: "b", project: project, confidence: 0.9, reason: .pathInside)
        let decided = ["b": ProjectAttributionDecision(choice: .accepted, projectPath: project.path, decidedAt: finalNow)]
        XCTAssertEqual(ProjectAttributionSuggestion.undecided([open, answered], decided: decided), [open])
    }
}

final class WorkCategoryRetryTests: XCTestCase {
    private func item(_ key: String) -> SessionWorkMetadata {
        SessionWorkMetadata(key: key, fingerprint: "1", title: "Session \(key)", project: "app", gitBranch: nil,
                            prompts: 1, toolCalls: 1, commands: 0, mcpCalls: 0, subagents: 0, failedActions: 0, durationMinutes: 1)
    }

    func testRuleOnlyEstimatesAreRevisitedWhenTheModelIsAvailable() {
        var coverage = WorkCategoryCoverage()
        let items = [item("rule"), item("model")]
        coverage.record(items, verdicts: [
            "rule": SessionWorkCategoryVerdict(category: .other, confidence: 0.35, source: .rule, fingerprint: "1", decidedAt: finalNow),
            "model": SessionWorkCategoryVerdict(category: .ops, confidence: 0.8, source: .model, fingerprint: "1", decidedAt: finalNow, modelChecked: true),
        ])
        XCTAssertEqual(coverage.pending(items, modelAvailable: false), [], "nothing to do while the model is off")
        XCTAssertEqual(coverage.pending(items, modelAvailable: true), ["rule"], "only the estimate is asked again")
    }

    func testEstimateMadeWhileOffGetsTheModelLater() async {
        let gateway = FakeInsightGateway(unavailable: .disabled)
        let store = SessionInsightStore(url: nil)
        let evaluator = SessionWorkCategoryEvaluator(client: finalClient(gateway), store: store)
        var coverage = WorkCategoryCoverage()
        let items = [item("a")]
        coverage.record(items, verdicts: await evaluator.categorize(items, now: finalNow))
        XCTAssertTrue(gateway.requests.isEmpty)
        gateway.unavailable = nil
        XCTAssertEqual(coverage.pending(items, modelAvailable: true), ["a"])
        _ = await evaluator.categorize(items, now: finalNow)
        XCTAssertEqual(gateway.requests.count, 1)
    }
}

final class SessionStatusFilterProjectionTests: XCTestCase {
    func testEachRowIsFilteredByItsOwnStatus() {
        let tree: [(id: String, depth: Int)] = [("child", 1), ("grandchild", 2), ("other", 1)]
        // A matching child under a non-matching parent: parent as context.
        XCTAssertEqual(SessionStatusFilterProjection.rows(root: "root", descendants: tree, allowed: ["child"]), [
            .init(id: "root", depth: 0, isContext: true),
            .init(id: "child", depth: 1, isContext: false),
        ])
        // A matching parent does not bring its non-matching children.
        XCTAssertEqual(SessionStatusFilterProjection.rows(root: "root", descendants: tree, allowed: ["root"]), [
            .init(id: "root", depth: 0, isContext: false),
        ])
        // A deep match keeps its whole ancestor chain as context.
        XCTAssertEqual(SessionStatusFilterProjection.rows(root: "root", descendants: tree, allowed: ["grandchild", "other"]), [
            .init(id: "root", depth: 0, isContext: true),
            .init(id: "child", depth: 1, isContext: true),
            .init(id: "grandchild", depth: 2, isContext: false),
            .init(id: "other", depth: 1, isContext: false),
        ])
        XCTAssertEqual(SessionStatusFilterProjection.rows(root: "root", descendants: tree, allowed: ["elsewhere"]), [])
    }
}

final class SkillUsageWindowTests: XCTestCase {
    func testOnlyUsesInsideTheWindowCount() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let since = finalNow.addingTimeInterval(-30 * 86_400)
        // Resumed inside the window, but the skill ran months earlier.
        let resumed = SessionActivityTally(
            days: [
                "2026-06-01": .init(tools: [:], skills: ["old-skill": 2]),
                "2027-01-14": .init(tools: ["Read": 1], skills: ["fresh-skill": 1]),
            ],
            skillLastUsed: ["old-skill": since.addingTimeInterval(-90 * 86_400), "fresh-skill": finalNow.addingTimeInterval(-86_400)],
            lastEventAt: finalNow.addingTimeInterval(-86_400 + 30)
        )
        let facts = SkillUsageFacts.from([resumed], windowDays: 30, since: since, calendar: calendar)
        XCTAssertNil(facts.sessionsUsing["old-skill"])
        XCTAssertEqual(facts.sessionsUsing["fresh-skill"], 1)
        XCTAssertNil(facts.sessionsAbandoning["old-skill"])
        XCTAssertEqual(facts.sessionsAbandoning["fresh-skill"], 1)
    }

    func testTruncatedScanClaimsOnlyWhatItRead() {
        XCTAssertEqual(SkillUsageFacts.coveredDays(requestedDays: 30, truncated: false, oldestScanned: nil, now: finalNow), 30)
        XCTAssertEqual(SkillUsageFacts.coveredDays(requestedDays: 30, truncated: true, oldestScanned: finalNow.addingTimeInterval(-9.5 * 86_400), now: finalNow), 9)
        XCTAssertEqual(SkillUsageFacts.coveredDays(requestedDays: 30, truncated: true, oldestScanned: nil, now: finalNow), 0)
        // The finding then names the shorter window.
        let usage = SkillUsageFacts(sessionsScanned: 40, windowDays: 9)
        let findings = SkillDiagnostics.ruleFindings(
            skills: [SkillDiagnosticSubject(id: "1", name: "x", description: "Use when the user asks for x.")], usage: usage, now: finalNow
        )
        XCTAssertTrue(findings.contains { $0.kind == .neverTriggered(days: 9) })
    }
}

final class MemoryMCPBudgetTests: XCTestCase {
    func testAgentDrivenMemoryCallsStayUnderTheDailyCapAndFallBack() async throws {
        let gateway = FakeInsightGateway.choosing(MemoryRelation.update.rawValue, probability: 0.9)
        let judge = ModelGatewayMemoryJudge(client: finalClient(gateway, cap: 5)) { true }
        let neighbour = MemoryJudgeCandidate(handle: "h", title: "t", kind: nil, scope: "global", text: "The build uses Swift 6.1.")
        var relations: [[MemoryRelation]] = []
        // An agent hammering memory.save / memory.search through MCP.
        for _ in 0..<50 {
            relations.append(try await judge.relate("The build uses Swift 6.1.", to: [neighbour]))
            _ = try await judge.rerank(query: "swift", task: nil, candidates: [neighbour])
        }
        XCTAssertEqual(gateway.requests.count, 5, "the per-purpose cap holds")
        XCTAssertTrue(gateway.requests.allSatisfy { $0.1 == InsightPurpose.memoryJudge.callPurpose })
        XCTAssertEqual(relations.last, [.same], "past the cap the rule judge answers, without an error")
    }

    func testFailingEndpointIsAskedOncePerCooldown() async throws {
        let gateway = FakeInsightGateway { _ in .failed(.network) }
        let judge = ModelGatewayMemoryJudge(client: finalClient(gateway)) { true }
        let neighbour = MemoryJudgeCandidate(handle: "h", title: "t", kind: nil, scope: "global", text: "x")
        for _ in 0..<20 { _ = try await judge.relate("y", to: [neighbour]) }
        XCTAssertEqual(gateway.requests.count, 1)
    }
}
