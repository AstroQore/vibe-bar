import XCTest
@testable import VibeBarCore

final class DeepSeekQuotaAdapterTests: XCTestCase {
    private static let response = Data("""
        {"is_available":true,"balance_infos":[
          {"currency":"CNY","total_balance":"59.370001","granted_balance":"0.000001","topped_up_balance":"59.37"},
          {"currency":"USD","total_balance":"0.00","granted_balance":"0.00","topped_up_balance":"0.00"}
        ]}
        """.utf8)

    func testOfficialRequestAndMultiCurrencyWallets() async throws {
        let reader = DeepSeekCreditReader(resolveKey: { id in
            XCTAssertEqual(id, "fixture-copy")
            return "synthetic-key"
        }, send: { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.deepseek.com/user/balance")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-key")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            return (Self.response, Self.http(request, status: 200))
        })
        let account = AccountIdentity(id: AccountStore.miscAccountId(forInstanceID: "fixture-copy"),
                                      tool: .deepSeek, source: .apiToken)
        let quota = try await DeepSeekQuotaAdapter(reader: reader).fetch(for: account)
        let credits = try XCTUnwrap(quota.apiCredits)
        XCTAssertTrue(quota.buckets.isEmpty)
        XCTAssertTrue(quota.hasUsageData)
        XCTAssertEqual(credits.source, .officialAPI)
        XCTAssertEqual(credits.wallets.map(\.unit), ["CNY", "USD"])
        XCTAssertEqual(credits.wallets.map { $0.total.flatMap(APICreditWallet.exactMicros) }, [59_370_001, 0])
        XCTAssertEqual(credits.wallets.map { $0.toppedUp.flatMap(APICreditWallet.exactMicros) }, [59_370_000, 0])
        XCTAssertEqual(credits.wallets.map { $0.granted.flatMap(APICreditWallet.exactMicros) }, [1, 0])
        XCTAssertTrue(credits.wallets.allSatisfy { $0.grants.isEmpty })
        XCTAssertNil(credits.nextExpiry(at: quota.queriedAt))
    }

    func testUnavailableInferenceStillReturnsZeroWallet() throws {
        let payload = Data("""
            {"is_available":false,"balance_infos":[
              {"currency":"USD","total_balance":"0","granted_balance":"0.00","topped_up_balance":"0"}
            ]}
            """.utf8)
        let credits = try DeepSeekCreditReader.parse(payload, observedAt: Date()).get()
        XCTAssertTrue(credits.hasAmounts)
        XCTAssertEqual(credits.wallets.first?.total, 0)
    }

    func testMalformedAmountAndEmptyBalanceFailDecoding() {
        for payload in [
            #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"1oops","granted_balance":"0","topped_up_balance":"1"}]}"#,
            #"{"is_available":false,"balance_infos":[]}"#,
        ] {
            XCTAssertEqual(DeepSeekCreditReader.parse(Data(payload.utf8), observedAt: Date()), .failure(.decodingFailed))
        }
    }

    func testRateLimitAndRejectedKeyReturnTypedFailures() async {
        for (status, expected) in [(429, APICreditReadFailure.rateLimited), (401, .denied)] {
            let reader = DeepSeekCreditReader(resolveKey: { _ in "synthetic-key" }, send: { request in
                (Data(), Self.http(request, status: status))
            })
            let result = await reader.readCredits(using: "fixture")
            XCTAssertEqual(result, .failure(expected))
        }
    }

    func testAdapterUsesLocalizedGenericErrors() async {
        let account = AccountIdentity(id: "misc-fixture", tool: .deepSeek, source: .apiToken)
        let cases: [(Int, QuotaError, String)] = [
            (200, .parseFailure(""), L10n.Error.parseFailure),
            (503, .network(""), L10n.Error.network),
            (429, .rateLimited, L10n.Error.rateLimited),
            (401, .credentialRejected(""), L10n.Error.credentialRejected),
        ]
        for (status, expected, message) in cases {
            let reader = DeepSeekCreditReader(resolveKey: { _ in "synthetic-key" }, send: { request in
                (Data(), Self.http(request, status: status))
            })
            do {
                _ = try await DeepSeekQuotaAdapter(reader: reader).fetch(for: account)
                XCTFail("Expected HTTP fixture to fail")
            } catch let error as QuotaError {
                XCTAssertEqual(error, expected)
                XCTAssertEqual(error.userFacingMessage, message)
                XCTAssertEqual(error.agentFacingMessage, expected.agentFacingMessage)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testAccountDiscoveryUsesEachCopyKey() {
        let primary = MiscProviderInstance.defaultInstance(for: .deepSeek)
        let copy = MiscProviderInstance(id: "fixture-copy", tool: .deepSeek)
        let accounts = AccountStore.miscAccounts(for: [primary, copy], hasDeepSeekAPIKey: { $0 == copy.id })
        XCTAssertEqual(accounts.map(\.source), [.notConfigured, .apiToken])
        XCTAssertEqual(accounts.map(\.id), [primary, copy].map { AccountStore.miscAccountId(forInstanceID: $0.id) })
    }

    func testMissingCredentialDoesNotSendRequest() async {
        let reader = DeepSeekCreditReader(resolveKey: { _ in nil }, send: { _ in
            XCTFail("Missing credentials must not send a request")
            throw URLError(.cancelled)
        })
        let result = await reader.readCredits(using: "fixture")
        XCTAssertEqual(result, .failure(.noCredential))
    }

    @MainActor
    func testFailedRefreshPreservesPreviousWalletAndObservationTime() async throws {
        let codes = ResponseCodes()
        let reader = DeepSeekCreditReader(resolveKey: { _ in "synthetic-key" }, send: { request in
            (Self.response, Self.http(request, status: await codes.next()))
        })
        let account = AccountIdentity(id: "misc-fixture", tool: .deepSeek, source: .apiToken)
        let service = try makeQuotaService(adapters: [.deepSeek: DeepSeekQuotaAdapter(reader: reader)],
                                           mockProvider: { false })
        let initial = await service.refresh(account)
        XCTAssertNotNil(initial.apiCredits)
        let retained = await service.refresh(account)
        XCTAssertEqual(retained.apiCredits, initial.apiCredits)
        XCTAssertEqual(retained.error, .rateLimited)
        XCTAssertEqual(service.lastUpdatedByAccount[account.id], initial.queriedAt)
    }

    private static func http(_ request: URLRequest, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private actor ResponseCodes {
        private var codes = [200, 429]
        func next() -> Int { codes.removeFirst() }
    }
}
