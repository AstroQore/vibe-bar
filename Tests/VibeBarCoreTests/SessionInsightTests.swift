import Foundation
import XCTest
@testable import VibeBarCore

// The model layer's applications. Every test runs in memory or under a
// temporary directory; nothing reads the real home directory, the Keychain
// or the network. The fake gateway counts what would have been sent.

/// A gateway double: answers from a handler and counts every `decide`.
final class FakeInsightGateway: InsightDecisionGateway, @unchecked Sendable {
    typealias Handler = @Sendable (DecisionRequest) -> ModelResult<DecisionResponse>

    private let lock = NSLock()
    private var _requests: [(DecisionRequest, ModelCallPurpose)] = []
    var unavailable: ModelUnavailableReason?
    private let handler: Handler

    init(unavailable: ModelUnavailableReason? = nil, handler: @escaping Handler = { _ in .success(DecisionResponse(answers: [:], calibrated: true)) }) {
        self.unavailable = unavailable
        self.handler = handler
    }

    var requests: [(DecisionRequest, ModelCallPurpose)] { lock.withLock { _requests } }

    func decide(_ request: DecisionRequest, purpose: ModelCallPurpose) async -> ModelResult<DecisionResponse> {
        if let unavailable = lock.withLock({ self.unavailable }) { return .unavailable(unavailable) }
        lock.withLock { _requests.append((request, purpose)) }
        return handler(request)
    }

    func availability(for use: ModelUse, dataClass: ModelDataClass) async -> ModelUnavailableReason? {
        lock.withLock { unavailable }
    }

    /// Answers every Choice question with `option` at `probability`.
    static func choosing(_ option: String, probability: Double) -> FakeInsightGateway {
        FakeInsightGateway { request in
            var answers: [String: DecisionAnswer] = [:]
            for question in request.questions {
                guard case let .choice(options) = question.kind else { continue }
                var probabilities: [String: Double] = [:]
                let rest = (1 - probability) / Double(max(1, options.count - 1))
                for candidate in options { probabilities[candidate.id] = candidate.id == option ? probability : rest }
                let top = probabilities.max { $0.value < $1.value }!.key
                answers[question.id] = .choice(ChoiceAnswer(choice: top, probabilities: probabilities, confidence: nil))
            }
            return .success(DecisionResponse(answers: answers, calibrated: true))
        }
    }

    /// Answers every Noul question with `yes`.
    static func noul(_ yes: Double) -> FakeInsightGateway {
        FakeInsightGateway { request in
            var answers: [String: DecisionAnswer] = [:]
            for question in request.questions { answers[question.id] = .noul(NoulAnswer(yes: yes)) }
            return .success(DecisionResponse(answers: answers, calibrated: true))
        }
    }
}

private func allOn(cap: Int = 40) -> ModelInsightSettings {
    ModelInsightSettings(
        sessionStatusEnabled: true, turnEndNotificationsEnabled: true, workCategoriesEnabled: true,
        skillDiagnosticsEnabled: true, projectAttributionEnabled: true, memoryModelEnabled: true,
        dailyRequestLimitPerPurpose: cap
    )
}

private func client(
    _ gateway: InsightDecisionGateway?,
    settings: ModelInsightSettings = allOn(),
    store: SessionInsightStore = SessionInsightStore(url: nil),
    now: Date = Date(timeIntervalSince1970: 1_800_000_000)
) -> InsightModelClient {
    InsightModelClient(gateway: gateway, settings: { settings }, store: store, now: { now }, timeZone: TimeZone(identifier: "UTC")!)
}

private func summary(_ id: String, path: String? = nil, lastActive: Date? = nil, provider: SessionProvider = .claude, title: String? = nil, projectDir: String? = "/Users/example/code/app") -> SessionSummary {
    SessionSummary(
        provider: provider, sessionID: id, providerVariant: nil, harness: nil, model: nil,
        title: title, summary: nil, projectDir: projectDir, createdAt: nil,
        lastActiveAt: lastActive, sourcePath: path ?? "/Users/example/sessions/\(id).jsonl", sizeBytes: 0, messageCount: -1
    )
}

private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

private func fingerprint(secondsAgo: TimeInterval, size: Int64 = 100) -> SessionFileFingerprint {
    SessionFileFingerprint(mtimeNs: Int64((fixedNow.timeIntervalSince1970 - secondsAgo) * 1_000_000_000), size: size)
}

