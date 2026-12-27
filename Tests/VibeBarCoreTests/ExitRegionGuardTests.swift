import XCTest
@testable import VibeBarCore

final class ExitRegionGuardTests: XCTestCase {
    private static let claude = ExitRegionSettings(rules: ["anthropic": ["JP"]])

    // MARK: - Trace parsing

    func testTraceGivesTheCountryAndNothingElse() {
        XCTAssertEqual(ExitRegionGuard.country(inTrace: Self.trace("JP")), "JP")
        XCTAssertEqual(ExitRegionGuard.country(inTrace: Data("ip=192.0.2.1\r\nloc=TW\r\n".utf8)), "TW")
    }

    func testAnythingUnexpectedInATraceIsNoAnswer() {
        for body in ["", "ip=192.0.2.1\n", "loc=\n", "loc=XX\n", "loc=T1\n", "loc=jp\n", "loc=JPN\n", "loc=ZZ\n",
                     "loc=JP\nloc=US\n", "xloc=JP\n", " loc=JP\n", "<html>loc=JP</html>",
                     "loc=JP\n" + String(repeating: "a", count: 5000)] {
            XCTAssertNil(ExitRegionGuard.country(inTrace: Data(body.utf8)), String(body.prefix(40)))
        }
    }

    // MARK: - Decisions

    func testNoRuleSendsNoCheck() async {
        let stub = TraceStub { _ in (200, "JP") }
        let sut = Self.make(.default, stub)
        let decision = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(decision, .notGuarded)
        XCTAssertEqual(stub.hosts, [])
    }

    func testEveryTraceableHostMustPass() async {
        let stub = TraceStub { host in (200, host == "claude.ai" ? "JP" : "HK") }
        let sut = Self.make(Self.claude, stub)
        let blocked = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(blocked, .blocked(country: "HK", allowed: ["JP"]))
        XCTAssertEqual(Set(stub.hosts), ["claude.ai", "api.anthropic.com"])

        sut.apply(ExitRegionSettings(rules: ["anthropic": ["jp", "HK"]]))
        let allowed = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(allowed, .allowed)
    }

