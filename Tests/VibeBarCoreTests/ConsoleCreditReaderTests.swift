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
        }, resolve: { _ in [{ ["sessionKey=fixture"] }] })

        let credits = try await reader.readCredits(using: .init()).get()
        XCTAssertEqual(credits.source, .consoleSession)
        XCTAssertEqual(credits.wallets.map(\.total), [1.23, 0])
        XCTAssertEqual(credits.organizations?.walletNumbers, [1, 3])
        XCTAssertEqual(credits.organizations?.denied, 1)
        XCTAssertEqual(credits.organizations?.failed, 0)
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
        }, resolve: { _ in [{ ["sessionKey=fixture"] }] })
        let result = await reader.readCredits(using: .init())
        XCTAssertEqual(result, .failure(.denied))
    }

    func testTypeSafeRequestHeadersAndAPIWallet() async throws {
        let reader = TypeSafeConsoleCreditReader(http: ConsoleCreditHTTP { request in
            XCTAssertEqual(request.url?.absoluteString, "https://console.typesafe.ai/api/billing/overview")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://console.typesafe.ai")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://console.typesafe.ai/billing")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Language"), "en-US,en;q=0.9")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Sec-Fetch-Site"), "same-origin")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Sec-Fetch-Mode"), "cors")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Sec-Fetch-Dest"), "empty")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), BrowserRequestHeaders.chromeUserAgent)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "opaque=fixture; another=synthetic")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let data = Data("""
            {"billing":{"balance":"8.50","purchased":7,"freeCreditsRemaining":3,"spent":2,"credits":[{"id":"fixture","reason":"signup_bonus","remaining":2.5,"amount":5,"createdAt":"2023-01-01T00:00:00Z","expiresAt":"2099-12-31T00:00:00Z"}]}}
            """.utf8)
            return (data, Self.response(request, 200))
        })
        let adapter = TypeSafeQuotaAdapter(reader: reader)
        let account = AccountIdentity(id: "misc-typeSafe", tool: .typeSafe, source: .notConfigured)
        let quota = try await adapter.fetch(cookie: "Cookie: opaque=fixture; another=synthetic", for: account)
        let wallet = try XCTUnwrap(quota.apiCredits?.wallets.first)
        XCTAssertEqual(quota.apiCredits?.source, .consoleSession)
        XCTAssertEqual(wallet.unit, "USD")
        XCTAssertEqual(wallet.total, 8.5)
        XCTAssertNil(wallet.toppedUp)
        XCTAssertNil(wallet.granted)
        XCTAssertNil(wallet.spend)
        XCTAssertEqual(wallet.grants.map(\.remaining), [2.5])
        XCTAssertEqual(wallet.grants.map(\.kind), [.promotional])
        XCTAssertEqual(wallet.grants.compactMap(\.limit), [5])
        XCTAssertNotNil(wallet.grants.first?.issuedAt)
        XCTAssertNotNil(wallet.grants.first?.expiresAt)
    }

    func testTypeSafeReasonsNameTheirGrant() throws {
        let cases: [(String, APICreditGrant.Kind)] = [
            ("signup_bonus", .promotional), ("signupCredit", .promotional), ("Sign-up bonus", .promotional),
            ("free_credits", .promotional), ("trial", .promotional), ("PROMO_CODE", .promotional),
            ("top-up", .purchased), ("topup", .purchased), ("credit purchase", .purchased),
            ("plan_credit", .subscriptionGrant), ("subscriptionGrant", .subscriptionGrant),
            ("monthly_credit", .monthly), ("free monthly credits", .monthly),
            ("adjustment", .other), ("support_credit", .other), ("", .other),
        ]
        for (reason, kind) in cases {
            let data = Data(#"{"billing":{"credits":[{"id":"fixture","reason":"\#(reason)","remaining":1,"amount":5}]}}"#.utf8)
            let credits = try TypeSafeConsoleCreditReader.parse(data, observedAt: Date(timeIntervalSince1970: 1_800_000_000))
            XCTAssertEqual(credits.wallets.first?.grants.first?.kind, kind, reason)
        }
    }

    func testOpenAISessionBearerAndTotals() async throws {
        let reader = OpenAIConsoleCreditReader(http: ConsoleCreditHTTP { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sess-fixture")
            XCTAssertNil(request.value(forHTTPHeaderField: "OpenAI-Organization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            if request.url?.absoluteString == "https://api.openai.com/v1/dashboard/billing/wallet" {
                return (Data(), Self.response(request, 404))
            }
            XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/dashboard/billing/credit_grants")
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
        let cases: [(Int, [String: String], APICreditReadFailure)] = [
            (401, [:], .sessionExpired),
            (403, [:], .denied),
            (429, [:], .rateLimited),
            (302, [:], .httpStatus(302)),
            (302, ["Location": "/billing?return=/login"], .httpStatus(302)),
            (302, ["Location": "/auth/sign-in?return=/billing"], .sessionExpired),
            (307, ["Location": "https://login.example.invalid/continue"], .sessionExpired),
            (404, [:], .httpStatus(404)),
            (500, [:], .httpStatus(500)),
            (503, ["Content-Type": "text/html"], .httpStatus(503)),
            (403, ["Content-Type": "text/html", "CF-Ray": "fixture"], .accessProtection(403)),
            (503, ["Content-Type": "text/html", "CF-Ray": "fixture"], .accessProtection(503)),
            (200, ["Content-Type": "text/html", "CF-Mitigated": "challenge"], .accessProtection(200)),
            (200, ["Content-Type": "text/html"], .sessionExpired)
        ]
        for (status, headers, expected) in cases {
            let http = ConsoleCreditHTTP { request in
                (Data(), Self.response(request, status, headers: headers))
            }
            let anthropic = await AnthropicConsoleCreditReader(http: http, resolve: { _ in [{ ["sessionKey=fixture"] }] })
                .readCredits(using: .init())
            let typeSafe = await TypeSafeConsoleCreditReader(http: http).readCredits(using: "opaque=fixture")
            let openAI = await OpenAIConsoleCreditReader(http: http).readCredits(using: "sess-fixture")
            XCTAssertEqual(anthropic, .failure(expected))
            XCTAssertEqual(typeSafe, .failure(expected == .denied ? .sessionExpired : expected))
            XCTAssertEqual(openAI, .failure(expected))
        }

        let http = ConsoleCreditHTTP { _ in
            (Data(#"{"total_available":0}"#.utf8), HTTPURLResponse(
                url: URL(string: "https://example.invalid/redirect")!,
                statusCode: 200, httpVersion: nil, headerFields: nil
            )!)
        }
        let result = await OpenAIConsoleCreditReader(http: http).readCredits(using: "sess-fixture")
        XCTAssertEqual(result, .failure(.decodingFailed))
    }

    func testTransportFailureIsNetworkError() async throws {
        let adapter = TypeSafeQuotaAdapter(reader: .init(http: ConsoleCreditHTTP { _ in
            throw URLError(.timedOut)
        }))
        let account = AccountIdentity(id: "misc-typeSafe", tool: .typeSafe, source: .notConfigured)
        do {
            _ = try await adapter.fetch(cookie: "opaque=fixture", for: account)
            XCTFail("Expected transport failure")
        } catch {
            XCTAssertEqual(error as? QuotaError, .network(""))
        }
    }

    func testMissingOrWrongCredentialNeverSendsRequest() async {
        let http = ConsoleCreditHTTP { _ in
            XCTFail("Unsupported credentials must not send a request")
            throw URLError(.cancelled)
        }
        let openAI = OpenAIConsoleCreditReader(http: http)
        for credential in ["", "sk-fixture", "sk-admin-fixture", "sess-", "sess-fixture\r\nInjected: fixture"] {
            let result = await openAI.readCredits(using: credential)
            XCTAssertEqual(result, .failure(credential.isEmpty ? .noCredential : .requiresConsoleSession))
        }
        let result = await AnthropicConsoleCreditReader(http: http, resolve: { _ in [] }).readCredits(using: .init())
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
        XCTAssertFalse(partial.hasAmounts(at: Self.now))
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
            ConsoleCreditBrowserSession.anthropic.headers(from: records, now: Self.now), ["sessionKey=anthropic-fixture"]
        )
    }

    func testConsoleCookieDomainsNormalizeAndRespectLabelBoundaries() {
        let anthropic = [
            Self.cookie(".PLATFORM.CLAUDE.COM", "sessionKey", "console-domain"),
            Self.cookie(".claude.com", "sessionKey", "parent-domain"),
            Self.cookie(".latform.claude.com", "sessionKey", "partial-label"),
            Self.cookie("evilplatform.claude.com.example.org", "sessionKey", "lookalike"),
            Self.cookie(".other.platform.claude.com", "sessionKey", "child-domain")
        ]
        XCTAssertEqual(
            Set(ConsoleCreditBrowserSession.anthropic.headers(from: anthropic, now: Self.now)),
            ["sessionKey=console-domain", "sessionKey=parent-domain"]
        )
    }

    func testTypeSafeImportsAllMatchingCookieNamesAndPaths() throws {
        let now = Self.now
        let spec = try XCTUnwrap(MiscCookieSpecCatalog.spec(for: .typeSafe))
        let records = [
            Self.cookie("console.typesafe.ai", "opaque", "specific", path: "/api/billing"),
            Self.cookie(".typesafe.ai", "opaque", "parent"),
            Self.cookie("console.typesafe.ai", "another", "host"),
            Self.cookie("typesafe.ai", "wrong", "host-only"),
            Self.cookie("www.typesafe.ai", "wrong", "sibling"),
            Self.cookie("console.typesafe.ai.evil.invalid", "wrong", "lookalike"),
            Self.cookie("console.typesafe.ai", "wrong", "path", path: "/api/bill"),
            Self.cookie("console.typesafe.ai", "wrong", "stale", expires: now),
            Self.cookie("console.typesafe.ai", "wrong", "bad;injected=value")
        ]
        let header = "opaque=specific; another=host; opaque=parent"
        XCTAssertEqual(spec.scopedBrowserHeader(from: records, now: now), header)
        XCTAssertEqual(spec.manualPasteHeader(from: "Cookie: " + header), header)
        XCTAssertNil(spec.manualPasteHeader(from: "no usable header"))
    }

    @MainActor
    func testTypeSafeOptInMigratesAndPreservesUnknownConsoleProviders() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(AppSettings.default)) as? [String: Any])
        legacy.removeValue(forKey: "miscProviderInstances")
        legacy["enabledConsoleCredits"] = ["typeSafe", "anthropic", "futureConsole"]
        let settings = SettingsStore.migrated(try decoder.decode(
            AppSettings.self, from: JSONSerialization.data(withJSONObject: legacy)
        ))
        let instances = settings.miscProviderInstances.filter { $0.tool == .typeSafe }
        XCTAssertEqual(instances.count, 1)
        XCTAssertTrue(try XCTUnwrap(instances.first).isVisible)
        XCTAssertEqual(settings.enabledConsoleCredits, [.anthropic])
        let encoded = try encoder.encode(settings)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["enabledConsoleCredits"] as? [String], ["anthropic", "futureConsole"])
        XCTAssertEqual(SettingsStore.migrated(try decoder.decode(AppSettings.self, from: encoded)), settings)

        var hidden = settings
        hidden.setMiscProviderInstanceVisible(false, forID: ToolType.typeSafe.rawValue)
        let reloaded = SettingsStore.migrated(try decoder.decode(AppSettings.self, from: encoder.encode(hidden)))
        XCTAssertFalse(try XCTUnwrap(reloaded.miscProviderInstance(id: ToolType.typeSafe.rawValue)).isVisible)
        XCTAssertFalse(reloaded.deviceSyncQuotaPresentation(registry: .empty).miscOrder?.contains(.typeSafe) == true)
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

    func testAnthropicNullCurrencyAndExponentFallBackToNestedMoney() throws {
        let data = Data("""
        {
          "currency": null,
          "balance": {"credits": {"exponent": null}, "money": {"currency": "USD", "exponent": 3, "amount_minor": 4000}},
          "tranches": [
            {"currency": null, "remaining": {"money": {"currency": "EUR", "amount_minor": 900}}},
            {"currency": null, "remaining": {"money": {"currency": "USD", "exponent": null, "amount_minor": 1250}},
             "granted": {"money": {"currency": "USD", "exponent": null, "amount_minor": 2000}}}
          ]
        }
        """.utf8)
        let wallet = try AnthropicConsoleCreditReader.parseWallet(data, observedAt: Self.now)
        XCTAssertEqual(wallet.total, 4)
        XCTAssertEqual(wallet.grants.map(\.remaining), [1.25])
        XCTAssertEqual(wallet.grants.map(\.limit), [2])
        XCTAssertThrowsError(try AnthropicConsoleCreditReader.parseWallet(
            Data(#"{"currency":null,"balance":{"money":{"currency":"EUR","amount_minor":100}}}"#.utf8),
            observedAt: Self.now
        ))
    }

    func testAnthropicKeepsSuccessfulWalletsWhenOtherOrganizationsFail() async throws {
        let ids = (1...5).map { "00000000-0000-0000-0000-00000000000\($0)" }
        let reader = AnthropicConsoleCreditReader(http: ConsoleCreditHTTP { request in
            if request.url?.lastPathComponent == "organizations" {
                let list = try JSONEncoder().encode(ids.map { ["uuid": $0] })
                return (list, Self.response(request, 200))
            }
            let path = request.url!.pathComponents
            let org = path[path.count - 3]
            switch ids.firstIndex(of: org) {
            case 0: return (Data(), Self.response(request, 404))
            case 1: return (Data(), Self.response(request, 503))
            case 2: return (Data(#"{"amount":123}"#.utf8), Self.response(request, 200))
            case 3: return (Data(), Self.response(request, 429))
            default: return (Data(#"{}"#.utf8), Self.response(request, 200))
            }
        }, resolve: { _ in [{ ["sessionKey=fixture"] }] })
        let credits = try await reader.readCredits(using: .init()).get()
        XCTAssertEqual(credits.wallets.map(\.total), [1.23])
        XCTAssertEqual(credits.organizations?.walletNumbers, [3])
        XCTAssertEqual(credits.organizations?.failed, 4)
    }

    func testAnthropicDistinguishesNoAPIOrganizationsFromAllFailed() async throws {
        let reader = AnthropicConsoleCreditReader(http: ConsoleCreditHTTP { request in
            XCTAssertEqual(request.url?.lastPathComponent, "organizations")
            return (Data(#"[{"capabilities":["chat"]}]"#.utf8), Self.response(request, 200))
        }, resolve: { _ in [{ ["sessionKey=fixture"] }] })
        let empty = try await reader.readCredits(using: .init()).get()
        XCTAssertEqual(empty.organizations?.total, 0)
        XCTAssertTrue(empty.wallets.isEmpty)

        let failed = AnthropicConsoleCreditReader(http: ConsoleCreditHTTP { request in
            if request.url?.lastPathComponent == "organizations" {
                return (
                    Data(#"[{"uuid":"00000000-0000-0000-0000-000000000001"}]"#.utf8),
                    Self.response(request, 200)
                )
            }
            return (Data(), Self.response(request, 429))
        }, resolve: { _ in [{ ["sessionKey=fixture"] }] })
        let result = await failed.readCredits(using: .init())
        XCTAssertEqual(result, .failure(.rateLimited))
    }

    func testAnthropicRetriesOrganization401WithFreshSession() async throws {
        let reader = AnthropicConsoleCreditReader(http: ConsoleCreditHTTP { request in
            if request.url?.lastPathComponent == "organizations" {
                return (
                    Data(#"[{"uuid":"00000000-0000-0000-0000-000000000001"}]"#.utf8),
                    Self.response(request, 200)
                )
            }
            if request.value(forHTTPHeaderField: "Cookie") == "sessionKey=expired" {
                return (Data(), Self.response(request, 401))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sessionKey=valid")
            return (Data(#"{"amount":200}"#.utf8), Self.response(request, 200))
        }, resolve: { _ in [{ ["sessionKey=expired", "sessionKey=valid"] }] })
        let credits = try await reader.readCredits(using: .init()).get()
        XCTAssertEqual(credits.wallets.map(\.total), [2])
    }

    func testFailedRefreshRetainsOnlyTheSameSessionReading() {
        let credits = APICredits(wallets: [.init(unit: "USD", observedAt: Self.now, total: 2)], source: .consoleSession)
        var reading = ConsoleCreditReading()
        reading.record(.init(result: .success(credits), session: .identified(1)))
        reading.record(.init(result: .failure(.rateLimited), session: .identified(1)))
        XCTAssertEqual(reading.credits?.wallets.first?.observedAt, Self.now)
        XCTAssertEqual(reading.failure, .rateLimited)
        reading.record(.init(result: .failure(.temporarilyUnavailable), session: .identified(2)))
        XCTAssertNil(reading.credits)
        reading.record(.init(result: .success(credits), session: .identified(2)))
        reading.record(.init(result: .failure(.noCredential), session: .removed))
        XCTAssertNil(reading.credits)
    }

    func testVaultReadFailureKeepsLastOpenAIBalanceAndIdentity() async {
        let http = ConsoleCreditHTTP { request in
            (Data(#"{"total_available":2}"#.utf8), Self.response(request, 200))
        }
        func read(_ stored: @escaping @Sendable () throws -> OpenAIConsoleSession) async -> ConsoleCreditObservation {
            await OpenAIConsoleCreditReader(http: http, store: .init(read: stored, revision: { 0 }, write: { _, _ in true })).readStoredObservation()
        }
        let credential = "sess-fixture"
        let success = await read { OpenAIConsoleSession(token: credential) }
        var reading = ConsoleCreditReading()
        reading.record(success)
        let unavailable = await read {
            throw KeychainStore.KeychainError.unhandledStatus(-25308)
        }
        reading.record(unavailable)
        XCTAssertEqual(reading.credits?.wallets.first?.total, 2)
        XCTAssertEqual(reading.failure, .vaultUnavailable)
        reading.record(.init(result: .failure(.rateLimited), session: .identified(credential.hashValue)))
        XCTAssertEqual(reading.credits?.wallets.first?.total, 2)
        let removed = await read { throw KeychainStore.KeychainError.itemNotFound }
        reading.record(removed)
        XCTAssertEqual(reading.failure, .noCredential)
        XCTAssertNil(reading.credits)
    }

    func testUnreadableBrowserStoreKeepsLastConsoleBalance() async {
        let session = ConsoleCreditBrowserSession.anthropic
        let http = ConsoleCreditHTTP { _ in
            XCTFail("An unreadable store must not send a request")
            throw URLError(.unsupportedURL)
        }
        let candidates: [ConsoleCreditBrowserSession.CandidateBatch] = [
            { try session.loadHeaders(in: .firefox, mayPrompt: false) { _ in throw CocoaError(.fileReadNoPermission) } }
        ]
        let observation = await AnthropicConsoleCreditReader(http: http, resolve: { _ in candidates }).readObservation(using: .init())
        let credits = APICredits(wallets: [.init(unit: "USD", observedAt: Self.now, total: 3)], source: .consoleSession)
        var reading = ConsoleCreditReading()
        reading.record(.init(result: .success(credits), session: .identified(1)))
        reading.record(observation)
        XCTAssertEqual(reading.credits?.wallets.first?.total, 3)
        XCTAssertEqual(reading.failure, .browserUnavailable)
    }

    func testMissingBrowserStoreReportsNoCredential() async {
        let session = ConsoleCreditBrowserSession.anthropic
        let reader = AnthropicConsoleCreditReader(http: ConsoleCreditHTTP { _ in
            XCTFail("A missing store must not send a request")
            throw URLError(.unsupportedURL)
        }, resolve: { _ in [
            {
                try session.loadHeaders(in: .firefox, mayPrompt: false) { _ in
                    throw BrowserCookieError.notFound(browser: .firefox, details: "synthetic")
                }
            }
        ] })
        let observation = await reader.readObservation(using: .init())
        guard case .failure(.noCredential) = observation.result else {
            return XCTFail("Expected a missing credential")
        }
    }

    func testAutomaticConsoleRefreshThrottlesAndBacksOffPerReading() {
        var reading = ConsoleCreditReading()
        let interval = 600
        let success = ConsoleCreditObservation(
            result: .success(APICredits(wallets: [], source: .consoleSession)),
            session: .identified(1)
        )
        let failure = ConsoleCreditObservation(result: .failure(.rateLimited), session: .identified(1))
        XCTAssertTrue(reading.isDueForAutomaticRefresh(intervalSeconds: interval, now: Self.now))
        reading.record(success, startedAt: Self.now)
        XCTAssertFalse(reading.isDueForAutomaticRefresh(intervalSeconds: interval, now: Self.now.addingTimeInterval(569)))
        XCTAssertTrue(reading.isDueForAutomaticRefresh(intervalSeconds: interval, now: Self.now.addingTimeInterval(570)))

        for delay in [1_200.0, 2_400, 4_800, 4_800] {
            reading.record(failure, startedAt: Self.now)
            XCTAssertFalse(reading.isDueForAutomaticRefresh(intervalSeconds: interval, now: Self.now.addingTimeInterval(delay - 1)))
            XCTAssertTrue(reading.isDueForAutomaticRefresh(intervalSeconds: interval, now: Self.now.addingTimeInterval(delay)))
            XCTAssertTrue(ConsoleCreditReading().isDueForAutomaticRefresh(intervalSeconds: interval, now: Self.now))
        }
        reading.record(success, startedAt: Self.now)
        XCTAssertTrue(reading.isDueForAutomaticRefresh(intervalSeconds: interval, now: Self.now.addingTimeInterval(600)))
    }

    private static func response(_ request: URLRequest, _ status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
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