final class InsightModelClientTests: XCTestCase {
    func testFeatureSwitchOffSendsNothing() async {
        let gateway = FakeInsightGateway()
        let sut = client(gateway, settings: ModelInsightSettings())
        let outcome = await sut.decide(SessionAttentionModel.request(for: [.init(id: "a", excerpt: "Done.")]), purpose: .sessionStatus)
        guard case .skipped(.featureOff) = outcome else { return XCTFail("expected featureOff, got \(outcome)") }
        XCTAssertTrue(gateway.requests.isEmpty)
    }

    func testModelLayerOffOrClassNotPermittedSendsNothing() async {
        for reason in [ModelUnavailableReason.disabled, .notPermitted, .notConfigured, .privacyMode] {
            let gateway = FakeInsightGateway(unavailable: reason)
            let sut = client(gateway)
            let outcome = await sut.decide(SessionAttentionModel.request(for: [.init(id: "a", excerpt: "x")]), purpose: .sessionStatus)
            guard case .skipped(.unavailable(reason)) = outcome else { return XCTFail("expected \(reason), got \(outcome)") }
            XCTAssertTrue(gateway.requests.isEmpty)
            let counts = await sut.todayCounts()
            XCTAssertTrue(counts.isEmpty, "a refused call must not count against the cap")
        }
    }

    func testDailyCapPerPurpose() async {
        let gateway = FakeInsightGateway.choosing("finished", probability: 0.9)
        let sut = client(gateway, settings: allOn(cap: 2))
        let request = SessionAttentionModel.request(for: [.init(id: "a", excerpt: "x")])
        for _ in 0..<5 { _ = await sut.decide(request, purpose: .sessionStatus) }
        XCTAssertEqual(gateway.requests.count, 2)
        let counts = await sut.todayCounts()
        XCTAssertEqual(counts[.sessionStatus], 2)
        // Another purpose has its own cap.
        _ = await sut.decide(SessionWorkCategoryModel.request(for: [metadata("k")]), purpose: .workCategory)
        XCTAssertEqual(gateway.requests.count, 3)
        XCTAssertEqual(gateway.requests.last?.1, InsightPurpose.workCategory.callPurpose)
    }

    func testFailureCoolsDownInsteadOfRetrying() async {
        let gateway = FakeInsightGateway { _ in .failed(.server(status: 500)) }
        let sut = client(gateway)
        let request = SessionAttentionModel.request(for: [.init(id: "a", excerpt: "x")])
        for _ in 0..<4 { _ = await sut.decide(request, purpose: .sessionStatus) }
        XCTAssertEqual(gateway.requests.count, 1)
        let reason = await sut.skipReason(for: .sessionStatus)
        guard case .coolingDown = reason else { return XCTFail("expected a cool-down, got \(String(describing: reason))") }
    }

    func testBudgetPersistsUnderTemporaryHome() async throws {
        let home = try makeTemporaryModelHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = VibeBarLocalStore.sessionInsightsURL(homeDirectory: home.path)
        let store = SessionInsightStore(url: url, base: url.deletingLastPathComponent())
        let gateway = FakeInsightGateway.choosing("finished", probability: 0.9)
        let sut = client(gateway, store: store)
        _ = await sut.decide(SessionAttentionModel.request(for: [.init(id: "a", excerpt: "x")]), purpose: .sessionStatus)
        await store.flush()
        let data = try Data(contentsOf: url)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("insights.sessionStatus"))
        XCTAssertFalse(text.contains("\"x\""), "no excerpt may reach the state file")
        let reread = await SessionInsightStore(url: url, base: url.deletingLastPathComponent()).snapshot()
        XCTAssertEqual(reread.budgetCounts["insights.sessionStatus"], 1)
    }
}

/// The real gateway with a recording transport: nothing reaches it while
/// the master switch is off or the data class is not permitted.
final class InsightGatewayIntegrationTests: XCTestCase {
    private func gateway(_ settings: ModelEndpointSettings, transport: FakeModelTransport) -> ModelGateway {
        let provider = settings.decisionProviders.first!
        return ModelGateway(
            environment: { ModelGatewayEnvironment(settings: settings, privacyModeEnabled: false) },
            keys: FakeModelKeyStore([.decision(id: provider.id): syntheticModelKey]),
            transport: transport,
            usageStore: nil,
            isDemoMode: { false },
            logSink: { _ in }
        )
    }