    func testAHostThatCannotAnswerBlocks() async {
        for (status, code) in [(200, "XX"), (200, "T1"), (200, ""), (403, "JP"), (302, "JP"), (500, "JP")] {
            let sut = Self.make(Self.claude, TraceStub { _ in (status, code) })
            let decision = await sut.evaluate(.tool(.claude))
            XCTAssertEqual(decision, .blocked(country: nil, allowed: ["JP"]), "\(status) \(code)")
        }
        let failing = ExitRegionGuard(rules: Self.claude) { _ in throw URLError(.notConnectedToInternet) }
        let failed = await failing.evaluate(.tool(.claude))
        XCTAssertEqual(failed, .blocked(country: nil, allowed: ["JP"]))
        let moved = ExitRegionGuard(rules: Self.claude) { _ in
            let elsewhere = URL(string: "https://example.com/cdn-cgi/trace")!
            return (Self.trace("JP"), HTTPURLResponse(url: elsewhere, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let redirected = await moved.evaluate(.tool(.claude))
        XCTAssertEqual(redirected, .blocked(country: nil, allowed: ["JP"]))
    }

    func testAStalledCheckBlocksAtItsOwnTimeout() async {
        let sut = ExitRegionGuard(rules: Self.claude, timeout: 0.05) { _ in
            try await Task.sleep(for: .seconds(30))
            throw URLError(.timedOut)
        }
        let started = Date()
        let decision = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(decision, .blocked(country: nil, allowed: ["JP"]))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testHostsWithoutATraceAreUnverifiedAndRefreshAsUsual() async {
        let stub = TraceStub { _ in (200, "HK") }
        let sut = Self.make(ExitRegionSettings(rules: ["google-ai": ["JP"], "spacexai": ["JP"], "meta-ai": ["JP"]]), stub)
        for tool in [ToolType.gemini, .antigravity, .cursor, .muse, .museAgent] {
            let decision = await sut.evaluate(.tool(tool))
            XCTAssertEqual(decision, .unverified, tool.rawValue)
            XCTAssertTrue(decision.allowsRequest)
        }
        XCTAssertEqual(stub.hosts, [])
    }

    func testConsoleReadsFollowTheirCompanyOnTheirOwnHost() async {
        let stub = TraceStub { _ in (200, "HK") }
        let sut = Self.make(ExitRegionSettings(rules: ["openai": ["JP"]]), stub)
        let openAI = await sut.evaluate(.console(.openAI))
        XCTAssertEqual(openAI, .blocked(country: "HK", allowed: ["JP"]))
        XCTAssertEqual(stub.hosts, ["api.openai.com"])
        let anthropic = await sut.evaluate(.console(.anthropic))
        XCTAssertEqual(anthropic, .notGuarded)
        // Google's hosts cannot say where they were reached from.
        let google = Self.make(ExitRegionSettings(rules: ["google-ai": ["JP"]]), stub)
        let googleCloud = await google.evaluate(.console(.googleCloud))
        XCTAssertEqual(googleCloud, .unverified)
        XCTAssertEqual(stub.hosts, ["api.openai.com"])
    }

    // MARK: - Caching

    func testAPassIsReusedForAMinuteAndAFailureNever() async {
        let clock = ExitRegionTestClock()
        let stub = TraceStub { _ in (200, "JP") }
        let sut = Self.make(Self.claude, stub, clock)
        for _ in 0..<3 { _ = await sut.evaluate(.tool(.claude)) }
        XCTAssertEqual(stub.hosts.count, 2)
        clock.advance(61)
        _ = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(stub.hosts.count, 4)
        clock.advance(-30)
        _ = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(stub.hosts.count, 6, "a clock set back ends a pass")

        let failing = TraceStub { _ in (200, "HK") }
        let blocked = Self.make(Self.claude, failing, clock)
        for _ in 0..<2 { _ = await blocked.evaluate(.tool(.claude)) }
        XCTAssertEqual(failing.hosts.count, 4)
    }

    func testReusingAPassDoesNotExtendIt() async {
        let clock = ExitRegionTestClock()
        let stub = TraceStub { _ in (200, "JP") }
        let sut = Self.make(Self.claude, stub, clock)
        for _ in 0..<4 {
            _ = await sut.evaluate(.tool(.claude))
            clock.advance(25)
        }
        XCTAssertEqual(stub.hosts.count, 4)
    }

    func testANetworkChangeForgetsEarlierPasses() async {
        let stub = TraceStub { _ in (200, "JP") }
        let sut = Self.make(Self.claude, stub)
        _ = await sut.evaluate(.tool(.claude))
        sut.invalidate()
        _ = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(stub.hosts.count, 4)
    }

    func testAnAnswerFromBeforeANetworkChangeIsAskedAgain() async {
        let box = GuardBox()
        let stub = TraceStub { _ in
            // The network moves while the first round is out.
            if box.takeFirst() { box.value?.invalidate(); return (200, "JP") }
            return (200, "HK")
        }
        let sut = Self.make(ExitRegionSettings(rules: ["mistral-ai": ["JP"]]), stub)
        box.value = sut
        let decision = await sut.evaluate(.tool(.mistralVibe))
        XCTAssertEqual(decision, .blocked(country: "HK", allowed: ["JP"]))
        XCTAssertEqual(stub.hosts.count, 2)
    }

    func testANetworkThatKeepsChangingBlocks() async {
        let box = GuardBox()
        let stub = TraceStub { _ in box.value?.invalidate(); return (200, "JP") }
        let sut = Self.make(Self.claude, stub)
        box.value = sut
        let decision = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(decision, .blocked(country: nil, allowed: ["JP"]))
    }

    func testConcurrentChecksShareOneRequestPerHost() async {
        let stub = TraceStub(delay: .milliseconds(200)) { _ in (200, "JP") }
        let sut = Self.make(Self.claude, stub)
        await withTaskGroup(of: ExitRegionDecision.self) { group in
            for _ in 0..<8 { group.addTask { await sut.evaluate(.tool(.claude)) } }
            for await decision in group { XCTAssertEqual(decision, .allowed) }
        }
        XCTAssertEqual(stub.hosts.count, 2)
    }

    // MARK: - Settings page

    func testCheckNowReportsCountriesWithoutARuleAndNeverTheAddress() async {
        let stub = TraceStub { host in host == "grok.com" ? (200, "JP") : (500, "JP") }
        let sut = Self.make(.default, stub)
        let hosts = ExitRegionHosts.hosts(in: .company(.spaceXAI))
        let before = await sut.lastResults(hosts)
        XCTAssertEqual(before.filter { $0.answer == .notChecked }.count, 3)
        let results = await sut.check(hosts)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: results.map { ($0.host, $0.answer) }), [
            "grok.com": .country("JP"), "cli-chat-proxy.grok.com": .noAnswer,
            "auth.x.ai": .noAnswer, "cursor.com": .cannotVerify
        ])
        XCTAssertFalse(String(reflecting: results).contains("192.0.2.1"))
    }

    func testCheckNowReplacesAnEarlierPass() async {
        let country = Locked("JP")
        let clock = ExitRegionTestClock()
        let sut = Self.make(Self.claude, TraceStub { _ in (200, country.value) }, clock)
        let first = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(first, .allowed)
        clock.advance(5)
        country.value = "HK"
        _ = await sut.check(ExitRegionHosts.hosts(for: .tool(.claude)))
        let second = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(second, .blocked(country: "HK", allowed: ["JP"]))
    }

    func testAClockSetBackDoesNotReviveAnOlderAnswer() async {
        let country = Locked("JP")
        let clock = ExitRegionTestClock()
        let sut = Self.make(Self.claude, TraceStub { _ in (200, country.value) }, clock)
        _ = await sut.evaluate(.tool(.claude))
        clock.advance(-3600)
        country.value = "HK"
        let decision = await sut.evaluate(.tool(.claude))
        XCTAssertEqual(decision, .blocked(country: "HK", allowed: ["JP"]))
    }

    // MARK: - The request

    func testTheTraceRequestCarriesNoCredentialAndKeepsTheSystemProxy() async throws {
        let configuration = ExitRegionGuard.configuration()
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(
            configuration.connectionProxyDictionary?.count, URLSessionConfiguration.default.connectionProxyDictionary?.count
        )
        let request = ExitRegionGuard.request(URL(string: "https://claude.ai/cdn-cgi/trace")!)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.allHTTPHeaderFields, ["User-Agent": "VibeBar"])

        let refusal = ExitRegionGuard.RedirectRefusal()
        let task = URLSession.shared.dataTask(with: request)
        defer { task.cancel() }
        let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        var followed: URLRequest? = request
        refusal.urlSession(.shared, task: task, willPerformHTTPRedirection: response, newRequest: request) { followed = $0 }
        XCTAssertNil(followed)
    }

    // MARK: - Errors

    func testTheErrorIsNoCredentialStateAndKeepsTheCountryOnScreen() {
        let error = QuotaError.exitRegionBlocked(country: "HK", allowed: ["JP"])
        XCTAssertFalse(error.isCredentialState)
        XCTAssertTrue(error.userFacingMessage.contains("HK"))
        XCTAssertFalse(error.logSafeMessage.contains("HK"))
        XCTAssertFalse(error.agentFacingMessage.contains("HK"))
    }

    func testARefusedConsoleReadKeepsItsBalanceAndDoesNotBackOff() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var reading = ConsoleCreditReading()
        let credits = APICredits(
            wallets: [APICreditWallet(unit: "USD", observedAt: start, total: 5, grants: [])], source: .consoleSession
        )
        reading.record(ConsoleCreditObservation(result: .success(credits), session: .identified(1)), startedAt: start)
        let refusal = ConsoleCreditObservation.refused(country: "HK", allowed: ["JP"])
        for _ in 0..<3 { reading.record(refusal, startedAt: start) }
        XCTAssertEqual(reading.credits, credits)
        XCTAssertEqual(reading.failure, .exitRegionBlocked(country: "HK", allowed: ["JP"]))
        XCTAssertTrue(reading.isDueForAutomaticRefresh(intervalSeconds: 600, now: start.addingTimeInterval(600)))
    }

