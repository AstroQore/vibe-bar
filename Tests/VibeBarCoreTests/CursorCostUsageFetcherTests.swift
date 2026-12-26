import XCTest
@testable import VibeBarCore

final class CursorCostUsageFetcherTests: XCTestCase {
    override func tearDown() {
        CursorCostStubURLProtocol.handler = nil
        CursorCostStubURLProtocol.contentType = "application/json"
        super.tearDown()
    }

    /// `prepareSnapshot` is the single-slot seam `fetch` drives; these tests
    /// call it directly and feed the ledger the way `fetch` would.
    private func snapshot(
        from fetcher: CursorCostUsageFetcher,
        cookieHeader: String,
        since: Date? = nil,
        until: Date?,
        now: Date,
        eventSink: (any CostUsageEventSink)? = nil,
        sourceID: String = "default"
    ) async throws -> CostSnapshot {
        let prepared = try await fetcher.prepareSnapshot(
            cookieHeader: cookieHeader,
            since: since,
            until: until,
            now: now,
            sourceID: sourceID,
            includeEventBatch: eventSink != nil
        )
        if let eventSink, let batch = prepared.eventBatch {
            await eventSink.consume(batch)
        }
        return prepared.snapshot
    }

    func testProbeUsesDecryptedCredentialAndExportsOnlyFieldCounts() async throws {
        let keychain = CursorFakeSafeStorage(.password(CursorAppAuthTests.fixturePassword))
        let probe = makeProbe(keychain: keychain) { CursorAppAuthTests.fixtureEncrypted }
        CursorCostStubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.host, "cursor.test")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Cookie")?.hasSuffix(CursorAppAuthTests.fixtureToken) == true)
            return Self.response("""
            {"totalUsageEventsCount": 4, "usageEventsDisplay": [
              {"clientType":"desktop","eventId":"fixture-event-body","deviceId":"private-device",
               "timestamp":"1900000000000","model":"private-model-name","tokenUsage":{"inputTokens":0}},
              {"clientType":"cli","requestId":7,"clientId":"fixture-client","email":"fixture-email@example.invalid",
               "tokenUsage":{"outputTokens":"17","cacheReadTokens":null}},
              {"clientType":"grok-bot","model":"bot-model"},
              {"clientType":"fixture-account","eventId":null,"body":"fixture-event-body"}
            ]}
            """)
        }

        let result = await probe.run(sourceEnabled: true, now: CursorAppAuthTests.fixtureNow)
        XCTAssertEqual(result.state, .events)
        XCTAssertEqual(result.coverage?.map(\.source), [.desktop, .cli, .botOrCloud, .unknown])
        XCTAssertEqual(result.coverage?.map(\.eventCount), [1, 1, 1, 1])
        XCTAssertEqual(result.coverage?.first?.fields,
                       ["clientType": 1, "eventId": 1, "deviceId": 1, "model": 1,
                        "timestamp": 1, "tokenUsage.inputTokens": 1])
        XCTAssertEqual(result.coverage?.dropFirst().first?.fields,
                       ["clientType": 1, "requestId": 1, "clientId": 1, "tokenUsage.outputTokens": 1])
        let output = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        for secret in [CursorAppAuthTests.fixtureToken, CursorAppAuthTests.fixturePassword,
                       "fixture-email@example.invalid", "fixture-event-body", "fixture-account",
                       "private-device", "private-model-name", "fixture-client"] {
            XCTAssertFalse(output.contains(secret))
        }
    }

    func testProbeSeparatesHTTPDecodeTruncatedAndValidEmptyResponses() async {
        let probe = makeProbe { CursorAppAuthTests.fixtureToken }
        let cases: [(Int, String, CursorAccountEventsDiagnostic.State)] = [
            (401, "fixture-secret-error-body", .httpError),
            (503, "fixture-secret-error-body", .httpError),
            (200, "fixture-secret-error-body", .decodeError),
            (200, "{\"totalUsageEventsCount\":-1,\"usageEventsDisplay\":[]}", .decodeError),
            (200, "{\"totalUsageEventsCount\":1,\"usageEventsDisplay\":[]}", .truncated),
            (206, "fixture-secret-error-body", .truncated),
            (200, "{\"totalUsageEventsCount\":0,\"usageEventsDisplay\":[]}", .empty)
        ]
        for (status, body, expected) in cases {
            CursorCostStubURLProtocol.handler = { _ in (status, Data(body.utf8)) }
            let result = await probe.run(sourceEnabled: true, now: CursorAppAuthTests.fixtureNow)
            XCTAssertEqual(result.state, expected)
            XCTAssertEqual(result.httpStatus, status)
            if expected == .httpError {
                XCTAssertNil(result.responseShape)
            } else {
                XCTAssertNotNil(result.responseShape)
            }
            if expected == .empty {
                XCTAssertEqual(result.coverage, [])
            } else {
                XCTAssertNil(result.coverage)
            }
        }
        CursorCostStubURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let transportFailure = await probe.run(sourceEnabled: true, now: CursorAppAuthTests.fixtureNow)
        XCTAssertEqual(transportFailure.state, .transportError)
    }

    func testDecodeShapeExportsOnlyKeysFromTheirSchema() async throws {
        let raw = """
        {"model":"private-account","rootAccountABC123":true,
         "usageEventsDisplay":[{"timestamp":1900000000000,
           "eventAccountABC123":"private-event-body","tokenUsage":{"inputTokens":"bad-number",
           "meterAccountABC123":23}}]}
        """
        let result = await shapeProbe(raw)
        XCTAssertEqual(result.state, .decodeError)
        let shape = try XCTUnwrap(result.responseShape)
        XCTAssertEqual(result.httpStatus, 200)
        XCTAssertEqual(shape.contentType, "application/json")
        XCTAssertEqual(shape.responseBytes, raw.utf8.count)
        XCTAssertEqual(shape.isJSON, true)
        XCTAssertEqual(shape.topLevelType, .object)
        XCTAssertEqual(shape.topLevelKeys?.map(\.name), ["usageEventsDisplay"])
        XCTAssertEqual(shape.topLevelRedactedKeyCount, 2)
        let item = try XCTUnwrap(shape.topLevelKeys?.first)
        XCTAssertEqual(item.arrayLength, 1)
        XCTAssertEqual(item.firstElementType, .object)
        XCTAssertEqual(item.firstElementKeys?.keys.map(\.name), ["timestamp", "tokenUsage"])
        XCTAssertEqual(item.firstElementKeys?.redactedKeyCount, 1)
        let tokenUsage = try XCTUnwrap(item.firstElementKeys?.keys.last?.objectKeys)
        XCTAssertEqual(tokenUsage.keys, [.init(name: "inputTokens", type: .string)])
        XCTAssertEqual(tokenUsage.redactedKeyCount, 1)
        let output = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        for secret in ["rootAccountABC123", "eventAccountABC123", "meterAccountABC123",
                       "private-account", "private-event-body", "bad-number"] {
            XCTAssertFalse(output.contains(secret))
        }
    }

    func testDecodeFailureIdentifiesLaterElementFieldAndAcceptsKnownNumericStrings() async {
        let malformed = await shapeProbe("""
        {"usageEventsDisplay":[{"model":"fixture"},{"tokenUsage":{"inputTokens":"private-invalid-number"}}]}
        """)
        XCTAssertEqual(malformed.state, .decodeError)
        XCTAssertEqual(malformed.decodeFailure, .init(
            layer: .eventElement, field: "inputTokens", expected: [.number, .string], actual: .string
        ))
        let valid = await shapeProbe("""
        {"usageEventsDisplay":[{"timestamp":"1900000000000","tokenUsage":{"inputTokens":"42"},"futureField":{}}]}
        """)
        XCTAssertEqual(valid.state, .events)
        XCTAssertNil(valid.responseShape)
        let arrayRoot = await shapeProbe("[{}]")
        XCTAssertEqual(arrayRoot.decodeFailure, .init(
            layer: .topLevel, field: nil, expected: [.object], actual: .array
        ))
    }

    func testShapeOnlyClassifiesHTMLAndEmptyBodyAndDropsHeaderParameters() async throws {
        CursorCostStubURLProtocol.contentType = "text/html; charset=utf-8; account=private-header-value"
        let html = "<html>fixture-login-secret</html>"
        let result = await shapeProbe(html)
        XCTAssertEqual(result.responseShape?.contentType, "text/html")
        XCTAssertEqual(result.responseShape?.firstByteCategory, .html)
        XCTAssertEqual(result.responseShape?.isJSON, false)
        XCTAssertEqual(result.responseShape?.responseBytes, html.utf8.count)
        XCTAssertEqual(result.decodeFailure?.layer, .invalidJSON)
        let output = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        XCTAssertFalse(output.contains("fixture-login-secret"))
        XCTAssertFalse(output.contains("private-header-value"))
        let empty = await shapeProbe("")
        XCTAssertEqual(empty.state, .decodeError)
        XCTAssertEqual(empty.responseShape?.responseBytes, 0)
        XCTAssertEqual(empty.responseShape?.isJSON, false)
        XCTAssertNil(empty.responseShape?.firstByteCategory)
    }

    func testShapeDescribesEmptyAndTruncatedPages() async {
        let empty = await shapeProbe("{\"usageEventsDisplay\":[]}")
        XCTAssertEqual(empty.state, .empty)
        XCTAssertEqual(empty.responseShape?.topLevelKeys?.first?.arrayLength, 0)
        let partial = await shapeProbe("{\"usageEventsDisplay\":[]}", status: 206)
        XCTAssertEqual(partial.state, .truncated)
        XCTAssertEqual(partial.httpStatus, 206)
        XCTAssertEqual(partial.responseShape?.isJSON, true)
    }

    private func shapeProbe(_ body: String, status: Int = 200) async -> CursorAccountEventsDiagnostic {
        let probe = makeProbe { CursorAppAuthTests.fixtureToken }
        CursorCostStubURLProtocol.handler = { _ in (status, Data(body.utf8)) }
        return await probe.run(sourceEnabled: true, now: CursorAppAuthTests.fixtureNow)
    }

    func testInitialEmptyLegacyObjectIsOmittedAndProbesV2() async {
        let result = await billingProbe(legacy: "{}") { _ in
            Self.response("{\"data\":[],\"pagination\":{\"hasMore\":false}}")
        }
        XCTAssertEqual(result.state, .legacyEndpointEmpty)
        XCTAssertNil(result.decodeFailure)
        XCTAssertNil(result.coverage)
        XCTAssertEqual(result.billingItems?.state, .empty)
        XCTAssertEqual(result.billingItems?.responseShape?.topLevelType, .object)
    }

    func testLegacyCountOnlyResponsePreservesTypedDecodeErrors() async {
        let badCounts: [(String, CursorResponseShape.JSONType)] = [
            ("true", .boolean), ("{}", .object), ("[]", .array), ("null", .null),
            ("\"bad-count\"", .string), ("-1", .number)
        ]
        for (payload, type) in badCounts {
            let result = await shapeProbe("{\"totalUsageEventsCount\":\(payload)}")
            XCTAssertEqual(result.state, .decodeError)
            XCTAssertEqual(result.decodeFailure, .init(
                layer: .topLevel, field: "totalUsageEventsCount", expected: [.number, .string], actual: type
            ))
        }

        let result = await shapeProbe("{\"totalUsageEventsCount\":17}")
        XCTAssertEqual(result.state, .decodeError)
        XCTAssertEqual(result.decodeFailure, .init(
            layer: .topLevel, field: "usageEventsDisplay", expected: [.array], actual: .missing
        ))
    }

    func testEmptyLegacyObjectDuringPaginationIsADecodeError() async {
        let probe = makeProbe(pageSize: 1) { CursorAppAuthTests.fixtureToken }
        var legacyRequests = 0
        CursorCostStubURLProtocol.handler = { request in
            if request.url?.path == "/api/dashboard/get-filtered-usage-events" {
                legacyRequests += 1
                return Self.response(legacyRequests == 1 ? "{\"usageEventsDisplay\":[{}]}" : "{}")
            }
            return Self.response("{\"data\":[]}")
        }
        let result = await probe.run(sourceEnabled: true, now: CursorAppAuthTests.fixtureNow)
        XCTAssertEqual(legacyRequests, 2)
        XCTAssertEqual(result.state, .decodeError)
        XCTAssertNil(result.coverage)
        XCTAssertEqual(result.decodeFailure, .init(
            layer: .topLevel, field: "usageEventsDisplay", expected: [.array], actual: .missing
        ))
    }

    func testV2SuccessProjectsNestedShapeAndCoverageWithoutResponseValues() async throws {
        let secretFields = ["private-billing-item", "private-event-timestamp", "private-request", "private-email@example.invalid",
                            "private-device", "private-model", "86753091", "private-event-body",
                            "private-team-id", "userEmail", "details", CursorAppAuthTests.fixtureToken]
        let result = await billingProbe(legacy: "{}") { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.host, "cursor.test")
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.httpBodyStream)
            XCTAssertTrue(request.value(forHTTPHeaderField: "Cookie")?.hasSuffix(CursorAppAuthTests.fixtureToken) == true)
            let components = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
            let query = Dictionary(uniqueKeysWithValues: components.queryItems?.map { ($0.name, $0.value) } ?? [])
            XCTAssertEqual(Set(query.keys), ["scope", "startTime", "endTime", "pageSize"])
            XCTAssertEqual(query["scope"], "user")
            XCTAssertEqual(query["pageSize"], "500")
            XCTAssertNotNil(ISO8601DateFormatter().date(from: (query["startTime"] ?? nil) ?? ""))
            XCTAssertNotNil(ISO8601DateFormatter().date(from: (query["endTime"] ?? nil) ?? ""))
            for secret in secretFields { XCTAssertFalse(components.percentEncodedQuery?.contains(secret) == true) }
            return Self.response("""
            {"data":[{"billingItemId":"private-billing-item","eventTime":"private-event-timestamp","product":"grok-bot",
              "requestId":"private-request","deviceId":"private-device",
              "principal":{"id":"private-team-id"},"displayExtras":{"model":"private-model","userEmail":"private-email@example.invalid"},
              "pricing":{"contracted":"86753091"},"usage":{"prompt-text-tokens":"86753091"},
              "details":[{"body":"private-event-body"}]},
              {"clientType":"cli","totalTokens":"3"}, {"clientType":"desktop"}, {"product":"cursor"}]}
            """)
        }
        let v2 = try XCTUnwrap(result.billingItems)
        XCTAssertEqual(v2.state, .events)
        XCTAssertEqual(v2.coverage?.map(\.source), [.desktop, .cli, .botOrCloud, .unknown])
        XCTAssertEqual(v2.coverage?.first { $0.source == .botOrCloud }?.fields["usage.inputTokens"], 1)
        let data = try XCTUnwrap(v2.responseShape?.topLevelKeys?.first { $0.name == "data" })
        let fields = try XCTUnwrap(data.firstElementKeys?.keys)
        XCTAssertEqual(data.arrayLength, 4)
        XCTAssertEqual(fields.first { $0.name == "displayExtras" }?.objectKeys?.keys.map(\.name), ["model"])
        XCTAssertEqual(fields.first { $0.name == "displayExtras" }?.objectKeys?.redactedKeyCount, 1)
        XCTAssertEqual(fields.first { $0.name == "principal" }?.objectKeys?.redactedKeyCount, 1)
        XCTAssertEqual(data.firstElementKeys?.redactedKeyCount, 1)
        XCTAssertEqual(fields.first { $0.name == "usage" }?.objectKeys?.keys.map(\.name), ["prompt-text-tokens"])
        XCTAssertEqual(fields.first { $0.name == "usage" }?.objectKeys?.redactedKeyCount, 0)
        let output = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        for secret in secretFields { XCTAssertFalse(output.contains(secret)) }
    }

    func testV2StatisticsCountEnumsCrossTabsAndUnknownSources() async throws {
        let fixture = """
        {"data":[
          {"product":"cursor","usageType":"included","chargeCategory":"usage","hasTokenMeters":true,
           "principal":{"type":"user","id":"private-principal-id"},"billingItemId":"private-billing-id",
           "eventTime":"2026-12-02T00:00:00.123+02:00",
           "displayExtras":{"userEmail":"fixture-email@example.invalid","displayLabel":"private-label-text"},
           "pricing":{"currency":"USD","contracted":"0.000"},
           "totalTokens":"10","usage":{"prompt-text-tokens":"1","cached-prompt-text-tokens":2,
             "cache-write-text-tokens":"3","completion-text-tokens":"4","meter.extra":1,"9private-meter":2}},
          {"product":"cursor","usageType":"on_demand","chargeCategory":"usage","hasTokenMeters":false,
           "principal":{"type":"team"},"billingItemId":"private-billing-id","eventTime":"2026-12-01T22:00:00Z",
           "displayExtras":{"model":"fixture-model"},"pricing":{"currency":"EUR","contracted":"86753091"},
           "totalTokens":"9","usage":{"Prompt text tokens":"1","Cached prompt text tokens":"2",
             "Cache write text tokens":"3","Completion text tokens":"4"}},
          {"product":"grok-bot","usageType":"included","chargeCategory":"grant","billingItemId":"private-unique-id",
           "eventTime":1796256000,"pricing":{"currency":"USD","contracted":"0oops"}},
          {"product":"cursor","eventTime":"1796256000123","clientType":"fixture-unmapped-client"}
        ]}
        """
        let result = await billingProbe(legacy: "{}") { _ in Self.response(fixture) }
        let stats = try XCTUnwrap(result.billingItems?.statistics)
        XCTAssertEqual(stats.enumCounts["product"], ["cursor": 3, "grok-bot": 1])
        XCTAssertEqual(stats.enumCounts["usageType"], ["included": 2, "on_demand": 1, "<missing>": 1])
        XCTAssertEqual(stats.enumCounts["chargeCategory"], ["usage": 2, "grant": 1, "<missing>": 1])
        XCTAssertEqual(stats.enumCounts["principal.type"], ["user": 1, "team": 1, "<missing>": 2])
        XCTAssertEqual(stats.enumCounts["pricing.currency"], ["USD": 2, "EUR": 1, "<missing>": 1])
        XCTAssertEqual(stats.enumCounts["hasTokenMeters"], ["true": 1, "false": 1, "<missing>": 2])
        XCTAssertEqual(stats.productByUsageType["cursor"], ["included": 1, "on_demand": 1, "<missing>": 1])
        XCTAssertEqual(stats.productByModelPresence["cursor"], ["present": 1, "missing": 2])
        XCTAssertEqual(stats.productByPrincipalType["cursor"], ["user": 1, "team": 1, "<missing>": 1])
        XCTAssertEqual(stats.unknownProductByUsageType, ["cursor": ["included": 1, "on_demand": 1, "<missing>": 1]])
        XCTAssertEqual(stats.unknownSourceReasons, ["noClientTypeOrBotHint": 2, "unrecognizedClientType": 1])
        XCTAssertEqual(result.billingItems?.coverage?.first { $0.source == .botOrCloud }?.eventCount, 1)
        XCTAssertEqual(result.billingItems?.coverage?.first { $0.source == .unknown }?.eventCount, 3)

        XCTAssertEqual(stats.eventTime.formats, [
            "iso8601FractionalSeconds": 1, "iso8601Seconds": 1, "epochSeconds": 1, "epochMilliseconds": 1
        ])
        XCTAssertEqual(stats.eventTime.maxRowsInOneSecond, 2)
        XCTAssertEqual(stats.billingItemIDs, .init(
            rowsWithID: 3, distinctIDs: 2, repeatedRows: 1, uniqueAcrossAllRows: false
        ))
        XCTAssertEqual(stats.tokenTotalsMatch, .init(matchingRows: 1, comparableRows: 2))
        XCTAssertEqual(stats.contractedPriceIsZero, .init(matchingRows: 1, comparableRows: 2))
        let fields = try XCTUnwrap(result.billingItems?.responseShape?.topLevelKeys?.first?.firstElementKeys?.keys)
        let usage = try XCTUnwrap(fields.first { $0.name == "usage" }?.objectKeys)
        XCTAssertEqual(usage.keys.map(\.name), [
            "cache-write-text-tokens", "cached-prompt-text-tokens", "completion-text-tokens", "prompt-text-tokens"
        ])
        XCTAssertEqual(usage.redactedKeyCount, 2)

        let output = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        for secret in ["private-principal-id", "private-billing-id", "private-unique-id", "fixture-email@example.invalid",
                       "private-label-text", "fixture-model", "fixture-unmapped-client", "86753091", "2026-12-02T00:00", "1796256000123", "9private-meter", "meter.extra",
                       "earliestUTCDate", "latestUTCDate", "2026-12-01", "2026-12-03"] {
            XCTAssertFalse(output.contains(secret))
        }
    }

    func testV2EnumBucketsNeverExportUnknownValuesOrCrossTabLabels() async throws {
        let fixture = """
        {"data":[{"product":"grok-chat","usageType":"included","principal":{"type":"user"}},
          {"product":"AccountABC123","usageType":"PlanABC123","principal":{"type":"PrincipalABC123"},
           "chargeCategory":"ChargeABC123","pricing":{"currency":"CurrencyABC123"},"hasTokenMeters":"true"},
          {"product":true,"usageType":7,"principal":{"type":"cursor"},"hasTokenMeters":true}]}
        """
        let result = await billingProbe(legacy: "{}") { _ in Self.response(fixture) }
        let stats = try XCTUnwrap(result.billingItems?.statistics)
        XCTAssertEqual(stats.enumCounts["product"], ["grok-chat": 1, "<other>": 2])
        XCTAssertEqual(stats.enumCounts["usageType"], ["included": 1, "<other>": 2])
        XCTAssertEqual(stats.enumCounts["principal.type"], ["user": 1, "<other>": 2])
        XCTAssertEqual(stats.enumCounts["chargeCategory"], ["<other>": 1, "<missing>": 2])
        XCTAssertEqual(stats.enumCounts["pricing.currency"], ["<other>": 1, "<missing>": 2])
        XCTAssertEqual(stats.enumCounts["hasTokenMeters"], ["<other>": 1, "true": 1, "<missing>": 1])
        XCTAssertEqual(stats.productByUsageType["<other>"], ["<other>": 2])
        XCTAssertEqual(stats.productByPrincipalType["<other>"], ["<other>": 2])
        XCTAssertEqual(stats.unknownProductByUsageType, stats.productByUsageType)
        let serialized = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        XCTAssertFalse(serialized.contains("ABC123"))
    }

    func testV2StatisticsCombinePagesAndReportMissingDenominators() async throws {
        let unique = await billingProbe(legacy: "{}") { req in
            if URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.last?.name != "cursor" {
                return Self.response("""
                {"data":[{"billingItemId":"fixture-a","product":"cursor","usageType":"included"}],
                 "pagination":{"hasMore":true,"nextCursor":"fixture-next"}}
                """)
            }
            return Self.response("""
            {"data":[{"billingItemId":"fixture-b","product":"cursor","usageType":"included"}]}
            """)
        }
        let uniqueStats = try XCTUnwrap(unique.billingItems?.statistics)
        XCTAssertEqual(uniqueStats.billingItemIDs.uniqueAcrossAllRows, true)
        XCTAssertEqual(uniqueStats.productByUsageType["cursor"]?["included"], 2)
        XCTAssertNil(uniqueStats.tokenTotalsMatch.fraction)
        XCTAssertNil(uniqueStats.contractedPriceIsZero.fraction)

        let missing = await billingProbe(legacy: "{}") { _ in
            Self.response("{\"data\":[{}, {\"billingItemId\":\"fixture-c\",\"eventTime\":\"malformed\",\"pricing\":{\"contracted\":\"-0e+999\"}}]}")
        }
        let missingStats = try XCTUnwrap(missing.billingItems?.statistics)
        XCTAssertNil(missingStats.billingItemIDs.uniqueAcrossAllRows)
        XCTAssertEqual(missingStats.eventTime.formats, ["missing": 1, "unrecognized": 1])
        XCTAssertEqual(missingStats.contractedPriceIsZero, .init(matchingRows: 1, comparableRows: 1))
    }

    func testV2PaginationUsesOpaqueCursorAndSharesLegacyPageBudget() async throws {
        var v2Requests = 0
        let result = await billingProbe(legacy: "{\"unexpected\":1}", maxPages: 4) { request in
            v2Requests += 1
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            if v2Requests == 1 {
                XCTAssertNil(query?.first { $0.name == "cursor" })
                return Self.response("""
                {"data":[{"clientType":"cli"}],"pagination":{"hasMore":true,"nextCursor":"private+page="}}
                """)
            }
            if v2Requests == 2 {
                XCTAssertEqual(query?.first { $0.name == "cursor" }?.value, "private+page=")
                XCTAssertTrue(request.url?.absoluteString.contains("private%2Bpage") == true)
                return Self.response("""
                {"data":[{"clientType":"cli"}],"pagination":{"hasMore":true,"nextCursor":"terminal-page"}}
                """)
            }
            XCTAssertEqual(query?.first { $0.name == "cursor" }?.value, "terminal-page")
            return Self.response("{\"data\":[],\"pagination\":{\"hasMore\":false}}")
        }
        XCTAssertEqual(result.state, .decodeError)
        XCTAssertEqual(result.billingItems?.coverage?.first?.eventCount, 2)
        XCTAssertEqual(v2Requests, 3)
        XCTAssertEqual(result.billingItems?.responseShape?.topLevelKeys?.first?.arrayLength, 1)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("private+page="))

        let capped = await billingProbe(legacy: "{}", maxPages: 2) { _ in
            Self.response("{\"data\":[{}],\"pagination\":{\"hasMore\":true,\"nextCursor\":\"fixture-next\"}}")
        }
        XCTAssertEqual(capped.billingItems?.state, .truncated)
        XCTAssertNil(capped.billingItems?.coverage)
        XCTAssertEqual(capped.billingItems?.responseShape?.topLevelType, .object)
    }

    func testV2RejectsInvalidCursorLengthAndCharactersBeforeAnotherRequest() async throws {
        for cursor in ["", String(repeating: "c", count: 4097), "has space", "has%20escape", "非ASCII", "a&b", "a.b"] {
            try await assertRejectedCursor(cursor)
        }
    }

    func testV2RejectsRawAndEncodedTokenReflectionsBeforeAnotherRequest() async throws {
        let token = CursorAppAuthTests.fixtureToken
        let opaque = "fixture-opaque-token"
        let opaqueCookie = "WorkosCursorSessionToken=fixture-user%3A%3A" + opaque
        try await assertRejectedCursor(token)
        try await assertRejectedCursor(opaque, cookieHeader: opaqueCookie)
        try await assertRejectedCursor("prefix-" + opaque + "-suffix", cookieHeader: opaqueCookie)

        // This fixture's encoding contains +, / and padding, so the variants differ.
        let alternate = "aa>aa?x"
        let alternateCookie = "WorkosCursorSessionToken=fixture-user%3A%3Aaa%3Eaa%3Fx"
        let base64 = Data(alternate.utf8).base64EncodedString()
        let base64URL = base64.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        for encoding in [base64, base64URL] {
            try await assertRejectedCursor(encoding, cookieHeader: alternateCookie)
            try await assertRejectedCursor("prefix-" + encoding.replacingOccurrences(of: "=", with: "") + "-suffix",
                                           cookieHeader: alternateCookie)
        }
    }

    private func assertRejectedCursor(_ cursor: String, cookieHeader: String? = nil) async throws {
        let page = try JSONSerialization.data(withJSONObject: [
            "data": [], "pagination": ["hasMore": true, "nextCursor": cursor]
        ])
        var requests = 0
        let result = await billingProbe(legacy: "{}", cookieHeader: cookieHeader) { _ in
            requests += 1
            return (200, page)
        }
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(result.billingItems?.state, .decodeError)
        XCTAssertEqual(result.billingItems?.decodeFailure?.field, "nextCursor")
    }

    func testV2MalformedHTMLAndOversizeReturnShapeWithoutCoverage() async {
        let invalid = await billingProbe(legacy: "{}") { _ in
            Self.response("{\"data\":[{\"displayExtras\":{\"model\":23}}]}")
        }
        XCTAssertEqual(invalid.billingItems?.state, .decodeError)
        XCTAssertEqual(invalid.billingItems?.decodeFailure, .init(
            layer: .eventElement, field: "model", expected: [.string], actual: .number
        ))
        XCTAssertNil(invalid.billingItems?.coverage)
        XCTAssertNotNil(invalid.billingItems?.responseShape)

        let html = await billingProbe(legacy: "{}") { _ in Self.response("<html>private-login</html>") }
        XCTAssertEqual(html.billingItems?.state, .decodeError)
        XCTAssertEqual(html.billingItems?.responseShape?.firstByteCategory, .html)
        XCTAssertEqual(html.billingItems?.responseShape?.isJSON, false)

        let oversized = await billingProbe(legacy: "{}", pageBytes: 64) { _ in
            (200, Data(repeating: 65, count: 65))
        }
        XCTAssertEqual(oversized.billingItems?.state, .truncated)
        XCTAssertEqual(oversized.billingItems?.responseShape?.responseBytes, 65)
        XCTAssertNil(oversized.billingItems?.responseShape?.isJSON)
    }

    func testV2IsSkippedForPopulatedLegacyAndHTTPFailure() async {
        for (status, legacy) in [(200, "{\"usageEventsDisplay\":[{}]}"), (403, "{}")] {
            let result = await billingProbe(legacy: legacy, legacyStatus: status) { _ in
                XCTFail("V2 must not run for this legacy result")
                return (500, Data())
            }
            XCTAssertNil(result.billingItems)
        }
    }

    private func billingProbe(
        legacy: String, legacyStatus: Int = 200, maxPages: Int = 20, pageBytes: Int = 4 * 1024 * 1024,
        cookieHeader: String? = nil,
        handler: @escaping (URLRequest) throws -> (Int, Data)
    ) async -> CursorAccountEventsDiagnostic {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CursorCostStubURLProtocol.self]
        let fetcher = CursorCostUsageFetcher(
            session: URLSession(configuration: config, delegate: CursorProbeRedirectPolicy(), delegateQueue: nil),
            baseURL: URL(string: "https://cursor.test")!, maxPages: maxPages, diagnosticPageByteLimit: pageBytes
        )
        CursorCostStubURLProtocol.handler = { request in
            if request.url?.path == "/api/dashboard/get-filtered-usage-events" {
                return (legacyStatus, Data(legacy.utf8))
            }
            XCTAssertEqual(request.url?.path, "/api/dashboard/v2/query-billing-items")
            return try handler(request)
        }
        return await fetcher.diagnose(
            cookieHeader: cookieHeader ?? ("WorkosCursorSessionToken=fixture-user%3A%3A" + CursorAppAuthTests.fixtureToken),
            since: CursorAppAuthTests.fixtureNow.addingTimeInterval(-86_400), until: CursorAppAuthTests.fixtureNow
        )
    }

    func testDisabledOrMissingCredentialProbeDoesNotUseTransportOrKeychain() async {
        let keychain = CursorFakeSafeStorage(.failed)
        CursorCostStubURLProtocol.handler = { _ in
            XCTFail("The probe must not open a connection without a credential")
            throw URLError(.cancelled)
        }
        let probe = makeProbe(keychain: keychain) {
            XCTFail("The disabled probe must not open the database")
            return CursorAppAuthTests.fixtureEncrypted
        }
        let disabled = await probe.run(sourceEnabled: false)
        let missing = await makeProbe(keychain: keychain) { nil }.run(sourceEnabled: true)
        let readFailure = await makeProbe(keychain: keychain) { throw CocoaError(.fileReadNoPermission) }
            .run(sourceEnabled: true)
        XCTAssertEqual(disabled.state, .disabled)
        XCTAssertEqual(missing.state, .noCredential)
        XCTAssertEqual(readFailure.state, .credentialReadFailed)
        XCTAssertTrue(keychain.interactions.isEmpty)
    }

    func testProbeSettingsGateAndThrottle() async {
        let guardedProbe = makeProbe {
            XCTFail("A disabled probe must not open the credential store")
            return nil
        }
        var settings = AppSettings.default
        settings.setCoreProviderVisible(true, for: .cursor)
        settings.mcpServer.allowRefreshTools = false
        let time = CursorAppAuthTests.fixtureNow
        let disabled = await guardedProbe.run(settings: settings, mock: false, demo: false, retry: true, now: time)
        XCTAssertEqual(disabled.state, .disabled)
        settings.mcpServer.allowRefreshTools = true
        settings.costData.privacyModeEnabled = true
        let privacy = await guardedProbe.run(settings: settings, mock: false, demo: false, now: time)
        XCTAssertEqual(privacy.state, .disabled)
        settings.costData.privacyModeEnabled = false
        let mock = await guardedProbe.run(settings: settings, mock: true, demo: false, now: time)
        let demo = await guardedProbe.run(settings: settings, mock: false, demo: true, now: time)
        XCTAssertEqual(mock.state, .disabled)
        XCTAssertEqual(demo.state, .disabled)
        settings.setCoreProviderVisible(false, for: .cursor)
        let hidden = await guardedProbe.run(settings: settings, mock: false, demo: false, now: time)
        XCTAssertEqual(hidden.state, .disabled)
        settings.setCoreProviderVisible(true, for: .cursor)
        let probe = makeProbe { nil }
        let accepted = await probe.run(settings: settings, mock: false, demo: false, now: time)
        let throttled = await probe.run(settings: settings, mock: false, demo: false, retry: true, now: time)
        let later = await probe.run(settings: settings, mock: false, demo: false, now: time.addingTimeInterval(20))
        XCTAssertEqual(accepted.state, .noCredential)
        XCTAssertEqual(throttled.state, .throttled)
        XCTAssertEqual(later.state, .noCredential)
    }

    func testProbeSingleFlightRejectsRetryWhileKeychainReadIsPending() async {
        let entered = expectation(description: "fake Keychain read entered")
        let release = DispatchSemaphore(value: 0)
        let keychain = CursorBlockingKeychain(entered: entered, release: release)
        let probe = CursorAccountEventsProbe(
            auth: CursorDiagnosticAuth(keychain: keychain),
            readToken: { CursorAppAuthTests.fixtureEncrypted },
            fetcher: CursorCostUsageFetcher(baseURL: URL(string: "https://cursor.test")!)
        )
        var settings = AppSettings.default
        settings.mcpServer.allowRefreshTools = true
        settings.setCoreProviderVisible(true, for: .cursor)
        let enabled = settings
        let now = CursorAppAuthTests.fixtureNow
        async let first = probe.run(settings: enabled, mock: false, demo: false, now: now)
        await fulfillment(of: [entered], timeout: 2)
        let concurrent = await probe.run(settings: enabled, mock: false, demo: false, retry: true, now: now)
        release.signal()
        let result = await first
        XCTAssertEqual(concurrent.state, .inProgress)
        XCTAssertEqual(result.state, .keychainDenied)
    }

    func testProbeMarksOversizedPageAndTwentyPageCapTruncated() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CursorCostStubURLProtocol.self]
        let fetcher = CursorCostUsageFetcher(
            session: URLSession(configuration: config), baseURL: URL(string: "https://cursor.test")!,
            pageSize: 1, maxPages: 20, diagnosticPageByteLimit: 128
        )
        CursorCostStubURLProtocol.handler = { _ in (200, Data(repeating: 65, count: 129)) }
        let now = CursorAppAuthTests.fixtureNow
        let oversized = await fetcher.diagnose(cookieHeader: "fixture", since: now, until: now)
        XCTAssertEqual(oversized.state, .truncated)
        XCTAssertEqual(oversized.responseShape?.responseBytes, 129)
        XCTAssertEqual(oversized.responseShape?.bodyComplete, false)
        XCTAssertNil(oversized.responseShape?.isJSON)
        var pages = 0
        CursorCostStubURLProtocol.handler = { _ in
            pages += 1
            return Self.response("{\"usageEventsDisplay\":[{}]}")
        }
        let capped = await fetcher.diagnose(cookieHeader: "fixture", since: now, until: now)
        XCTAssertEqual(capped.state, .truncated)
        XCTAssertEqual(pages, 20)
    }

    func testProbeTotalNetworkDeadlineCancelsStalledPage() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CursorStalledPageURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let probe = CursorAccountEventsProbe(
            auth: CursorDiagnosticAuth(keychain: CursorFakeSafeStorage(.failed)),
            readToken: { CursorAppAuthTests.fixtureToken },
            fetcher: CursorCostUsageFetcher(session: session, baseURL: URL(string: "https://cursor.test")!),
            networkTimeout: 0.05
        )
        let result = await probe.run(sourceEnabled: true, now: CursorAppAuthTests.fixtureNow)
        XCTAssertEqual(result.state, .timedOut)
    }

    func testCursorProbeRedirectPolicyRefusesForwardingCredential() async throws {
        let from = try XCTUnwrap(URL(string: "https://cursor.test/api/dashboard/v2/query-billing-items"))
        let to = try XCTUnwrap(URL(string: "https://other.test"))
        let response = try XCTUnwrap(HTTPURLResponse(url: from, statusCode: 302, httpVersion: nil, headerFields: nil))
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: from)
        defer { task.cancel(); session.invalidateAndCancel() }
        var redirect = URLRequest(url: to)
        redirect.setValue("fixture", forHTTPHeaderField: "Cookie")
        let request: URLRequest? = await withCheckedContinuation { continuation in
            CursorProbeRedirectPolicy().urlSession(
                session, task: task, willPerformHTTPRedirection: response, newRequest: redirect
            ) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(request)
    }

    private func makeProbe(
        keychain: CursorFakeSafeStorage = CursorFakeSafeStorage(.failed),
        pageSize: Int = 1_000,
        readToken: @escaping @Sendable () throws -> String?
    ) -> CursorAccountEventsProbe {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CursorCostStubURLProtocol.self]
        return CursorAccountEventsProbe(
            auth: CursorDiagnosticAuth(keychain: keychain),
            readToken: readToken,
            fetcher: CursorCostUsageFetcher(
                session: URLSession(configuration: configuration),
                baseURL: URL(string: "https://cursor.test")!, pageSize: pageSize
            )
        )
    }

    func testBuildsSnapshotFromCursorEventsAndAttributesGrokBotRows() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CursorCostStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let now = Date(timeIntervalSince1970: 1_786_968_000)
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("cursor-dashboard")
        defer { try? FileManager.default.removeItem(at: directory) }
        var firstEventInputTokens = 100
        var firstEventCostCents = 100

        CursorCostStubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/dashboard/get-filtered-usage-events")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://cursor.test")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "WorkosCursorSessionToken=fixture")
            let body = try Self.body(of: request)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let page = try XCTUnwrap(object["page"] as? Int)

            if page == 1 {
                return Self.response("""
                {
                  "totalUsageEventsCount": 3,
                  "usageEventsDisplay": [
                    {
                      "timestamp": "1786967900000",
                      "model": "cursor-grok-4.6-high-fast",
                      "clientType": "cli",
                      "tokenUsage": {
                        "inputTokens": \(firstEventInputTokens),
                        "outputTokens": 50,
                        "cacheWriteTokens": 5,
                        "cacheReadTokens": 10,
                        "totalCents": \(firstEventCostCents)
                      }
                    },
                    {
                      "timestamp": "1786967950000",
                      "model": "composer-2.5",
                      "tokenUsage": {
                        "inputTokens": "10",
                        "outputTokens": "5",
                        "cacheWriteTokens": 0,
                        "cacheReadTokens": 0,
                        "totalCents": "50"
                      }
                    }
                  ]
                }
                """)
            }
            return Self.response("""
            {
              "totalUsageEventsCount": "3",
              "usageEventsDisplay": [
                {
                  "timestamp": "1786967990000",
                  "model": "cloud-model",
                  "clientType": "grok-bot",
                  "tokenUsage": {
                    "inputTokens": 999,
                    "outputTokens": 999,
                    "cacheWriteTokens": 0,
                    "cacheReadTokens": 0,
                    "totalCents": 999
                  }
                }
              ]
            }
            """)
        }

        let fetcher = CursorCostUsageFetcher(
            session: session,
            baseURL: URL(string: "https://cursor.test")!,
            pageSize: 2,
            maxPages: 3
        )
        let snapshot = try await self.snapshot(
            from: fetcher,
            cookieHeader: "WorkosCursorSessionToken=fixture",
            until: now,
            now: now,
            eventSink: ledger,
            sourceID: "fixture-account"
        )

        // The grok-bot row counts too — as Grok Bot's, not the editor's.
        XCTAssertEqual(snapshot.tool, .cursor)
        XCTAssertEqual(snapshot.allTimeRequests, 3)
        XCTAssertEqual(snapshot.allTimeTokens, 2_178)
        XCTAssertEqual(snapshot.allTimeCostUSD, 11.49, accuracy: 0.000_001)
        XCTAssertEqual(Set(snapshot.modelBreakdowns.map(\.modelName)), [
            "cursor-grok-4.6-high-fast", "composer-2.5", "cloud-model"
        ])

        let filter = UsageQueryFilter(range: DateInterval(
            start: now.addingTimeInterval(-300),
            end: now.addingTimeInterval(1)
        ))
        let ledgerSummary = try await ledger.summary(filter)
        XCTAssertEqual(ledgerSummary.requests, snapshot.allTimeRequests)
        XCTAssertEqual(ledgerSummary.realTotalTokens, Int64(snapshot.allTimeTokens))
        XCTAssertEqual(ledgerSummary.costMicros, 11_490_000)
        XCTAssertEqual(ledgerSummary.freshInput, 1_109)
        XCTAssertEqual(ledgerSummary.output, 1_054)
        XCTAssertEqual(ledgerSummary.cacheCreation, 5)
        XCTAssertEqual(ledgerSummary.cacheRead, 10)
        let ledgerTools = try await ledger.providerStats(filter).map(\.tool)
        XCTAssertEqual(ledgerTools, [.cursor])
        let harnesses = try await ledger.harnessStats(filter)
        XCTAssertEqual(Set(harnesses.map(\.harness)), [.cursor, .grokBot])
        XCTAssertEqual(harnesses.first { $0.harness == .grokBot }?.requests, 1)
        _ = try await ledger.prepareForPricingRevision("cursor-authoritative-v1")
        let repricedSummary = try await ledger.summary(filter)
        XCTAssertEqual(repricedSummary.costMicros, ledgerSummary.costMicros)

        // Re-fetching an unchanged dashboard must update neither side's
        // final totals nor duplicate request rows in the Workbench ledger.
        _ = try await self.snapshot(
            from: fetcher,
            cookieHeader: "WorkosCursorSessionToken=fixture",
            until: now,
            now: now,
            eventSink: ledger,
            sourceID: "fixture-account"
        )
        let secondLedgerSummary = try await ledger.summary(filter)
        XCTAssertEqual(secondLedgerSummary, ledgerSummary)

        // Cursor may correct a row in place while keeping both the total event
        // count and latest timestamp unchanged. The content fingerprint must
        // force a re-ingest, while the stable event identity updates instead
        // of duplicating the request.
        firstEventInputTokens = 120
        firstEventCostCents = 125
        let correctedSnapshot = try await self.snapshot(
            from: fetcher,
            cookieHeader: "WorkosCursorSessionToken=fixture",
            until: now,
            now: now,
            eventSink: ledger,
            sourceID: "fixture-account"
        )
        let correctedLedgerSummary = try await ledger.summary(filter)
        XCTAssertEqual(correctedSnapshot.allTimeRequests, 3)
        XCTAssertEqual(correctedSnapshot.allTimeTokens, 2_198)
        XCTAssertEqual(correctedSnapshot.allTimeCostUSD, 11.74, accuracy: 0.000_001)
        XCTAssertEqual(correctedLedgerSummary.requests, 3)
        XCTAssertEqual(correctedLedgerSummary.realTotalTokens, 2_198)
        XCTAssertEqual(correctedLedgerSummary.costMicros, 11_740_000)
    }

    func testRejectedCursorAppSessionFallsBackWithoutDoubleCounting() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CursorCostStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let preferred = MiscCookieResolver.Resolution(
            slotID: nil,
            header: "WorkosCursorSessionToken=revoked-app",
            sourceLabel: "Cursor.app"
        )
        let fallback = MiscCookieResolver.Resolution(
            slotID: UUID(),
            header: "WorkosCursorSessionToken=working-browser",
            sourceLabel: "Browser"
        )
        let plan = CursorSessionResolutionPlan(preferred: preferred, fallbacks: [fallback])

        CursorCostStubURLProtocol.handler = { request in
            if request.value(forHTTPHeaderField: "Cookie") == preferred.header {
                return (401, Data())
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), fallback.header)
            return Self.response("""
            {
              "totalUsageEventsCount": 1,
              "usageEventsDisplay": [
                {
                  "timestamp": "1786967900000",
                  "model": "composer-2.5",
                  "tokenUsage": {
                    "inputTokens": 100,
                    "outputTokens": 50,
                    "cacheWriteTokens": 0,
                    "cacheReadTokens": 0,
                    "totalCents": 25
                  }
                }
              ]
            }
            """)
        }

        let outcome = await CursorCostUsageFetcher.fetch(
            homeDirectory: "/Users/example",
            now: Date(timeIntervalSince1970: 1_786_968_000),
            retentionDays: 30,
            session: session,
            resolutionPlan: plan
        )
        guard case .success(let snapshot) = outcome else {
            return XCTFail("Expected browser fallback snapshot")
        }
        XCTAssertEqual(snapshot.allTimeRequests, 1)
        XCTAssertEqual(snapshot.allTimeTokens, 150)
        XCTAssertEqual(snapshot.allTimeCostUSD, 0.25, accuracy: 0.000_001)
    }

    func testPartialFallbackFailurePublishesAndIngestsNothing() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CursorCostStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let now = Date(timeIntervalSince1970: 1_786_968_000)
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("cursor-partial-slots")
        defer { try? FileManager.default.removeItem(at: directory) }
        let working = MiscCookieResolver.Resolution(
            slotID: UUID(),
            header: "WorkosCursorSessionToken=working-slot",
            sourceLabel: "Working"
        )
        let failed = MiscCookieResolver.Resolution(
            slotID: UUID(),
            header: "WorkosCursorSessionToken=failed-slot",
            sourceLabel: "Failed"
        )
        let plan = CursorSessionResolutionPlan(preferred: nil, fallbacks: [working, failed])

        CursorCostStubURLProtocol.handler = { request in
            if request.value(forHTTPHeaderField: "Cookie") == failed.header {
                return (500, Data())
            }
            return Self.response("""
            {
              "totalUsageEventsCount": 1,
              "usageEventsDisplay": [{
                "timestamp": "1786967900000",
                "model": "composer-2.5",
                "tokenUsage": {
                  "inputTokens": 100,
                  "outputTokens": 50,
                  "cacheWriteTokens": 0,
                  "cacheReadTokens": 0,
                  "totalCents": 25
                }
              }]
            }
            """)
        }

        let outcome = await CursorCostUsageFetcher.fetch(
            homeDirectory: "/Users/example",
            now: now,
            retentionDays: 30,
            session: session,
            resolutionPlan: plan,
            eventSink: ledger
        )
        guard case .failed = outcome else {
            return XCTFail("A partial account set must retain the previous complete snapshot")
        }
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 0)
        XCTAssertEqual(summary.realTotalTokens, 0)
    }

    func testDuplicateAppAndBrowserHistoryIsCountedOnce() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CursorCostStubURLProtocol.self]
        let plan = CursorSessionResolutionPlan(
            preferred: .init(slotID: nil, header: "WorkosCursorSessionToken=app", sourceLabel: "Cursor.app"),
            fallbacks: [.init(slotID: UUID(), header: "WorkosCursorSessionToken=web", sourceLabel: "Browser")])
        CursorCostStubURLProtocol.handler = { _ in
            Self.response("""
            {"totalUsageEventsCount":1,"usageEventsDisplay":[{"timestamp":"1786967900000","model":"composer",
            "tokenUsage":{"inputTokens":100,"outputTokens":50,"totalCents":25}}]}
            """)
        }
        let result = await CursorCostUsageFetcher.fetch(homeDirectory: "/Users/example",
            now: Date(timeIntervalSince1970: 1_786_968_000), retentionDays: 30,
            session: URLSession(configuration: config), resolutionPlan: plan)
        guard case .success(let snapshot) = result else { return XCTFail("missing snapshot") }
        XCTAssertEqual(snapshot.allTimeTokens, 150)
        XCTAssertEqual(snapshot.allTimeCostUSD, 0.25)
    }

    /// Cursor.app plus a separate browser cookie slot are two independent
    /// accounts. Publishing only the preferred one used to look like a
    /// complete refresh, and `CostHistoryStore.replaceAndAugment` would drop
    /// the cookie account's history on the floor.
    func testCursorAppSlotIsCombinedWithCookieSlotsInsteadOfPublishedAlone() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CursorCostStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let now = Date(timeIntervalSince1970: 1_786_968_000)
        let preferred = MiscCookieResolver.Resolution(
            slotID: nil,
            header: "WorkosCursorSessionToken=app-account",
            sourceLabel: "Cursor.app"
        )
        let cookieSlot = MiscCookieResolver.Resolution(
            slotID: UUID(),
            header: "WorkosCursorSessionToken=browser-account",
            sourceLabel: "Browser"
        )
        let plan = CursorSessionResolutionPlan(preferred: preferred, fallbacks: [cookieSlot])

        var seenCookies: Set<String> = []
        CursorCostStubURLProtocol.handler = { request in
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            seenCookies.insert(cookie)
            let cents = cookie == preferred.header ? 25 : 75
            return Self.response("""
            {
              "totalUsageEventsCount": 1,
              "usageEventsDisplay": [{
                "timestamp": "1786967900000",
                "model": "composer-2.5",
                "tokenUsage": {
                  "inputTokens": 100,
                  "outputTokens": 50,
                  "cacheWriteTokens": 0,
                  "cacheReadTokens": 0,
                  "totalCents": \(cents)
                }
              }]
            }
            """)
        }

        let outcome = await CursorCostUsageFetcher.fetch(
            homeDirectory: "/Users/example",
            now: now,
            retentionDays: 30,
            session: session,
            resolutionPlan: plan
        )
        guard case .success(let snapshot) = outcome else {
            return XCTFail("Expected both Cursor accounts to publish together")
        }
        XCTAssertEqual(seenCookies, [preferred.header, cookieSlot.header])
        XCTAssertEqual(snapshot.allTimeRequests, 2)
        XCTAssertEqual(snapshot.allTimeTokens, 300)
        XCTAssertEqual(snapshot.allTimeCostUSD, 1.00, accuracy: 0.000_001)
    }

    /// The mirror case: a failing cookie slot must not let the healthy
    /// Cursor.app slot publish a snapshot that omits the other account.
    func testFailingCookieSlotSuppressesTheHealthyCursorAppSlot() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CursorCostStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let now = Date(timeIntervalSince1970: 1_786_968_000)
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("cursor-preferred-partial")
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferred = MiscCookieResolver.Resolution(
            slotID: nil,
            header: "WorkosCursorSessionToken=app-account",
            sourceLabel: "Cursor.app"
        )
        let cookieSlot = MiscCookieResolver.Resolution(
            slotID: UUID(),
            header: "WorkosCursorSessionToken=broken-account",
            sourceLabel: "Browser"
        )
        let plan = CursorSessionResolutionPlan(preferred: preferred, fallbacks: [cookieSlot])

        CursorCostStubURLProtocol.handler = { request in
            if request.value(forHTTPHeaderField: "Cookie") == cookieSlot.header {
                return (500, Data())
            }
            return Self.response("""
            {
              "totalUsageEventsCount": 1,
              "usageEventsDisplay": [{
                "timestamp": "1786967900000",
                "model": "composer-2.5",
                "tokenUsage": {
                  "inputTokens": 100,
                  "outputTokens": 50,
                  "cacheWriteTokens": 0,
                  "cacheReadTokens": 0,
                  "totalCents": 25
                }
              }]
            }
            """)
        }

        let outcome = await CursorCostUsageFetcher.fetch(
            homeDirectory: "/Users/example",
            now: now,
            retentionDays: 30,
            session: session,
            resolutionPlan: plan,
            eventSink: ledger
        )
        guard case .failed = outcome else {
            return XCTFail("A partial account set must retain the previous complete snapshot")
        }
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 0)
    }

    private static func body(of request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private static func response(_ body: String) -> (Int, Data) {
        (200, Data(body.utf8))
    }
}