    private func settings(enabled: Bool, permitted: Set<ModelDataClass>) -> ModelEndpointSettings {
        let provider = DecisionProviderConfig(id: "d", name: "TypeSafe", kind: .typeSafe, apiKeyPresent: true)
        return ModelEndpointSettings(
            enabled: enabled, decisionProviders: [provider],
            routing: ModelPurposeRouting(decisionProviderID: "d"),
            permittedDataClasses: permitted, insights: allOn()
        )
    }

    func testZeroRequestsWhenMasterSwitchOff() async {
        let transport = FakeModelTransport(json: "{}")
        let config = settings(enabled: false, permitted: Set(ModelDataClass.allCases))
        let sut = client(gateway(config, transport: transport), settings: config.insights)
        let evaluator = SessionAttentionEvaluator(client: sut, fingerprint: { _ in fingerprint(secondsAgo: 600) }) { _, idle in
            SessionAttentionSignals(lastTurnIndex: 3, lastTurnStatus: .completed, lastMessageTail: "I updated the parser.", secondsSinceWrite: idle)
        }
        let verdicts = await evaluator.evaluate([summary("a")], now: fixedNow)
        XCTAssertEqual(verdicts.values.first?.isUncertain, true)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testZeroRequestsWhenDataClassNotPermitted() async {
        let transport = FakeModelTransport(json: "{}")
        // Everything else is on and routed; only the excerpt class is closed.
        let config = settings(enabled: true, permitted: [.metadataOnly, .memoryNote])
        let sut = client(gateway(config, transport: transport), settings: config.insights)
        let evaluator = SessionAttentionEvaluator(client: sut, fingerprint: { _ in fingerprint(secondsAgo: 600) }) { _, idle in
            SessionAttentionSignals(lastTurnIndex: 3, lastTurnStatus: .completed, lastMessageTail: "I updated the parser.", secondsSinceWrite: idle)
        }
        _ = await evaluator.evaluate([summary("a")], now: fixedNow)
        XCTAssertTrue(transport.requests.isEmpty)
        let skip = await sut.skipReason(for: .sessionStatus)
        XCTAssertEqual(skip, .unavailable(.notPermitted))
        let env = ModelGatewayEnvironment(settings: config, privacyModeEnabled: false)
        XCTAssertFalse(env.allowsDecision(for: .sessionStatus, demoMode: false))
        XCTAssertTrue(env.allowsDecision(for: .workCategory, demoMode: false))
        XCTAssertFalse(env.allowsDecision(for: .workCategory, demoMode: true))
    }
}

final class SessionAttentionTests: XCTestCase {
    private func classify(_ status: SessionStructure.TurnStatus?, idle: TimeInterval, tail: String? = nil, pending: Int = 0, failed: Bool = false) -> SessionAttentionRules.Outcome {
        SessionAttentionRules.classify(SessionAttentionSignals(
            lastTurnIndex: 1, lastTurnStatus: status, lastMessageTail: tail,
            pendingActions: pending, lastActionFailed: failed, secondsSinceWrite: idle
        ))
    }

    func testStructuralRules() {
        XCTAssertEqual(classify(.open, idle: 5).verdict.state, .running)
        XCTAssertEqual(classify(.open, idle: 120, pending: 1).verdict.state, .waitingApproval)
        XCTAssertEqual(classify(.open, idle: 120, failed: true).verdict.state, .error)
        XCTAssertEqual(classify(.aborted, idle: 120).verdict.state, .ended)
        XCTAssertEqual(classify(.aborted, idle: 120, failed: true).verdict.state, .error)
        XCTAssertEqual(classify(.completed, idle: 13 * 3_600, tail: "Shall I?").verdict.state, .ended)
        let question = classify(.completed, idle: 120, tail: "Should I also update the docs？")
        XCTAssertEqual(question.verdict.state, .waitingReply)
        XCTAssertFalse(question.needsModel)
        XCTAssertFalse(question.verdict.isUncertain)
        let ambiguous = classify(.completed, idle: 120, tail: "I updated the parser and the tests pass.")
        XCTAssertTrue(ambiguous.needsModel)
        XCTAssertTrue(ambiguous.verdict.isUncertain)
    }