    // MARK: - Paths beside QuotaService

    func testABlockedConsoleReadNeverCallsItsReader() async {
        let country = Locked("HK"), reads = Locked(0)
        let sut = Self.make(ExitRegionSettings(rules: ["openai": ["JP"]]), TraceStub { _ in (200, country.value) })
        let read: @Sendable () async -> ConsoleCreditObservation = {
            await sut.run(.console(.openAI), refused: ConsoleCreditObservation.refused) {
                reads.value += 1
                return ConsoleCreditObservation(result: .failure(.sessionExpired), session: .unknown)
            }
        }
        let blocked = await read()
        XCTAssertEqual(blocked.result, .failure(.exitRegionBlocked(country: "HK", allowed: ["JP"])))
        XCTAssertEqual(reads.value, 0)
        country.value = "JP"
        let read2 = await read()
        XCTAssertEqual(read2.result, .failure(.sessionExpired))
        XCTAssertEqual(reads.value, 1)
    }

    /// The hidden refresher's own consoles cannot be verified today, so this
    /// runs its shape against a host that can.
    func testABlockedPageLoadNeverStarts() async {
        let loads = Locked(0)
        let sut = Self.make(ExitRegionSettings(rules: ["kimi": ["JP"], "tencent": ["JP"]]), TraceStub { _ in (200, "HK") })
        for (tool, expected) in [(ToolType.kimi, 0), (.tencentHunyuan, 1)] {
            let changed = await sut.run(.tool(tool), refused: { _, _ in false }) { loads.value += 1; return true }
            XCTAssertEqual(loads.value, expected, tool.rawValue)
            XCTAssertEqual(changed, expected == 1)
        }
    }

