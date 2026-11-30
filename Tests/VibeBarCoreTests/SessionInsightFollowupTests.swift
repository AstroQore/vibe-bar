import Foundation
import XCTest
@testable import VibeBarCore

// Follow-ups deferred from #487. Fake gateways and temporary directories only.

private let followupNow = Date(timeIntervalSince1970: 1_800_000_000)

final class SessionInsightFollowupTests: XCTestCase {
    func testNotificationsAloneEnableTheStatusJudgement() async {
        let notificationsOnly = ModelInsightSettings(turnEndNotificationsEnabled: true)
        XCTAssertTrue(notificationsOnly.isEnabled(.sessionStatus))
        XCTAssertFalse(ModelInsightSettings().isEnabled(.sessionStatus))

        let gateway = FakeInsightGateway.choosing("waiting_for_user", probability: 0.9)
        let client = InsightModelClient(
            gateway: gateway, settings: { notificationsOnly }, store: SessionInsightStore(url: nil),
            now: { followupNow }, timeZone: TimeZone(identifier: "UTC")!, home: "/Users/example"
        )
        let outcome = await client.decide(SessionAttentionModel.request(for: [.init(id: "a", excerpt: "Done.")]), purpose: .sessionStatus)
        XCTAssertNotNil(outcome.response, "a finished turn can still be judged for its notification")
        XCTAssertEqual(gateway.requests.count, 1)

        // The data class still has the last word.
        var endpoints = ModelEndpointSettings(
            enabled: true,
            decisionProviders: [DecisionProviderConfig(id: "d", name: "d", kind: .typeSafe, apiKeyPresent: true)],
            routing: ModelPurposeRouting(decisionProviderID: "d"),
            permittedDataClasses: [.metadataOnly],
            insights: notificationsOnly
        )
        XCTAssertFalse(ModelGatewayEnvironment(settings: endpoints, privacyModeEnabled: false).allowsDecision(for: .sessionStatus, demoMode: false))
        endpoints.permittedDataClasses.insert(.sessionExcerpt)
        XCTAssertTrue(ModelGatewayEnvironment(settings: endpoints, privacyModeEnabled: false).allowsDecision(for: .sessionStatus, demoMode: false))
    }

    func testQualifiedAndBareSkillNamesAbandonOnce() {
        let since = followupNow.addingTimeInterval(-30 * 86_400)
        let used = followupNow.addingTimeInterval(-3_600)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let tally = SessionActivityTally(
            days: ["2027-01-15": .init(tools: [:], skills: ["acme:deploy": 1, "deploy": 1])],
            skillLastUsed: ["acme:deploy": used, "deploy": used],
            lastEventAt: used.addingTimeInterval(10)
        )
        let facts = SkillUsageFacts.from([tally], windowDays: 30, since: since, calendar: calendar)
        XCTAssertEqual(facts.sessionsUsing["deploy"], 1)
        XCTAssertEqual(facts.sessionsAbandoning["deploy"], 1, "one session, one abandonment")
    }

    func testTooShortACoverageNeverConcludesNeverTriggered() {
        // A truncated scan whose oldest session is hours old.
        let days = SkillUsageFacts.coveredDays(
            requestedDays: 30, truncated: true, oldestScanned: followupNow.addingTimeInterval(-5 * 3_600), now: followupNow
        )
        XCTAssertEqual(days, 0)
        let skills = [SkillDiagnosticSubject(id: "1", name: "x", description: "Use when the user asks for x.")]
        for short in [0, 1, SkillDiagnostics.minimumWindowDaysForNeverTriggered - 1] {
            let findings = SkillDiagnostics.ruleFindings(skills: skills, usage: SkillUsageFacts(sessionsScanned: 200, windowDays: short), now: followupNow)
            XCTAssertFalse(findings.contains { if case .neverTriggered = $0.kind { true } else { false } }, "\(short) days")
        }
        let enough = SkillDiagnostics.ruleFindings(
            skills: skills,
            usage: SkillUsageFacts(sessionsScanned: 200, windowDays: SkillDiagnostics.minimumWindowDaysForNeverTriggered),
            now: followupNow
        )
        XCTAssertTrue(enough.contains { $0.kind == .neverTriggered(days: SkillDiagnostics.minimumWindowDaysForNeverTriggered) })
    }

    func testDroppedSaveReasonIsAgentFacingText() async throws {
        let gateway = FakeInsightGateway { request in
            var answers: [String: DecisionAnswer] = [:]
            for question in request.questions {
                switch question.kind {
                case .noul: answers[question.id] = .noul(NoulAnswer(yes: 0.05))
                case let .choice(options):
                    answers[question.id] = .choice(ChoiceAnswer(choice: options[0].id, probabilities: [options[0].id: 0.9], confidence: nil))
                case .score: break
                }
            }
            return .success(DecisionResponse(answers: answers, calibrated: true))
        }
        let client = InsightModelClient(
            gateway: gateway, settings: { ModelInsightSettings(memoryModelEnabled: true) }, store: SessionInsightStore(url: nil),
            now: { followupNow }, timeZone: TimeZone(identifier: "UTC")!, home: "/Users/example"
        )
        let judge = ModelGatewayMemoryJudge(client: client) { true }
        let result = try await judge.classify("ok thanks", hints: MemoryClassificationHints())
        XCTAssertFalse(result.worthKeeping)
        XCTAssertEqual(result.reason, ModelGatewayMemoryJudge.notWorthKeepingReason)
    }
}