    func testStructureSufficientNeverAsksModel() async {
        let gateway = FakeInsightGateway.choosing("finished", probability: 0.95)
        let sut = client(gateway)
        let prints: [String: SessionFileFingerprint] = [
            "/s/run.jsonl": fingerprint(secondsAgo: 3),
            "/s/ask.jsonl": fingerprint(secondsAgo: 300),
            "/s/perm.jsonl": fingerprint(secondsAgo: 300),
        ]
        let evaluator = SessionAttentionEvaluator(client: sut, fingerprint: { prints[$0] }) { summary, idle in
            switch summary.sessionID {
            case "ask": SessionAttentionSignals(lastTurnIndex: 2, lastTurnStatus: .completed, lastMessageTail: "Which one do you want?", secondsSinceWrite: idle)
            default: SessionAttentionSignals(lastTurnIndex: 2, lastTurnStatus: .open, pendingActions: 1, secondsSinceWrite: idle)
            }
        }
        let verdicts = await evaluator.evaluate([
            summary("run", path: "/s/run.jsonl"), summary("ask", path: "/s/ask.jsonl"),
            summary("perm", path: "/s/perm.jsonl"), summary("old", lastActive: fixedNow.addingTimeInterval(-5 * 86_400)),
        ], now: fixedNow)
        XCTAssertEqual(verdicts[summary("run", path: "/s/run.jsonl").id]?.state, .running)
        XCTAssertEqual(verdicts[summary("ask", path: "/s/ask.jsonl").id]?.state, .waitingReply)
        XCTAssertEqual(verdicts[summary("perm", path: "/s/perm.jsonl").id]?.state, .waitingApproval)
        XCTAssertEqual(verdicts[summary("old", lastActive: fixedNow.addingTimeInterval(-5 * 86_400)).id]?.state, .ended)
        XCTAssertTrue(gateway.requests.isEmpty)
    }

    func testAmbiguousTurnsAreBatchedAndCached() async {
        let gateway = FakeInsightGateway.choosing("finished", probability: 0.9)
        let sut = client(gateway)
        let reads = InsightReadCounter()
        let evaluator = SessionAttentionEvaluator(client: sut, fingerprint: { _ in fingerprint(secondsAgo: 600) }) { _, idle in
            reads.increment()
            return SessionAttentionSignals(lastTurnIndex: 4, lastTurnStatus: .completed, lastMessageTail: "Updated the parser; mail ops@example.com with sk-ant-SYNTHETIC0000000000 for access.", secondsSinceWrite: idle)
        }
        let sessions = (0..<3).map { summary("s\($0)") }
        let first = await evaluator.evaluate(sessions, now: fixedNow)
        XCTAssertEqual(gateway.requests.count, 1, "three sessions, one batched request")
        XCTAssertEqual(gateway.requests.first?.0.questions.count, 3)
        XCTAssertEqual(gateway.requests.first?.1.dataClass, .sessionExcerpt)
        for verdict in first.values {
            XCTAssertEqual(verdict.state, .ended)
            XCTAssertEqual(verdict.source, .model)
        }
        // The excerpt went out minimised.
        if case let .object(fields)? = gateway.requests.first?.0.state, case let .string(text)? = fields["m0"] {
            XCTAssertFalse(text.contains("ops@example.com"))
            XCTAssertFalse(text.contains("SYNTHETIC0000000000"))
        } else {
            XCTFail("state shape")
        }
        // Same fingerprints: no re-read, no new request.
        let second = await evaluator.evaluate(sessions, now: fixedNow)
        XCTAssertEqual(second, first)
        XCTAssertEqual(gateway.requests.count, 1)
        XCTAssertEqual(reads.value, 3)
    }

    func testLowConfidenceStaysUncertain() async {
        let gateway = FakeInsightGateway.choosing("finished", probability: 0.52)
        let sut = client(gateway)
        let evaluator = SessionAttentionEvaluator(client: sut, fingerprint: { _ in fingerprint(secondsAgo: 600) }) { _, idle in
            SessionAttentionSignals(lastTurnIndex: 1, lastTurnStatus: .completed, lastMessageTail: "Updated.", secondsSinceWrite: idle)
        }
        let verdict = await evaluator.evaluate([summary("a")], now: fixedNow).values.first
        XCTAssertEqual(gateway.requests.count, 1)
        XCTAssertEqual(verdict?.source, .rule)
        XCTAssertEqual(verdict?.isUncertain, true)
    }