    /// The app target has no test bundle, so its call sites are checked in the
    /// source: each must ask the guard before it starts its request.
    func testAppPathsAskBeforeTheyStart() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VibeBarApp")
        for (file, ask, start) in [
            ("Controllers/ConsoleCreditRefresh.swift", ".run(\n                .console(provider)", "ConsoleCreditReader()"),
            ("HiddenCookieRefresher.swift", ".run(.tool(tool)", "self.performRefresh(config)"),
            ("AppEnvironment.swift", ".evaluate(.tool(.claude)).allowsRequest", "ClaudeRoutineBudgetWebViewFetcher.fetch()"),
            ("ClaudeWebLoginController.swift", ".evaluate(.tool(.claude)).allowsRequest", "ClaudeOrganizationIDFetcher.fetch(")
        ] {
            let code = try String(contentsOf: app.appendingPathComponent(file), encoding: .utf8)
            let asked = try XCTUnwrap(code.range(of: "ExitRegionGuard.shared" + ask), file)
            let started = try XCTUnwrap(code.range(of: start), file)
            XCTAssertLessThan(asked.lowerBound, started.lowerBound, file)
        }
    }

    // MARK: - QuotaService

    @MainActor
    func testABlockedTypeSafeRefreshNeverReachesItsAdapter() async throws {
        let stub = TraceStub { _ in (200, "HK") }
        let adapter = CountingAdapter(tool: .typeSafe)
        var rules = ExitRegionSettings.default
        rules.setRegions(["JP"], for: .tool(.typeSafe))
        let service = try makeQuotaService(
            adapters: [.typeSafe: adapter], mockProvider: { false }, exitRegionGuard: Self.make(rules, stub)
        )
        let quota = await service.refresh(AccountIdentity(id: "synthetic-typesafe", tool: .typeSafe, source: .webCookie))
        XCTAssertEqual(quota.error, .exitRegionBlocked(country: "HK", allowed: ["JP"]))
        XCTAssertEqual(adapter.fetches.value, 0)
        XCTAssertEqual(stub.hosts, ["console.typesafe.ai"])
    }

    @MainActor
    func testABlockedRefreshNeverReachesTheAdapterAndKeepsTheLastReading() async throws {
        let country = Locked("JP")
        let sut = Self.make(Self.claude, TraceStub { _ in (200, country.value) })
        let adapter = CountingAdapter(tool: .claude)
        let service = try makeQuotaService(
            adapters: [.claude: adapter], mockProvider: { false }, exitRegionGuard: sut
        )
        let account = AccountIdentity(id: "synthetic-claude", tool: .claude, source: .oauthCLI)
        let first = await service.refresh(account)
        XCTAssertNil(first.error)
        XCTAssertEqual(adapter.fetches.value, 1)

        country.value = "HK"
        sut.invalidate()
        let blocked = await service.refresh(account)
        let expected = QuotaError.exitRegionBlocked(country: "HK", allowed: ["JP"])
        XCTAssertEqual(adapter.fetches.value, 1, "no provider request")
        XCTAssertEqual(blocked.error, expected)
        XCTAssertEqual(blocked.buckets, first.buckets)
        XCTAssertEqual(service.lastErrorByAccount[account.id], expected, "shown at once, without the credential grace")
        XCTAssertEqual(service.lastUpdatedByAccount[account.id], first.queriedAt)
        XCTAssertFalse(service.inFlightAccountIds.contains(account.id))

        country.value = "JP"
        let recovered = await service.refresh(account)
        XCTAssertNil(recovered.error, "a failure is not cached")
        XCTAssertNil(service.lastErrorByAccount[account.id])
        XCTAssertEqual(adapter.fetches.value, 2)
    }

    @MainActor
    func testAnUnverifiableProviderStillRefreshes() async throws {
        let stub = TraceStub { _ in (200, "HK") }
        let adapter = CountingAdapter(tool: .gemini)
        let service = try makeQuotaService(
            adapters: [.gemini: adapter], mockProvider: { false },
            exitRegionGuard: Self.make(ExitRegionSettings(rules: ["google-ai": ["JP"]]), stub)
        )
        let quota = await service.refresh(AccountIdentity(id: "synthetic-gemini", tool: .gemini, source: .webCookie))
        XCTAssertNil(quota.error)
        XCTAssertEqual(adapter.fetches.value, 1)
        XCTAssertEqual(stub.hosts, [])
    }

    // MARK: - Fixtures

    private static func make(
        _ rules: ExitRegionSettings, _ stub: TraceStub, _ clock: ExitRegionTestClock = ExitRegionTestClock()
    ) -> ExitRegionGuard {
        ExitRegionGuard(rules: rules, now: { clock.now }, transport: stub.send)
    }

    fileprivate static func trace(_ country: String) -> Data {
        Data("fl=synthetic\nh=example.com\nip=192.0.2.1\nts=1\nloc=\(country)\ntls=TLSv1.3\n".utf8)
    }
}

