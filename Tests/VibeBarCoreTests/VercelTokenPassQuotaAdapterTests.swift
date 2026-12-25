import Foundation
import XCTest
@testable import VibeBarCore

final class VercelTokenPassQuotaAdapterTests: XCTestCase {
    private let account = AccountIdentity(id: "misc-vercelTokenPass", tool: .vercelTokenPass,
                                         alias: "Demo", source: .apiToken)

    private func parse(_ json: String) throws -> AccountQuota {
        try VercelTokenPassQuotaAdapter.parse(Data(json.utf8), account: account, now: Date())
    }

    func testPassIsIndependentOfGatewayBalance() throws {
        let quota = try parse("""
        {"balance":"500","total_used":"120","token_pass":{
          "granted":"5","remaining":"3.75","resets_at":"2027-02-01T00:00:00.000Z",
          "window":{"limit":"1","used":"0.125","resets_at":"2027-01-10T15:30:00Z"}
        }}
        """)
        XCTAssertEqual(quota.buckets.map(\.id), ["vercel.fiveHour", "vercel.monthly"])
        XCTAssertEqual(quota.buckets.map(\.usedPercent), [12.5, 25])
        XCTAssertEqual(quota.buckets.first?.rawWindowSeconds, 18_000)
        XCTAssertEqual(quota.buckets.last?.resetAt, ISO8601DateFormatter().date(from: "2027-02-01T00:00:00Z"))
        XCTAssertEqual(quota.tokenPass?.remainingUSD, 3.75)
        let at = try XCTUnwrap(SyncQuota.seconds(quota.queriedAt))
        XCTAssertEqual(SyncQuota.money(quota.buckets.last?.amount, usedPPM: 250_000, now: at)?.limitMicros, 5_000_000)
        XCTAssertEqual(try JSONDecoder().decode(AccountQuota.self, from: JSONEncoder().encode(quota)), quota)
    }

    func testPlusAndIdleDoNotInventWindows() throws {
        let plus = try parse(#"{"token_pass":{"granted":20,"remaining":"15","window":null}}"#)
        XCTAssertEqual(plus.buckets.map(\.usedPercent), [25])
        let unbounded = try parse(#"{"token_pass":{"remaining":"7","window":null}}"#)
        XCTAssertTrue(unbounded.hasUsageData)
        XCTAssertTrue(unbounded.buckets.isEmpty)
        let idle = try parse(#"{"token_pass":{"remaining":"3","window":{"limit":1,"used":"0","resets_at":null}}}"#)
        XCTAssertTrue(try XCTUnwrap(idle.buckets.first).notStarted)
        XCTAssertEqual(idle.buckets.last?.usedPercent, 40)
        let at = try XCTUnwrap(SyncQuota.seconds(idle.queriedAt))
        XCTAssertNil(SyncQuota.money(idle.buckets.last?.amount, usedPPM: 400_000, now: at))
    }

    func testUnknownIsNotZero() throws {
        let partial = try parse(#"{"token_pass":{"remaining":null,"window":{"limit":1,"used":0.25}}}"#)
        XCTAssertEqual(partial.buckets.map(\.id), ["vercel.fiveHour"])
        for invalid in [#"{"balance":"50"}"#, #"{"token_pass":null}"#,
                        #"{"token_pass":{"remaining":"-1"}}"#,
                        #"{"token_pass":{"window":{"limit":0,"used":0}}}"#] {
            XCTAssertThrowsError(try parse(invalid))
        }
    }

    func testMismatchedInstanceCannotReadAnotherProviderKey() async {
        let adapter = VercelTokenPassQuotaAdapter(session: .shared) { _ in
            XCTFail("Foreign instance reached the credential store")
            return nil
        }
        let foreign = AccountIdentity(id: "misc-openCodeGo", tool: .vercelTokenPass,
                                      alias: "Other", source: .apiToken)
        do {
            _ = try await adapter.fetch(for: foreign)
            XCTFail("Expected missing key")
        } catch { XCTAssertEqual(error as? QuotaError, .noCredential) }
    }

    func testCopyUsesOnlyItsOwnKeyWithoutCookies() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TokenPassTestProtocol.self]
        let adapter = VercelTokenPassQuotaAdapter(session: URLSession(configuration: config)) {
            $0 == "vercelTokenPass-copy" ? "test-copy" : nil
        }
        let instance = AccountIdentity(id: "misc-vercelTokenPass-copy", tool: .vercelTokenPass, alias: "Copy", source: .apiToken)
        let result = try await adapter.fetch(for: instance)
        XCTAssertEqual(result.accountId, instance.id)
        do {
            _ = try await adapter.fetch(for: account)
            XCTFail("Expected missing key")
        } catch { XCTAssertEqual(error as? QuotaError, .noCredential) }
    }
}

private final class TokenPassTestProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertEqual(request.url?.absoluteString, "https://ai-gateway.vercel.sh/v1/credits")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-copy")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertFalse(request.httpShouldHandleCookies)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"token_pass":{"remaining":"2","granted":"5"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