    func testNotificationGateOncePerTurnAndSuppressedWhileViewed() {
        var gate = SessionTurnNotificationGate()
        let running = SessionAttentionVerdict(state: .running, confidence: 0.9, source: .rule, turnIndex: 1)
        let waiting = SessionAttentionVerdict(state: .waitingReply, confidence: 0.85, source: .rule, turnIndex: 1)
        XCTAssertEqual(gate.observe(key: "k", verdict: waiting, isBeingViewed: false, now: fixedNow), .none, "first sight is not a transition")
        XCTAssertEqual(gate.observe(key: "k", verdict: running, isBeingViewed: false, now: fixedNow), .none)
        XCTAssertEqual(gate.observe(key: "k", verdict: waiting, isBeingViewed: false, now: fixedNow), .notify)
        XCTAssertEqual(gate.observe(key: "k", verdict: running, isBeingViewed: false, now: fixedNow), .none)
        XCTAssertEqual(gate.observe(key: "k", verdict: waiting, isBeingViewed: false, now: fixedNow), .none, "same turn twice")
        // Next turn, while the user is looking at it.
        var next = waiting
        next.turnIndex = 2
        _ = gate.observe(key: "k", verdict: running, isBeingViewed: true, now: fixedNow)
        XCTAssertEqual(gate.observe(key: "k", verdict: next, isBeingViewed: true, now: fixedNow), .suppressed)
        _ = gate.observe(key: "k", verdict: running, isBeingViewed: false, now: fixedNow)
        XCTAssertEqual(gate.observe(key: "k", verdict: next, isBeingViewed: false, now: fixedNow), .none, "a suppressed turn is not announced later")
        // An uncertain verdict never notifies.
        var unsure = next
        unsure.turnIndex = 3
        unsure.confidence = 0.4
        _ = gate.observe(key: "k", verdict: running, isBeingViewed: false, now: fixedNow)
        XCTAssertEqual(gate.observe(key: "k", verdict: unsure, isBeingViewed: false, now: fixedNow), .none)
        gate.prune(olderThan: 60, now: fixedNow.addingTimeInterval(3_600))
        XCTAssertTrue(gate.lastStates.isEmpty)
    }
}

private func metadata(_ key: String, title: String? = nil, fingerprint: String = "1:1", commands: Int = 0, tools: Int = 4, branch: String? = nil) -> SessionWorkMetadata {
    SessionWorkMetadata(
        key: key, fingerprint: fingerprint, title: title, project: "app", gitBranch: branch,
        prompts: 2, toolCalls: tools, commands: commands, mcpCalls: 0, subagents: 0, failedActions: 0, durationMinutes: 12
    )
}

final class SessionWorkCategoryTests: XCTestCase {
    func testRules() {
        XCTAssertEqual(SessionWorkCategoryRules.classify(metadata("a", title: "Fix crash when the list is empty"), now: fixedNow).category, .bugFix)
        XCTAssertEqual(SessionWorkCategoryRules.classify(metadata("b", title: "重构会话列表"), now: fixedNow).category, .refactor)
        XCTAssertEqual(SessionWorkCategoryRules.classify(metadata("c", branch: "docs/readme"), now: fixedNow).category, .writing)
        let shape = SessionWorkCategoryRules.classify(metadata("d", tools: 0), now: fixedNow)
        XCTAssertEqual(shape.category, .research)
        XCTAssertTrue(shape.isEstimate)
        XCTAssertTrue(shape.isUncertain)
    }

    func testModelOffGivesEstimatesAndNoRequests() async {
        let gateway = FakeInsightGateway(unavailable: .disabled)
        let evaluator = SessionWorkCategoryEvaluator(client: client(gateway), store: SessionInsightStore(url: nil))
        let verdicts = await evaluator.categorize([metadata("a", title: "Add export button")], now: fixedNow)
        XCTAssertEqual(verdicts["a"]?.category, .feature)
        XCTAssertEqual(verdicts["a"]?.isEstimate, true)
        XCTAssertTrue(gateway.requests.isEmpty)
    }

    func testCacheHitIsNotJudgedAgainUntilTheSessionChanges() async {
        let gateway = FakeInsightGateway.choosing(SessionWorkCategory.ops.rawValue, probability: 0.8)
        let store = SessionInsightStore(url: nil)
        let evaluator = SessionWorkCategoryEvaluator(client: client(gateway), store: store)
        let items = (0..<12).map { metadata("k\($0)", title: "Session \($0)") }
        let first = await evaluator.categorize(items, now: fixedNow)
        XCTAssertEqual(gateway.requests.count, 2, "batches of ten")
        XCTAssertTrue(gateway.requests.allSatisfy { $0.1.dataClass == .metadataOnly })
        XCTAssertTrue(first.values.allSatisfy { $0.category == .ops && $0.source == .model })
        _ = await evaluator.categorize(items, now: fixedNow)
        XCTAssertEqual(gateway.requests.count, 2, "cached at the same fingerprint")
        var changed = items[0]
        changed.fingerprint = "2:2"
        _ = await evaluator.categorize([changed], now: fixedNow)
        XCTAssertEqual(gateway.requests.count, 3, "new content is judged again")
    }