final class ExitRegionSettingsTests: XCTestCase {
    func testDefaultsToNoRulesAndRoundTripsThroughAppSettings() throws {
        XCTAssertEqual(AppSettings.default.exitRegionGuard, .default)
        XCTAssertNil(AppSettings.default.exitRegionGuard.allowedRegions(for: .tool(.claude)))
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(legacy.exitRegionGuard, .default)

        var settings = AppSettings.default
        settings.exitRegionGuard.setRegions(["jp", " TW ", "JP"], for: .company(.anthropic))
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
        XCTAssertEqual(decoded.exitRegionGuard.regions(for: .company(.anthropic)), ["JP", "TW"])

        settings.exitRegionGuard.setRegions([], for: .company(.anthropic))
        XCTAssertEqual(settings.exitRegionGuard, .default)
    }

    func testDecodingIsLenientAndKeepsWhatItCannotRead() throws {
        let json = #"{"note":{"a":1},"rules":{"anthropic":["jp"],"openai":"us","later":["DE"],"odd":{"mode":1},"gemini":[1],"xiaomi":[],"kimi":null}}"#
        let settings = try JSONDecoder().decode(ExitRegionSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.rules, ["anthropic": ["JP"], "openai": ["US"], "later": ["DE"]])
        XCTAssertEqual(settings.allowedRegions(for: .tool(.gemini)), [], "an unreadable rule allows nothing")
        XCTAssertNil(settings.allowedRegions(for: .tool(.mimo)), "an empty list is no check")

        let encoded = try JSONEncoder().encode(settings)
        let object = try JSONDecoder().decode([String: JSONValue].self, from: encoded)
        XCTAssertEqual(object["note"], .object(["a": .number(1)]))
        XCTAssertEqual(object["rules"], .object([
            "anthropic": .array([.string("JP")]), "openai": .array([.string("US")]), "later": .array([.string("DE")]),
            "odd": .object(["mode": .number(1)]), "gemini": .array([.number(1)])
        ]))
        XCTAssertEqual(try JSONDecoder().decode(ExitRegionSettings.self, from: encoded), settings)
    }