private final class CursorCostStubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    static var contentType = "application/json"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let handler = try XCTUnwrap(Self.handler)
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": Self.contentType]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    func testGrokBotRequestsAreGrokBotsByClientTypeOrModel() {
        XCTAssertTrue(CursorCostUsageFetcher.isGrokBot(clientType: "grok-bot", model: "gpt-5.6-luna-high"))
        XCTAssertTrue(CursorCostUsageFetcher.isGrokBot(clientType: "Grok-Bot", model: "anything"))
        XCTAssertTrue(CursorCostUsageFetcher.isGrokBot(clientType: nil, model: "grok-bot-default"))
        XCTAssertTrue(CursorCostUsageFetcher.isGrokBot(clientType: "cursor", model: "Grok-Bot-cua"))
        XCTAssertFalse(CursorCostUsageFetcher.isGrokBot(clientType: "cursor", model: "cursor-grok-4.6-xhigh-fast"))
        XCTAssertFalse(CursorCostUsageFetcher.isGrokBot(clientType: nil, model: "gpt-5.6-luna-high"))
    }
}


private struct CursorBlockingKeychain: CursorSafeStorageReading {
    let entered: XCTestExpectation
    let release: DispatchSemaphore

    func read(allowInteraction: Bool) -> CursorSafeStorageResult {
        entered.fulfill()
        _ = release.wait(timeout: .now() + 3)
        return .denied
    }
}