    func testReportPutsUncertainSessionsInTheirOwnRow() {
        let sure = SessionWorkCategoryVerdict(category: .bugFix, confidence: 0.9, source: .model, fingerprint: "f", decidedAt: fixedNow)
        let unsure = SessionWorkCategoryVerdict(category: .feature, confidence: 0.3, source: .rule, fingerprint: "f", decidedAt: fixedNow)
        let report = SessionWorkCategoryReport.build([
            .init(verdict: sure, costUSD: 2, tokens: 100),
            .init(verdict: sure, costUSD: 1, tokens: 50),
            .init(verdict: unsure, costUSD: 5, tokens: 10),
        ])
        XCTAssertEqual(report.rows.first?.category, .bugFix)
        XCTAssertEqual(report.rows.first?.costUSD, 3)
        XCTAssertEqual(report.rows.last?.category, nil)
        XCTAssertEqual(report.rows.last?.estimated, 1)
        XCTAssertEqual(report.totalTokens, 160)
    }
}

final class SkillDiagnosticsTests: XCTestCase {
    private let skills = [
        SkillDiagnosticSubject(id: "1", name: "pdf-tools", description: "Use when the user asks to read, merge or split PDF files and extract tables from them."),
        SkillDiagnosticSubject(id: "2", name: "pdf-reader", description: "Use when the user asks to read PDF files, merge PDF files, split them or extract tables from them."),
        SkillDiagnosticSubject(id: "3", name: "release", description: "Publishes the app."),
        SkillDiagnosticSubject(id: "4", name: "long", description: "Use when needed. " + String(repeating: "x ", count: 600)),
    ]

    func testRuleFindingsWithoutModel() async {
        let gateway = FakeInsightGateway(unavailable: .disabled)
        var using = ["pdf-tools": 6, "release": 4]
        using["long"] = 1
        let usage = SkillUsageFacts(sessionsUsing: using, sessionsAbandoning: ["pdf-tools": 4], sessionsScanned: 50, windowDays: 30)
        let findings = await SkillDiagnosticsRunner.run(skills: skills, usage: usage, client: client(gateway), now: fixedNow)
        XCTAssertTrue(gateway.requests.isEmpty)
        let kinds = Dictionary(grouping: findings, by: \.skillName).mapValues { $0.map(\.kind) }
        XCTAssertTrue(kinds["pdf-reader"]?.contains(.neverTriggered(days: 30)) ?? false)
        XCTAssertTrue(kinds["pdf-tools"]?.contains(.oftenAbandoned(abandoned: 4, triggered: 6)) ?? false)
        XCTAssertTrue(kinds["pdf-tools"]?.contains(.overlaps(otherName: "pdf-reader")) ?? false)
        XCTAssertTrue(kinds["release"]?.contains(.missingTrigger) ?? false)
        XCTAssertTrue(kinds["long"]?.contains { if case .descriptionTooLong = $0 { true } else { false } } ?? false)
    }

    func testTooFewSessionsSaysNothingAboutUsage() {
        let usage = SkillUsageFacts(sessionsScanned: 3)
        let findings = SkillDiagnostics.ruleFindings(skills: skills, usage: usage, now: fixedNow)
        XCTAssertFalse(findings.contains { if case .neverTriggered = $0.kind { true } else { false } })
    }

    func testModelOverlapForPairsTheTextRuleLeftOpen() async {
        let pair = [
            SkillDiagnosticSubject(id: "a", name: "deploy-web", description: "Use when shipping the website: build static pages and upload them to the server."),
            SkillDiagnosticSubject(id: "b", name: "publish-site", description: "Use when the user wants the website live: build pages, upload to hosting, purge cache."),
        ]
        XCTAssertFalse(SkillDiagnostics.modelPairs(pair).isEmpty)
        let gateway = FakeInsightGateway.noul(0.85)
        let findings = await SkillDiagnosticsRunner.run(skills: pair, usage: nil, client: client(gateway), now: fixedNow)
        XCTAssertEqual(gateway.requests.count, 1)
        XCTAssertEqual(gateway.requests.first?.1, InsightPurpose.skillOverlap.callPurpose)
        XCTAssertEqual(findings.filter { $0.source == .model }.count, 2)
    }
}

final class ProjectAttributionTests: XCTestCase {
    private let home = "/Users/example"
    private let candidates = [
        ProjectCandidate(path: "/Users/example/code/vibe"),
        ProjectCandidate(path: "/Users/example/code/vibe/web"),
        ProjectCandidate(path: "/Users/example/code/notes"),
        ProjectCandidate(path: "/Users/example/work/notes"),
    ]