    func testAToolRuleOverridesItsCompany() {
        let settings = ExitRegionSettings(rules: ["spacexai": ["JP"], "cursor": ["US"]])
        XCTAssertEqual(settings.allowedRegions(for: .tool(.grok)), ["JP"])
        XCTAssertEqual(settings.allowedRegions(for: .tool(.cursor)), ["US"])
    }

    func testTypedListsAreCountryCodesOrNamedAsWrong() {
        XCTAssertEqual(ExitRegionSettings.parse(" jp，TW、hk/us jp").codes, ["JP", "TW", "HK", "US"])
        XCTAssertEqual(ExitRegionSettings.parse("JP, UK, Japan, 1").invalid, ["UK", "JAPAN", "1"])
        XCTAssertTrue(ExitRegionSettings.parse("  ").codes.isEmpty)
    }
}

/// The table is only as good as its agreement with the adapters, so this reads
/// their sources: every `https://` host a file names must be listed for the
/// tool (or console) the file belongs to.
final class ExitRegionHostTableTests: XCTestCase {
    /// Longest prefix wins. A new source that contacts a provider needs a line.
    private static let owners: [(prefix: String, subjects: [ExitRegionSubject])] = [
        ("AlibabaQuota", [.tool(.alibaba)]), ("AlibabaTokenPlan", [.tool(.alibabaTokenPlan)]),
        ("Baidu", [.tool(.baiduQianfan)]), ("ChatGPTChat", [.tool(.chatgptChat)]),
        ("Claude", [.tool(.claude)]), ("Codex", [.tool(.codex)]),
        ("ConsoleCredit", ConsoleCreditProvider.allCases.map { .console($0) } + [.tool(.typeSafe)]),
        ("TypeSafe", [.tool(.typeSafe)]),
        ("Copilot", [.tool(.copilot)]), ("Cursor", [.tool(.cursor)]), ("DeepSeek", [.tool(.deepSeek)]),
        ("Devin", [.tool(.devin)]), ("Gemini", [.tool(.gemini)]), ("GoogleCloud", [.console(.googleCloud)]), ("Grok", [.tool(.grok)]),
        ("IFlyTek", [.tool(.iflytek)]), ("Kilo", [.tool(.kilo)]), ("Kimi", [.tool(.kimi)]),
        ("Mimo", [.tool(.mimo)]), ("MiniMax", [.tool(.minimax)]), ("Mistral", [.tool(.mistralVibe)]),
        ("MuseAgent", [.tool(.museAgent)]), ("Muse", [.tool(.muse)]), ("Ollama", [.tool(.ollama)]),
        ("OpenCodeGo", [.tool(.openCodeGo)]), ("OpenRouter", [.tool(.openRouter)]),
        ("TencentHunyuan", [.tool(.tencentHunyuan)]), ("TencentTokenPlan", [.tool(.tencentTokenPlan)]),
        ("Vercel", [.tool(.vercelTokenPass)]), ("VolcengineAgentPlan", [.tool(.volcengineAgentPlan)]),
        ("VolcengineQuota", [.tool(.volcengine)]), ("Warp", [.tool(.warp)]), ("Zai", [.tool(.zai)])
    ]

    /// Pages a card links to; nothing in the refresh path requests them.
    private static let linksOnly: Set<String> = ["platform.deepseek.com", "vercel.com", "github.com"]

    private static var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func sources() throws -> [URL] {
        let manager = FileManager.default
        let adapters = try manager.contentsOfDirectory(
            at: root.appendingPathComponent("Sources/VibeBarCore/Adapters"), includingPropertiesForKeys: nil
        )
        let services = try manager.contentsOfDirectory(
            at: root.appendingPathComponent("Sources/VibeBarCore/Services"), includingPropertiesForKeys: nil
        ).filter { file in
            ["Claude", "Codex", "Cursor", "Grok"].contains { file.lastPathComponent.hasPrefix($0) }
        }
        let app = ["ClaudeRoutineBudgetWebViewFetcher.swift", "GeminiWebQuotaCalibrator.swift", "ChatGPTChatWebFetcher.swift"]
            .map { root.appendingPathComponent("Sources/VibeBarApp/\($0)") }
        return (adapters + services + app).filter { $0.pathExtension == "swift" }
    }

