import SweetCookieKit
import XCTest
@testable import VibeBarCore

final class GoogleCloudCreditReaderTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_767_225_600)
    private static let first = "billingAccounts/000000-AAAAAA-000000"
    private static let second = "billingAccounts/000000-BBBBBB-000000"
    private static let third = "billingAccounts/000000-CCCCCC-000000"
    // Assembled, so that no scanner takes the source for a real key.
    private static let key = "AIza" + String(repeating: "a", count: 35)
    private static let otherKey = "AIza" + String(repeating: "b", count: 35)
    private static let cookies = "__Secure-1PSID=psid-fixture; SAPISID=sapi-fixture; "
        + "__Secure-1PAPISID=papi1-fixture; __Secure-3PAPISID=papi3-fixture"
    private static let account = GoogleCloudCreditReader.BillingAccount(resource: first, currency: "CNY")

    // MARK: - API key

    func testTheConfiguredKeyComesFirstAndLookalikesAreIgnored() throws {
        let page = #"<html><script>{"PeqOqb":"\#(Self.otherKey)","WIu0Nc":"\#(Self.key)","again":"\#(Self.otherKey)"}</script>"#
        XCTAssertEqual(try GoogleCloudCreditReader.parseAPIKeys(Data(page.utf8)), [Self.key, Self.otherKey])
        // The field was renamed: the page's keys still stand.
        let renamed = #"{"renamed":"\#(Self.key)"}"#
        XCTAssertEqual(try GoogleCloudCreditReader.parseAPIKeys(Data(renamed.utf8)), [Self.key])
        for page in ["", "<html></html>", #"{"WIu0Nc":""}"#, #"{"WIu0Nc":"\#(Self.key)a"}"#,
                     #"{"WIu0Nc":"\#(Self.key.dropLast())"}"#, #"{"WIu0Nc":"\#(Self.key.dropLast())!"}"#] {
            XCTAssertThrowsError(try GoogleCloudCreditReader.parseAPIKeys(Data(page.utf8)), page) {
                XCTAssertEqual($0 as? APICreditReadFailure, .decodingFailed)
            }
        }
    }

    // MARK: - Signature

    func testAuthorizationSignsEachCookieForTheOrigin() {
        XCTAssertEqual(
            GoogleCloudCreditReader.authorization(cookies: Self.cookies, at: Self.now),
            "SAPISIDHASH 1767225600_2aa1aff2a390bed6dd102512c31f20e78feaa8b4"
                + " SAPISID1PHASH 1767225600_e580ee3ed1dbffec5f2e5ffc1f79d3157e26f658"
                + " SAPISID3PHASH 1767225600_889a71e586f5e07e1428d4a9e49945834116c21a"
        )
        // Without SAPISID the third-party cookie signs both, as Google's page does.
        XCTAssertEqual(
            GoogleCloudCreditReader.authorization(cookies: "__Secure-3PAPISID=papi3-fixture", at: Self.now),
            "SAPISIDHASH 1767225600_889a71e586f5e07e1428d4a9e49945834116c21a"
                + " SAPISID3PHASH 1767225600_889a71e586f5e07e1428d4a9e49945834116c21a"
        )
        XCTAssertNil(GoogleCloudCreditReader.authorization(cookies: "__Secure-1PSID=psid-fixture; SAPISID=", at: Self.now))
    }

    func testOnlyAccountWideCookiesAreUsed() {
        XCTAssertEqual(
            GoogleCloudCreditReader.accountCookies(
                "OSID=host; " + Self.cookies + "; __Secure-OSID=host; COMPASS=host"),
            Self.cookies
        )
        XCTAssertNil(GoogleCloudCreditReader.accountCookies("__Secure-1PSID=psid-fixture"))
    }

    func testBrowserCookiesAreThoseTheServiceHostWouldGet() {
        func cookie(_ domain: String, _ name: String, _ value: String, expires: Date? = nil) -> BrowserCookieRecord {
            BrowserCookieRecord(domain: domain, name: name, path: "/", value: value,
                                expires: expires, isSecure: true, isHTTPOnly: true)
        }
        let records = [
            cookie(".google.com", "__Secure-1PSID", "psid-fixture"),
            cookie(".google.com", "SAPISID", "expired", expires: Self.now.addingTimeInterval(-1)),
            cookie(".google.com", "SAPISID", "sapi-fixture"),
            cookie(".google.com", "NID", "unrelated"),
            cookie("gemini.google.com", "OSID", "gemini-only"),
            cookie("aistudio.google.com", "OSID", "studio-only"),
            cookie(".google.com.evil.invalid", "SID", "lookalike"),
        ]
        XCTAssertEqual(
            ConsoleCreditBrowserSession.googleCloud.headers(from: records, now: Self.now).map { Set($0.components(separatedBy: "; ")) },
            [["__Secure-1PSID=psid-fixture", "SAPISID=sapi-fixture"]]
        )
    }

    // MARK: - Accounts

    func testAccountsKeepOnlyTheirResourceAndCurrency() throws {
        let data = Data(#"""
        )]}'
        [[["\#(Self.first)","Fixture account","CNY",1,null,[1,2],null,1,1,1,1,1,"CNY"],
          ["\#(Self.second)","Fixture account","USD"],["\#(Self.first)"],["\#(Self.third)",null,null]]]
        """#.utf8)
        XCTAssertEqual(try GoogleCloudCreditReader.parseAccounts(data), [
            .init(resource: Self.first, currency: "CNY"), .init(resource: Self.second, currency: "USD"),
            .init(resource: Self.third, currency: nil),
        ])
        for empty in ["[]", "[[]]", "[null]", ")]}'\n[[]]"] {
            XCTAssertEqual(try GoogleCloudCreditReader.parseAccounts(Data(empty.utf8)), [], empty)
        }
        for broken in ["", "{}", "[1]", "[[1]]", #"[["billingAccounts/x"]]"#, #"[[["projects/x"]]]"#, #"[[["billingAccounts/../x"]]]"#] {
            XCTAssertThrowsError(try GoogleCloudCreditReader.parseAccounts(Data(broken.utf8)), broken) {
                XCTAssertEqual($0 as? APICreditReadFailure, .decodingFailed)
            }
        }
    }

    // MARK: - Credits

    private static func credit(
        name: String = "Fixture credit", owner: String = first, total: String = #"["CNY","1320"]"#,
        used: String = #"["CNY"]"#, left: String, id: String, expires: Int = 1_798_761_600
    ) -> String {
        #"["\#(name)","\#(owner)",\#(total),\#(used),\#(left),"\#(id)",[1],["1764547200"],["\#(expires)",999000000]]"#
    }

    private static func parse(_ credits: [String], prefix: String = "") throws -> [APICreditWallet] {
        try GoogleCloudCreditReader.parseCredits(
            Data((prefix + "[[" + credits.joined(separator: ",") + "]]").utf8), account: account, observedAt: now)
    }

    func testCreditsAddNanosAndReadACurrencyAloneAsZero() throws {
        let wallets = try Self.parse([
            Self.credit(used: #"["CNY","8",886443000]"#, left: #"["CNY","1311",113557000]"#, id: "a"),
            Self.credit(total: #"["CNY","1297"]"#, used: #"["CNY","1297"]"#, left: #"["CNY"]"#, id: "b"),
            Self.credit(left: #"["CNY",null,500000000]"#, id: "c"),
        ], prefix: ")]}'\n")
        let wallet = try XCTUnwrap(wallets.first)
        XCTAssertEqual(wallets.count, 1)
        XCTAssertEqual(wallet.unit, "CNY")
        XCTAssertNil(wallet.total)
        XCTAssertEqual(wallet.grants.map(\.remaining), ["1311.113557", "0", "0.5"].map { Decimal(string: $0)! })
        XCTAssertEqual(wallet.grants.map(\.limit), [1320, 1297, 1320])
        XCTAssertEqual(wallet.grants.map(\.state), [.available, .usedUp, .available])
        XCTAssertEqual(wallet.grants.first?.name, "Fixture credit")
        XCTAssertEqual(wallet.grants.first?.startsAt, Date(timeIntervalSince1970: 1_764_547_200))
        XCTAssertEqual(wallet.grants.first?.expiresAt, Date(timeIntervalSince1970: 1_798_761_600))
    }

    func testCreditsSharingANameStayApartAndKeepTheirIdentity() throws {
        let a = Self.credit(left: #"["CNY","10"]"#, id: "a"), b = Self.credit(left: #"["CNY","20"]"#, id: "b")
        let grants = try XCTUnwrap(Self.parse([a, b]).first).grants
        XCTAssertEqual(Set(grants.map(\.id)).count, 2)
        XCTAssertEqual(grants.map(\.hasStableID), [true, true])
        XCTAssertEqual(try XCTUnwrap(Self.parse([b, a]).first).grants.map(\.id), grants.map(\.id).reversed())
    }

    /// The row takes the billing account's currency as it is, and the usual
    /// rules hide what has expired or been spent.
    func testCreditsBecomeQuotaRowsInTheirOwnCurrency() throws {
        let wallets = try Self.parse([
            Self.credit(left: #"["CNY","330"]"#, id: "a"),
            Self.credit(left: #"["CNY","330"]"#, id: "expired", expires: 1_767_225_600),
            Self.credit(left: #"["CNY"]"#, id: "spent"),
        ])
        XCTAssertEqual(wallets.first?.grants.map(\.state), [.available, .expired, .usedUp])
        let rows = APICreditCardProjection(credits: APICredits(wallets: wallets, source: .consoleSession), now: Self.now).rows
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(CreditQuotaRow(
            id: rows[0].id, grant: XCTUnwrap(rows[0].grant), unit: rows[0].unit, isPending: false, forecast: nil))
        XCTAssertEqual(row.bucket.amount?.currencyCode, "CNY")
        XCTAssertEqual(row.bucket.amount?.limit, 1320)
        XCTAssertEqual(row.bucket.usedPercent, 75, accuracy: 0.001)
    }

    func testCurrenciesAreNeverMixed() throws {
        let wallets = try Self.parse([
            Self.credit(left: #"["CNY","1"]"#, id: "a"),
            Self.credit(total: #"["USD","5"]"#, left: #"["USD","2"]"#, id: "b"),
            Self.credit(total: #"["USD","5"]"#, left: #"["CNY","3"]"#, id: "c"),
        ])
        XCTAssertEqual(wallets.map(\.unit), ["CNY", "USD"])
        XCTAssertEqual(wallets.map { $0.grants.map(\.remaining) }, [[1, 3], [2]])
        XCTAssertEqual(wallets.first?.grants.map(\.limit), [1320, nil])
    }

    func testMissingBalancesAreDerivedAndUnreadableOnesAreNotZero() throws {
        let derived = try Self.parse([Self.credit(used: #"["CNY","20"]"#, left: "null", id: "a")])
        XCTAssertEqual(derived.first?.grants.map(\.remaining), [1300])
        XCTAssertThrowsError(try Self.parse([Self.credit(used: "null", left: #"["CNY","1oops"]"#, id: "a")]))
        XCTAssertThrowsError(try Self.parse([Self.credit(owner: Self.second, left: #"["CNY","1"]"#, id: "a")]))
        // Present but unreadable is not the same as left out: nothing is derived.
        for broken in [#"["CNY","1oops"]"#, #"["yuan","1"]"#, "7", #"["CNY","1",1000000000]"#, #"["CNY","1","-9223372036854775808"]"#] {
            XCTAssertThrowsError(try Self.parse([Self.credit(left: broken, id: "a")]), broken)
        }
        // One readable credit does not stand for the account.
        XCTAssertThrowsError(try Self.parse([
            Self.credit(left: #"["CNY","1"]"#, id: "a"), Self.credit(used: "null", left: #"["CNY","1oops"]"#, id: "b"),
        ]))
        let empty = try GoogleCloudCreditReader.parseCredits(Data("[]".utf8), account: Self.account, observedAt: Self.now)
        XCTAssertEqual(empty.map(\.unit), ["CNY"])
        XCTAssertEqual(empty.first?.grants, [])
    }

    // MARK: - Requests

    private static func reader(
        _ candidates: [ConsoleCreditBrowserSession.CandidateBatch] = [{ [cookies] }],
        send: @escaping ConsoleCreditHTTP.Transport
    ) -> GoogleCloudCreditReader {
        GoogleCloudCreditReader(http: ConsoleCreditHTTP(send: send), candidates: { _ in candidates }, now: { now })
    }

    private static func page(_ keys: String...) -> Data {
        Data(("<html>" + keys.map { #""\#($0)""# }.joined(separator: ",") + "</html>").utf8)
    }

    private static func respond(_ request: URLRequest, _ status: Int = 200, _ headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
    }

    private static func method(_ request: URLRequest) -> String { request.url!.lastPathComponent }

    func testReadsEveryAccountAndExportsNoIdentity() async throws {
        let reader = Self.reader { request in
            if request.url == GoogleCloudCreditReader.configurationURL {
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                return (Self.page(Self.key), Self.respond(request, 200, ["Content-Type": "text/html"]))
            }
            XCTAssertEqual(request.url?.host, "alkalimakersuite-pa.clients6.google.com")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json+protobuf")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), Self.cookies)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Api-Key"), Self.key)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-AuthUser"), "0")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://aistudio.google.com")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                           GoogleCloudCreditReader.authorization(cookies: Self.cookies, at: Self.now))
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let answer: String
            switch (Self.method(request), body) {
            case ("ListBillingAccounts", "[]"):
                answer = #"[[["\#(Self.first)","Fixture name","CNY"],["\#(Self.second)","Fixture name","USD"],["\#(Self.third)","x","USD"]]]"#
            case ("BatchGetCredits", #"[["\#(Self.first)"]]"#):
                answer = "[[" + Self.credit(left: #"["CNY","7"]"#, id: "credit-fixture-id") + "]]"
            case ("BatchGetCredits", #"[["\#(Self.second)"]]"#):
                answer = "[]"
            case ("BatchGetCredits", #"[["\#(Self.third)"]]"#):
                return (Data(), Self.respond(request, 403))
            default:
                XCTFail("Unexpected call \(body)")
                throw URLError(.unsupportedURL)
            }
            return (Data(answer.utf8), Self.respond(request, 200, ["Content-Type": "application/json+protobuf"]))
        }
        let credits = try await reader.readCredits(using: .init()).get()
        XCTAssertEqual(credits.source, .consoleSession)
        XCTAssertEqual(credits.wallets.map(\.unit), ["CNY", "USD"])
        XCTAssertEqual(credits.wallets.map(\.grants.count), [1, 0])
        XCTAssertEqual(credits.organizations?.walletNumbers, [1, 2])
        XCTAssertEqual(credits.organizations?.total, 3)
        XCTAssertEqual(credits.organizations?.denied, 1)
        let encoded = String(decoding: try JSONEncoder().encode(credits), as: UTF8.self)
        for secret in ["AAAAAA", "Fixture name", "credit-fixture-id", "sapi-fixture", Self.key] {
            XCTAssertFalse(encoded.contains(secret), secret)
        }
    }

    func testAnAccountWithoutBillingAccountsIsAnEmptyReading() async throws {
        let credits = try await Self.reader { request in
            (request.httpMethod == "GET" ? Self.page(Self.key) : Data("[]".utf8), Self.respond(request))
        }.readCredits(using: .init()).get()
        XCTAssertEqual(credits.wallets, [])
        XCTAssertEqual(credits.organizations?.total, 0)
    }

    func testARefusedKeyGivesWayToTheNextOne() async throws {
        let reader = Self.reader { request in
            if request.httpMethod == "GET" { return (Self.page(Self.otherKey, Self.key), Self.respond(request)) }
            let accepted = request.value(forHTTPHeaderField: "X-Goog-Api-Key") == Self.key
            return (Data("[]".utf8), Self.respond(request, accepted ? 200 : 403))
        }
        _ = try await reader.readCredits(using: .init()).get()
    }

    func testFailuresAreClassified() async {
        let html = ["Content-Type": "text/html"]
        let cases: [(Int, [String: String], APICreditReadFailure)] = [
            (401, [:], .sessionExpired),
            (403, [:], .denied),
            (429, [:], .rateLimited),
            (400, [:], .httpStatus(400)),
            (500, [:], .httpStatus(500)),
            (302, ["Location": "https://accounts.google.com/ServiceLogin?continue=x"], .sessionExpired),
            (302, ["Location": "https://accounts.google.com/CookieMismatch"], .sessionExpired),
            (302, ["Location": "https://ai.google.dev/available-regions"], .httpStatus(302)),
            (200, html, .sessionExpired),
            (200, [:], .decodingFailed),
        ]
        for (status, headers, expected) in cases {
            let result = await Self.reader { request in
                if request.httpMethod == "GET" { return (Self.page(Self.key), Self.respond(request, 200, html)) }
                return (Data("<p>".utf8), Self.respond(request, status, headers))
            }.readCredits(using: .init())
            XCTAssertEqual(result, .failure(expected), "\(status) \(headers)")
        }
    }

    /// The page is asked without a session, so no answer of its says that the
    /// person has to sign in again.
    func testAPageWithoutAKeyIsAParseFailureAndNothingElseIsSent() async {
        let signIn = ["Location": "https://accounts.google.com/ServiceLogin"]
        for (status, headers) in [(200, ["Content-Type": "text/html"]), (302, signIn)] {
            let result = await Self.reader { request in
                XCTAssertEqual(request.httpMethod, "GET")
                return (Data("<html></html>".utf8), Self.respond(request, status, headers))
            }.readCredits(using: .init())
            XCTAssertEqual(result, .failure(.decodingFailed))
        }
    }

    func testWithoutASessionNothingIsSent() async {
        let send: ConsoleCreditHTTP.Transport = { _ in
            XCTFail("No session, no request")
            throw URLError(.cancelled)
        }
        let none = await Self.reader([{ [] }], send: send).readCredits(using: .init())
        XCTAssertEqual(none, .failure(.noCredential))
        let unreadable = await Self.reader([{ throw CocoaError(.fileReadNoPermission) }], send: send).readCredits(using: .init())
        XCTAssertEqual(unreadable, .failure(.browserUnavailable))
    }

    func testAnExpiredStoredSessionFallsBackToTheBrowser() async throws {
        let stale = Self.cookies.replacingOccurrences(of: "sapi-fixture", with: "stale-fixture")
        let reader = Self.reader([{ [stale] }, { [Self.cookies] }]) { request in
            if request.httpMethod == "GET" { return (Self.page(Self.key), Self.respond(request)) }
            let isCurrent = request.value(forHTTPHeaderField: "Cookie") == Self.cookies
            return (Data("[]".utf8), Self.respond(request, isCurrent ? 200 : 401))
        }
        _ = try await reader.readCredits(using: .init()).get()
    }

    /// Google renews cookies between reads. That is the same sign-in, so a
    /// failed read after it keeps the credits on screen.
    func testAFailureAfterACookieRotationKeepsTheLastReading() async {
        func observe(_ cookies: String, status: Int) async -> ConsoleCreditObservation {
            await Self.reader([{ [cookies] }]) { request in
                if request.httpMethod == "GET" { return (Self.page(Self.key), Self.respond(request)) }
                let answer = Self.method(request) == "ListBillingAccounts"
                    ? #"[[["\#(Self.first)","x","CNY"]]]"# : "[[" + Self.credit(left: #"["CNY","7"]"#, id: "a") + "]]"
                return (Data(answer.utf8), Self.respond(request, status))
            }.readObservation(using: .init())
        }
        var reading = ConsoleCreditReading()
        reading.record(await observe(Self.cookies + "; SIDCC=old", status: 200))
        reading.record(await observe(Self.cookies + "; SIDCC=new", status: 500))
        XCTAssertEqual(reading.credits?.wallets.first?.grants.first?.remaining, 7)
        XCTAssertEqual(reading.credits?.wallets.first?.observedAt, Self.now)
        XCTAssertEqual(reading.failure, .httpStatus(500))
        reading.record(await observe(Self.cookies, status: 401))
        XCTAssertNotNil(reading.credits)
    }

    // MARK: - Switch

    func testTheSourceIsOffByDefaultAndDrawsOnlyWhenOn() throws {
        let item = try XCTUnwrap(DisplayItemCatalog.item(.googleCloud))
        XCTAssertEqual(item.id.rawValue, "google-cloud/credits")
        XCTAssertEqual(item.name, L10n.Quota.Wallet.gcpCredits)
        var settings = AppSettings.default
        settings.setCoreProviderVisible(true, for: .gemini)
        XCTAssertFalse(settings.isDisplayItemOn(item))
        XCTAssertFalse(DisplayVisibility(settings: settings).showsAPICredits(.googleCloud))
        settings.setDisplayItem(item, on: true)
        XCTAssertEqual(settings.enabledConsoleCredits, [.googleCloud])
        XCTAssertTrue(DisplayVisibility(settings: settings).showsAPICredits(.googleCloud))

        for id in [DisplayItemID.geminiWebQuota, .antigravityQuota] {
            settings.setDisplayItem(try XCTUnwrap(DisplayItemCatalog.item(id)), on: false)
        }
        let visibility = DisplayVisibility(settings: settings)
        XCTAssertTrue(visibility.showsQuotaCard(.gemini))
        XCTAssertFalse(visibility.namesProduct(.gemini))
        XCTAssertTrue(visibility.namesProduct(.codex))
    }

    /// The app target has no test bundle, so the gate is checked in its source:
    /// the switch is read before the task that reads cookies and sends.
    func testTheAppReadsNothingWhileTheSwitchIsOff() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VibeBarApp/Controllers/ConsoleCreditRefresh.swift")
        let code = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(code.components(separatedBy: "GoogleCloudCreditReader()").count, 2)
        let gate = try XCTUnwrap(code.range(of: "settingsStore.settings.enabledConsoleCredits.contains(provider),"))
        let task = try XCTUnwrap(code.range(of: "Task.detached"))
        let read = try XCTUnwrap(code.range(of: "GoogleCloudCreditReader()"))
        XCTAssertLessThan(gate.lowerBound, task.lowerBound)
        XCTAssertLessThan(task.lowerBound, read.lowerBound)
    }
}
