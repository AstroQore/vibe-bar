import Foundation
import os.lock
import SweetCookieKit
import XCTest
@testable import VibeBarCore

/// Synthetic localStorage, HTTP and vault throughout.
final class OpenAIPlatformImportTests: XCTestCase {
    private static let accessToken = "synthetic-access-token"
    private static let imported = OpenAIConsoleSession(token: "sess-old", organization: "org-active", isImported: true)
    private var roots: [URL] = []

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        super.tearDown()
    }

    // MARK: - Local storage

    func testReadsAccessTokenWithQuotedOrBareOrganization() throws {
        for organization in [#""org-active""#, "org-active"] {
            let home = try makeHome(["oai-auth:onboard": Self.onboard(), "oai/activeOrg": organization])
            XCTAssertEqual(
                try logins(home), [.init(accessToken: Self.accessToken, activeOrganization: "org-active")], organization
            )
        }
    }

    func testMissingOrUnusableOrganizationIsLeftOut() throws {
        for organization in [nil, "", "null", #""user-1""#, "org-bad\r\nInjected: x"] {
            var storage = ["oai-auth:onboard": Self.onboard()]
            storage["oai/activeOrg"] = organization
            XCTAssertEqual(
                try logins(try makeHome(storage)), [.init(accessToken: Self.accessToken, activeOrganization: nil)],
                organization ?? "missing"
            )
        }
    }

    func testMissingOrBrokenLoginIsNoLogin() throws {
        for document in [nil, "{\"accessToken\":\"synthetic-acc", "[]", #"{"refreshToken":"synthetic-refresh-token"}"#,
                         #"{"accessToken":12}"#, #"{"accessToken":""}"#] {
            var storage = ["oai/activeOrg": "org-active"]
            storage["oai-auth:onboard"] = document
            XCTAssertEqual(try logins(try makeHome(storage)), [], document ?? "missing")
        }
        let elsewhere = try makeHome(["oai-auth:onboard": Self.onboard()], origin: "https://chatgpt.com")
        XCTAssertEqual(try logins(elsewhere), [])
    }

    func testAnUninstalledBrowsersLeftoverProfileIsNotASignIn() throws {
        let home = try makeHome(["oai-auth:onboard": Self.onboard()])
        XCTAssertEqual(try logins(home).count, 1)
        XCTAssertEqual(try logins(home, installed: false), [])
    }

    func testOnlyTheAccessTokenLeavesTheLoginDocument() {
        let headers = OpenAIPlatformBrowserLogin.credentials.compactMap { $0.cookieHeader(from: Self.onboard()) }
        XCTAssertTrue(headers.contains { $0.contains(Self.accessToken) })
        XCTAssertFalse(headers.contains { $0.contains("synthetic-refresh-token") || $0.contains("synthetic-id-token") })
    }

    // MARK: - Import

    func testImportExchangesOnceStoresTheSessionAndReadsTheBalance() async throws {
        let server = Server()
        let store = Store(nil)
        let observation = await reader(server, store).importObservation()
        let wallet = try XCTUnwrap(try observation.result.get().wallets.first)
        XCTAssertEqual(wallet.total, 9)
        XCTAssertEqual(store.session, .init(token: "sess-new", organization: "org-active", isImported: true))

        let requests = server.requests
        XCTAssertEqual(requests.map(\.url?.path), [
            "/dashboard/onboarding/login", "/v1/dashboard/billing/credit_grants", "/v1/dashboard/billing/wallet"
        ])
        XCTAssertEqual(requests[0].httpMethod, "POST")
        XCTAssertEqual(requests[0].httpBody, Data("{}".utf8))
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer " + Self.accessToken)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Content-Type"), "application/json")
        for request in requests.dropFirst() {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sess-new")
            XCTAssertEqual(request.value(forHTTPHeaderField: "OpenAI-Organization"), "org-active")
        }
        XCTAssertTrue(requests.allSatisfy { $0.url?.host == "api.openai.com" })

        _ = await reader(server, store).readStoredObservation()
        XCTAssertEqual(server.exchanges, 1, "a stored session is reused")
    }

    func testImportFailuresKeepTheStoredSessionAndTheLastBalance() async throws {
        let cases: [(Int?, APICreditReadFailure)] = [
            (401, .browserSignInNeeded), (403, .browserSignInNeeded), (429, .rateLimited), (nil, .temporarilyUnavailable)
        ]
        for (status, expected) in cases {
            let server = Server()
            let store = Store(Self.imported)
            var reading = ConsoleCreditReading()
            reading.record(await reader(server, store).readStoredObservation())
            server.exchangeStatus = status
            reading.record(await reader(server, store).importObservation())
            XCTAssertEqual(reading.failure, expected)
            XCTAssertEqual(reading.credits?.wallets.first?.total, 9)
            XCTAssertEqual(store.session, Self.imported)
        }
    }

    func testAnExpiredAccessTokenSendsNothing() async {
        let payload = Data(#"{"exp":1000}"#.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let server = Server()
        let sut = reader(server, Store(nil), logins: [.init(accessToken: "e30.\(payload).sig", activeOrganization: nil)])
        let result = await sut.importObservation().result
        XCTAssertEqual(result, .failure(.browserSignInNeeded))
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testNoLoginAndUnreadableBrowserAreToldApart() async {
        let server = Server()
        let none = await reader(server, Store(nil), logins: []).importObservation().result
        XCTAssertEqual(none, .failure(.noCredential))
        let blocked = await OpenAIConsoleCreditReader(
            http: server.http, store: Store(nil).store,
            browserLogins: { _ in [{ throw APICreditReadFailure.browserUnavailable }] }, renewals: .init()
        ).importObservation().result
        XCTAssertEqual(blocked, .failure(.browserUnavailable))
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testOrganizationFallsBackToDefaultThenFirst() throws {
        func organization(_ orgs: String, active: String?) throws -> String? {
            let data = Data(#"{"user":{"session":{"sensitive_id":"sess-new"},"orgs":{"data":[\#(orgs)]}}}"#.utf8)
            return try OpenAIConsoleCreditReader.parseLogin(data, activeOrganization: active).organization
        }
        let both = #"{"id":"org-a","is_default":false},{"id":"org-b","is_default":true}"#
        XCTAssertEqual(try organization(both, active: "org-a"), "org-a")
        XCTAssertEqual(try organization(both, active: nil), "org-b")
        XCTAssertEqual(try organization(both, active: "org-other-account"), "org-b")
        XCTAssertEqual(try organization(#"{"id":"org-a"},{"id":"org-b"}"#, active: nil), "org-a")
        XCTAssertEqual(try organization("", active: "org-a"), "org-a")
        XCTAssertNil(try organization("", active: nil))
        for broken in ["{}", "[]", #"{"user":{"session":{"sensitive_id":"sk-wrong"}}}"#] {
            XCTAssertThrowsError(try OpenAIConsoleCreditReader.parseLogin(Data(broken.utf8), activeOrganization: nil)) {
                XCTAssertEqual($0 as? APICreditReadFailure, .decodingFailed)
            }
        }
    }

    // MARK: - Renewal

    func testBillingRejectionRenewsAnImportedSessionOnce() async throws {
        let server = Server()
        server.acceptedTokens = ["sess-new"]
        let store = Store(Self.imported)
        let renewals = OpenAIConsoleRenewalLimit()
        let renewed = await reader(server, store, renewals: renewals).readStoredObservation()
        XCTAssertEqual(try renewed.result.get().wallets.first?.total, 9)
        XCTAssertEqual(store.session?.token, "sess-new")
        XCTAssertEqual(server.exchanges, 1)

        // The replacement is refused as well: no loop, and no second exchange.
        server.acceptedTokens = []
        for _ in 0..<3 {
            let result = await reader(server, store, renewals: renewals).readStoredObservation().result
            XCTAssertEqual(result, .failure(.browserSignInNeeded))
        }
        XCTAssertEqual(server.exchanges, 1)
    }

    func testAPastedSessionIsNeverReplaced() async {
        let server = Server()
        server.acceptedTokens = []
        let store = Store(.init(token: "sess-pasted"))
        let result = await reader(server, store).readStoredObservation().result
        XCTAssertEqual(result, .failure(.sessionExpired))
        XCTAssertEqual(server.exchanges, 0)
        XCTAssertEqual(store.session?.token, "sess-pasted")
    }

    func testAnImportWithoutAnOrganizationIsNotRenewed() async {
        let server = Server()
        server.acceptedTokens = ["sess-new"]
        let store = Store(.init(token: "sess-old", isImported: true))
        let result = await reader(server, store).readStoredObservation().result
        XCTAssertEqual(result, .failure(.browserSignInNeeded))
        XCTAssertEqual(server.exchanges, 0)
        XCTAssertEqual(store.session?.token, "sess-old")
    }

    func testAPasteOrClearDuringAnExchangeStands() async {
        for (stored, choice) in [(Self.imported, OpenAIConsoleSession(token: "sess-pasted")), (Self.imported, nil), (nil, nil)] {
            let server = Server()
            server.acceptedTokens = ["sess-new"]
            let store = Store(stored)
            server.onExchange = { store.replace(with: choice) }
            let sut = reader(server, store)
            let observation = await stored == nil ? sut.importObservation() : sut.readStoredObservation()
            XCTAssertEqual(server.exchanges, 1)
            XCTAssertEqual(observation.result, .failure(.temporarilyUnavailable))
            XCTAssertEqual(store.session, choice)
        }
    }

    func testARenewalStaysWithTheImportedOrganization() async {
        let server = Server()
        server.acceptedTokens = ["sess-new"]
        let store = Store(.init(token: "sess-old", organization: "org-elsewhere", isImported: true))
        let result = await reader(server, store).readStoredObservation().result
        XCTAssertEqual(result, .failure(.browserSignInNeeded))
        XCTAssertEqual(store.session?.token, "sess-old")
    }

    func testRenewalLimitGrowsAndRecovers() async {
        let limit = OpenAIConsoleRenewalLimit()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func claim(_ minutes: Double) async -> Bool { await limit.claim(at: start.addingTimeInterval(minutes * 60)) }
        var claims = [await claim(0), await claim(29), await claim(30), await claim(89), await claim(90)]
        XCTAssertEqual(claims, [true, false, true, false, true])
        await limit.recordHealthyRead()
        claims = [await claim(209), await claim(210), await claim(239), await claim(240)]
        XCTAssertEqual(claims, [false, true, false, true])
        await limit.recordImport(at: start.addingTimeInterval(1_000 * 60))
        claims = [await claim(1_029), await claim(1_030)]
        XCTAssertEqual(claims, [false, true])
    }

    // MARK: - Billing

    func testGrantStatesIncludingScheduledExpiredAndZero() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let data = Data("""
        {"total_granted":60,"total_used":4,"total_available":21,"grants":{"data":[
          {"id":"a","grant_amount":10,"used_amount":4,"effective_at":1790000000,"expires_at":1810000000,"is_scheduled":false},
          {"id":"b","grant_amount":10,"used_amount":0,"effective_at":1700000000,"expires_at":1790000000},
          {"id":"c","grant_amount":15,"used_amount":0,"effective_at":1805000000,"expires_at":1815000000,"is_scheduled":true},
          {"id":"d","grant_amount":15,"used_amount":0,"effective_at":null,"expires_at":1815000000,"is_scheduled":true},
          {"id":"e","grant_amount":15,"used_amount":0,"effective_at":1790000000,"expires_at":1815000000,"is_scheduled":true},
          {"id":"f","grant_amount":0,"used_amount":0,"effective_at":1790000000,"expires_at":1815000000}
        ]}}
        """.utf8)
        let credits = try OpenAIConsoleCreditReader.parse(data, observedAt: now, balance: 6)
        let wallet = try XCTUnwrap(credits.wallets.first)
        XCTAssertEqual(wallet.total, 21)
        XCTAssertEqual(wallet.used, 4)
        XCTAssertEqual(wallet.grants.map { $0.state(at: now) }, [.available, .expired, .pending, .pending, .pending, .usedUp])
        XCTAssertEqual(wallet.grants[0].remaining, 6)
        XCTAssertEqual(wallet.grants[0].limit, 10)
        XCTAssertEqual(wallet.grants[0].startsAt, Date(timeIntervalSince1970: 1_790_000_000))
        XCTAssertEqual(wallet.grants[0].expiresAt, Date(timeIntervalSince1970: 1_810_000_000))
        let shown = APICreditCardProjection(credits: credits, now: now).rows.compactMap(\.grant)
        XCTAssertEqual(shown.count, 4)
        XCTAssertEqual(try OpenAIConsoleCreditReader.parse(data, observedAt: now).wallets.first?.total, 21)
    }

    func testBalanceIncludesGrantsTheWalletLeavesOut() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func wallet(paid: String, balance: Decimal) throws -> APICreditWallet {
            let data = Data("""
            {"total_granted":500,"total_used":491,"total_available":9,"total_paid_available":\(paid),"grants":{"data":[
              {"id":"a","grant_amount":500,"used_amount":491,"effective_at":1790000000,"expires_at":1810000000}
            ]}}
            """.utf8)
            return try XCTUnwrap(OpenAIConsoleCreditReader.parse(data, observedAt: now, balance: balance).wallets.first)
        }
        let given = try wallet(paid: "0", balance: 0)
        XCTAssertEqual(given.total, 9)
        XCTAssertEqual(given.grants.map(\.kind), [.promotional])
        XCTAssertEqual(try wallet(paid: "0", balance: 30).total, 30)
        XCTAssertEqual(try wallet(paid: "9", balance: 9).total, 9)
        XCTAssertEqual(try wallet(paid: "0", balance: -3).total, -3)
        XCTAssertEqual(try wallet(paid: "9", balance: 9).grants.map(\.kind), [.other])
        XCTAssertEqual(try wallet(paid: "null", balance: 0).grants.map(\.kind), [.other])
    }

    func testWalletFailuresEitherFallBackOrFailTheRead() async throws {
        for (status, body) in [(404, ""), (403, ""), (200, "{}"), (200, #"{"balance":3,"currency":"eur"}"#)] {
            let server = Server()
            server.wallet = (status, body)
            let credits = try await reader(server, Store(Self.imported)).readStoredObservation().result.get()
            XCTAssertEqual(credits.wallets.first?.total, 9, "\(status) \(body)")
        }
        let server = Server()
        server.wallet = (500, "")
        let result = await reader(server, Store(Self.imported)).readStoredObservation().result
        XCTAssertEqual(result, .failure(.httpStatus(500)), "a passing outage must not swap one figure for another")
    }

    // MARK: - Switches

    func testTheSourceSwitchStopsTheOpenAIRead() throws {
        let source = try XCTUnwrap(DisplayItemCatalog.all.first { $0.kind == .apiCredits(.openAI) })
        var settings = AppSettings.default
        XCTAssertFalse(settings.enabledConsoleCredits.contains(.openAI))
        settings.setDisplayItem(source, on: true)
        XCTAssertTrue(settings.enabledConsoleCredits.contains(.openAI))
        settings.setDisplayItem(source, on: false)
        XCTAssertFalse(settings.enabledConsoleCredits.contains(.openAI))

        // The app target has no test bundle, so the gate is checked in source:
        // it comes before the task that reads, and no other file reads.
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VibeBarApp")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        let readers = try files.filter {
            try String(contentsOf: $0, encoding: .utf8).contains("OpenAIConsoleCreditReader()")
        }
        XCTAssertEqual(readers.map(\.lastPathComponent), ["ConsoleCreditRefresh.swift"])
        let code = try String(contentsOf: XCTUnwrap(readers.first), encoding: .utf8)
        let gate = try XCTUnwrap(code.range(of: "settings.enabledConsoleCredits.contains(provider),"))
        let read = try XCTUnwrap(code.range(of: "OpenAIConsoleCreditReader()"))
        XCTAssertLessThan(gate.lowerBound, read.lowerBound)
    }

    // MARK: - Fixtures

    private static func onboard() -> String {
        #"{"accessToken":"\#(accessToken)","refreshToken":"synthetic-refresh-token","idToken":"synthetic-id-token","expiresIn":864000,"tokenType":"Bearer"}"#
    }

    private func reader(
        _ server: Server, _ store: Store,
        logins: [OpenAIPlatformBrowserLogin] = [.init(accessToken: accessToken, activeOrganization: "org-active")],
        renewals: OpenAIConsoleRenewalLimit = .init()
    ) -> OpenAIConsoleCreditReader {
        OpenAIConsoleCreditReader(
            http: server.http, store: store.store, browserLogins: { _ in [{ logins }] }, renewals: renewals
        )
    }

    private func logins(_ home: URL, installed: Bool = true) throws -> [OpenAIPlatformBrowserLogin] {
        try OpenAIPlatformBrowserLogin.batches(
            interactive: false, order: [.safari, .chrome], homeDirectory: home,
            detection: BrowserDetection(homeDirectory: home.path, fileExists: { _ in installed })
        ).flatMap { try $0() }
    }

    private func makeHome(_ storage: [String: String], origin: String = "https://platform.openai.com") throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        roots.append(home)
        let levelDB = home.appendingPathComponent(
            "Library/Application Support/Google/Chrome/Default/Local Storage/leveldb", isDirectory: true
        )
        try FileManager.default.createDirectory(at: levelDB, withIntermediateDirectories: true)
        var log = Data()
        for (key, value) in storage {
            var batch = Data(repeating: 0, count: 8) + [1, 0, 0, 0, 1]
            for field in [Data("_\(origin)\0\u{1}\(key)".utf8), Data([1]) + Data(value.utf8)] {
                batch.append(contentsOf: Self.varint(field.count))
                batch.append(field)
            }
            log.append(Data(repeating: 0, count: 4) + [UInt8(batch.count & 0xff), UInt8(batch.count >> 8), 1] + batch)
        }
        try log.write(to: levelDB.appendingPathComponent("000003.log"))
        return home
    }

    private static func varint(_ value: Int) -> [UInt8] {
        value < 128 ? [UInt8(value)] : [UInt8(value & 0x7f) | 0x80] + varint(value >> 7)
    }

    private final class Store: Sendable {
        private let state: OSAllocatedUnfairLock<(session: OpenAIConsoleSession?, revision: UInt64)>
        init(_ session: OpenAIConsoleSession?) { state = .init(initialState: (session, 0)) }
        var session: OpenAIConsoleSession? { state.withLock { $0.session } }
        /// The person pastes (or, with nil, clears).
        func replace(with session: OpenAIConsoleSession?) { state.withLock { $0 = (session, $0.revision + 1) } }
        var store: OpenAIConsoleSessionStore {
            .init(
                read: { [self] in
                    guard let session else { throw KeychainStore.KeychainError.itemNotFound }
                    return session
                },
                revision: { [state] in state.withLock { $0.revision } },
                write: { [state] session, revision in
                    state.withLock {
                        guard $0.revision == revision else { return false }
                        $0 = (session, revision + 1)
                        return true
                    }
                }
            )
        }
    }

    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [URLRequest] = []
        var onExchange: @Sendable () -> Void = {}
        /// nil fails the connection.
        var exchangeStatus: Int? = 200
        var acceptedTokens: Set<String> = ["sess-old", "sess-new", "sess-pasted"]
        var wallet = (200, #"{"balance":7.5,"balances":{},"currency":"usd","refreshed_at":"2026-01-01T00:00:00Z"}"#)

        var requests: [URLRequest] { lock.withLock { log } }
        var exchanges: Int { requests.count { $0.httpMethod == "POST" } }

        var http: ConsoleCreditHTTP {
            ConsoleCreditHTTP { [self] request in
                lock.withLock { log.append(request) }
                let answer = try answer(request)
                return (Data(answer.1.utf8), HTTPURLResponse(
                    url: request.url!, statusCode: answer.0, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
                )!)
            }
        }

        private func answer(_ request: URLRequest) throws -> (Int, String) {
            if request.httpMethod == "POST" {
                onExchange()
                guard let exchangeStatus else { throw URLError(.notConnectedToInternet) }
                return (exchangeStatus, """
                {"user":{"session":{"sensitive_id":"sess-new"},"orgs":{"data":[
                  {"id":"org-default","is_default":true},{"id":"org-active","is_default":false}]}}}
                """)
            }
            let token = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
            guard acceptedTokens.contains(token) else { return (401, "{}") }
            return request.url?.lastPathComponent == "wallet" ? wallet : (200, #"{"total_available":9,"grants":{"data":[]}}"#)
        }
    }
}