    private static func hosts(in file: URL) throws -> Set<String> {
        let code = try String(contentsOf: file, encoding: .utf8)
            .split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        return Set(code.matches(of: #/https://([a-z0-9][a-z0-9.-]*\.[a-z]+)/#).map { String($0.1) })
    }

    func testEveryHostAnAdapterNamesIsInTheTable() throws {
        var contacted: Set<String> = []
        for file in try Self.sources() {
            let name = file.lastPathComponent
            let found = try Self.hosts(in: file).subtracting(Self.linksOnly)
            guard !found.isEmpty else { continue }
            let owner = Self.owners.filter { name.hasPrefix($0.prefix) }.max { $0.prefix.count < $1.prefix.count }
            let subjects = try XCTUnwrap(owner, "\(name) names \(found.sorted()) and belongs to no tool here").subjects
            let listed = Set(subjects.flatMap(ExitRegionHosts.hosts(for:)).map(\.name))
            XCTAssertEqual(found.subtracting(listed), [], "\(name): add to ExitRegionHosts")
            contacted.formUnion(found)
        }
        XCTAssertGreaterThan(contacted.count, 25, "the scan found too little to mean anything")
    }

    func testAHostHasOneCapability() {
        let subjects = ToolType.allCases.map { ExitRegionSubject.tool($0) }
            + ConsoleCreditProvider.allCases.map { .console($0) }
        let traceable = Dictionary(grouping: subjects.flatMap(ExitRegionHosts.hosts(for:)), by: \.name)
        for (name, entries) in traceable { XCTAssertEqual(Set(entries).count, 1, name) }
    }

    func testCompanyPagesListTheirToolsHosts() {
        XCTAssertEqual(
            ExitRegionHosts.hosts(in: .company(.anthropic), consoles: [.anthropic]).map(\.name),
            ["claude.ai", "api.anthropic.com", "platform.claude.com"]
        )
        XCTAssertEqual(ExitRegionHosts.hosts(in: .company(.openAI)).map(\.name), ["chatgpt.com", "auth.openai.com"])
        XCTAssertFalse(ExitRegionHosts.hosts(in: .company(.googleAI)).contains(where: \.isTraceable))
        for tool in ToolType.coreProviderRepresentatives {
            guard let company = ProviderCatalog.quotaIdentity(tool: tool, bucketID: nil)?.company.id else {
                XCTFail(tool.rawValue)
                continue
            }
            XCTAssertFalse(ExitRegionHosts.hosts(in: .company(company)).isEmpty, company.rawValue)
        }
    }
}

// MARK: - Stubs

private final class TraceStub: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []
    private let delay: Duration?
    private let answer: @Sendable (String) -> (Int, String)

    init(delay: Duration? = nil, answer: @escaping @Sendable (String) -> (Int, String)) {
        self.delay = delay
        self.answer = answer
    }

    var hosts: [String] { lock.withLock { asked } }

    func send(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        XCTAssertEqual(url.path, "/cdn-cgi/trace")
        let host = url.host ?? ""
        lock.withLock { asked.append(host) }
        if let delay { try await Task.sleep(for: delay) }
        let (status, country) = answer(host)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (ExitRegionGuardTests.trace(country), response)
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class GuardBox: @unchecked Sendable {
    private let lock = NSLock()
    private var isFirst = true
    var value: ExitRegionGuard?
    func takeFirst() -> Bool { lock.withLock { defer { isFirst = false }; return isFirst } }
}

private final class ExitRegionTestClock: @unchecked Sendable {
    private let current = Locked(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { current.value }
    func advance(_ seconds: TimeInterval) { current.value = current.value.addingTimeInterval(seconds) }
}

private final class CountingAdapter: QuotaAdapter, @unchecked Sendable {
    let tool: ToolType
    let fetches = Locked(0)
    init(tool: ToolType) { self.tool = tool }

    func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        fetches.value += 1
        return AccountQuota(
            accountId: account.id, tool: tool,
            buckets: [QuotaBucket(id: "synthetic", title: "Weekly", shortLabel: "Weekly", usedPercent: 10)],
            queriedAt: Date()
        )
    }
}
