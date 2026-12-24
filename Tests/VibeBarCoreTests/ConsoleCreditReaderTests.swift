import SweetCookieKit
import XCTest
@testable import VibeBarCore

final class ConsoleCreditReaderTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_767_225_600)

    func testAnthropicMinorUnitsAndGrantStates() throws {
        let data = Data("""
        {
          "amount": 4250, "currency": "USD", "balance": {"credits": {"exponent": 3}},
          "promo_tranches": [
            {"remaining_amount_minor_units": 1250, "granted_amount_minor_units": 2400, "expires_at": "2027-02-01T00:00:00.123Z"},
            {"remaining_amount_minor_units": 1000, "expires_at": "2025-01-01T00:00:00Z"},
            {"remaining_amount_minor_units": 0},
            {"granted_amount_minor_units": 4000}
          ],
          "tranches": [{"remaining_amount_minor_units": 3000, "granted_amount_minor_units": 3000}]
        }
        """.utf8)
        let wallet = try AnthropicConsoleCreditReader.parseWallet(data, observedAt: Self.now)
        XCTAssertEqual(wallet.unit, "USD")
        XCTAssertEqual(wallet.total, 4.25)
        XCTAssertEqual(wallet.grants.map(\.remaining), [1.25, 1, 0, 3])
        XCTAssertEqual(wallet.grants.map(\.kind), [.promotional, .promotional, .promotional, .purchased])
        XCTAssertEqual(wallet.grants.map(\.state), [.available, .expired, .usedUp, .available])
        XCTAssertNotNil(wallet.grants.first?.expiresAt)
    }

    func testAnthropicReadsEachAccessibleOrganizationWithoutExportingIdentity() async throws {
        let first = "00000000-0000-0000-0000-000000000001"
        let second = "00000000-0000-0000-0000-000000000002"
        let denied = "00000000-0000-0000-0000-000000000003"
        let chatOnly = "00000000-0000-0000-0000-000000000004"
        let reader = AnthropicConsoleCreditReader(http: ConsoleCreditHTTP { request in
            XCTAssertEqual(request.url?.host, "platform.claude.com")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sessionKey=fixture")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let data: Data
            switch request.url?.path {
            case "/api/organizations":
                data = Data("""
                [
                  {"uuid": "\(first)", "name": "fixture account", "capabilities": ["api"]},
                  {"uuid": "\(denied)", "capabilities": ["api"]},
                  {"uuid": "\(second)"},
                  {"uuid": "\(first)"},
                  {"uuid": "\(chatOnly)", "capabilities": ["chat"]}
                ]
                """.utf8)
            case "/api/organizations/\(first)/prepaid/credits":
                data = Data(#"{"amount":123,"promo_tranches":[]}"#.utf8)
            case "/api/organizations/\(second)/prepaid/credits":
                data = Data(#"{"amount":0,"promo_tranches":[]}"#.utf8)
            case "/api/organizations/\(denied)/prepaid/credits":
                return (Data(), Self.response(request, 403))
            default:
                XCTFail("Unexpected request route")
                throw URLError(.unsupportedURL)
            }
            return (data, Self.response(request, 200))
        }, resolve: { _ in "sessionKey=fixture" })

        let credits = try await reader.readCredits(using: .init()).get()
        XCTAssertEqual(credits.source, .consoleSession)
        XCTAssertEqual(credits.wallets.map(\.total), [1.23, 0])
        XCTAssertTrue(credits.wallets.allSatisfy(\.grants.isEmpty))
        let serialized = String(decoding: try JSONEncoder().encode(credits), as: UTF8.self)
        XCTAssertFalse(serialized.contains(first))
        XCTAssertFalse(serialized.contains(second))
        XCTAssertFalse(serialized.contains("fixture account"))
    }

    func testAnthropicRejectsUnusableOrganizationRouteAndAllDenied() async {
        XCTAssertThrowsError(try AnthropicConsoleCreditReader.parseOrganizations(
            Data(#"[{"uuid":"../../v1"}]"#.utf8)
        )) { XCTAssertEqual($0 as? APICreditReadFailure, .decodingFailed) }
        let reader = AnthropicConsoleCreditReader(http: ConsoleCreditHTTP { request in
            if request.url?.path == "/api/organizations" {
                let list = Data(#"[{"uuid":"00000000-0000-0000-0000-000000000001"}]"#.utf8)
                return (list, Self.response(request, 200))
            }
            return (Data(), Self.response(request, 403))
        }, resolve: { _ in "sessionKey=fixture" })
        let result = await reader.readCredits(using: .init())
        XCTAssertEqual(result, .failure(.denied))
    }

    func testTypeSafeOriginAndBillingOverview() async throws {
        let reader = TypeSafeConsoleCreditReader(http: ConsoleCreditHTTP { request in
            XCTAssertEqual(request.url?.absoluteString, "https://console.typesafe.ai/api/billing/overview")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://console.typesafe.ai")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "session=fixture")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let data = Data("""
            {"billing":{"balance":"8.50","credits":[{"remaining":2.5,"amount":5,"expiresAt":"2099-12-31T00:00:00Z"}]}}
            """.utf8)
            return (data, Self.response(request, 200))
        }, resolve: { access in
            XCTAssertTrue(access.allowKeychainPrompt)
            return "session=fixture"
        })
        let result = try await reader.readCredits(using: .init(allowKeychainPrompt: true)).get()
        let wallet = try XCTUnwrap(result.wallets.first)
        XCTAssertEqual(wallet.total, 8.5)
        XCTAssertEqual(wallet.grants.map(\.remaining), [2.5])
    }

    func testOpenAISessionBearerAndTotals() async throws {
        let reader = OpenAIConsoleCreditReader(http: ConsoleCreditHTTP { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/dashboard/billing/credit_grants")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sess-fixture")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let data = Data("""
            {"total_granted":23,"total_used":"3.07","total_available":4.9,"grants":{"data":[
                {"id":"fixture grant id","grant_amount":5,"used_amount":0.1,"expires_at":4102444800},
                {"grant_amount":18,"used_amount":2.97,"expires_at":1577836800},
                {"grant_amount":42}
            ]}}
            """.utf8)
            return (data, Self.response(request, 200))
        })
        let result = try await reader.readCredits(using: " sess-fixture ").get()
        let wallet = try XCTUnwrap(result.wallets.first)
        XCTAssertEqual(wallet.total, 4.9)
        XCTAssertEqual(wallet.granted, 23)
        XCTAssertEqual(wallet.used, 3.07)
        XCTAssertNil(wallet.spend)
        XCTAssertEqual(wallet.grants.map { APICreditWallet.exactMicros($0.remaining) }, [4_900_000, 15_030_000])
        XCTAssertEqual(wallet.grants.map(\.state), [.available, .expired])
        let encoded = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        XCTAssertFalse(encoded.contains("fixture grant id"))
    }

    func testHTTPStatusesAndUnexpectedResponseOrigin() async {
        let cases: [(Int, APICreditReadFailure)] = [
            (401, .sessionExpired), (403, .denied), (429, .rateLimited), (302, .temporarilyUnavailable)
        ]
        for (status, expected) in cases {
            let http = ConsoleCreditHTTP { request in (Data(), Self.response(request, status)) }
            let anthropic = await AnthropicConsoleCreditReader(http: http, resolve: { _ in "sessionKey=fixture" })
                .readCredits(using: .init())
            let typeSafe = await TypeSafeConsoleCreditReader(http: http, resolve: { _ in "session=fixture" })
                .readCredits(using: .init())
            let openAI = await OpenAIConsoleCreditReader(http: http).readCredits(using: "sess-fixture")
            XCTAssertEqual(anthropic, .failure(expected))
            XCTAssertEqual(typeSafe, .failure(expected))
            XCTAssertEqual(openAI, .failure(expected))
        }

        let http = ConsoleCreditHTTP { _ in
            (Data(#"{"total_available":0}"#.utf8), HTTPURLResponse(
                url: URL(string: "https://example.invalid/redirect")!,
                statusCode: 200, httpVersion: nil, headerFields: nil
            )!)
        }
        let result = await OpenAIConsoleCreditReader(http: http).readCredits(using: "sess-fixture")
        XCTAssertEqual(result, .failure(.temporarilyUnavailable))
    }

    func testMissingOrWrongCredentialNeverSendsRequest() async {
        let http = ConsoleCreditHTTP { _ in
            XCTFail("Unsupported credentials must not send a request")
            throw URLError(.cancelled)
        }
        let openAI = OpenAIConsoleCreditReader(http: http)
        for credential in ["", "sk-fixture", "sk-admin-fixture", "sess-", "sess-fixture\r\nInjected: fixture"] {
            let result = await openAI.readCredits(using: credential)
            XCTAssertEqual(result, .failure(.noCredential))
        }
        let result = await AnthropicConsoleCreditReader(http: http, resolve: { _ in nil }).readCredits(using: .init())
        XCTAssertEqual(result, .failure(.noCredential))
    }

    func testMissingAmountsStayUnknownAndZeroRemainsValid() throws {
        let emptyTypeSafe = Data(#"{"billing":{"balance":0,"credits":[]}}"#.utf8)
        let emptyOpenAI = Data(#"{"total_available":0,"grants":{"data":[]}}"#.utf8)
        let typeSafe = try TypeSafeConsoleCreditReader.parse(emptyTypeSafe, observedAt: Self.now)
        let openAI = try OpenAIConsoleCreditReader.parse(emptyOpenAI, observedAt: Self.now)
        XCTAssertEqual(typeSafe.wallets.first?.total, 0)
        XCTAssertEqual(openAI.wallets.first?.total, 0)
        XCTAssertTrue(typeSafe.wallets.first?.grants.isEmpty == true)
        XCTAssertTrue(openAI.wallets.first?.grants.isEmpty == true)
        XCTAssertNil(openAI.wallets.first?.used)
        XCTAssertNil(openAI.wallets.first?.granted)
        let partial = try OpenAIConsoleCreditReader.parse(Data(#"{"total_used":3}"#.utf8), observedAt: Self.now)
        XCTAssertNil(partial.wallets.first?.total)
        XCTAssertThrowsError(try AnthropicConsoleCreditReader.parseWallet(
            Data(#"{"promo_tranches":[]}"#.utf8), observedAt: Self.now
        ))
        XCTAssertThrowsError(try TypeSafeConsoleCreditReader.parse(
            Data(#"{"billing":{"balance":true,"credits":[]}}"#.utf8), observedAt: Self.now
        ))
        XCTAssertThrowsError(try OpenAIConsoleCreditReader.parse(
            Data(#"{"total_available":"1oops","grants":[]}"#.utf8), observedAt: Self.now
        ))
    }

    func testCookieSelectionIsExactByHostNamePathAndExpiry() {
        let stale = Self.now.addingTimeInterval(-1)
        let records = [
            Self.cookie("platform.claude.com.evil.invalid", "sessionKey", "wrong-suffix"),
            Self.cookie("claude.com", "sessionKey", "wrong-parent"),
            Self.cookie("claude.ai", "sessionKey", "wrong-domain"),
            Self.cookie("platform.claude.com", "other", "unrelated"),
            Self.cookie("platform.claude.com", "sessionKey", "wrong-path", path: "/billing"),
            Self.cookie("platform.claude.com", "sessionKey", "expired", expires: stale),
            Self.cookie("platform.claude.com", "sessionKey", "bogus;other=fixture"),
            Self.cookie("platform.claude.com", "sessionKey", "anthropic-fixture"),
            Self.cookie("console.typesafe.ai", "session", "typesafe-fixture", path: "/api/billing"),
            Self.cookie("console.typesafe.ai", "other", "unrelated")
        ]
        XCTAssertEqual(
            ConsoleCreditBrowserSession.anthropic.header(from: records, now: Self.now), "sessionKey=anthropic-fixture"
        )
        XCTAssertEqual(
            ConsoleCreditBrowserSession.typeSafe.header(from: records, now: Self.now), "session=typesafe-fixture"
        )
    }

    func testConsoleReadersDefaultOffAndOptInsRoundTripIndependently() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        XCTAssertTrue(AppSettings.default.enabledConsoleCredits.isEmpty)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(AppSettings.default)) as? [String: Any])
        legacy.removeValue(forKey: "enabledConsoleCredits")
        var settings = try decoder.decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(settings.enabledConsoleCredits.isEmpty)
        settings.enabledConsoleCredits = [.anthropic, .openAI]
        let roundTrip = try decoder.decode(AppSettings.self, from: encoder.encode(settings))
        XCTAssertEqual(roundTrip.enabledConsoleCredits, [.anthropic, .openAI])
    }

    private static func response(_ request: URLRequest, _ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private static func cookie(
        _ domain: String, _ name: String, _ value: String, path: String = "/", expires: Date? = nil
    ) -> BrowserCookieRecord {
        BrowserCookieRecord(
            domain: domain, name: name, path: path, value: value,
            expires: expires, isSecure: true, isHTTPOnly: true
        )
    }
}