    func testPathInsideWinsDeepest() {
        let paths = ProjectAttributionRules.paths(in: "edit ~/code/vibe/web/src/app.ts and /tmp/x", homeDirectory: home)
        XCTAssertEqual(paths, ["/Users/example/code/vibe/web/src/app.ts"])
        let evidence = ProjectAttributionEvidence(key: "k", title: "tweak", mentionedPaths: paths, texts: [])
        guard case let .suggestion(found) = ProjectAttributionRules.classify(evidence, candidates: candidates) else {
            return XCTFail("expected a suggestion")
        }
        XCTAssertEqual(found.project.path, "/Users/example/code/vibe/web")
        XCTAssertEqual(found.reason, .pathInside)
    }

    func testAmbiguousNameGoesToModelAndNoneIsHonoured() async {
        let evidence = [ProjectAttributionEvidence(key: "k", title: "Clean up notes index", mentionedPaths: [], texts: [])]
        XCTAssertEqual(ProjectAttributionRules.classify(evidence[0], candidates: candidates), .ambiguous([candidates[2], candidates[3]]))
        let picks = FakeInsightGateway.choosing("work/notes", probability: 0.8)
        let found = await ProjectAttributionRunner.suggest(evidence, candidates: candidates, client: client(picks), homeDirectory: home)
        XCTAssertEqual(found.first?.project.path, "/Users/example/work/notes")
        XCTAssertEqual(picks.requests.first?.1.dataClass, .metadataOnly)
        let none = FakeInsightGateway.choosing("none_of_these", probability: 0.9)
        let nothing = await ProjectAttributionRunner.suggest(evidence, candidates: candidates, client: client(none), homeDirectory: home)
        XCTAssertTrue(nothing.isEmpty)
        let off = FakeInsightGateway(unavailable: .notPermitted)
        let ruleOnly = await ProjectAttributionRunner.suggest(evidence, candidates: candidates, client: client(off), homeDirectory: home)
        XCTAssertTrue(ruleOnly.isEmpty)
        XCTAssertTrue(off.requests.isEmpty)
    }

    func testRequestsCarryHomeRelativePaths() {
        let evidence = ProjectAttributionEvidence(key: "k", title: "x", mentionedPaths: ["/Users/example/code/vibe/a.swift"], texts: [])
        let request = ProjectAttributionModel.request(for: [.init(evidence: evidence, candidates: candidates)], homeDirectory: home)
        let encoded = String(decoding: try! JSONEncoder().encode(request.state), as: UTF8.self)
        XCTAssertFalse(encoded.contains("/Users/example"))
        XCTAssertNoThrow(try request.validate())
    }

    func testAssignmentsMoveTheSessionIntoItsProject() {
        let session = summary("p1", projectDir: "/Users/example/Documents/Codex/2026-01-01/chat")
        var signals = SessionProjectlessSignals(homeDirectory: home)
        XCTAssertEqual(SessionProjectScope.placement(for: session, signals: signals), .projectless)
        signals.assignedProjects[SessionInsightKey.of(session)] = "/Users/example/code/vibe"
        XCTAssertEqual(SessionProjectScope.placement(for: session, signals: signals), .project("/Users/example/code/vibe"))
    }
}

final class MemoryModelAdapterTests: XCTestCase {
    func testUnavailableJudgeBehavesLikeTheRuleJudge() async throws {
        let gateway = FakeInsightGateway()
        let judge = ModelGatewayMemoryJudge(client: client(gateway)) { false }
        XCTAssertFalse(judge.isModelBacked)
        let neighbour = MemoryJudgeCandidate(handle: "h", title: "t", kind: nil, scope: "global", text: "The build uses Swift 6.2.")
        let relations = try await judge.relate("The build uses Swift 6.2.", to: [neighbour])
        XCTAssertEqual(relations, [.same])
        let scores = try await judge.rerank(query: "swift", task: nil, candidates: [neighbour])
        XCTAssertEqual(scores, [nil])
        let domain = try await judge.domainCheck("x", domains: ["company"])
        XCTAssertEqual(domain, .uncertain)
        XCTAssertTrue(gateway.requests.isEmpty)
    }