private final class CursorStalledPageURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

extension CursorCostUsageFetcherTests {
    static func billingRow(_ id: String, _ product: String, at time: Int = 1_899_999_900) -> String {
        """
        {"billingItemId":"\(id)","product":"\(product)","eventTime":\(time),"chargeCategory":"usage",
         "displayExtras":{"model":"grok-test"},"totalTokens":"10",
         "usage":{"prompt-text-tokens":"1","cached-prompt-text-tokens":2,
                  "cache-write-text-tokens":"3","completion-text-tokens":4}}
        """
    }

    private func cloudRun(_ ledger: UsageEventLedger, privacy: Bool = false,
                          now: Date = CursorAppAuthTests.fixtureNow) async -> CursorAccountEventsDiagnostic {
        var settings = AppSettings.default
        settings.setCoreProviderVisible(true, for: .cursor)
        settings.costData.privacyModeEnabled = privacy
        settings.mcpServer.allowRefreshTools = true
        let probe = makeProbe {
            XCTAssertFalse(privacy)
            return CursorAppAuthTests.fixtureToken
        }
        return await probe.run(settings: settings, mock: false, demo: false,
                               backfill: .init(ledger: ledger, allowed: { true }), now: now)
    }

    func testCloudPagesDeduplicateAcrossOrderAndFoldingAndStayLocal() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CloudPages")
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = CursorAppAuthTests.fixtureNow
        let a = Self.billingRow("a", "cursor")
        let b = Self.billingRow("b", "grok-bot", at: 1_899_999_800)
        let c = Self.billingRow("c", "grok-chat")
        let unknown = Self.billingRow("d", "other")
        CursorCostStubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/dashboard/v2/query-billing-items")
            if request.url?.query?.contains("cursor=page2") == true {
                return Self.response("{\"data\":[\(b),\(c),\(a),\(unknown)]}")
            }
            return Self.response("""
                {"data":[\(a),\(b)],"pagination":{"hasMore":true,"nextCursor":"page2"}}
                """)
        }
        let result = await cloudRun(ledger)
        XCTAssertEqual(result.importedEvents, 3, "\(result.state)")
        var filter = UsageLedgerFixtures.wideFilter(around: now)
        filter.harnesses = [.grokBuild]
        let summary = try await ledger.summary(filter)
        XCTAssertEqual([summary.freshInput, summary.cacheRead, summary.cacheCreation, summary.output], [3,6,9,12])
        let page = try await ledger.usageSyncPage(from: filter.range.start, to: filter.range.end, pageSize: 10)
        XCTAssertTrue(page.events.isEmpty)
        let days = try await ledger.syncTokenDayRecords(now: now)
        XCTAssertTrue(days.isEmpty)
        try await ledger.rollupAndPrune(now: now.addingTimeInterval(40 * 86400), retentionDays: 0)
        let again = await cloudRun(ledger, now: now.addingTimeInterval(-1))
        XCTAssertEqual(again.importedEvents, 0)
        let folded = try await ledger.summary(filter)
        XCTAssertEqual(folded.requests, 3)
        let foldedDays = try await ledger.syncTokenDayRecords(now: now)
        XCTAssertTrue(foldedDays.isEmpty)
    }

    func testCloudHookOverlapInEitherOrder() async throws {
        for (hookFirst, folded) in [(true, false), (false, false), (false, true)] {
            let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CloudHook")
            defer { try? FileManager.default.removeItem(at: directory) }
            let now = CursorAppAuthTests.fixtureNow
            let event = UsageLedgerFixtures.event(date: now.addingTimeInterval(-95), model: "grok-test",
                                                 sourceKey: "grok-desktop-v1-synthetic", harness: .grokBuild)
            var batch = UsageLedgerFixtures.batch(tool: .grok, events: [.init(event: event, costUSD: nil)])
            batch.desktopQueue = true
            let rows = [Self.billingRow("turn", "cursor"), Self.billingRow("bot", "grok-bot"),
                        Self.billingRow("chat", "grok-chat")].joined(separator: ",")
            CursorCostStubURLProtocol.handler = { _ in Self.response("{\"data\":[\(rows)]}") }
            if hookFirst { try await ledger.ingest(batch) }
            let result = await cloudRun(ledger)
            XCTAssertEqual(result.importedEvents, hookFirst ? 2 : 3)
            if folded {
                try await ledger.rollupAndPrune(now: now.addingTimeInterval(40 * 86400), retentionDays: 0)
            }
            if !hookFirst { try await ledger.ingest(batch) }
            let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
            XCTAssertEqual(summary.requests, 3)
            XCTAssertEqual(summary.freshInput, 1002)
            let replay = await cloudRun(ledger)
            XCTAssertEqual(replay.importedEvents, 0)
        }
    }

    func testCloudPrivacyAndFailedContinuationLeaveLedgerAlone() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CloudPrivacy")
        defer { try? FileManager.default.removeItem(at: directory) }
        CursorCostStubURLProtocol.handler = { _ in XCTFail("unexpected transport"); return Self.response("{}") }
        let disabled = await cloudRun(ledger, privacy: true)
        XCTAssertEqual(disabled.state, .disabled)
        let revision = await ledger.contentRevision()
        XCTAssertEqual(revision, 0)
        CursorCostStubURLProtocol.handler = { _ in
            Self.response("{\"data\":[\(Self.billingRow("saved", "grok-chat"))]}")
        }
        let success = await cloudRun(ledger)
        XCTAssertEqual(success.importedEvents, 1)
        CursorCostStubURLProtocol.handler = { _ in
            Self.response("""
                {"data":[\(Self.billingRow("partial", "cursor"))],"pagination":{"hasMore":true,"nextCursor":"loop"}}
                """)
        }
        let failure = await cloudRun(ledger)
        XCTAssertEqual(failure.state, .decodeError)
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: CursorAppAuthTests.fixtureNow))
        XCTAssertEqual(summary.requests, 1)
    }
}

extension CursorCostUsageFetcherTests {
    func testCloudHistoryCheckpointsAndEraseFence() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CloudProgress")
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = CursorAppAuthTests.fixtureNow
        let window = try await ledger.cloudWindow(account: "one", now: now, retentionDays: 90)
        _ = try await ledger.commitCloud([], window: window)
        let later = try await ledger.cloudWindow(account: "one", now: now.addingTimeInterval(60), retentionDays: 90)
        XCTAssertEqual(later.ranges.count, 2)
        XCTAssertEqual(later.ranges.first?.upperBound, window.ranges.first?.lowerBound)
        let rollback = try await ledger.cloudWindow(account: "one", now: now.addingTimeInterval(-60), retentionDays: 90)
        XCTAssertEqual(rollback.upper, window.upper - 60)
        let other = try await ledger.cloudWindow(account: "two", now: now, retentionDays: 90)
        XCTAssertEqual(other.ranges, window.ranges)
        try await ledger.eraseAll()
        do {
            _ = try await ledger.commitCloud([], window: later)
            XCTFail("A queued response survived erase")
        } catch is CancellationError {}
    }

    func testCloudSourceIsolation() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CloudIsolation")
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = CursorAppAuthTests.fixtureNow
        let at = now.addingTimeInterval(-100)
        let day = await ledger.dayString(for: at)
        CursorCostStubURLProtocol.handler = { _ in
            Self.response("{\"data\":[\(Self.billingRow("editor", "cursor"))]}")
        }
        let result = await cloudRun(ledger)
        XCTAssertEqual(result.importedEvents, 1)
        for folded in [false, true] {
            if folded {
                try await ledger.rollupAndPrune(now: now.addingTimeInterval(40 * 86400), retentionDays: 0)
            }
            let hours = try await ledger.syncHourRevisions()
            let legacy = try await ledger.syncLegacyDays(before: 0, fallback: [
                .init(tool: .cursor, day: day, tokens: 42, micros: 7)
            ], hours: hours)
            XCTAssertEqual(legacy.count, 1, "folded=\(folded)")
            let range = DateInterval(start: at.addingTimeInterval(-600), duration: 1200)
            for tools: [ToolType]? in [nil, [.cursor], [.grok]] {
                let filter = UsageQueryFilter(range: range, tools: tools, harnesses: [.grokBuild])
                let hourly = try await ledger.supportsHourlyTrend(filter)
                XCTAssertEqual(hourly, !folded || tools == [.grok], "tools=\(String(describing: tools))")
            }
        }
        let floor = try await ledger.detailFloorDay(for: .cursor)
        XCTAssertNil(floor)
        let event = UsageLedgerFixtures.event(date: at, sourceKey: "cursor-event-v1-first", harness: .cursor)
        try await ledger.ingest(UsageLedgerFixtures.batch(tool: .cursor, events: [.init(event: event, costUSD: 1)]))
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.freshInput, 1000)
        let hours = try await ledger.syncHourRevisions()
        let legacy = try await ledger.syncLegacyDays(before: 0, fallback: [
            .init(tool: .cursor, day: day, tokens: 42, micros: 7)
        ], hours: hours)
        XCTAssertTrue(legacy.isEmpty)
    }

    func testCloudLatePageCanFillAnAlreadyFoldedDay() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CloudFold")
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = CursorAppAuthTests.fixtureNow
        let window = try await ledger.cloudWindow(account: "one", now: now, retentionDays: 90)
        let range = try XCTUnwrap(window.ranges.first)
        func event(_ id: String) throws -> CursorCloudEvent {
            let data = Data(Self.billingRow(id, "cursor").utf8)
            let row = try JSONDecoder().decode(CursorBillingItemsPage.Item.self, from: data)
            return try XCTUnwrap(CursorCloudEvent(row, account: window.account, range: range, clock: .init()))
        }
        let first = try event("first")
        _ = try await ledger.commitCloud([first], window: window)
        try await ledger.rollupAndPrune(now: now.addingTimeInterval(40 * 86400), retentionDays: 0)
        let added = try await ledger.commitCloud([first, try event("late")], window: window)
        XCTAssertEqual(added, 1)
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.output, 8)
    }
}