    func testModelBackedJudgeUsesMemoryNoteClassAndConfidence() async throws {
        let gateway = FakeInsightGateway.choosing(MemoryRelation.update.rawValue, probability: 0.85)
        let judge = ModelGatewayMemoryJudge(client: client(gateway)) { true }
        let neighbour = MemoryJudgeCandidate(handle: "h", title: "t", kind: nil, scope: "global", text: "The build uses Swift 6.1.")
        let relations = try await judge.relate("The build uses Swift 6.2.", to: [neighbour])
        XCTAssertEqual(relations, [.update])
        XCTAssertEqual(gateway.requests.first?.1, InsightPurpose.memoryJudge.callPurpose)
        XCTAssertEqual(gateway.requests.first?.1.dataClass, .memoryNote)

        let unsure = FakeInsightGateway.choosing(MemoryRelation.contradicts.rawValue, probability: 0.4)
        let cautious = ModelGatewayMemoryJudge(client: client(unsure)) { true }
        let kept = try await cautious.relate("Totally different.", to: [neighbour])
        XCTAssertEqual(kept, [.unrelated], "a low-confidence answer keeps the rule's relation")
    }

    func testEmbedderReportsUnavailableInsteadOfFakingVectors() async {
        XCTAssertFalse(ModelGatewayMemoryEmbedder.isSupported(.default))
        do {
            _ = try await ModelGatewayMemoryEmbedder().embed(["x"])
            XCTFail("must not return vectors")
        } catch {
            XCTAssertTrue(error is ModelGatewayMemoryEmbedder.Unavailable)
        }
    }
}

final class InsightSettingsTests: XCTestCase {
    func testEverythingIsOffByDefaultAndDecodesLeniently() throws {
        let settings = ModelEndpointSettings.default
        XCTAssertTrue(InsightPurpose.allCases.allSatisfy { !settings.insights.isEnabled($0) })
        XCTAssertFalse(settings.insights.turnEndNotificationsEnabled)
        let old = try JSONDecoder().decode(ModelEndpointSettings.self, from: Data(#"{"enabled":true}"#.utf8))
        XCTAssertEqual(old.insights, .default)
        let junk = try JSONDecoder().decode(ModelEndpointSettings.self, from: Data(#"{"insights":{"workCategoriesEnabled":"yes","dailyRequestLimitPerPurpose":999999}}"#.utf8))
        XCTAssertFalse(junk.insights.workCategoriesEnabled)
        XCTAssertEqual(junk.insights.dailyRequestLimitPerPurpose, ModelInsightSettings.dailyRequestLimitRange.upperBound)
        let roundTrip = try JSONDecoder().decode(ModelEndpointSettings.self, from: JSONEncoder().encode(ModelEndpointSettings(insights: allOn())))
        XCTAssertEqual(roundTrip.insights, allOn())
    }

    func testDataClassesArePinnedPerPurpose() {
        XCTAssertEqual(InsightPurpose.sessionStatus.dataClass, .sessionExcerpt)
        XCTAssertEqual(InsightPurpose.workCategory.dataClass, .metadataOnly)
        XCTAssertEqual(InsightPurpose.skillOverlap.dataClass, .metadataOnly)
        XCTAssertEqual(InsightPurpose.projectAttribution.dataClass, .metadataOnly)
        XCTAssertEqual(InsightPurpose.memoryJudge.dataClass, .memoryNote)
    }

    func testExcerptMasksAndTruncates() {
        let text = "Contact jane.doe@example.com, token sk-proj-SYNTHETIC00000000 in /Users/example/code/app\n\nthen more"
        let out = InsightText.excerpt(text, limit: 200, homeDirectory: "/Users/example") ?? ""
        XCTAssertFalse(out.contains("jane.doe@example.com"))
        XCTAssertFalse(out.contains("SYNTHETIC00000000"))
        XCTAssertTrue(out.contains("~/code/app"))
        XCTAssertFalse(out.contains("\n"))
        XCTAssertEqual(InsightText.excerpt(String(repeating: "ab ", count: 20), limit: 10, keep: .tail)?.count, 10)
    }
}

/// A thread-safe counter for closures the evaluators call.
final class InsightReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