extension CursorCostUsageFetcherTests {
    func testCloudLegacyAccountDayTakesPrecedence() async throws {
        let now = CursorAppAuthTests.fixtureNow
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CloudLegacy")
        defer { try? FileManager.default.removeItem(at: directory) }
        CursorCostStubURLProtocol.handler = { _ in
            Self.response("{\"data\":[\(Self.billingRow("hosted", "grok-bot"))]}")
        }
        let imported = await cloudRun(ledger)
        XCTAssertEqual(imported.importedEvents, 1)
        let event = UsageLedgerFixtures.event(date: now.addingTimeInterval(-100),
                                              sourceKey: "cursor-event-v1-fixture", harness: .grokBot)
        try await ledger.ingest(UsageLedgerFixtures.batch(tool: .cursor, events: [.init(event: event, costUSD: 1)]))
        let replay = await cloudRun(ledger)
        XCTAssertEqual(replay.importedEvents, 0)
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.freshInput, 1000)
    }

    func testCloudPageLimitRollsBackAndShrinksTheNextWindow() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("CloudLimit")
        defer { try? FileManager.default.removeItem(at: directory) }
        var calls = 0
        var starts: [String] = []
        let probe = makeProbe { CursorAppAuthTests.fixtureToken }
        let target = CursorAccountEventsProbe.Backfill(ledger: ledger, allowed: { true })
        let now = CursorAppAuthTests.fixtureNow
        var settings = AppSettings.default
        settings.setCoreProviderVisible(true, for: .cursor)
        settings.mcpServer.allowRefreshTools = true
        CursorCostStubURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            starts.append(try XCTUnwrap(query?.first { $0.name == "startTime" }?.value))
            calls += 1
            if calls > 20 { return Self.response("{\"data\":[]}") }
            return Self.response("""
                {"data":[\(Self.billingRow("a", "cursor"))],"pagination":{"hasMore":true,"nextCursor":"p\(calls)"}}
                """)
        }
        let failed = await probe.run(settings: settings, mock: false, demo: false, backfill: target, now: now)
        XCTAssertEqual(failed.state, .truncated)
        XCTAssertEqual(calls, 20)
        let retry = await probe.run(settings: settings, mock: false, demo: false, backfill: target,
                                    now: now.addingTimeInterval(30))
        XCTAssertEqual(retry.importedEvents, 0)
        XCTAssertEqual(calls, 21)
        XCTAssertNotEqual(starts.first, starts.last)
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 0)
    }
}
